import Foundation
import Observation

/// One diff being shown: a file's, or the whole task's (`file` nil).
struct TaskDiffState: Equatable {
    let file: String?
    var loading = true
    /// The unified diff as the server wrote it (the view parses it).
    var raw: String?
    var error: String?
}

/// The task page (`Route.workTask`): the task, its timeline and its changed
/// files, read again on every `task://changed` that concerns it (at most one
/// read a second while a run streams events), on reconnects and on the
/// board's polls — bound to one reading at a time.
@MainActor
@Observable
final class TaskDetailModel {
    let taskID: Int
    let writes: TaskWrites

    /// The task as `work_task_get` has it (no list-only live fields).
    private(set) var fetched: WorkTask?
    private(set) var events: [WorkTaskEvent] = []
    private(set) var files: [WorkTaskChangedFile]?
    private(set) var loading = true
    private(set) var error: String?
    /// Deleted elsewhere (an event, or the server no longer knows it).
    private(set) var deleted = false
    private(set) var diff: TaskDiffState?
    /// The project's `origin`, read for a reviewed ordinary task not delivered
    /// yet: when it is a forge, delivering is offered beside the merge.
    private(set) var folderRemote: ForgeRemote?
    @ObservationIgnored private var remoteRead: (reading: TaskReading, folderID: Int)?

    @ObservationIgnored private let capabilities: ServerCapabilities
    @ObservationIgnored private let store: WorkTaskStore
    @ObservationIgnored private let backendFor: @MainActor (ServerIdentity) -> WorkTaskBackend
    /// The reading `fetched` was read under.
    @ObservationIgnored private var reading: TaskReading?
    @ObservationIgnored private var loadGeneration = 0
    @ObservationIgnored private var throttle: Task<Void, Never>?
    @ObservationIgnored private var reloadAgain = false
    @ObservationIgnored private let eventSpacing: Duration

    init(
        taskID: Int,
        capabilities: ServerCapabilities,
        store: WorkTaskStore,
        eventSpacing: Duration = .seconds(1),
        backendFor: @escaping @MainActor (ServerIdentity) -> WorkTaskBackend = { CodegClient(baseURL: $0.baseURL, token: $0.token) }
    ) {
        self.taskID = taskID
        self.capabilities = capabilities
        self.store = store
        self.eventSpacing = eventSpacing
        self.backendFor = backendFor
        var reload: (() -> Void)?
        writes = TaskWrites(capabilities: capabilities, store: store, backendFor: backendFor, onWritten: {
            store.refreshNow()
            reload?()
        })
        reload = { [weak self] in self?.scheduleReload() }
    }

    /// The task with the list-only live fields (`latest_progress`,
    /// `compacting`, `background_wait`) taken from the board's rows: `get`
    /// doesn't fill them.
    var task: WorkTask? {
        guard var task = fetched else { return nil }
        let listed = store.task(taskID)
        task.latestProgress = listed?.latestProgress
        task.compacting = listed?.compacting ?? false
        task.backgroundWait = listed?.backgroundWait ?? task.backgroundWait
        return task
    }

    var folderName: String? { fetched.flatMap { store.folderNames[$0.folderId] } }

    /// The project folders (the Edit sheet's choices until it lists its own).
    var folders: [FolderDetail] { projectFolders(store.folders) }

    // MARK: Loading

    /// Pull to refresh: the task, and the board's rows with the project list —
    /// the Edit sheet's project picker starts from that list, so a project
    /// added elsewhere shows up there too.
    func refresh() async {
        store.refreshNow()
        await reload()
    }

    /// Read the task, its timeline and its files again. A newer read replaces
    /// an older one's answer.
    func reload() async {
        readingChanged()
        guard !deleted, let reading = capabilities.ticket() else { return }
        self.reading = reading
        loadGeneration += 1
        let generation = loadGeneration
        // Stamped before it goes out: a write acknowledged before this read is
        // settled by its answer, one acknowledged while it is out isn't.
        let stamp = TaskClock.tick()
        let backend = backendFor(reading.snapshot.identity)
        let id = taskID
        do {
            async let events = try? backend.workTaskEvents(taskID: id)
            async let files = try? backend.workTaskChangedFiles(id: id)
            let task = try await backend.workTaskGet(id: id)
            let (e, f) = await (events, files)
            guard generation == loadGeneration, capabilities.ticket() == reading else { return }
            fetched = task
            if task.status == .review && task.deliversToFolderRemote { loadRemote(reading, task.folderId) }
            if let e { self.events = e }
            if let f { self.files = f }
            loading = false
            error = nil
            writes.onRead(issuedAt: stamp, reading: reading)
        } catch is CancellationError {
        } catch {
            guard generation == loadGeneration, capabilities.ticket() == reading else { return }
            loading = false
            if ServerErrorText.isWorkTaskNotFound(error) {
                deleted = true
            } else {
                self.error = (error as? LocalizedError)?.errorDescription ?? error.localizedDescription
            }
        }
    }

    /// Reload, at most once per `eventSpacing`: a running task emits an event
    /// per step.
    func scheduleReload() {
        if throttle != nil {
            reloadAgain = true
            return
        }
        throttle = Task { [weak self] in
            guard let self else { return }
            repeat {
                self.reloadAgain = false
                await self.reload()
                try? await Task.sleep(for: self.eventSpacing)
            } while self.reloadAgain && !Task.isCancelled
            self.throttle = nil
        }
    }

    /// A hub event: this task's upsert, a refresh or a settings change reads
    /// it again; its deletion ends the page.
    func handle(_ event: ServerHubEvent) {
        switch event {
        case .refresh:
            scheduleReload()
        case .message(let channel, let payload):
            guard channel == ServerChannel.taskChanged else { return }
            switch WorkTaskChange(payload: payload) {
            case .upsert(let id): if id == taskID { scheduleReload() }
            case .deleted(let id): if id == taskID { deleted = true }
            case .settings, .refresh, .other: scheduleReload()
            }
        }
    }

    /// Another server (or token): what was read is another server's. (The
    /// page's sheets move its writes to the new reading themselves.)
    func readingChanged() {
        guard let reading, let now = capabilities.ticket(), now.snapshot != reading.snapshot else { return }
        self.reading = nil
        fetched = nil
        folderRemote = nil
        remoteRead = nil
        events = []
        files = nil
        loading = true
        error = nil
        diff = nil
    }

    /// Read the project's `origin` once per reading and project.
    private func loadRemote(_ reading: TaskReading, _ folderID: Int) {
        if let read = remoteRead, read.reading == reading, read.folderID == folderID { return }
        remoteRead = (reading, folderID)
        let backend = backendFor(reading.snapshot.identity)
        Task {
            let remote = try? await backend.folderForgeRemote(folderID: folderID)
            guard capabilities.ticket() == reading, remoteRead?.folderID == folderID else { return }
            folderRemote = remote ?? nil
        }
    }

    // MARK: Diff

    /// Show `file`'s diff, or the whole task's with nil.
    func openDiff(_ file: String?) async {
        guard let reading = capabilities.ticket() else { return }
        diff = TaskDiffState(file: file)
        do {
            let raw = try await backendFor(reading.snapshot.identity).workTaskDiff(id: taskID, file: file)
            guard diff?.file == file, capabilities.isCurrent(reading.snapshot) else { return }
            diff = TaskDiffState(file: file, loading: false, raw: raw)
        } catch {
            guard diff?.file == file else { return }
            diff = TaskDiffState(file: file, loading: false,
                                 error: (error as? LocalizedError)?.errorDescription ?? error.localizedDescription)
        }
    }

    func closeDiff() { diff = nil }
}
