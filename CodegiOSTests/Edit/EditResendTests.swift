import Foundation
import Testing
@testable import Codeg

/// "Edit and resend" (codeg 0.49, desktop `isEditableUserTurn` /
/// `handleEditUserTurn`): which messages offer it, what the request carries,
/// and — above all — that `rewind` reaches no connection that hasn't said it
/// rewinds. An older server ignores the key and would send the edit as a new
/// message, so the counterfactual cases below are the ones that matter.
@MainActor
@Suite struct EditResendTests {
    private let t0 = Date(timeIntervalSince1970: 1_800_000_000)

    private func user(_ id: String, _ text: String = "q", agentID: String? = "uuid-\(UUID().uuidString)",
                      blocks extra: [ContentBlock] = []) -> MessageTurn {
        MessageTurn(id: id, role: .user, blocks: [.text(text)] + extra, timestamp: t0, agentMessageId: agentID)
    }

    private func reply(_ id: String) -> MessageTurn {
        MessageTurn(id: id, role: .assistant, blocks: [.text("a")], timestamp: t0, agentMessageId: "msg_1")
    }

    private func encode(_ body: some Encodable) throws -> [String: Any] {
        let data = try CodegJSON.encoder.encode(body)
        return try #require(try JSONSerialization.jsonObject(with: data) as? [String: Any])
    }

    // MARK: Which messages

    @Test func theFirstMessageAndUnnamedOnesAreNotEditable() {
        let turns = [user("turn-0", agentID: "u0"), reply("turn-1"), user("turn-2", agentID: "u2"),
                     user("turn-3", agentID: nil)]
        let first = EditResend.firstUserTurnID(in: turns, windowOffset: 0)
        #expect(first == "turn-0")
        #expect(EditResend.blocker(for: turns[0], firstUserTurnID: first) == .firstMessage)
        #expect(EditResend.blocker(for: turns[1], firstUserTurnID: first) == .notUserMessage)
        #expect(EditResend.blocker(for: turns[2], firstUserTurnID: first) == nil)
        #expect(EditResend.blocker(for: turns[3], firstUserTurnID: first) == .unnamed)
        // A blank id names nothing either.
        #expect(EditResend.blocker(for: user("turn-4", agentID: "  "), firstUserTurnID: first) == .unnamed)
    }

    @Test func aPagedWindowCannotTellTheFirstMessage() {
        let turns = [user("turn-40", agentID: "u40"), reply("turn-41")]
        #expect(EditResend.firstUserTurnID(in: turns, windowOffset: 40) == nil)
        #expect(EditResend.blocker(for: turns[0], firstUserTurnID: nil) == nil)
        // No window at all is the whole transcript.
        #expect(EditResend.firstUserTurnID(in: turns, windowOffset: nil) == "turn-40")
    }

    /// U10: an image whose data the transcript didn't keep makes the message
    /// not editable (shown with the reason), rather than resent without it.
    @Test func aMessageWithAnImageWithoutDataIsNotEditable() {
        let kept = user("turn-2", blocks: [.image(ImageData(data: "iVBORw0K", mimeType: "image/png", uri: nil))])
        let lost = user("turn-3", blocks: [.image(ImageData(data: "", mimeType: "image/png", uri: "file:///a.png"))])
        #expect(EditResend.blocker(for: kept, firstUserTurnID: "turn-0") == nil)
        #expect(EditResend.blocker(for: lost, firstUserTurnID: "turn-0") == .imagesNotStored)
        #expect(EditResend.target(for: lost, firstUserTurnID: "turn-0") == nil)
        // Shown (greyed, with why) — the other blockers hide the entry.
        #expect(EditResend.showsEntry(despite: .imagesNotStored))
        #expect(!EditResend.showsEntry(despite: .unnamed))
        #expect(!EditResend.showsEntry(despite: .firstMessage))
        #expect(EditResend.showsEntry(despite: nil))
    }

    @Test func theTargetCarriesTheOriginalTextAndTheImagesGoAgain() throws {
        let image = ImageData(data: "iVBORw0K", mimeType: "image/png", uri: "file:///shot.png")
        let turn = MessageTurn(id: "turn-2", role: .user,
                               blocks: [.text("first  part"), .image(image), .text("second\npart")],
                               timestamp: t0, agentMessageId: "c1a2")
        let target = try #require(EditResend.target(for: turn, firstUserTurnID: "turn-0"))
        #expect(target == RewindTargetBody(agentMessageId: "c1a2", text: "first  part\nsecond\npart"))
        #expect(EditResend.images(of: turn) == [image])
    }

    // MARK: The wire

    @Test func theRewindTargetEncodesCamelCase() throws {
        let json = try encode(RewindTargetBody(agentMessageId: "c1a2", text: "hello"))
        #expect(json.keys.sorted() == ["agentMessageId", "text"])
        #expect(json["agentMessageId"] as? String == "c1a2")
    }

    /// Every other prompt goes out without the key at all — not as null.
    @Test func anOrdinaryPromptCarriesNoRewindKey() throws {
        let json = try encode(PromptBody(connectionId: "c", blocks: [.text("hi")], folderId: 1,
                                         conversationId: 2, clientMessageId: "m"))
        #expect(json["rewind"] == nil)
        #expect(json.keys.sorted() == ["blocks", "clientMessageId", "connectionId", "conversationId", "folderId"])
    }

    @Test func anEditBodyCarriesTheEditedTextTheImagesAndTheRewind() throws {
        let image = ImageData(data: "iVBORw0K", mimeType: "image/png", uri: nil)
        let reading = RewindReading(connectionID: "conn-1", supported: true)
        let body = try #require(EditResend.promptBody(
            connection: "conn-1", reading: reading, text: "edited", images: [image], folderId: 3,
            conversationId: 9, clientMessageId: "m-1",
            rewind: RewindTargetBody(agentMessageId: "c1a2", text: "original")))
        let json = try encode(body)
        let rewind = try #require(json["rewind"] as? [String: Any])
        #expect(rewind["agentMessageId"] as? String == "c1a2")
        #expect(rewind["text"] as? String == "original")
        let blocks = try #require(json["blocks"] as? [[String: Any]])
        #expect(blocks.count == 2)
        #expect(blocks[0]["type"] as? String == "text")
        #expect(blocks[0]["text"] as? String == "edited")
        #expect(blocks[1]["type"] as? String == "image")
        #expect(blocks[1]["mime_type"] as? String == "image/png")
        #expect(json["conversationId"] as? Int == 9)
    }

    // MARK: Gating — the counterfactuals

    /// No reading (not connected, or a server that never sends one), a
    /// reading of false, or another connection's reading: no body with
    /// `rewind` is built at all.
    @Test func noRewindGoesOutWithoutThatConnectionsOwnYes() {
        func body(_ reading: RewindReading?) -> PromptBody? {
            EditResend.promptBody(connection: "conn-1", reading: reading, text: "edited", images: [],
                                  folderId: nil, conversationId: 9, clientMessageId: "m",
                                  rewind: RewindTargetBody(agentMessageId: "c1a2", text: "original"))
        }
        #expect(body(nil) == nil)
        #expect(body(RewindReading(connectionID: "conn-1", supported: false)) == nil)
        #expect(body(RewindReading(connectionID: "conn-other", supported: true)) == nil)
        #expect(body(RewindReading(connectionID: "conn-1", supported: true)) != nil)
    }

    @Test func theEditIsOfferedOnlyForTheScreensOwnConnection() {
        let yes = RewindReading(connectionID: "conn-1", supported: true)
        #expect(EditResend.connection(for: nil, sending: "conn-1", watched: "conn-1") == nil)
        #expect(EditResend.connection(for: RewindReading(connectionID: "conn-1", supported: false),
                                      sending: "conn-1", watched: nil) == nil)
        #expect(EditResend.connection(for: yes, sending: nil, watched: nil) == nil)
        #expect(EditResend.connection(for: yes, sending: "conn-2", watched: "conn-3") == nil)
        #expect(EditResend.connection(for: yes, sending: "conn-1", watched: nil) == "conn-1")
        // Between turns the screen only watches the connection.
        #expect(EditResend.connection(for: yes, sending: nil, watched: "conn-1") == "conn-1")
    }

    /// A v0.48 server's snapshot has no `rewind_supported`: it reads false,
    /// so the edit stays hidden and no body can be built from it.
    @Test func aSnapshotWithoutTheKeyReadsFalse() throws {
        let old = try CodegJSON.decoder.decode(LiveSessionSnapshot.self, from: Data(#"""
        {"connection_id":"conn-1","status":"connected","fork_supported":true,"active_tool_calls":[]}
        """#.utf8))
        let oldReading = EditResend.reading(from: old, connection: "conn-1")
        #expect(oldReading == RewindReading(connectionID: "conn-1", supported: false))
        #expect(EditResend.connection(for: oldReading, sending: "conn-1", watched: nil) == nil)
        #expect(!EditResend.mayRewind(on: "conn-1", reading: oldReading))

        let new = try CodegJSON.decoder.decode(LiveSessionSnapshot.self, from: Data(#"""
        {"connection_id":"conn-1","status":"connected","fork_supported":true,"rewind_supported":true}
        """#.utf8))
        #expect(EditResend.mayRewind(on: "conn-1", reading: EditResend.reading(from: new, connection: "conn-1")))
    }

    @Test func theRewindSupportedEventDecodes() throws {
        let event = try CodegJSON.decoder.decode(AcpEvent.self, from: Data(#"""
        {"type":"rewind_supported","supported":true}
        """#.utf8))
        #expect(event == .rewindSupported(supported: true))
        let off = try CodegJSON.decoder.decode(AcpEvent.self, from: Data(#"""
        {"type":"rewind_supported","supported":false}
        """#.utf8))
        #expect(off == .rewindSupported(supported: false))
        // Without the flag it says nothing at all.
        let bare = try CodegJSON.decoder.decode(AcpEvent.self, from: Data(#"{"type":"rewind_supported"}"#.utf8))
        #expect(bare == .unknown(type: "rewind_supported"))
    }

    @Test func aTranscriptTurnCarriesItsAgentMessageId() throws {
        let turn = try CodegJSON.decoder.decode(MessageTurn.self, from: Data(#"""
        {"id":"turn-2","role":"user","blocks":[{"type":"text","text":"hi"}],
         "timestamp":"2026-11-29T10:00:00Z","agent_message_id":"3f1c-uuid"}
        """#.utf8))
        #expect(turn.agentMessageId == "3f1c-uuid")
        let older = try CodegJSON.decoder.decode(MessageTurn.self, from: Data(#"""
        {"id":"turn-2","role":"user","blocks":[],"timestamp":"2026-11-29T10:00:00Z"}
        """#.utf8))
        #expect(older.agentMessageId == nil)
    }

    // MARK: Answers

    @Test func aRefusalIsReadOutOfTheServersMessage() {
        let refused = APIError.from(status: 400, body: Data(#"""
        {"code":"invalid_input","message":"edited message refused: beforeCompaction"}
        """#.utf8))
        #expect(refused.rewindRefusedReason == "beforeCompaction")
        #expect(EditResend.outcome(for: refused) == .refused(reason: "beforeCompaction"))
        let plain = APIError.from(status: 400, body: Data(#"{"code":"invalid_input","message":"bad"}"#.utf8))
        #expect(plain.rewindRefusedReason == nil)
        #expect(APIError.rewindRefusedReason(in: "turn already in progress") == nil)
    }

    @Test func aRunningTurnIsBusyAndAProtocolErrorFails() {
        let busy = APIError.from(status: 409, body: Data(#"{"code":"turn_in_progress","message":"x"}"#.utf8))
        #expect(EditResend.outcome(for: busy) == .busy)
        let mismatch = APIError.from(status: 500, body: Data(#"""
        {"code":"task_execution_failed","message":"The message to edit is not in the agent's history; reopen the conversation and try again"}
        """#.utf8))
        guard case .failed = EditResend.outcome(for: mismatch) else {
            Issue.record("a history mismatch is a failure, not a refusal")
            return
        }
    }

    @Test func everyRefusalReasonHasItsWords() {
        let reasons = ["busy", "backgroundWork", "beforeCompaction", "clearedContext", "unavailable"]
        let texts = Set(reasons.map(EditResend.refusalText))
        #expect(texts.count == reasons.count)
        #expect(EditResend.refusalText("persistFailed") == EditResend.refusalText("somethingNew"))
        #expect(!texts.contains(EditResend.refusalText("persistFailed")))
    }
}
