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
