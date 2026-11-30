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

    private let question = PendingAsk.Payload(text: "> passage\n[Main](codeg://session/12) why?", attachments: [])
    private let revision = PendingAsk.Payload(text: "> passage\n[Main](codeg://session/12) why, exactly?", attachments: [])

    /// Never tried: the one a reopened ask sends by itself.
    private func neverTried() -> PendingAsk {
        PendingAsk(conversationID: 31, agentType: .claudeCode, selection: SelectorPrefs(modeId: "plan"),
                   unsent: question, autoSend: true)
    }

    /// Went out, answer cut short.
    private func inDoubt(revised: Bool = false) -> PendingAsk {
        PendingAsk(conversationID: 31, agentType: .claudeCode, selection: SelectorPrefs(modeId: "plan"),
                   attempt: .init(clientMessageID: "m1", payload: question), unsent: revised ? revision : nil)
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
        #expect(neverTried().resolution(promptArrived: false) == .send(question))
        // A user message there that this screen never sent: not replayed over it.
        #expect(neverTried().resolution(promptArrived: true) == .restore(question, fromAttempt: nil))
        // Any user message is no proof of the attempt (round 4, item A): it
        // is settled only by its echo or `Attempt.landed` — until then, back
        // to the composer.
        #expect(inDoubt().resolution(promptArrived: true) == .restore(question, fromAttempt: "m1"))
        #expect(inDoubt().resolution(promptArrived: false) == .restore(question, fromAttempt: "m1"))
    }

    /// Round 3, item 3: the attempt showing up settles only the attempt —
    /// the revision made after it stays, for the user.
    @Test func confirmingTheAttemptKeepsTheRevision() throws {
        #expect(inDoubt(revised: true).resolution(promptArrived: true) == .restore(revision, fromAttempt: nil))
        let rest = try #require(inDoubt(revised: true).confirmingAttempt())
        #expect(rest.attempt == nil)
        #expect(rest.unsent == revision)
        #expect(!rest.autoSend)
        #expect(inDoubt().confirmingAttempt() == nil)
    }

    /// Round 3, item 7: stopped before it went out, it is the user's again —
    /// restored, never sent by itself.
    @Test func aStoppedQuestionIsNeverReplayed() {
        var stopped = neverTried()
        stopped.autoSend = false
        #expect(stopped.resolution(promptArrived: false) == .restore(question, fromAttempt: nil))
    }

    @Test func oneScreenHoldsAParkedQuestionAtATime() {
        let store = PendingAskStore()
        let first = UUID(), second = UUID()
        store.park(neverTried(), baseURL: server, token: "t")
        #expect(store.claim(conversationID: 31, baseURL: server, token: "t", owner: first) != nil)
        #expect(store.claim(conversationID: 31, baseURL: server, token: "t", owner: second) == nil)
        // The holder going lets the next screen take it; the question stays.
        store.release(owner: first)
        #expect(store.claim(conversationID: 31, baseURL: server, token: "t", owner: second)?.unsent == question)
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
        // Round 3, item 2: idle and not found (an image-only prompt has no
        // words to find; the turn may be over) is not a refusal — held.
        #expect(PromptAdmission.settle(running: .some(nil), transcriptHasIt: false, clientMessageID: "m1") == .unknown)
        // Running someone else's prompt, or no answer at all: still open —
        // the queue stays held.
        #expect(PromptAdmission.settle(running: .some("other"), transcriptHasIt: false, clientMessageID: "m1") == .unknown)
        #expect(PromptAdmission.settle(running: nil, transcriptHasIt: false, clientMessageID: "m1") == .unknown)
        #expect(PromptAdmission.settle(running: .some(nil), transcriptHasIt: nil, clientMessageID: "m1") == .unknown)
    }

    private func image(_ bytes: [UInt8]) -> Codeg.Attachment {
        Codeg.Attachment(name: "shot", mimeType: "image/png", data: Data(bytes))
    }

    private func sent(_ id: String, _ text: String, images: [Codeg.Attachment] = []) -> MessageTurn {
        MessageTurn(id: id, role: .user,
                    blocks: [ContentBlock.text(text)] + images.map { ContentBlock.image(ImageData(data: $0.base64, mimeType: $0.mimeType, uri: nil)) },
                    timestamp: t0)
    }

    /// Round 4, item A: the ask's first question (before the revision's
    /// baseline) doesn't prove the revision landed; one after it does.
    @Test func onlyAMatchAfterTheBaselineConfirmsAnAttempt() {
        let revision = PendingAsk.Attempt(clientMessageID: "m2", payload: .init(text: "why, exactly?", attachments: []),
                                          baseline: 2)
        let original = [sent("turn-0", "why, exactly?"), MessageTurn(id: "turn-1", role: .assistant,
                                                                      blocks: [.text("because")], timestamp: t0)]
        #expect(!revision.landed(in: original, offset: 0))
        #expect(revision.landed(in: original + [sent("turn-2", "why,  exactly?")], offset: 0))
        // Paged: an older page wholly before the baseline proves nothing.
        #expect(!revision.landed(in: [sent("turn-0", "why, exactly?")], offset: 0))
        #expect(revision.landed(in: [sent("turn-5", "why, exactly?")], offset: 5))
    }

    /// Android addendum: full content, not counts — a retry with the
    /// screenshot swapped is another message; an image alone matches by data.
    @Test func anAttemptMatchesByTextAndImageContent() {
        let attempt = PendingAsk.Attempt(clientMessageID: "m1",
                                         payload: .init(text: "look", attachments: [image([1, 2])]), baseline: 0)
        #expect(attempt.landed(in: [sent("turn-0", "look", images: [image([1, 2])])], offset: 0))
        #expect(!attempt.landed(in: [sent("turn-0", "look", images: [image([9, 9])])], offset: 0))
        #expect(!attempt.landed(in: [sent("turn-0", "look")], offset: 0))
        let imageOnly = PendingAsk.Attempt(clientMessageID: "m1", payload: .init(text: "", attachments: [image([3])]),
                                           baseline: 0)
        #expect(imageOnly.landed(in: [sent("turn-0", "", images: [image([3])])], offset: 0))
        #expect(!imageOnly.landed(in: [sent("turn-0", "", images: [image([4])])], offset: 0))
        // Nothing to match on: never "found".
        let empty = PendingAsk.Attempt(clientMessageID: nil, payload: .init(text: " ", attachments: []), baseline: 0)
        #expect(!empty.landed(in: [sent("turn-0", "")], offset: 0))
    }

    /// Round 4, item 2: a queued message in doubt is passed by — only its own
    /// Retry sends it.
    @Test func aPausedQueuedMessageIsPassedBy() {
        var queue = MessageQueue()
        let doubtful = QueuedPrompt(text: "", attachments: [image([1])])
        let next = QueuedPrompt(text: "next")
        queue.enqueue(doubtful)
        queue.enqueue(next)
        #expect(queue.hasItems(except: [doubtful.id]))
        #expect(queue.dequeue(skipping: [doubtful.id])?.id == next.id)
        #expect(!queue.hasItems(except: [doubtful.id]))
        #expect(queue.dequeue(skipping: [doubtful.id]) == nil)
        #expect(queue.items.map(\.id) == [doubtful.id])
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
        // The original sat at global index 42 (window from 40); the
        // transcript then held agent ids u40 and orig.
        var draft = EditDraft(turn: user("turn-42", "original", agentID: "orig"), conversationID: 9, agentMessageID: "orig")
        draft.text = "edited"
        draft.cutIndex = 42
        draft.knownAgentIDs = ["u40", "orig", "u41-old"]
        let before = [user("turn-40", "first", agentID: "u40"), MessageTurn(id: "turn-41", role: .assistant,
                                                                          blocks: [.text("a")], timestamp: t0)]
        // Cut back, the replacement not admitted (yet): not proof.
        #expect(!draft.replacementShown(in: before, offset: 40))
        // A NEW user turn at the cut point saying the edit: proof.
        #expect(draft.replacementShown(in: before + [user("turn-42", "edited", agentID: "new")], offset: 40))
        // Round 3, item 5: an OLDER message saying the same is not.
        let olderSame = [user("turn-40", "edited", agentID: "u40"), before[1]]
        #expect(!draft.replacementShown(in: olderSame, offset: 40))
        // At the cut point, but a message the transcript already had.
        #expect(!draft.replacementShown(in: before + [user("turn-42", "edited", agentID: "u41-old")], offset: 40))
        // Another text at the cut point (someone else's message).
        #expect(!draft.replacementShown(in: before + [user("turn-42", "something else", agentID: "new")], offset: 40))
        // Unknown cut point: nothing proves it.
        var unplaced = draft
        unplaced.cutIndex = nil
        #expect(!unplaced.replacementShown(in: before + [user("turn-42", "edited", agentID: "new")], offset: 40))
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

/// Round 3, item 4: a restore beside what the user typed is never marked as
/// restored, so a late confirmation can't clear their input.
@MainActor
@Suite struct RestoredDraftMarkingTests {
    @Test func onlyARestoreIntoAnEmptyComposerIsClearable() {
        let image = Attachment(name: "a", mimeType: "image/png", data: Data([1]))
        // Typed a follow-up while the image send was pending: the old image
        // went back beside it — nothing is marked.
        #expect(PromptAdmission.RestoredDraft.marking(before: "follow-up", [], after: "follow-up", [image]) == nil)
        #expect(PromptAdmission.RestoredDraft.marking(before: "", [image], after: "old text", [image]) == nil)
        // An empty composer: all of it came from the attempt.
        #expect(PromptAdmission.RestoredDraft.marking(before: "  ", [], after: "", [image])
                == PromptAdmission.RestoredDraft(text: "", attachments: [image]))
    }
}

/// Round 5: a message put back (after Stop, a failed creation, a reopened
/// ask) never drops what the user typed, nor is dropped beside it.
@MainActor
@Suite struct PutBackTests {
    private let one = Codeg.Attachment(name: "a", mimeType: "image/png", data: Data([1]))
    private let two = Codeg.Attachment(name: "b", mimeType: "image/png", data: Data([2]))

    @Test func intoAnEmptyComposerItIsTheWholeDraft() {
        let merged = PromptAdmission.putBack("> q\nwhy?", [one], into: "  ", [])
        #expect(merged.draft == "> q\nwhy?")
        #expect(merged.attachments.map(\.data) == [one.data])
        #expect(merged.whole)
    }

    @Test func besideTypedTextItGoesAboveAndIsNotClearable() {
        let merged = PromptAdmission.putBack("why?", [one], into: "follow-up", [two])
        #expect(merged.draft == "why?\n\nfollow-up")
        #expect(merged.attachments.map(\.data) == [one.data, two.data])
        #expect(!merged.whole)
        // An image alone beside typed text: the text stays as typed.
        let imageOnly = PromptAdmission.putBack("", [one], into: "follow-up", [])
        #expect(imageOnly.draft == "follow-up")
        #expect(imageOnly.attachments.map(\.data) == [one.data])
        #expect(!imageOnly.whole)
    }
}

/// Round 6: putting a message back twice (a screen coming back to its own
/// recovery) adds nothing, and every image put in is its own copy.
@MainActor
@Suite struct PutBackIdempotenceTests {
    private let shot = Codeg.Attachment(name: "shot", mimeType: "image/png", data: Data([5, 6]))

    @Test func aSecondPutBackOfTheSameMessageAddsNothing() {
        let first = PromptAdmission.putBack("why?", [shot], into: "", [])
        let again = PromptAdmission.putBack("why?", [shot], into: first.draft, first.attachments)
        #expect(again.draft == first.draft)
        #expect(again.attachments == first.attachments)
        #expect(again.whole)
        // Beside typed text too.
        let beside = PromptAdmission.putBack("why?", [shot], into: "follow-up", [])
        let besideAgain = PromptAdmission.putBack("why?", [shot], into: beside.draft, beside.attachments)
        #expect(besideAgain.draft == beside.draft)
        #expect(besideAgain.attachments.count == 1)
        #expect(!besideAgain.whole)
    }

    @Test func everyPutBackImageIsAFreshCopy() {
        let merged = PromptAdmission.putBack("", [shot], into: "", [])
        #expect(merged.attachments.count == 1)
        #expect(merged.attachments[0].data == shot.data)
        #expect(merged.attachments[0].id != shot.id)
        // The same image again, beside a copy already there, by content:
        // nothing added — and two copies never share an id.
        let twoShots = PromptAdmission.putBack("", [shot, shot], into: "", merged.attachments)
        #expect(twoShots.attachments.count == 3)
        #expect(Set(twoShots.attachments.map(\.id)).count == 3)
    }
}

/// Round 7: a returning screen never writes an older draft over a newer one,
/// and put-back matches whole messages, never substrings.
@MainActor
@Suite struct ParkedRevisionTests {
    private let server = URL(string: "http://10.0.0.2:3080")!

    private func entry(unsent text: String) -> PendingAsk {
        PendingAsk(conversationID: 31, agentType: .claudeCode, selection: SelectorPrefs(),
                   unsent: .init(text: text, attachments: []))
    }

    @Test func everySaveIsANewRevision() {
        let store = PendingAskStore()
        let first = store.park(entry(unsent: "v1"), baseURL: server, token: "t")
        let second = store.park(entry(unsent: "v2"), baseURL: server, token: "t")
        #expect(second == first + 1)
        #expect(store.entry(conversationID: 31, baseURL: server, token: "t")?.revision == second)
    }

    @Test func aReturningScreenAdoptsANewerDraft() {
        var stored = entry(unsent: "newer, from the second screen")
        stored.revision = 5
        let old = PendingAsk.Payload(text: "older", attachments: [])
        // Nothing newer: keep the composer.
        #expect(stored.reclaim(seenRevision: 5, composerThen: old, composerNow: old) == .keep)
        // Newer, composer untouched since this screen saved: replace.
        #expect(stored.reclaim(seenRevision: 3, composerThen: old, composerNow: old)
                == .replace(.init(text: "newer, from the second screen", attachments: [])))
        // Newer, and the user typed here since: the newer goes above.
        #expect(stored.reclaim(seenRevision: 3, composerThen: old,
                               composerNow: .init(text: "older, plus more", attachments: []))
                == .merge(.init(text: "newer, from the second screen", attachments: [])))
        // Never saw it: nothing to compare (first recovery handles it).
        #expect(stored.reclaim(seenRevision: nil, composerThen: nil, composerNow: old) == .keep)
    }

    @Test func putBackMatchesTheWholeMessageNotASubstring() {
        let restored = PromptAdmission.putBack("go", [], into: "The goal is to ship", [])
        #expect(restored.draft == "go\n\nThe goal is to ship")
        // Already there as the whole draft, or as the block at its start.
        #expect(PromptAdmission.putBack("go", [], into: "go", []).draft == "go")
        #expect(PromptAdmission.putBack("go", [], into: "go\n\nThe goal is to ship", []).draft
                == "go\n\nThe goal is to ship")
        // At the end, not the start: not a put-back of it.
        #expect(PromptAdmission.putBack("ship", [], into: "The goal is to ship", []).draft
                == "ship\n\nThe goal is to ship")
    }
}
