import Foundation
import Testing
@testable import Codeg

/// Antigravity tells a failed executor as an ordinary reply chunk, then the
/// server reads the typed record off its trajectory and marks it
/// `echoed_in_reply` (codeg ≥ 0.48.1). The failure line takes the place of
/// those words in the live reply — said once, as on reload. Fixtures from the
/// desktop's fe17c5e16 tests.
@MainActor
@Suite struct EchoedFailureTests {
    private func turn(_ chunks: [String]) -> LiveTurn {
        let live = LiveTurn()
        for chunk in chunks { live.appendText(chunk) }
        return live
    }

    private func texts(_ live: LiveTurn) -> [String] {
        live.segments.compactMap { if case .text(let run) = $0 { return run.fullText }; return nil }
    }

    private func record(_ title: String, echoed: Bool = true, revision: Int = 1) -> SessionFailureRecord {
        SessionFailureRecord(id: "f-1", revision: revision, category: "limit", severity: "error",
                             title: title, echoedInReply: echoed)
    }

    @Test func theAccountIsCutOutAndTheRestRejoined() {
        let account = "Your current account is not eligible."
        let live = turn(["Let me look first.\(account)", "\n\nSources: x"])
        #expect(live.dropEchoedFailureText(account))
        #expect(texts(live) == ["Let me look first.\n\nSources: x"])
    }

    @Test func aReplyThatWasOnlyTheAccountLeavesNothing() {
        let account = "Usage Limit Reached\n\nYou have reached your quota."
        let live = turn([account])
        live.dropEchoedFailureText(account)
        #expect(live.segments.isEmpty)
    }

    @Test func onlyTheLastOccurrenceGoes() {
        let live = turn(["Quota exceeded. Retrying. Quota exceeded."])
        live.dropEchoedFailureText("Quota exceeded.")
        #expect(texts(live) == ["Quota exceeded. Retrying."])
    }

    @Test func surroundingWhitespaceOnEitherSideIsForgiven() {
        let live = turn(["Hello\n\n  Quota exceeded.  \n"])
        live.dropEchoedFailureText("  Quota exceeded.\n")
        #expect(texts(live) == ["Hello"])
    }

    @Test func theLastTextRunIsSearchedEvenWithAToolAfterIt() {
        let live = turn(["Working. Quota exceeded."])
        live.upsertToolCall(id: "t1", title: "Read", kind: "read", status: "completed",
                            rawInput: nil, rawOutput: nil, content: nil)
        live.dropEchoedFailureText("Quota exceeded.")
        #expect(texts(live) == ["Working."])
        #expect(live.segments.count == 2)
    }

    @Test func textTheAccountIsntInStays() {
        let live = turn(["Set the banner to: The connection was lost"])
        #expect(!live.dropEchoedFailureText("Quota exceeded."))
        #expect(texts(live) == ["Set the banner to: The connection was lost"])
    }

    /// The terminal record on the running turn: one failure line, in the
    /// agent's words, and no copy of them left in the reply. Reverting the
    /// drop in `applyTerminalFailure` leaves the text segment — this fails.
    @Test func aTerminalEchoedRecordLeavesOneFailureLineAndNoReply() {
        let account = "You have exhausted your quota."
        let live = turn([account])
        #expect(SessionDetailViewModel.applyTerminalFailure(record(account), to: live, turnActive: true))
        #expect(live.segments.isEmpty)
        #expect(live.errorMessage == account)
        #expect(live.errorFromAgent)
    }

    @Test func anUnmarkedRecordKeepsTheReply() {
        let account = "You have exhausted your quota."
        let live = turn([account])
        #expect(SessionDetailViewModel.applyTerminalFailure(record(account, echoed: false), to: live, turnActive: true))
        #expect(texts(live) == [account])
        #expect(live.errorMessage == account)
    }

    /// A turn that already ended (the desktop's prompting guard) is left alone.
    @Test func aSettledTurnIsNotRewritten() {
        let account = "You have exhausted your quota."
        let live = turn([account])
        #expect(!SessionDetailViewModel.applyTerminalFailure(record(account), to: live, turnActive: false))
        #expect(texts(live) == [account])
        #expect(live.errorMessage == nil)
    }

    @Test func recordAndSnapshotDecodeTheNewFields() throws {
        let rec = try CodegJSON.decoder.decode(SessionFailureRecord.self, from: Data(#"""
        {"id":"f","revision":1,"category":"limit","severity":"error","title":"Quota.","actions":[],"resolved":false,"echoed_in_reply":true}
        """#.utf8))
        #expect(rec.echoedInReply)
        let old = try CodegJSON.decoder.decode(SessionFailureRecord.self, from: Data(#"{"id":"f","revision":1,"title":"x"}"#.utf8))
        #expect(!old.echoedInReply)

        let snap = try CodegJSON.decoder.decode(LiveMessageSnapshot.self, from: Data(#"{"content":[],"turn_error":"  Quota. "}"#.utf8))
        #expect(snap.failure == "Quota.")
        let none = try CodegJSON.decoder.decode(LiveMessageSnapshot.self, from: Data(#"{"content":[]}"#.utf8))
        #expect(none.failure == nil)
    }
}

/// A reconnect that fell back to the snapshot: the server sends the running
/// turn's content with the echoed account already taken out — possibly
/// nothing left — and `turn_error`. The turn on screen takes both.
@MainActor
@Suite struct ReconnectSnapshotFailureTests {
    private func texts(_ live: LiveTurn) -> [String] {
        live.segments.compactMap { if case .text(let run) = $0 { return run.fullText }; return nil }
    }

    @Test func anEmptiedSnapshotReplacesTheEchoAndKeepsTheFailure() {
        let account = "You have exhausted your quota."
        let live = LiveTurn()
        live.appendText(account)               // streamed before the socket dropped
        let rebuilt = LiveTurn()               // the snapshot: content [], turn_error set
        #expect(SessionDetailViewModel.adoptSnapshotTurn(rebuilt, failure: account, into: live, turnActive: true))
        #expect(live.segments.isEmpty)
        #expect(live.errorMessage == account)
        #expect(live.errorFromAgent)
    }

    @Test func aSnapshotWithContentKeepsTheFailureToo() {
        let live = LiveTurn()
        live.appendText("Let me look first.You have exhausted your quota.")
        let rebuilt = LiveTurn()
        rebuilt.appendText("Let me look first.")
        SessionDetailViewModel.adoptSnapshotTurn(rebuilt, failure: "You have exhausted your quota.", into: live, turnActive: true)
        #expect(texts(live) == ["Let me look first."])
        #expect(live.errorMessage == "You have exhausted your quota.")
    }

    @Test func anEmptySnapshotWithoutAFailureLeavesTheTurn() {
        let live = LiveTurn()
        live.appendText("still streaming")
        #expect(!SessionDetailViewModel.adoptSnapshotTurn(LiveTurn(), failure: nil, into: live, turnActive: true))
        #expect(texts(live) == ["still streaming"])
        #expect(live.errorMessage == nil)
    }
}
