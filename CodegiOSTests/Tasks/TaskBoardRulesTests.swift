import Foundation
import Testing
@testable import Codeg

/// The board's filing and finding (desktop `board-columns.test.ts`,
/// `task-search.test.ts`, `tasks-time-filter.test.ts`; Android `TaskBoardTest`).
@Suite struct TaskBoardRulesTests {
    private static let now = BoardTest.date("2026-11-29T12:00:00Z")

    private func task(_ id: Int, _ status: WorkTaskStatus = .todo, folder: Int = 3, updated: Date? = now,
                      _ change: (inout WorkTask) -> Void = { _ in }) -> WorkTask {
        var t = WorkTask(id: id, folderId: folder, title: "Task \(id)", status: status, updatedAt: updated)
        change(&t)
        return t
    }

    @Test func everyStatusLandsInExactlyOneColumn() {
        let expected: [WorkTaskStatus: BoardColumn] = [
            .todo: .todo, .queued: .todo, .preparing: .inProgress, .running: .inProgress,
            .awaitingInput: .attention, .review: .attention, .merging: .attention, .failed: .attention,
            .done: .done, .canceled: .done, .unknown("x"): .done,
        ]
        for (status, column) in expected { #expect(columnForStatus(status) == column, "\(status)") }
        #expect(Set(WorkTaskStatus.known).isSubset(of: Set(expected.keys)))
    }

    @Test func aDeferredReviewOrFailureWaitsUnderDoneAStaleMarkOnALiveTaskDoesNot() {
        #expect(task(1, .review) { $0.deferredAt = Self.now }.column == .done)
        #expect(task(1, .failed) { $0.deferredAt = Self.now }.column == .done)
        #expect(task(1, .running) { $0.deferredAt = Self.now }.column == .inProgress)
    }

    @Test func canceledAndArchivedAreHiddenUnlessShownColumnsFreshestFirstAndStableOnTies() {
        let tie = Self.now
        let rows = [
            task(1, .todo, updated: tie), task(2, .todo, updated: tie.addingTimeInterval(60)), task(3, .todo, updated: tie),
            task(4, .canceled), task(5, .done) { $0.archivedAt = Self.now },
        ]
        let hidden = groupByColumn(rows, showCanceled: false, showArchived: false)
        #expect(hidden[.todo]?.map(\.id) == [2, 1, 3])
        #expect(hidden[.done]?.isEmpty == true)
        let shown = groupByColumn(rows, showCanceled: true, showArchived: true)
        #expect(shown[.done]?.map(\.id).sorted() == [4, 5])
    }

    @Test func timeWindowsAreRollingOverUpdatedAtEdgesIncluded() {
        let edge = task(1, updated: Self.now.addingTimeInterval(-24 * 3600))
        let older = task(2, updated: Self.now.addingTimeInterval(-24 * 3600 - 1))
        #expect(edge.matches(.day, now: Self.now))
        #expect(!older.matches(.day, now: Self.now))
        #expect(older.matches(.week, now: Self.now))
        #expect(task(3, updated: nil).matches(.all, now: Self.now))
        #expect(!task(3, updated: nil).matches(.month, now: Self.now))
    }

    @Test func searchEveryTermMustMatchHashNumberIsExactOnTheIdOrAForgeItem() {
        let plain = task(12) { $0.title = "Fix login"; $0.config = ["display_text": .string("validate email")]; $0.workBranch = "codeg/task-12" }
        let forge = task(40) {
            $0.title = "Issue"
            $0.config = ["display_text": .string("boilerplate brief")]
            $0.sourceMeta = .object(["owner_repo": .string("owner/repo"), "items": .array([
                .object(["number": .number(7), "title": .string("Crash on start"), "url": .string("https://g/7")]),
            ])])
        }
        #expect(taskMatchesSearch(plain, terms: searchTerms("login EMAIL"), folderName: nil))
        #expect(!taskMatchesSearch(plain, terms: searchTerms("login nope"), folderName: nil))
        #expect(taskMatchesSearch(plain, terms: searchTerms("#12"), folderName: nil))
        #expect(!taskMatchesSearch(plain, terms: searchTerms("#1"), folderName: nil))
        #expect(taskMatchesSearch(plain, terms: searchTerms("myproj"), folderName: "MyProj"))
        #expect(taskMatchesSearch(forge, terms: searchTerms("#7"), folderName: nil))
        #expect(taskMatchesSearch(forge, terms: searchTerms("crash"), folderName: nil))
        #expect(!taskMatchesSearch(forge, terms: searchTerms("boilerplate"), folderName: nil))
        #expect(taskMatchesSearch(forge, terms: searchTerms("owner/repo#7"), folderName: nil))
    }

    @Test func aFilterFolderThatNoLongerExistsFallsBackToAllAndReorderOnlyOnOneFolderNoSearchAnyTime() {
        let rows = [task(1, folder: 3), task(2, folder: 4)]
        let names = [3: "a", 4: "b"]
        let gone = buildBoardView(tasks: rows, filter: TaskBoardFilter(folderID: 9), query: "", folderNames: names, fixedFolderID: nil, now: Self.now)
        #expect(gone.effectiveFolder == nil)
        #expect(gone.tasks(in: .todo).count == 2)
        #expect(!gone.reorderable)
        let one = buildBoardView(tasks: rows, filter: TaskBoardFilter(folderID: 3), query: "", folderNames: names, fixedFolderID: nil, now: Self.now)
        #expect(one.tasks(in: .todo).map(\.id) == [1])
        #expect(one.reorderable)
        #expect(!buildBoardView(tasks: rows, filter: TaskBoardFilter(folderID: 3), query: "x", folderNames: names, fixedFolderID: nil, now: Self.now).reorderable)
        #expect(!buildBoardView(tasks: rows, filter: TaskBoardFilter(folderID: 3, time: .week), query: "", folderNames: names, fixedFolderID: nil, now: Self.now).reorderable)
        // A project's own tab is fixed to its folder, whatever the filter.
        let fixed = buildBoardView(tasks: rows, filter: .default, query: "", folderNames: [:], fixedFolderID: 4, now: Self.now)
        #expect(fixed.tasks(in: .todo).map(\.id) == [2])
        #expect(fixed.reorderable)
    }

    @Test func reorderSendsTheFoldersWholeToDoOrderWithOneTaskMoved() {
        let column = [task(1), task(2), task(9, folder: 4), task(3)]
        #expect(reorderedTodoIDs(column, folderID: 3, taskID: 2, by: -1) == [2, 1, 3])
        #expect(reorderedTodoIDs(column, folderID: 3, taskID: 3, by: 1) == nil)
        #expect(reorderedTodoIDs(column, folderID: 3, taskID: 9, by: 1) == nil)
    }

    @Test func sameTodoColumnComparesTasksOrderStatusAndRound() {
        let shown = [task(1), task(2), task(3)]
        #expect(sameTodoColumn(shown: shown, fresh: shown, folderID: 3))
        #expect(!sameTodoColumn(shown: shown, fresh: [task(1), task(2, .preparing) { $0.runSeq = 1 }, task(3)], folderID: 3))
        #expect(!sameTodoColumn(shown: shown, fresh: [task(1), task(2), task(3), task(4)], folderID: 3))
        #expect(!sameTodoColumn(shown: shown, fresh: [task(2), task(1), task(3, updated: Self.now.addingTimeInterval(-60))], folderID: 3))
    }

    @Test func attentionCountsNeedsYouTasksOnlyNotArchivedNotDeferred() {
        let rows = [
            task(1, .awaitingInput), task(2, .review), task(3, .failed), task(4, .running),
            task(5, .review) { $0.deferredAt = Self.now }, task(6, .failed) { $0.archivedAt = Self.now },
            task(7, .review, folder: 4),
        ]
        #expect(attentionCount(rows) == 4)
        #expect(attentionCount(rows, folderID: 3) == 3)
    }

    @Test func mergeQueueRanksPerProjectOldestFirstIdBreakingATie() {
        func queued(_ id: Int, _ at: String, folder: Int = 3) -> WorkTask {
            task(id, .review, folder: folder) { $0.mergeQueued = .object(["queued_at": .string(at)]) }
        }
        let rows = [queued(5, "2026-11-29T03:00:00Z"), queued(2, "2026-11-29T03:00:00Z"), queued(1, "2026-11-29T04:00:00Z"),
                    queued(8, "2026-11-29T05:00:00Z", folder: 4)]
        #expect(mergeQueueRanks(rows) == [2: 1, 5: 2, 1: 3, 8: 1])
    }

    @Test func onlyProjectRootsCanHoldToDos() {
        let folders = [WorkTaskFixtures.folder(1), WorkTaskFixtures.folder(2, parentId: 1),
                       WorkTaskFixtures.folder(3, kind: .chat), WorkTaskFixtures.folder(4, kind: .personal)]
        #expect(projectFolders(folders).map(\.id) == [1])
    }

    @Test func theBoardOpensOnNeedsYouWhenItHoldsAnythingElseInProgress() {
        let busy = buildBoardView(tasks: [task(1, .review)], filter: .default, query: "", folderNames: [:], fixedFolderID: nil, now: Self.now)
        #expect(defaultColumn(busy) == .attention)
        let calm = buildBoardView(tasks: [task(1, .todo)], filter: .default, query: "", folderNames: [:], fixedFolderID: nil, now: Self.now)
        #expect(defaultColumn(calm) == .inProgress)
    }
}
