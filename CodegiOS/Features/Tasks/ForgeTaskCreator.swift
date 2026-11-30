import Foundation
import Observation

/// Which list of the project's forge a picker shows.
enum ForgeTab: String, CaseIterable, Hashable, Sendable {
    case issues, prs
    var wire: String { rawValue }
}

/// What the user wants done with an item (`ForgeScenario`); the first of a kind is its default.
func forgeScenarios(isPR: Bool) -> [String] { isPR ? ["review_fix", "review_only"] : ["fix", "plan_first"] }

/// The trigger form for one picked item (desktop `ForgeStartDialog`).
struct ForgeTrigger: Equatable {
    var row: ForgeIssueRow
    var scenario: String
    var instruction = ""
    /// Comment the outcome back on the item: the dialog's box ships checked, and is always sent.
    var writeback = true
    /// The task's own agent; nil inherits the project's settings.
    var agentType: String?
    var creating = false
    /// A live task already handles the item: "create anyway" sends `force`.
    var duplicate: WorkTask?
    /// The project's origin is another repository than the item's.
    var mismatch: ForgeRemote?
    var mismatchNoRemote = false
    var errorText: String?

    init(row: ForgeIssueRow) {
        self.row = row
        scenario = forgeScenarios(isPR: row.isPR)[0]
    }
}

/// The "from an issue or pull request" sheet.
struct ForgeCreateState: Equatable {
    let id: Int
    let reading: TaskReading
    var folderID: Int
    var remote: RemoteRead = .loading
    var tab: ForgeTab = .issues
    var query = ""
    var rows: [ForgeIssueRow] = []
    var page = 0
    var hasNext = false
    var loading = false
    var errorText: String?
    var trigger: ForgeTrigger?
    var agents: [AcpAgentInfo]?

    /// The project's forge, once read and recognized.
    var forge: ForgeRemote? { remote.remote.flatMap { $0.supported ? $0 : nil } }
}

/// `work_task_create_from_forge`'s draft for `trigger` in `folderID` on
/// `remote`: the item's coordinates and its list row's display snapshot only —
/// the server derives everything trusted.
func forgeTaskDraft(folderID: Int, remote: ForgeRemote, trigger: ForgeTrigger, force: Bool) -> ForgeTaskDraftBody {
    let row = trigger.row
    let scenarios = forgeScenarios(isPR: row.isPR)
    let instruction = trigger.instruction.trimmingCharacters(in: .whitespacesAndNewlines)
    return ForgeTaskDraftBody(
        folderID: folderID,
        kind: row.isPR ? "pr" : "issue",
        provider: remote.provider,
        serverHost: remote.serverHost,
        ownerRepo: remote.ownerRepo,
        number: row.number,
        snapshotTitle: row.title,
        snapshotBody: row.body,
        labels: row.labels.map(\.name),
        author: row.author,
        scenario: scenarios.contains(trigger.scenario) ? trigger.scenario : scenarios[0],
        instruction: instruction.isEmpty ? nil : instruction,
        writeback: trigger.writeback,
        agentType: trigger.agentType,
        force: force
    )
}

/// Lists a project's forge issues and pull requests (from its `origin`, as
/// the server reads it) and makes a to-do of one. Bound to the connection it
/// was opened on; the create goes through the board's gate. A created task's
/// id lands in `created`.
@MainActor
@Observable
final class ForgeTaskCreator {
    private(set) var state: ForgeCreateState?
    /// Tasks created here not yet opened, oldest first.
    private(set) var created: [Int] = []

    @ObservationIgnored private let capabilities: ServerCapabilities
    @ObservationIgnored private let backendFor: @MainActor (ServerIdentity) -> WorkTaskBackend
    @ObservationIgnored private let onCreated: @MainActor () -> Void
    @ObservationIgnored private var seq = 0
    @ObservationIgnored private var listTask: Task<Void, Never>?

    init(
        capabilities: ServerCapabilities,
        backendFor: @escaping @MainActor (ServerIdentity) -> WorkTaskBackend = { CodegClient(baseURL: $0.baseURL, token: $0.token) },
        onCreated: @escaping @MainActor () -> Void = {}
    ) {
        self.capabilities = capabilities
        self.backendFor = backendFor
        self.onCreated = onCreated
    }

    func takeCreated() -> Int? { created.isEmpty ? nil : created.removeFirst() }

    private func backend(_ s: ForgeCreateState) -> WorkTaskBackend { backendFor(s.reading.snapshot.identity) }

    func open(folderID: Int) async {
        guard let reading = capabilities.ticket() else { return }
        seq += 1
        let id = seq
        state = ForgeCreateState(id: id, reading: reading, folderID: folderID)
        let backend = backendFor(reading.snapshot.identity)
        Task {
            guard let agents = try? await backend.listAgents() else { return }
            update(id) { $0.agents = agents.filter(\.enabled) }
        }
        await readRemote(id, folderID)
    }

    /// Another project: its own origin, its own list.
    func selectFolder(_ folderID: Int) async {
        guard var s = state, s.trigger?.creating != true, s.folderID != folderID else { return }
        listTask?.cancel()
        s.folderID = folderID
        s.remote = .loading
        s.rows = []
        s.page = 0
        s.hasNext = false
        s.errorText = nil
        s.trigger = nil
        state = s
        await readRemote(s.id, folderID)
    }

    private func readRemote(_ id: Int, _ folderID: Int) async {
        guard let s = state, s.id == id else { return }
        let read: RemoteRead
        do { read = .ready(try await backend(s).folderForgeRemote(folderID: folderID)) }
        catch { read = .failed }
        update(id) { if $0.folderID == folderID { $0.remote = read } }
        if read.remote?.supported == true { await load(reset: true) }
    }

    func selectTab(_ tab: ForgeTab) async {
        guard var s = state, s.tab != tab else { return }
        s.tab = tab
        s.rows = []
        s.page = 0
        s.hasNext = false
        state = s
        await load(reset: true)
    }

    func setQuery(_ query: String) { state?.query = query }

    /// Read the first page again (a new tab, a search), or the next one.
    func load(reset: Bool) async {
        guard var s = state, s.forge != nil else { return }
        if !reset && (s.loading || !s.hasNext) { return }
        listTask?.cancel()
        let id = s.id
        let page = reset ? 1 : s.page + 1
        let folderID = s.folderID
        let search = s.query.trimmingCharacters(in: .whitespacesAndNewlines)
        let query = ForgeListQuery(tab: s.tab.wire, search: search.isEmpty ? nil : search, page: page)
        s.loading = true
        s.errorText = nil
        state = s
        let backend = backend(s)
        let task = Task {
            do {
                let list = try await backend.forgeListIssues(folderID: folderID, query: query)
                if Task.isCancelled { return }
                update(id) { now in
                    guard now.folderID == folderID, now.tab.wire == query.tab else { return }
                    now.rows = reset ? list.rows : now.rows + list.rows.filter { r in !now.rows.contains { $0.number == r.number } }
                    now.page = list.page
                    now.hasNext = list.hasNext
                    now.loading = false
                }
            } catch {
                if Task.isCancelled || error is CancellationError { return }
                update(id) { now in
                    guard now.folderID == folderID, now.tab.wire == query.tab else { return }
                    now.loading = false
                    now.errorText = (error as? LocalizedError)?.errorDescription ?? error.localizedDescription
                }
            }
        }
        listTask = task
        await task.value
    }

    func pick(_ row: ForgeIssueRow) { state?.trigger = ForgeTrigger(row: row) }

    /// Change the trigger form — not while it is creating.
    func editTrigger(_ transform: (inout ForgeTrigger) -> Void) {
        guard var trigger = state?.trigger, !trigger.creating else { return }
        transform(&trigger)
        state?.trigger = trigger
    }

    /// Back from the form to the list.
    func unpick() {
        guard state?.trigger?.creating != true else { return }
        state?.trigger = nil
    }

    func dismiss() {
        guard state?.trigger?.creating != true else { return }
        listTask?.cancel()
        state = nil
    }

    /// Another server (or token): the sheet was this one's.
    func readingChanged() {
        guard let open = state, open.trigger?.creating != true else { return }
        if capabilities.ticket()?.snapshot != open.reading.snapshot {
            listTask?.cancel()
            state = nil
        }
    }

    /// Create the to-do — `force` after a duplicate answer ("create anyway").
    func create(force: Bool = false) async {
        guard let s = state, var trigger = s.trigger, let remote = s.forge, !trigger.creating else { return }
        let id = s.id
        let draft = forgeTaskDraft(folderID: s.folderID, remote: remote, trigger: trigger, force: force)
        trigger.creating = true
        trigger.errorText = nil
        trigger.duplicate = nil
        trigger.mismatch = nil
        trigger.mismatchNoRemote = false
        state?.trigger = trigger
        do {
            guard let now = capabilities.ticket(), now.snapshot == s.reading.snapshot else { throw CapabilityGateError.identityChanged }
            try capabilities.verify(now, for: [.workTasks], endpoint: nil)
            let result = try await backendFor(now.snapshot.identity).workTaskCreateFromForge(draft)
            switch result {
            case .created(let task):
                if state?.id == id { state = nil }
                onCreated()
                created.append(task.id)
            case .duplicate(let existing):
                updateTrigger(id) { $0.creating = false; $0.duplicate = existing }
            case .folderMismatch(let folderRemote):
                updateTrigger(id) {
                    $0.creating = false
                    $0.mismatch = folderRemote
                    $0.mismatchNoRemote = folderRemote == nil
                }
            }
        } catch {
            updateTrigger(id) {
                $0.creating = false
                $0.errorText = (error as? LocalizedError)?.errorDescription ?? error.localizedDescription
            }
        }
    }

    private func update(_ id: Int, _ transform: (inout ForgeCreateState) -> Void) {
        guard var s = state, s.id == id else { return }
        transform(&s)
        state = s
    }

    private func updateTrigger(_ id: Int, _ transform: (inout ForgeTrigger) -> Void) {
        update(id) { s in
            guard var trigger = s.trigger else { return }
            transform(&trigger)
            s.trigger = trigger
        }
    }
}
