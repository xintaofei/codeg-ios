import Foundation
import Testing
@testable import Codeg

/// The P3 writes (sync plan §3.6 "看板各操作的保护方式", §6.1 "看板跨轮确认"):
/// retry, requeue, follow-up, stop waiting, merge, unqueue, complete, defer,
/// archive and the worktree cleanups each re-read and compare before sending;
/// only merge carries `expectRunSeq` (0.50.0+), only a requeue
/// `continueSession` (0.50.1+). Names follow the Android `TaskRunWritesTest`.
@MainActor
@Suite struct TaskRunWritesTests {
    let server = WorkTaskServer()

    static func task(_ status: WorkTaskStatus, runSeq: Int = 3) -> WorkTask {
        WorkTask(id: 42, folderId: 3, title: "Fix", status: status, runSeq: runSeq, worktreeFolderId: 17,
                 conversationId: 9, baseBranch: "main", workBranch: "codeg/task-42", filesChanged: 2)
    }

    static var review: WorkTask { task(.review) }

    private func writes(_ version: String, rows: [WorkTask] = [], beforeSend: (@MainActor (TaskAction) async -> Void)? = nil) async -> TaskWrites {
        let caps = await BoardTest.capabilities(version)
        let server = self.server
        let writes = TaskWrites(capabilities: caps, backendFor: { _ in server }, rows: { rows })
        writes.beforeSend = beforeSend
        return writes
    }

    private func body(_ route: String) async -> String? { await server.sentTo(route).first }

    /// Open an acceptance and wait for its worktree default to be read.
    private func seeded(_ writes: TaskWrites) async {
        _ = await BoardTest.eventually { writes.dialog?.seeded == true }
    }

    // MARK: Retry, requeue

    @Test func retrySendsTheNoteForTheRoundShownAndNothingOnceItRanAgain() async {
        let writes = await writes("0.50.1")
        let failed = Self.task(.failed)
        await server.set(failed)
        writes.requestRestart(failed, kind: .retry)
        writes.editDialog { $0.note = "  run pnpm install first " }
        await writes.confirmDialog()
        #expect(await body("work_task_retry") == #"{"allowDuplicateSource":false,"blocks":[],"id":42,"note":"run pnpm install first"}"#)
        #expect(writes.dialog == nil)

        // Scenario 1: the desktop retried it meanwhile (round 4 failed again).
        await server.clear()
        writes.settleAll()
        await server.set(Self.task(.failed, runSeq: 4))
        writes.requestRestart(failed, kind: .retry)
        await writes.confirmDialog()
        #expect(await server.sentTo("work_task_retry").isEmpty)
        #expect(writes.notices.last == .changedElsewhere)
    }

    @Test func requeueContinuesTheCanceledSessionByDefaultFrom0501AndSaysSo() async {
        let writes = await writes("0.50.1")
        let canceled = Self.task(.canceled)
        await server.set(canceled)
        #expect(writes.offersSessionChoice(canceled))
        writes.requestRestart(canceled, kind: .requeue)
        #expect(writes.dialog?.offerSession == true)
        await writes.confirmDialog()
        #expect(await server.sentTo("work_task_requeue").last?.contains(#""continueSession":true"#) == true)

        writes.settleAll()
        writes.requestRestart(canceled, kind: .requeue)
        writes.editDialog { $0.continueSession = false }
        await writes.confirmDialog()
        #expect(await server.sentTo("work_task_requeue").last?.contains(#""continueSession":false"#) == true)

        // Nothing to continue: no choice offered, and the request says start over.
        writes.settleAll()
        var never = canceled
        never.conversationId = nil
        await server.set(never)
        #expect(!writes.offersSessionChoice(never))
        writes.requestRestart(never, kind: .requeue)
        await writes.confirmDialog()
        #expect(await server.sentTo("work_task_requeue").last?.contains(#""continueSession":false"#) == true)
    }

    @Test func below0501ARequeueOffersNoSessionChoiceAndNeverSendsContinueSession() async {
        let writes = await writes("0.50.0")
        let canceled = Self.task(.canceled)
        await server.set(canceled)
        #expect(!writes.offersSessionChoice(canceled))
        writes.requestRestart(canceled, kind: .requeue)
        // Even a dialog claiming the choice was made can't put it on an older server's wire.
        writes.editDialog { $0.offerSession = true; $0.continueSession = true }
        await writes.confirmDialog()
        #expect(await body("work_task_requeue") == #"{"allowDuplicateSource":false,"blocks":[],"id":42}"#)
    }

    @Test func aDuplicateSourceRefusalKeepsTheDialogNamesTheOtherTaskAndTheNextConfirmSendsPastIt() async {
        let writes = await writes("0.50.1")
        let failed = Self.task(.failed)
        await server.set(failed)
        await server.failNext("work_task_retry", [
            APIError.server(status: 500, code: "database_error", message: "Database operation failed",
                            detail: "validation error: duplicate_active_source: task #51 (Login (again)) is already active for this work item"),
            nil,
        ])
        writes.requestRestart(failed, kind: .retry)
        writes.editDialog { $0.note = "kept" }
        await writes.confirmDialog()
        let kept = writes.dialog
        #expect(kept?.duplicate == DuplicateSource(id: 51, title: "Login (again)"))
        #expect(kept?.note == "kept")
        #expect(kept?.sending == false)
        #expect(writes.notices.isEmpty)
        writes.settleAll()
        await writes.confirmDialog()
        #expect(await server.sentTo("work_task_retry").last?.contains(#""allowDuplicateSource":true"#) == true)
        #expect(writes.dialog == nil)
    }

    // MARK: Follow-up, stop waiting

    @Test func aFollowUpNeedsTextUnlessItIsASelfCheckAndIsSentWithItsIntent() async {
        let writes = await writes("0.50.1")
        await server.set(Self.review)
        writes.requestFollowUp(Self.review)
        await writes.confirmDialog()
        #expect(await server.sent.isEmpty)
        writes.editDialog { $0.intent = .verify }
        await writes.confirmDialog()
        #expect(await body("work_task_return") == #"{"blocks":[],"feedback":"","id":42,"intent":"verify"}"#)
    }

    @Test func aFailedFollowUpKeepsItsTextInTheDialogWithTheReasonAndNoToast() async {
        let writes = await writes("0.50.1")
        await server.set(Self.review)
        await server.fail("work_task_return", with: APIError.server(status: 500, code: "database_error", message: "x",
                                                                    detail: "validation error: task is not in review"))
        writes.requestFollowUp(Self.review)
        writes.editDialog { $0.text = "rename the helper" }
        await writes.confirmDialog()
        #expect(writes.dialog?.text == "rename the helper")
        #expect(writes.dialog?.failure != nil)
        #expect(!writes.notices.contains { if case .failed = $0 { true } else { false } })
    }

    @Test func stopWaitingOnARunThatAlreadyFinishedWaitingIsASuccess() async {
        let writes = await writes("0.50.1")
        var waiting = Self.task(.running)
        waiting.backgroundWait = WorkTaskBackgroundWait(tasks: ["pnpm dev"])
        await server.set(waiting)
        await server.fail("work_task_stop_background_wait", with: APIError.server(
            status: 500, code: "database_error", message: "x", detail: "validation error: this task is not waiting for background work"))
        writes.requestStopWaiting(waiting)
        await writes.confirmDialog()
        #expect(await body("work_task_stop_background_wait") == #"{"id":42}"#)
        #expect(writes.dialog == nil)
        #expect(writes.notices.isEmpty)
    }

    // MARK: Merge and its queue

    @Test(arguments: [("0.50.0", true), ("0.49.0", false)])
    func mergePinsTheRoundShownFrom0500OnlyAndSeedsTheWorktreeBoxFromTheFolder(_ version: String, _ pinned: Bool) async throws {
        let writes = await writes(version)
        await server.set(Self.review)
        await server.set(effective: ["delete_worktree_default": .bool(false), "merge_strategy": .string("squash")])
        writes.requestMerge(Self.review)
        await seeded(writes)
        #expect(writes.dialog?.deleteWorktree == false)
        await writes.confirmDialog()
        let sent = try #require(await body("work_task_merge"))
        #expect(sent.contains(#""expectRunSeq":3"#) == pinned)
        #expect(sent.contains(#""deleteWorktree":false"#))
        #expect(!sent.contains(#""message""#))
        #expect(writes.notices.isEmpty)
    }

    @Test func mergeScenario2ARoundStartedAfterTheCompareIsStillAskedForRoundN() async {
        let server = self.server
        let writes = await writes("0.50.0", beforeSend: { _ in await server.set(Self.task(.review, runSeq: 4)) })
        await server.set(Self.review)
        writes.requestMerge(Self.review)
        await seeded(writes)
        await writes.confirmDialog()
        #expect(await body("work_task_merge")?.contains(#""expectRunSeq":3"#) == true)
    }

    @Test func aMergeTheDesktopQueuedInTheSameRoundIsNotOverwrittenByThePhonesConfirm() async {
        let writes = await writes("0.50.1")
        // Same round, still in review — but parked in the merge queue with the desktop's options.
        var queued = Self.review
        queued.mergeQueued = .object(["message": .string("desktop message"), "delete_worktree": .bool(false),
                                      "queued_at": .string("2026-11-29T03:00:00Z")])
        await server.set(queued)
        await server.setMergeQueued(true)
        writes.requestMerge(Self.review)
        await seeded(writes)
        writes.editDialog { $0.autoMessage = false; $0.message = "phone message" }
        await writes.confirmDialog()
        #expect(await server.sentTo("work_task_merge").isEmpty)
        #expect(writes.notices == [.changedElsewhere])
    }

    @Test func aMergeThatJoinsTheQueueSaysSoAndTheQueueHintFollowsAnotherTaskMerging() async {
        let other = WorkTask(id: 7, folderId: 3, status: .merging)
        let writes = await writes("0.50.1", rows: [other])
        await server.set(Self.review)
        await server.setMergeQueued(true)
        writes.requestMerge(Self.review)
        await seeded(writes)
        #expect(writes.dialog?.anotherMerging == true)
        // The settings could be read without the key: the server's default (delete) applies.
        #expect(writes.dialog?.deleteWorktree == true)
        await writes.confirmDialog()
        #expect(writes.notices == [.mergeQueued])
    }

    @Test func leavingTheMergeQueueComparesTheWholeParkedMerge() async {
        let writes = await writes("0.50.1")
        func parked(_ at: String) -> WorkTask {
            var t = Self.review
            t.mergeQueued = .object(["delete_worktree": .bool(true), "queued_at": .string(at)])
            return t
        }
        await server.set(parked("2026-11-29T03:05:00Z"))
        await writes.act(parked("2026-11-29T03:00:00Z"), .unqueueMerge)
        #expect(await server.sentTo("work_task_merge_unqueue").isEmpty)
        await server.set(parked("2026-11-29T03:00:00Z"))
        await writes.act(parked("2026-11-29T03:00:00Z"), .unqueueMerge)
        #expect(await body("work_task_merge_unqueue") == #"{"id":42}"#)
    }

    // MARK: Complete, defer, archive, worktree

    @Test func completeScenario1ATaskReviewedAgainSinceIsNotCompletedTheSameRoundIsWithoutExpectRunSeq() async {
        let writes = await writes("0.50.1")
        var empty = Self.review
        empty.filesChanged = 0
        var again = empty
        again.runSeq = 4
        await server.set(again)
        await server.set(effective: ["delete_worktree_default": .bool(true)])
        writes.requestComplete(empty)
        await seeded(writes)
        await writes.confirmDialog()
        #expect(await server.sentTo("work_task_complete").isEmpty)
        #expect(writes.notices == [.changedElsewhere])

        await server.set(empty)
        writes.requestComplete(empty)
        await seeded(writes)
        await writes.confirmDialog()
        #expect(await body("work_task_complete") == #"{"deleteWorktree":true,"id":42}"#)
    }

    @Test func completeWaitsForTheFoldersDefaultBeforeItCanBeConfirmed() async {
        let writes = await writes("0.50.1")
        await server.hold("work_task_settings_effective")
        await server.set(effective: ["delete_worktree_default": .bool(false)])
        var empty = Self.review
        empty.filesChanged = 0
        await server.set(empty)
        writes.requestComplete(empty)
        _ = await BoardTest.eventually { await server.waiting("work_task_settings_effective") == 1 }
        #expect(writes.dialog?.canConfirm == false)
        await writes.confirmDialog()
        #expect(await server.sentTo("work_task_complete").isEmpty)
        await server.release("work_task_settings_effective")
        await seeded(writes)
        #expect(writes.dialog?.canConfirm == true)
        #expect(writes.dialog?.deleteWorktree == false)
    }

    @Test func deferArchiveAndTheirWayBackSendTheirFlagForTheTaskAsShown() async {
        let writes = await writes("0.50.1")
        await server.set(Self.review)
        await writes.act(Self.review, .defer)
        #expect(await body("work_task_defer") == #"{"deferred":true,"id":42}"#)
        writes.settleAll()
        let done = Self.task(.done)
        await server.set(done)
        await writes.act(done, .archive)
        #expect(await body("work_task_archive") == #"{"archived":true,"id":42}"#)
        // Archived elsewhere meanwhile: the archive isn't sent again.
        await server.clear()
        writes.settleAll()
        var archived = done
        archived.archivedAt = BoardTest.date("2026-11-29T04:00:00Z")
        await server.set(archived)
        await writes.act(done, .archive)
        #expect(await server.sentTo("work_task_archive").isEmpty)
        // And back: unarchive of the archived row.
        await writes.act(archived, .unarchive)
        #expect(await body("work_task_archive") == #"{"archived":false,"id":42}"#)
    }

    @Test func deletingAWorktreeThatWentMissingMeanwhileIsNotSentTheSameOneIs() async {
        let writes = await writes("0.50.1")
        let done = Self.task(.done)
        var missing = done
        missing.worktreeMissing = true
        await server.set(missing)
        writes.requestRemoveWorktree(done)
        await writes.confirmDialog()
        #expect(await server.sentTo("work_task_cleanup").isEmpty)
        await server.set(done)
        writes.requestRemoveWorktree(done)
        await writes.confirmDialog()
        #expect(await body("work_task_cleanup") == #"{"id":42}"#)
    }

    @Test func onlyMergeAndCancelCarryExpectRunSeqNoneOfTheOtherP3RequestsDoes() async {
        let writes = await writes("0.50.1")
        func run(_ t: WorkTask, _ open: () -> Void) async {
            await server.set(t)
            open()
            await seeded(writes)
            await writes.confirmDialog()
            writes.settleAll()
        }
        await run(Self.task(.failed)) { writes.requestRestart(Self.task(.failed), kind: .retry) }
        await run(Self.task(.canceled)) { writes.requestRestart(Self.task(.canceled), kind: .requeue) }
        await run(Self.review) { writes.requestFollowUp(Self.review); writes.editDialog { $0.text = "x" } }
        var empty = Self.review
        empty.filesChanged = 0
        await run(empty) { writes.requestComplete(empty) }
        await server.set(Self.review)
        await writes.act(Self.review, .defer)
        writes.settleAll()
        await server.set(Self.task(.done))
        await writes.act(Self.task(.done), .archive)
        let routes = ["work_task_retry", "work_task_requeue", "work_task_return", "work_task_complete", "work_task_defer", "work_task_archive"]
        for route in routes {
            let sent = await server.sentTo(route)
            #expect(sent.count == 1, "\(route)")
            #expect(sent.allSatisfy { !$0.contains("expectRunSeq") }, "\(route)")
        }
    }

    // MARK: Pure rules

    @Test func swipesRevealThePrimaryOnOneSideAndArchiveOrHandleLaterOnTheOther() {
        #expect(taskSwipeActions(taskActions(Self.review)) == SwipeActions(leading: .defer, trailing: .merge))
        #expect(taskSwipeActions(taskActions(Self.task(.canceled))) == SwipeActions(leading: .archive, trailing: .requeue))
        // Done leads with archive itself: nothing else to put on the other side.
        #expect(taskSwipeActions(taskActions(Self.task(.done))) == SwipeActions(leading: nil, trailing: .archive))
        #expect(taskSwipeActions(taskActions(Self.task(.running))) == SwipeActions(leading: nil, trailing: .cancel))
    }

    @Test func theDuplicateSourceMarkerIsRecognizedEvenWhenTheRestNoLongerParses() {
        let reworded = APIError.server(status: 500, code: "database_error", message: "Database operation failed",
                                       detail: "validation error: duplicate_active_source: something else")
        #expect(duplicateActiveSource(reworded) == DuplicateSource(id: nil, title: nil))
        #expect(duplicateActiveSource(APIError.server(status: 500, code: "database_error", message: "x",
                                                      detail: "validation error: task is not canceled")) == nil)
    }
}
