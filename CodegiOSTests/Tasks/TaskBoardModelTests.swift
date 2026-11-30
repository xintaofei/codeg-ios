import Foundation
import Testing
@testable import Codeg

/// The board view's model: a reorder is checked against the column the menu
/// offering it showed — not the rows read since (review fix 3).
@MainActor
@Suite struct TaskBoardModelTests {
    let server = WorkTaskServer()

    private func todo(_ id: Int) -> WorkTask {
        WorkTask(id: id, folderId: 3, title: "T\(id)", status: .todo, updatedAt: BoardTest.date("2026-11-29T03:00:00Z"))
    }

    @Test func aReorderIsCheckedAgainstTheColumnTheMenuShowedNotTheRowsReadSince() async {
        let caps = await BoardTest.capabilities("0.50.1")
        let server = self.server
        let store = WorkTaskStore(capabilities: caps, timing: WorkTaskStoreTests.timing, backendFor: { _ in server })
        store.readingChanged()
        let defaults = UserDefaults(suiteName: "TaskBoardModelTests-\(UUID().uuidString)")!
        let model = TaskBoardModel(store: store, capabilities: caps, fixedFolderID: 3, defaults: defaults, backendFor: { _ in server })
        await server.set(lists: [[todo(1), todo(2), todo(3)]])
        model.setVisible(true)
        #expect(await BoardTest.eventually { store.tasks?.count == 3 })
        // The menu is built over 1, 2, 3 ("move 3 up" would make it 1, 3, 2)…
        let shown = model.view.tasks(in: .todo)
        #expect(shown.map(\.id) == [1, 2, 3])
        // …then the desktop reorders to 1, 3, 2 and the board reads it before the tap.
        await server.set(lists: [[todo(1), todo(3), todo(2)]])
        store.refreshNow()
        #expect(await BoardTest.eventually { store.tasks?.map(\.id) == [1, 3, 2] })
        await model.move(todo(3), by: -1, shown: shown)
        #expect(await server.sentTo("work_task_reorder").isEmpty)
        #expect(model.writes.notices == [.changedElsewhere])
        // The column as it is now, moved from there, goes out.
        await model.move(todo(3), by: -1, shown: model.view.tasks(in: .todo))
        #expect(await server.sentTo("work_task_reorder") == [#"{"folderId":3,"orderedIds":[3,1,2]}"#])
        model.setVisible(false)
    }
}
