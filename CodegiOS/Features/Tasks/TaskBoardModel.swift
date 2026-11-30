import Foundation
import Observation

/// One board view — the Activity tab's 待办 segment and the iPad sidebar's
/// board (all folders, the filter kept per server profile) or a project's
/// 待办 tab (`fixedFolderID`). Rows come from the shared ``WorkTaskStore``;
/// writes go through ``TaskWrites``.
@MainActor
@Observable
final class TaskBoardModel {
    let store: WorkTaskStore
    let writes: TaskWrites
    /// The task-settings sheet (the project's, or the global defaults).
    let settings: TaskSettingsEditor
    /// The "from an issue or pull request" sheet.
    let forge: ForgeTaskCreator
    let fixedFolderID: Int?
    /// Identifies this view to the store's visibility count.
    let token = UUID()

    var query = ""
    /// The phone's open column; nil until the first rows pick one.
    var column: BoardColumn?
    private(set) var filter = TaskBoardFilter.default
    /// The profile whose saved filter `filter` is.
    @ObservationIgnored private var filterProfile: UUID?
    @ObservationIgnored private let capabilities: ServerCapabilities
    @ObservationIgnored private let defaults: UserDefaults

    init(
        store: WorkTaskStore,
        capabilities: ServerCapabilities,
        fixedFolderID: Int? = nil,
        defaults: UserDefaults = .standard,
        backendFor: @escaping @MainActor (ServerIdentity) -> WorkTaskBackend = { CodegClient(baseURL: $0.baseURL, token: $0.token) }
    ) {
        self.store = store
        self.capabilities = capabilities
        self.fixedFolderID = fixedFolderID
        self.defaults = defaults
        writes = TaskWrites(capabilities: capabilities, store: store, backendFor: backendFor)
        settings = TaskSettingsEditor(capabilities: capabilities, backendFor: backendFor, onSaved: { [weak store] in store?.refreshNow() })
        forge = ForgeTaskCreator(capabilities: capabilities, backendFor: backendFor, onCreated: { [weak store] in store?.refreshNow() })
        loadFilter()
    }

    // MARK: Derived

    var view: BoardView {
        buildBoardView(
            tasks: store.tasks ?? [],
            filter: filter,
            query: query,
            folderNames: store.folderNames,
            fixedFolderID: fixedFolderID,
            now: Date()
        )
    }

    var folders: [FolderDetail] { projectFolders(store.folders) }

    var mergeRanks: [Int: Int] { mergeQueueRanks(store.tasks ?? []) }

    var loaded: Bool { store.tasks != nil }

    /// No task at all (of the fixed folder, or anywhere).
    var isEmpty: Bool {
        guard let tasks = store.tasks else { return false }
        return !tasks.contains { fixedFolderID == nil || $0.folderId == fixedFolderID }
    }

    /// The board can't be used: a server known to be too old.
    var tooOld: Bool { capabilities.isBelowMinimum || capabilities.state(.workTasks) == .unsupported }

    var writable: CapabilityState { capabilities.state(.workTasks) }

    /// Every task needing the user (of the fixed folder, or all) — the 待办
    /// segment's count, whatever the filters.
    var attentionTotal: Int { attentionCount(store.tasks ?? [], folderID: fixedFolderID) }

    // MARK: Visibility

    func setVisible(_ visible: Bool) { store.setVisible(token, visible) }

    func refresh() { store.refreshNow() }

    // MARK: Filter

    /// Follow the selected profile: its saved filter (a project's own board
    /// keeps the defaults).
    func loadFilter() {
        guard fixedFolderID == nil else { return }
        let profile = capabilities.identity?.profileID
        guard profile != filterProfile else { return }
        filterProfile = profile
        filter = profile.flatMap { id in
            defaults.data(forKey: Self.filterKey(id)).flatMap { try? JSONDecoder().decode(TaskBoardFilter.self, from: $0) }
        } ?? .default
    }

    func updateFilter(_ transform: (inout TaskBoardFilter) -> Void) {
        var next = filter
        transform(&next)
        filter = next
        guard fixedFolderID == nil, let profile = filterProfile,
              let data = try? JSONEncoder().encode(next) else { return }
        defaults.set(data, forKey: Self.filterKey(profile))
    }

    static func filterKey(_ profile: UUID) -> String { "codeg.taskBoardFilter.\(profile.uuidString)" }

    // MARK: Writes

    /// Move `task` up or down its folder's to-do column — `shown`, the column
    /// as the menu that offered the move showed it (rows read since may have
    /// reordered it; the move is checked against what the user saw).
    func move(_ task: WorkTask, by: Int, shown: [WorkTask]) async {
        guard view.reorderable else { return }
        await writes.move(task, by: by, todoColumn: shown)
    }

    /// The settings a gear opens: the fixed or filtered project's, else the global defaults.
    var settingsFolder: Int { fixedFolderID ?? view.effectiveFolder ?? globalTaskSettings }

    /// Ask to start the unplanned to-dos of the column as shown — only when it
    /// isn't narrowed by a search or a time window (the server starts every
    /// one of the scope).
    func requestStartAll() {
        let view = view
        guard query.trimmingCharacters(in: .whitespaces).isEmpty, filter.time == .all else { return }
        writes.requestStartAll(folderID: fixedFolderID ?? view.effectiveFolder, todoColumn: view.tasks(in: .todo))
    }

    /// Whether "Start all" is on offer for the column as shown.
    var offersStartAll: Bool {
        query.trimmingCharacters(in: .whitespaces).isEmpty && filter.time == .all && !startAllTargets(view.tasks(in: .todo)).isEmpty
    }

    var offersArchiveAll: Bool { !archiveAllTargets(view.tasks(in: .done)).isEmpty }

    func requestArchiveAll() { writes.requestArchiveAll(doneColumn: view.tasks(in: .done)) }

    /// Where "New to-do" starts: the fixed or filtered folder, else the first project.
    var newTaskFolder: Int? { fixedFolderID ?? view.effectiveFolder ?? folders.first?.id }
}
