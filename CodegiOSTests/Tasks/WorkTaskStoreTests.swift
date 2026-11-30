import Foundation
import Testing
@testable import Codeg

/// The board's rows (appendix E §E.3.3, sync plan §3.3, §E.7.1 item 9): a
/// burst of events is one list after the debounce, a steady stream still
/// refreshes within the cap, one request at a time, a `deleted` tombstone
/// that an older list can't undo, readings kept apart, and the 30 s / 60 s
/// cadence. Names follow the Android `WorkTaskRepositoryTest`.
@MainActor
@Suite struct WorkTaskStoreTests {
    let server = WorkTaskServer()
    /// Scaled down: 40 ms debounce, 250 ms cap, polls every 60 / 120 ms.
    static let timing = WorkTaskStore.Timing(debounce: .milliseconds(40), maxWait: .milliseconds(250),
                                             pollWhileDown: .milliseconds(60), pollWhileUp: .milliseconds(120))

    private func store(_ caps: ServerCapabilities) -> WorkTaskStore {
        let server = self.server
        let store = WorkTaskStore(capabilities: caps, timing: Self.timing, backendFor: { _ in server })
        store.readingChanged()
        return store
    }

    private func changed(_ kind: String, _ id: Int) -> ServerHubEvent {
        .message(channel: ServerChannel.taskChanged, payload: .object(["kind": .string(kind), "id": .number(Double(id))]))
    }

    private func lists() async -> Int { await server.sentTo("work_task_list").count }

    @Test func becomingVisibleLoadsAtOnce() async {
        let caps = await BoardTest.capabilities("0.50.1")
        let store = store(caps)
        await server.set(WorkTask(id: 1, folderId: 3))
        store.setVisible(UUID(), true)
        #expect(await BoardTest.eventually { store.tasks?.map(\.id) == [1] })
        #expect(await lists() == 1)
        #expect(store.folders.count == 2)
    }

    @Test func aBurstOfEventsIsOneListRequestAfterTheDebounce() async {
        let caps = await BoardTest.capabilities("0.50.1")
        let store = store(caps)
        store.setVisible(UUID(), true)
        #expect(await BoardTest.eventually { store.tasks != nil })
        let before = await lists()
        for id in 1...10 { store.handle(changed("upsert", id)) }
        try? await Task.sleep(for: .milliseconds(150))
        #expect(await lists() == before + 1)
    }

    @Test func aSteadyStreamStillRefreshesWithinTheCap() async {
        let caps = await BoardTest.capabilities("0.50.1")
        let store = store(caps)
        store.setVisible(UUID(), true)
        #expect(await BoardTest.eventually { store.tasks != nil })
        let before = await lists()
        // An event every 20 ms (inside the 40 ms debounce) for 400 ms.
        for id in 1...20 {
            store.handle(changed("upsert", id))
            try? await Task.sleep(for: .milliseconds(20))
        }
        #expect(await lists() > before)
    }

    @Test func aTriggerWhileAListIsOutRunsOneMoreAfterItNeverTwoAtOnce() async {
        let caps = await BoardTest.capabilities("0.50.1")
        let store = store(caps)
        await server.hold("work_task_list")
        store.setVisible(UUID(), true)
        #expect(await BoardTest.eventually { await server.waiting("work_task_list") == 1 })
        store.refreshNow()
        store.handle(changed("upsert", 1))
        try? await Task.sleep(for: .milliseconds(80))
        #expect(await server.waiting("work_task_list") == 1)
        await server.release("work_task_list")
        #expect(await BoardTest.eventually { await lists() == 2 })
        try? await Task.sleep(for: .milliseconds(120))
        #expect(await lists() == 2)
    }

    /// Review "tombstones": a list that was out when the deletion came can't
    /// bring the row back.
    @Test func aDeletedEventDropsTheRowAtOnceAndAListAlreadyOutCannotBringItBack() async {
        let caps = await BoardTest.capabilities("0.50.1")
        let store = store(caps)
        // Every list still has the row: only the tombstone keeps it off.
        await server.set(lists: [[WorkTask(id: 1, folderId: 3), WorkTask(id: 2, folderId: 3)]])
        let token = UUID()
        store.setVisible(token, true)
        #expect(await BoardTest.eventually { store.tasks?.count == 2 })
        await server.hold("work_task_list")
        store.refreshNow()
        #expect(await BoardTest.eventually { await server.waiting("work_task_list") == 1 })
        // Hidden, so the deletion asks for no list of its own: the one out
        // since before it is the only answer to come.
        store.setVisible(token, false)
        store.handle(changed("deleted", 2))
        #expect(store.tasks?.map(\.id) == [1])
        #expect(store.deletedIDs == [2])
        await server.release("work_task_list")
        #expect(await BoardTest.eventually { await lists() == 2 && !store.isLoading })
        #expect(store.tasks?.map(\.id) == [1])
        // A list issued after the deletion is the server's word again.
        store.refreshNow()
        #expect(await BoardTest.eventually { store.tasks?.count == 2 })
    }

    @Test func aDeletedEventDropsTheRowEvenWhileNoBoardShows() async {
        let caps = await BoardTest.capabilities("0.50.1")
        let store = store(caps)
        let token = UUID()
        await server.set(WorkTask(id: 2, folderId: 3))
        store.setVisible(token, true)
        #expect(await BoardTest.eventually { store.tasks?.count == 1 })
        store.setVisible(token, false)
        let before = await lists()
        store.handle(changed("deleted", 2))
        #expect(store.tasks?.isEmpty == true)
        try? await Task.sleep(for: .milliseconds(80))
        #expect(await lists() == before)
    }

    @Test func anAnswerForTheServerBeforeASwitchIsDropped() async {
        let caps = await BoardTest.capabilities("0.50.1")
        let old = server
        let other = WorkTaskServer()
        let otherIdentity = ServerIdentity(profileID: UUID(), baseURL: URL(string: "https://b")!, token: "t")
        let store = WorkTaskStore(capabilities: caps, timing: Self.timing, backendFor: { $0 == otherIdentity ? other : old })
        store.readingChanged()
        await old.set(WorkTask(id: 1, folderId: 3))
        await other.set(WorkTask(id: 2, folderId: 8))
        await old.hold("work_task_list")
        store.setVisible(UUID(), true)
        #expect(await BoardTest.eventually { await old.waiting("work_task_list") == 1 })
        caps.setIdentity(otherIdentity)
        store.readingChanged()
        #expect(store.tasks == nil)
        #expect(await BoardTest.eventually { store.tasks?.map(\.id) == [2] })
        // The old server's answer, landing late, is another server's rows.
        await old.release("work_task_list")
        try? await Task.sleep(for: .milliseconds(60))
        #expect(store.tasks?.map(\.id) == [2])
    }

    @Test func aNewlyConfirmedVersionOfTheSameServerKeepsItsRowsWhileTheyAreReadAgain() async {
        let health = HealthBox("0.50.0")
        let caps = await BoardTest.capabilities(health)
        let store = store(caps)
        await server.set(WorkTask(id: 1, folderId: 3))
        store.setVisible(UUID(), true)
        #expect(await BoardTest.eventually { store.tasks?.count == 1 })
        await health.set("0.50.1")
        caps.refresh()
        await caps.fetchTask?.value
        store.readingChanged()
        #expect(store.tasks?.count == 1)
        #expect(await BoardTest.eventually { await lists() == 2 })
    }

    @Test func nothingIsListedOnAServerTooOldForTheBoard() async {
        let caps = await BoardTest.capabilities("0.45.0")
        let store = store(caps)
        store.setVisible(UUID(), true)
        try? await Task.sleep(for: .milliseconds(80))
        #expect(await lists() == 0)
        #expect(store.tasks == nil)
    }

    @Test func theBoardsCadencePollsWhileTheSocketIsDownAndOnlyWhileABoardShows() async {
        let caps = await BoardTest.capabilities("0.50.1")
        let store = store(caps)
        let hub = ServerEventHub()
        store.attach(hub: hub)
        let token = UUID()
        store.setVisible(token, true)
        #expect(await BoardTest.eventually { store.tasks != nil })
        // Socket down: every 60 ms (scaled 30 s).
        try? await Task.sleep(for: .milliseconds(320))
        let polled = await lists()
        #expect(polled >= 3)
        store.setVisible(token, false)
        try? await Task.sleep(for: .milliseconds(30))
        let hidden = await lists()
        try? await Task.sleep(for: .milliseconds(200))
        #expect(await lists() == hidden)
    }

    @Test func theBoardsCadenceSlowsToTheInsurancePollWhileTheSocketIsUp() async {
        let caps = await BoardTest.capabilities("0.50.1")
        let store = store(caps)
        let hub = ServerEventHub(timing: .init(backoff: [0.05], stableAfter: 10)) { _ in
            let (frames, continuation) = AsyncStream<EventStream.Frame>.makeStream()
            continuation.yield(.ready)
            return (frames, { continuation.finish() })
        }
        let socket = Task { await hub.maintain(BoardTest.identity) }
        defer { socket.cancel() }
        #expect(await BoardTest.eventually { hub.isConnected })
        store.attach(hub: hub)
        store.setVisible(UUID(), true)
        #expect(await BoardTest.eventually { store.tasks != nil })
        let start = await lists()
        // Up: every 120 ms (scaled 60 s) — not every 60 ms.
        try? await Task.sleep(for: .milliseconds(330))
        let polled = await lists() - start
        #expect(polled >= 1 && polled <= 3)
        // An event over the socket refreshes in between.
        hub.dispatch(changed("upsert", 1))
        let after = await lists()
        #expect(await BoardTest.eventually { await lists() > after })
    }

    /// Review item 8: the project list is read again on pull to refresh and on
    /// coming back to a board.
    @Test func theProjectListIsReadAgainOnPullToRefreshAndOnComingBackToABoard() async {
        let caps = await BoardTest.capabilities("0.50.1")
        let store = store(caps)
        let token = UUID()
        store.setVisible(token, true)
        #expect(await BoardTest.eventually { store.folders.count == 2 })
        await server.set(folders: [WorkTaskFixtures.folder(3), WorkTaskFixtures.folder(4), WorkTaskFixtures.folder(5, name: "new")])
        // An event refresh doesn't re-list the folders…
        store.handle(changed("upsert", 1))
        try? await Task.sleep(for: .milliseconds(100))
        #expect(store.folders.count == 2)
        // …pull to refresh does.
        store.refreshNow()
        #expect(await BoardTest.eventually { store.folders.count == 3 })
        await server.set(folders: [WorkTaskFixtures.folder(3)])
        store.setVisible(token, false)
        store.setVisible(token, true)
        #expect(await BoardTest.eventually { store.folders.count == 1 })
    }

    @Test func theListStampsWhenItsRequestWentOut() async {
        let caps = await BoardTest.capabilities("0.50.1")
        let store = store(caps)
        await server.hold("work_task_list")
        store.setVisible(UUID(), true)
        #expect(await BoardTest.eventually { await server.waiting("work_task_list") == 1 })
        // Acknowledged while the list is out: not settled by it.
        let ackedMeanwhile = TaskClock.tick()
        await server.release("work_task_list")
        #expect(await BoardTest.eventually { store.listedAt != nil })
        #expect(store.listedAt! < ackedMeanwhile)
    }
}
