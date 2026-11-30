import Foundation
import Testing
@testable import Codeg

/// The task page (appendix E §E.3.3 detail rules): live fields from the
/// board's rows, the deletion ending the page, pull to refresh re-reading the
/// project list, and a write's pending mark settled only by a read issued
/// after its acknowledgement. Names follow the Android `TaskDetailRefreshTest`.
@MainActor
@Suite struct TaskDetailTests {
    let server = WorkTaskServer()

    private func setUp(_ version: String = "0.50.1") async -> (ServerCapabilities, WorkTaskStore, TaskDetailModel) {
        let caps = await BoardTest.capabilities(version)
        let server = self.server
        let store = WorkTaskStore(capabilities: caps, timing: WorkTaskStoreTests.timing, backendFor: { _ in server })
        store.readingChanged()
        let model = TaskDetailModel(taskID: 42, capabilities: caps, store: store, eventSpacing: .milliseconds(20),
                                    backendFor: { _ in server })
        return (caps, store, model)
    }

    @Test func pullToRefreshOnTheTaskPageReReadsTheProjectsAsWellAsTheTask() async throws {
        let (_, store, model) = await setUp()
        let task = try WorkTaskFixtures.full
        await server.set(task)
        let token = UUID()
        store.setVisible(token, true)
        await model.reload()
        #expect(await BoardTest.eventually { store.folders.count == 2 })
        await server.set(folders: [WorkTaskFixtures.folder(3), WorkTaskFixtures.folder(4), WorkTaskFixtures.folder(5, name: "new")])
        let gets = await server.sentTo("work_task_get").count
        await model.refresh()
        #expect(await server.sentTo("work_task_get").count == gets + 1)
        #expect(await BoardTest.eventually { model.folders.count == 3 })
    }

    @Test func theLiveFieldsComeFromTheBoardsRows() async throws {
        let (_, store, model) = await setUp()
        var fetched = try WorkTaskFixtures.full
        let listed = fetched
        fetched.latestProgress = nil
        fetched.backgroundWait = nil
        await server.set(fetched)
        await server.set(lists: [[listed]])
        store.setVisible(UUID(), true)
        await model.reload()
        #expect(await BoardTest.eventually { store.tasks != nil })
        #expect(model.task?.latestProgress == "Running unit tests")
        #expect(model.task?.backgroundWait?.tasks == ["pnpm dev (port 3000)"])
    }

    @Test func aDeletionEndsThePageByEventOrByTheServerNoLongerKnowingIt() async throws {
        let (_, _, model) = await setUp()
        await server.set(try WorkTaskFixtures.full)
        await model.reload()
        model.handle(.message(channel: ServerChannel.taskChanged, payload: .object(["kind": .string("deleted"), "id": .number(7)])))
        #expect(!model.deleted)
        model.handle(.message(channel: ServerChannel.taskChanged, payload: .object(["kind": .string("deleted"), "id": .number(42)])))
        #expect(model.deleted)

        await server.remove(42)
        let (_, _, gone) = await setUp()
        await gone.reload()
        #expect(gone.deleted)
        #expect(gone.error == nil)
    }

    /// Review item 3 on the task page: a start's pending mark stays up while
    /// the only reads out were issued before its acknowledgement, and clears
    /// when the page's read issued after it comes back.
    @Test func aWriteFromThePageSettlesOnlyOnAReadOfThePageIssuedAfterIt() async {
        let (_, _, model) = await setUp()
        let todo = WorkTask(id: 42, folderId: 3, title: "T", status: .todo)
        await server.set(todo)
        await model.reload()
        // Keep the board's list out of it: only the page's own reads count here.
        await server.hold("work_task_list")
        await server.hold("work_task_events")
        let early = Task { await model.reload() }
        #expect(await BoardTest.eventually { await server.waiting("work_task_events") == 1 })
        await model.writes.start(todo)
        #expect(await server.sentTo("work_task_start").count == 1)
        #expect(model.writes.pending.contains(42))
        // The page reads again after the write; until that answers, the mark stays.
        #expect(await BoardTest.eventually { await server.waiting("work_task_events") == 2 })
        #expect(model.writes.pending.contains(42))
        await server.release("work_task_events")
        await early.value
        #expect(await BoardTest.eventually { !model.writes.pending.contains(42) })
        await server.release("work_task_list")
    }

    @Test func anUpsertOfThisTaskReadsItAgainAtMostOncePerSpacing() async throws {
        let (_, _, model) = await setUp()
        await server.set(try WorkTaskFixtures.full)
        await model.reload()
        let before = await server.sentTo("work_task_get").count
        for _ in 0..<5 {
            model.handle(.message(channel: ServerChannel.taskChanged, payload: .object(["kind": .string("upsert"), "id": .number(42)])))
        }
        model.handle(.message(channel: ServerChannel.taskChanged, payload: .object(["kind": .string("upsert"), "id": .number(9)])))
        try? await Task.sleep(for: .milliseconds(150))
        let reads = await server.sentTo("work_task_get").count - before
        #expect(reads >= 1 && reads <= 2)
    }
}
