import Foundation
import Testing
@testable import Codeg

/// What happens when a prompt's answer is lost (review of phase 4): an edit
/// is never run twice, an ask's question is never lost or its row deleted
/// while the server may have it, a sub-agent's message never edits the
/// parent's, and an ask keeps its own mode across a fresh connection.
@MainActor
@Suite struct PromptAdmissionTests {
    private let t0 = Date(timeIntervalSince1970: 1_800_000_000)
    private let server = URL(string: "http://10.0.0.2:3080")!

    private func user(_ id: String, _ text: String, agentID: String?) -> MessageTurn {
        MessageTurn(id: id, role: .user, blocks: [.text(text)], timestamp: t0, agentMessageId: agentID)
    }

    private func error(_ status: Int, _ body: String) -> APIError {
        APIError.from(status: status, body: Data(body.utf8))
    }

    // MARK: Uncertain vs. refused

    @Test func onlyALostAnswerIsUncertain() {
        #expect(PromptAdmission.isUncertain(APIError.transport("The request timed out.")))
        #expect(PromptAdmission.isUncertain(CancellationError()))
        #expect(PromptAdmission.isUncertain(error(502, "<html>Bad Gateway</html>")))
        #expect(PromptAdmission.isUncertain(error(504, "")))
        // The server answered: it did not take it.
        #expect(!PromptAdmission.isUncertain(error(500, #"{"code":"task_execution_failed","message":"x"}"#)))
        #expect(!PromptAdmission.isUncertain(error(400, #"{"code":"invalid_input","message":"edited message refused: busy"}"#)))
        #expect(!PromptAdmission.isUncertain(error(409, #"{"code":"turn_in_progress","message":"x"}"#)))
        #expect(!PromptAdmission.isUncertain(error(404, #"{"code":"connection_not_found","message":"x"}"#)))
        #expect(!PromptAdmission.isUncertain(APIError.unauthorized))
    }

    @Test func theEchoOrTheRunningPromptAdmits() {
        #expect(PromptAdmission.verdict(echoed: true, snapshotPrompt: nil, clientMessageID: "m1") == .admitted)
        #expect(PromptAdmission.verdict(echoed: false, snapshotPrompt: .some("m1"), clientMessageID: "m1") == .admitted)
        #expect(PromptAdmission.verdict(echoed: false, snapshotPrompt: .some("other"), clientMessageID: "m1") == .notAdmitted)
        #expect(PromptAdmission.verdict(echoed: false, snapshotPrompt: .some(nil), clientMessageID: "m1") == .notAdmitted)
        // No answer from the connection: can't tell — nothing is undone.
        #expect(PromptAdmission.verdict(echoed: false, snapshotPrompt: nil, clientMessageID: "m1") == .unknown)
    }

    // MARK: Item 1 — an accepted edit is never run twice

    /// The reload after a lost answer puts the replacement at the same
    /// `turn-N`: the draft finds its message by the agent's id, so a retry
    /// has nothing to rewind instead of rewinding the replacement.
    @Test func aRetryFindsNoMessageOnceTheEditReplacedIt() {
        let original = user("turn-2", "original", agentID: "uuid-original")
        var draft = EditDraft(turn: original, conversationID: 9, agentMessageID: "uuid-original")
        draft.text = "edited"
        #expect(EditDraft.target(in: [user("turn-0", "first", agentID: "u0"), original],
                                 agentMessageID: draft.agentMessageID) == original)
        let afterReload = [user("turn-0", "first", agentID: "u0"), user("turn-2", "edited", agentID: "uuid-replacement")]
        #expect(EditDraft.target(in: afterReload, agentMessageID: draft.agentMessageID) == nil)
    }

    @Test func noRetryWhileTheOutcomeIsOpen() {
        var draft = EditDraft(turn: user("turn-2", "original", agentID: "a"), conversationID: 9, agentMessageID: "a")
        draft.text = "edited"
        #expect(draft.canSend)
        #expect(draft.openAttempt == nil)
        draft.phase = .sending(clientMessageID: "m1")
        #expect(!draft.canSend)
        #expect(draft.openAttempt == "m1")
        draft.phase = .uncertain(clientMessageID: "m1", checking: false)
        #expect(!draft.canSend)
        #expect(draft.openAttempt == "m1")
        draft.phase = .editing
        draft.gone = true
        #expect(!draft.canSend)
    }

    @Test func theDraftKeepsTheOriginalForTheRewindCheck() {
        let turn = MessageTurn(id: "turn-2", role: .user,
                               blocks: [.text("a"), .image(ImageData(data: "iVBO", mimeType: "image/png", uri: nil)), .text("b")],
                               timestamp: t0, agentMessageId: "x")
        let draft = EditDraft(turn: turn, conversationID: 9, agentMessageID: "x")
        #expect(draft.originalText == "a\nb")
        #expect(draft.text == "a\nb")
        #expect(draft.images.count == 1)
        #expect(EditResend.Outcome.uncertain.message != nil)
    }

    // MARK: Item 4 — a sub-agent's message never edits the parent's

    @Test func onlyTheConversationsOwnMessageOpensTheEditor() {
        let parent = [user("turn-0", "first", agentID: "p0"), user("turn-1", "parent's", agentID: "p1")]
        // A delegated child's turn at the same position, its own agent id.
        let child = user("turn-1", "child's", agentID: "c1")
        #expect(EditDraft.ownTurn(child, in: parent) == nil)
        #expect(EditDraft.ownTurn(parent[1], in: parent) == parent[1])
        #expect(EditDraft.ownTurn(user("turn-1", "x", agentID: nil), in: parent) == nil)
    }

    // MARK: Items 2/3 — an ask's question survives, its row is kept

    private func ask(_ phase: PendingAsk.Phase) -> PendingAsk {
        PendingAsk(conversationID: 31, text: "> passage\n[Main](codeg://session/12) why?", attachments: [],
                   phase: phase, agentType: .claudeCode, selection: SelectorPrefs(modeId: "plan"))
    }

    private func detail(turns: [MessageTurn], inFlight: String? = nil) throws -> ConversationDetail {
        let turnsJSON = try String(decoding: JSONSerialization.data(withJSONObject: turns.map { turn -> [String: Any] in
            ["id": turn.id, "role": turn.role.rawValue, "timestamp": "2026-11-29T10:00:00Z",
             "blocks": [["type": "text", "text": "q"]]]
        }), as: UTF8.self)
        let inFlightJSON = inFlight.map { #","in_flight_user_turn_id":"\#($0)""# } ?? ""
        return try CodegJSON.decoder.decode(ConversationDetail.self, from: Data(#"""
        {"summary":{"id":31,"folder_id":4,"agent_type":"claude_code","status":"in_progress","kind":"ask",
          "parent_id":12,"message_count":0,"created_at":"2026-11-29T10:00:00Z","updated_at":"2026-11-29T10:00:00Z"},
         "turns":\#(turnsJSON)\#(inFlightJSON)}
        """#.utf8))
    }

    /// An ask's row is created `in_progress`, so the status says nothing: only
    /// a persisted user message (or one in flight) means the question arrived.
    @Test func anEmptyInProgressAskHasNotReceivedItsQuestion() throws {
        #expect(!PendingAsk.promptArrived(in: try detail(turns: [])))
        #expect(PendingAsk.promptArrived(in: try detail(turns: [user("turn-0", "q", agentID: nil)])))
        #expect(PendingAsk.promptArrived(in: try detail(turns: [], inFlight: "turn-0")))
    }

    @Test func reopeningDropsRestoresOrSends() {
        #expect(ask(.notTried).resolution(promptArrived: true) == .drop)
        #expect(ask(.cutShort).resolution(promptArrived: true) == .drop)
        #expect(ask(.cutShort).resolution(promptArrived: false) == .restore)
        #expect(ask(.notTried).resolution(promptArrived: false) == .send)
    }

    @Test func oneScreenHoldsAParkedQuestionAtATime() {
        let store = PendingAskStore()
        let first = UUID(), second = UUID()
        store.park(ask(.notTried), baseURL: server, token: "t")
        #expect(store.claim(conversationID: 31, baseURL: server, token: "t", owner: first) != nil)
        #expect(store.claim(conversationID: 31, baseURL: server, token: "t", owner: second) == nil)
        // The holder going lets the next screen take it; the question stays.
        store.release(owner: first)
        #expect(store.claim(conversationID: 31, baseURL: server, token: "t", owner: second)?.text == ask(.notTried).text)
        // Another server's conversation 31 is another conversation.
        #expect(store.claim(conversationID: 31, baseURL: URL(string: "http://10.0.0.9:3080")!, token: "t", owner: first) == nil)
        // Admitted: settled for good.
        store.drop(conversationID: 31, baseURL: server, token: "t")
        #expect(store.entry(conversationID: 31, baseURL: server, token: "t") == nil)
    }

    // MARK: Item 5 — an ask keeps its own mode on every connection

    @Test func theDraftsPicksOverrideTheDefaultsOnEveryConnect() {
        let defaults = SelectorPrefs(modeId: "default", configValues: ["model": "sonnet", "effort": "high"])
        var local = AgentOptionsModel.applying(.mode, value: "plan", to: SelectorPrefs())
        local = AgentOptionsModel.applying(.config(id: "model"), value: "opus", to: local)
        let connect = defaults.overlaid(with: local)
        #expect(connect.modeId == "plan")
        #expect(connect.configValues == ["model": "opus", "effort": "high"])
        // No local picks: the defaults as they are.
        #expect(defaults.overlaid(with: nil) == defaults)
        // A reverted pick (nil) leaves nothing local for it.
        #expect(AgentOptionsModel.applying(.config(id: "model"), value: nil, to: local).configValues == nil)
    }
}

/// Round two of the phase-4 review: leaving mid-connect, a queued prompt
/// whose answer was lost, revised recoveries, interrupted rewinds and the
/// ask's selector.
@MainActor
@Suite struct LostPromptTests {
    private let t0 = Date(timeIntervalSince1970: 1_800_000_000)

    private func user(_ id: String, _ text: String, agentID: String? = nil) -> MessageTurn {
        MessageTurn(id: id, role: .user, blocks: [.text(text)], timestamp: t0, agentMessageId: agentID)
    }

    /// Leaving a screen cancels its requests; URLSession reports that as
    /// `URLError.cancelled`, which must read as cancellation (not attempted)
    /// rather than a network failure that rolls a send back.
    @Test func aCancelledRequestIsCancellationNotATransportFailure() async {
        let config = URLSessionConfiguration.ephemeral
        config.waitsForConnectivity = true
        config.timeoutIntervalForRequest = 60
        let client = CodegClient(baseURL: URL(string: "http://192.0.2.1:9")!, token: "t",
                                 session: URLSession(configuration: config))
        let request = Task { try await client.connect(agentType: .claudeCode, workingDir: "/tmp", sessionId: nil,
                                                      preferredModeId: nil, preferredConfigValues: nil,
                                                      conversationId: 31) }
        try? await Task.sleep(for: .milliseconds(150))
        request.cancel()
        do {
            _ = try await request.value
            Issue.record("a cancelled request can't succeed")
        } catch {
            #expect(error is CancellationError, "got \(error)")
            #expect(!(error is APIError))
        }
    }

    @Test func aLostPromptIsSettledOnlyByEvidence() {
        #expect(PromptAdmission.settle(running: .some("m1"), transcriptHasIt: nil, clientMessageID: "m1") == .admitted)
        #expect(PromptAdmission.settle(running: nil, transcriptHasIt: true, clientMessageID: "m1") == .admitted)
        #expect(PromptAdmission.settle(running: .some(nil), transcriptHasIt: false, clientMessageID: "m1") == .notAdmitted)
        // Running someone else's prompt, or no answer at all: still open —
        // the queue stays held.
        #expect(PromptAdmission.settle(running: .some("other"), transcriptHasIt: false, clientMessageID: "m1") == .unknown)
        #expect(PromptAdmission.settle(running: nil, transcriptHasIt: false, clientMessageID: "m1") == .unknown)
        #expect(PromptAdmission.settle(running: .some(nil), transcriptHasIt: nil, clientMessageID: "m1") == .unknown)
    }

    @Test func theTranscriptHoldsAPromptBySameWords() {
        let turns = [user("turn-4", "run  the\ntests"), MessageTurn(id: "turn-5", role: .assistant,
                                                                     blocks: [.text("ok")], timestamp: t0)]
        #expect(PromptAdmission.transcript(turns, holdsUserText: "run the tests"))
        #expect(!PromptAdmission.transcript(turns, holdsUserText: "ok"))
        #expect(!PromptAdmission.transcript(turns, holdsUserText: "  "))
    }

    /// A late echo takes back what was restored only while the user hasn't
    /// touched it — text and images as one.
    @Test func aRestoredDraftIsClearedOnlyWhileUntouched() {
        let image = Attachment(name: "a", mimeType: "image/png", data: Data([1, 2]))
        let restored = PromptAdmission.RestoredDraft(text: "why?", attachments: [image])
        #expect(restored.isUntouched(draft: "why?", attachments: [image]))
        #expect(!restored.isUntouched(draft: "why? and how?", attachments: [image]))
        #expect(!restored.isUntouched(draft: "why?", attachments: []))
        #expect(!restored.isUntouched(draft: "why?", attachments: [image, image]))
    }

    /// The original missing is not proof the edit went in: the server can
    /// cut back before admitting the replacement. Only the replacement is.
    @Test func onlyTheReplacementProvesAnInterruptedEdit() {
        var draft = EditDraft(turn: user("turn-2", "original", agentID: "orig"), conversationID: 9, agentMessageID: "orig")
        draft.text = "edited"
        let cutBack = [user("turn-0", "first", agentID: "u0")]
        #expect(EditDraft.target(in: cutBack, agentMessageID: "orig") == nil)
        #expect(!draft.replacementShown(in: cutBack))
        #expect(draft.replacementShown(in: cutBack + [user("turn-1", "edited", agentID: "new")]))
        // Unchanged text: the original itself is not its replacement.
        var same = EditDraft(turn: user("turn-2", "original", agentID: "orig"), conversationID: 9, agentMessageID: "orig")
        same.text = "original"
        #expect(!same.replacementShown(in: [user("turn-2", "original", agentID: "orig")]))
        #expect(same.replacementShown(in: [user("turn-2", "original", agentID: "new")]))
    }

    @Test func aGoneEditKeepsItsTextAndImagesForANewMessage() {
        let turn = MessageTurn(id: "turn-2", role: .user,
                               blocks: [.text("q"), .image(ImageData(data: Data([7, 8]).base64EncodedString(),
                                                                     mimeType: "image/png", uri: nil))],
                               timestamp: t0, agentMessageId: "orig")
        let draft = EditDraft(turn: turn, conversationID: 9, agentMessageID: "orig")
        #expect(draft.imagesAsAttachments.map(\.data) == [Data([7, 8])])
        #expect(draft.imagesAsAttachments.first?.mimeType == "image/png")
    }

    /// The ask's sheet starts from what its connect sends — not the saved
    /// default it would no longer apply.
    @Test func theSelectorSeedsFromTheEffectivePreferences() {
        let options = AgentOptionsModel(client: CodegClient(baseURL: URL(string: "http://127.0.0.1:9")!, token: "t"))
        options.effectivePreferences = { _ in SelectorPrefs(modeId: "acceptEdits", configValues: ["model": "opus"]) }
        #expect(options.seedPreferences(for: .claudeCode) == SelectorPrefs(modeId: "acceptEdits", configValues: ["model": "opus"]))
    }
}
