import Foundation
import Observation

/// A process-wide, strictly increasing stamp for the board's reads and
/// acknowledged writes. A read stamped before it goes out settles the writes
/// acknowledged before that stamp — never one acknowledged while it was out.
@MainActor
enum TaskClock {
    private static var counter: UInt64 = 0

    static func tick() -> UInt64 {
        counter += 1
        return counter
    }
}

/// The board's reading of the selected server: its identity snapshot and the
/// version known then (``ServerCapabilities/ReadingTicket``). Rows, tombstones
/// and pending marks belong to one reading; a newer one (another server, or a
/// newly confirmed version of this one) starts them over.
typealias TaskReading = ServerCapabilities.ReadingTicket

/// The board's rows, one reading at a time (sync plan §3.3, appendix E
/// §E.3.3), shared by the Activity board, a project's to-do tab, the iPad
/// sidebar's board and the task detail (which reads the list-only live fields
/// from here).
///
/// - **Refresh**: the whole list (`work_task_list(null)`) — never patched per
///   event. Triggers are debounced (300 ms after the last, at most 2 s after
///   the first), and at most one list request is out at a time: one asked for
///   meanwhile runs once after it, so a burst can neither starve the board nor
///   let an older answer land after a newer one.
/// - **Live**: while any board view is visible (`setVisible`), every
///   `task://changed` event, every reconnect, every 30 s while the socket is
///   down and every 60 s while it is up refresh it.
/// - **Deleted elsewhere**: a `deleted` event drops the row at once and
///   tombstones it: a list that was already out when it came can't bring the
///   row back.
/// - **Readings**: another server starts from nothing; the same server with a
///   newly confirmed version keeps showing its rows while they are read again.
///   An answer for an older reading is dropped. Nothing is listed on a server
///   known to be older than the board's minimum.
@MainActor
@Observable
final class WorkTaskStore {
    struct Timing: Sendable {
        var debounce: Duration = .milliseconds(300)
        var maxWait: Duration = .seconds(2)
        var pollWhileDown: Duration = .seconds(30)
        var pollWhileUp: Duration = .seconds(60)
        static let standard = Timing()
    }

    /// The reading these rows are of.
    private(set) var reading: TaskReading?
    /// Every task (all folders, archived included); nil until the first list of this reading.
    private(set) var tasks: [WorkTask]?
    private(set) var folders: [FolderDetail] = []
    private(set) var isLoading = false
    /// The last refresh's failure; the rows from before it stay shown.
    private(set) var error: String?
    private(set) var lastUpdated: Date?
    /// The ``TaskClock`` stamp of the request behind `tasks` — what settles a
    /// write acknowledged before it.
    private(set) var listedAt: UInt64?
    /// Tasks deleted elsewhere (a `deleted` event) during this reading.
    private(set) var deletedIDs: Set<Int> = []
    /// List requests sent (internal for tests).
    private(set) var listRequests = 0

    @ObservationIgnored private let capabilities: ServerCapabilities
    @ObservationIgnored private let backendFor: @MainActor (ServerIdentity) -> WorkTaskBackend
    @ObservationIgnored private let timing: Timing
    @ObservationIgnored private weak var hub: ServerEventHub?
    @ObservationIgnored private var hubTask: Task<Void, Never>?
    @ObservationIgnored private var pollTask: Task<Void, Never>?
    @ObservationIgnored private var viewers: Set<UUID> = []

    // Refresh coalescing.
    @ObservationIgnored private var job: Task<Void, Never>?
    @ObservationIgnored private var generation = 0
    @ObservationIgnored private var fetching = false
    @ObservationIgnored private var again = false
    @ObservationIgnored private var lastRequestAt = ContinuousClock.now
    /// The folders should be listed (again) with the next list.
    @ObservationIgnored private var foldersStale = true
    /// List requests issued this reading; a tombstone names the last one issued before it.
    @ObservationIgnored private var issued = 0
    @ObservationIgnored private var tombstones: [Int: Int] = [:]

    init(
        capabilities: ServerCapabilities,
        timing: Timing = .standard,
        backendFor: @escaping @MainActor (ServerIdentity) -> WorkTaskBackend = { CodegClient(baseURL: $0.baseURL, token: $0.token) }
    ) {
        self.capabilities = capabilities
        self.timing = timing
        self.backendFor = backendFor
    }

    // MARK: Reading

    var folderNames: [Int: String] { Dictionary(folders.map { ($0.id, $0.name) }, uniquingKeysWith: { a, _ in a }) }

    func task(_ id: Int) -> WorkTask? { tasks?.first { $0.id == id } }

    var isVisible: Bool { !viewers.isEmpty }

    // MARK: Wiring

    /// Listen to the hub's `task://changed` frames and reconnects for as long
    /// as the store lives, and poll through it while a board is visible.
    func attach(hub: ServerEventHub) {
        self.hub = hub
        hubTask?.cancel()
        let stream = hub.events([ServerChannel.taskChanged], buffer: 64)
        hubTask = Task { [weak self] in
            for await event in stream {
                guard let self else { return }
                self.handle(event)
            }
        }
        if isVisible { startPolling() }
    }

    /// One hub event: a `deleted` drops its row at once (whether or not a
    /// board shows); anything else — and every reconnect — refreshes a
    /// visible board.
    func handle(_ event: ServerHubEvent) {
        switch event {
        case .refresh:
            if isVisible { request() }
        case .message(let channel, let payload):
            guard channel == ServerChannel.taskChanged else { return }
            if case .deleted(let id) = WorkTaskChange(payload: payload) {
                tombstones[id] = issued
                deletedIDs.insert(id)
                tasks?.removeAll { $0.id == id }
            }
            if isVisible { request() }
        }
    }

    /// A board view (`token`) became visible or hidden. The first becoming
    /// visible loads at once; coming back reads the project list again too.
    func setVisible(_ token: UUID, _ visible: Bool) {
        let was = isVisible
        if visible {
            let inserted = viewers.insert(token).inserted
            if inserted {
                foldersStale = true
                request(immediate: tasks == nil)
            }
        } else {
            viewers.remove(token)
        }
        if isVisible != was {
            if isVisible { startPolling() } else { stopPolling() }
        }
    }

    private func startPolling() {
        guard pollTask == nil, let hub else { return }
        let timing = self.timing
        pollTask = Task { [weak self, weak hub] in
            guard let hub else { return }
            await hub.fallbackPoll(every: timing.pollWhileDown, whileConnectedEvery: timing.pollWhileUp) {
                self?.request()
            }
        }
    }

    private func stopPolling() {
        pollTask?.cancel()
        pollTask = nil
    }

    // MARK: Refresh

    /// Refresh now (pull to refresh, after a write), the folders too — still
    /// one request at a time.
    func refreshNow() {
        foldersStale = true
        request(immediate: true)
    }

    /// Ask for a refresh; see the type's doc for the coalescing.
    func request(immediate: Bool = false) {
        lastRequestAt = .now
        if job != nil {
            if fetching || immediate { again = true }
            return
        }
        let gen = generation
        job = Task { [weak self] in await self?.run(immediate: immediate, generation: gen) }
    }

    private func run(immediate: Bool, generation gen: Int) async {
        var skipDebounce = immediate
        while true {
            if !skipDebounce { await debounce() }
            skipDebounce = false
            guard gen == generation, !Task.isCancelled else { return }
            fetching = true
            await fetchOnce(generation: gen)
            guard gen == generation else { return }
            fetching = false
            if !again {
                job = nil
                return
            }
            again = false
        }
    }

    /// Wait until `debounce` passed since the last request, but no longer
    /// than `maxWait` in all.
    private func debounce() async {
        let start = ContinuousClock.now
        while !Task.isCancelled {
            let deadline = min(lastRequestAt + timing.debounce, start + timing.maxWait)
            let wait = deadline - .now
            if wait <= .zero { return }
            try? await Task.sleep(for: wait)
        }
    }

    private func fetchOnce(generation gen: Int) async {
        readingChanged()
        guard gen == generation else { return }
        guard let reading, capabilities.isCurrent(reading.snapshot) else { return }
        if capabilities.state(.workTasks) == .unsupported { return }
        let stamp = TaskClock.tick()
        issued += 1
        let seq = issued
        let needFolders = foldersStale
        foldersStale = false
        isLoading = true
        listRequests += 1
        let backend = backendFor(reading.snapshot.identity)
        let result: Result<([WorkTask], [FolderDetail]?), Error>
        do {
            async let folders: [FolderDetail]? = needFolders ? try? backend.listFolders() : nil
            let tasks = try await backend.workTaskList(folderID: nil)
            result = .success((tasks, await folders))
        } catch {
            result = .failure(error)
        }
        // An answer for a reading that is gone: its rows are another server's.
        guard gen == generation, self.reading == reading, capabilities.isCurrent(reading.snapshot) else { return }
        isLoading = false
        switch result {
        case .success(let (tasks, folders)):
            if needFolders && folders == nil { foldersStale = true }
            self.tasks = tasks.filter { task in tombstones[task.id].map { seq > $0 } ?? true }
            if let folders { self.folders = folders }
            error = nil
            lastUpdated = Date()
            listedAt = stamp
        case .failure(let failure):
            if needFolders { foldersStale = true }
            if failure is CancellationError { return }
            error = (failure as? LocalizedError)?.errorDescription ?? failure.localizedDescription
        }
    }

    // MARK: Readings

    /// Follow the capabilities' current reading. Another server starts from
    /// nothing; the same one with a newly confirmed version keeps showing its
    /// rows while they are read again (every write re-reads its task before
    /// sending anyway) — but nothing already out for the old reading lands.
    func readingChanged() {
        let now = capabilities.ticket()
        guard now != reading else { return }
        let sameServer = now != nil && now?.snapshot == reading?.snapshot
        startOver(on: now, keepRows: sameServer)
    }

    /// Drop everything (the selected server changed or was edited in place).
    func reset() {
        startOver(on: nil, keepRows: false)
    }

    private func startOver(on next: TaskReading?, keepRows: Bool) {
        job?.cancel()
        job = nil
        generation += 1
        fetching = false
        again = false
        issued = 0
        tombstones = [:]
        deletedIDs = []
        foldersStale = true
        reading = next
        isLoading = false
        if !keepRows {
            tasks = nil
            folders = []
            error = nil
            lastUpdated = nil
            listedAt = nil
        }
        if isVisible && next != nil { request(immediate: true) }
    }
}
