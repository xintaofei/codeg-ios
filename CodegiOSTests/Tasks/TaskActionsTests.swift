import Foundation
import Testing
@testable import Codeg

/// The status → actions state machine (appendix E §E.4), one row per case.
/// The case names are the Android port's (`TaskActionsTest`), so both tables
/// read side by side.
@Suite struct TaskActionsTests {
    private static let now = BoardTest.date("2026-11-29T03:00:00Z")
    private static let queued = JSONValue.object(["queued_at": .string("2026-11-29T03:00:00Z")])

    private static func task(_ status: WorkTaskStatus, _ change: (inout WorkTask) -> Void = { _ in }) -> WorkTask {
        var t = WorkTask(id: 1, folderId: 3, status: status, worktreeFolderId: 17, conversationId: 9, filesChanged: 2)
        change(&t)
        return t
    }

    private static func set(_ primary: TaskAction?, _ secondaries: [TaskAction], _ menu: [TaskAction]) -> TaskActionSet {
        TaskActionSet(primary: primary, secondaries: secondaries, menu: menu)
    }

    struct Case: CustomTestStringConvertible, Sendable {
        let name: String
        let task: WorkTask
        let expected: TaskActionSet
        var testDescription: String { name }
    }

    static let cases: [Case] = [
        Case(name: "archived", task: task(.done) { $0.archivedAt = now }, expected: set(.unarchive, [.viewSession], [.delete])),
        Case(name: "todo", task: task(.todo) { $0.conversationId = nil; $0.worktreeFolderId = nil }, expected: set(.start, [.edit, .schedule], [.delete])),
        Case(name: "queued", task: task(.queued) { $0.conversationId = nil }, expected: set(.cancel, [], [.delete])),
        Case(name: "preparing", task: task(.preparing), expected: set(.cancel, [.viewSession], [.delete])),
        Case(name: "running", task: task(.running), expected: set(.cancel, [.viewSession], [.delete])),
        Case(name: "running_background_wait",
             task: task(.running) { $0.backgroundWait = WorkTaskBackgroundWait(since: "2026-11-29T03:00:00Z", tasks: ["pnpm dev"]) },
             expected: set(.cancel, [.stopWaiting, .viewSession], [.delete])),
        Case(name: "awaiting_input", task: task(.awaitingInput), expected: set(.respond, [.cancelTask], [.delete])),
        Case(name: "awaiting_input_no_conversation", task: task(.awaitingInput) { $0.conversationId = nil }, expected: set(.cancel, [], [.delete])),
        Case(name: "review_merge_queued", task: task(.review) { $0.mergeQueued = queued }, expected: set(nil, [.unqueueMerge, .viewSession], [.delete])),
        Case(name: "review_deferred", task: task(.review) { $0.deferredAt = now }, expected: set(.followUp, [.undefer, .viewSession], [.delete])),
        Case(name: "review_nothing_to_merge", task: task(.review) { $0.filesChanged = 0 }, expected: set(.complete, [.defer, .followUp, .viewSession], [.delete])),
        Case(name: "review_worktree_gone", task: task(.review) { $0.worktreeMissing = true }, expected: set(.complete, [.defer, .followUp, .viewSession], [.delete])),
        Case(name: "review_forge_pr", task: task(.review) { $0.sourceKind = "forge_pr" }, expected: set(.deliverPr, [.defer, .followUp, .viewSession], [.delete])),
        Case(name: "review", task: task(.review), expected: set(.merge, [.defer, .followUp, .viewSession], [.delete])),
        Case(name: "merging", task: task(.merging), expected: set(nil, [.viewSession], [])),
        Case(name: "failed", task: task(.failed), expected: set(.retry, [.edit, .defer, .archive, .viewSession], [.delete])),
        Case(name: "failed_deferred", task: task(.failed) { $0.deferredAt = now }, expected: set(.retry, [.edit, .undefer, .archive, .viewSession], [.delete])),
        Case(name: "done", task: task(.done), expected: set(.archive, [.viewSession], [.removeWorktree, .delete])),
        Case(name: "done_with_pr",
             task: task(.done) { $0.completionKind = "delivered_pr"; $0.worktreeFolderId = nil; $0.delivery = .object(["pr_url": .string("https://x/pr/1")]) },
             expected: set(.archive, [.openPr, .viewSession], [.delete])),
        Case(name: "canceled", task: task(.canceled), expected: set(.requeue, [.archive, .edit, .viewSession], [.removeWorktree, .delete])),
        Case(name: "cleanup_failed", task: task(.canceled) { $0.cleanupState = "failed" }, expected: set(.requeue, [.archive, .edit, .retryCleanup, .viewSession], [.delete])),
        Case(name: "unknown_status", task: task(.unknown("paused")), expected: set(nil, [.viewSession], [.delete])),
    ]

    @Test(arguments: cases)
    func everyRowOfTheStateMachineTable(_ row: Case) {
        #expect(taskActions(row.task) == row.expected)
    }

    @Test func everyKnownStatusHasARow() {
        let covered = Set(Self.cases.map(\.task.status))
        for status in WorkTaskStatus.known { #expect(covered.contains(status), "missing \(status)") }
    }

    /// P1 + P2: the read-only board with its conversation, and create / edit /
    /// delete / schedule / start / cancel; nothing of P3 / P4 is offered.
    @Test func thisBuildOffersTheP1AndP2ActionsOnly() {
        let todo = taskActions(Self.cases[1].task).limited(to: TaskActionSet.implemented)
        #expect(todo == Self.set(.start, [.edit, .schedule], [.delete]))
        let review = taskActions(Self.task(.review)).limited(to: TaskActionSet.implemented)
        #expect(review == Self.set(nil, [.viewSession], [.delete]))
        let awaiting = taskActions(Self.task(.awaitingInput)).limited(to: TaskActionSet.implemented)
        #expect(awaiting == Self.set(.respond, [.cancelTask], [.delete]))
        let failed = taskActions(Self.task(.failed)).limited(to: TaskActionSet.implemented)
        #expect(failed == Self.set(nil, [.edit, .viewSession], [.delete]))
        let running = taskActions(Self.cases[5].task).limited(to: TaskActionSet.implemented)
        #expect(running == Self.set(.cancel, [.viewSession], [.delete]))
    }
}
