import Foundation
import Observation

/// A board confirmation, opened on one row as shown — what its confirm is
/// checked against — and bound to the reading it was opened under.
struct TaskDialog: Identifiable, Equatable {
    enum Kind: Equatable {
        case cancel
        /// "Cancel task" beside "Respond" — the same request.
        case cancelTask
        case delete
        case schedule
    }

    let id: Int
    let kind: Kind
    let task: WorkTask
    let reading: TaskReading
    /// Cancel's optional reason.
    var reason = ""
    /// Cancel / delete: also delete the worktree (and work branch). Off by default.
    var deleteWorktree = false
    /// Schedule: the planned start; nil clears the plan.
    var scheduledAt: Date?
    var sending = false

    var action: TaskAction {
        switch kind {
        case .cancel: .cancel
        case .cancelTask: .cancelTask
        case .delete: .delete
        case .schedule: .schedule
        }
    }
}

/// The new / edit to-do sheet. Everything it shows lives here, so a sheet
/// rebuilt from scratch shows the same draft.
struct TaskEditorState: Identifiable, Equatable {
    let id: Int
    /// The reading the editor is bound to (rebound on the same server's
    /// re-confirmed version).
    var reading: TaskReading
    var draft: TaskDraft
    /// A save or a reload is out: the fields are locked.
    var saving = false
    /// Why the last save didn't happen.
    var errorText: String?
    /// The last save stopped because a field it changes was changed elsewhere.
    var conflict = false
    var problem: DraftProblem?
    /// Enabled agents the selector offers, once read.
    var agents: [AcpAgentInfo]?
    /// Project folders as last listed for this editor (the picker's choices).
    var folders: [FolderDetail]?
    var templates: [WorkTaskTemplate]?
    var templatesLoading = false
    /// `conversation_selection.replaces_conversation` of the row as last read (unlocks the agent).
    var replacesConversation = false
}

/// Something to tell the user once.
enum TaskNotice: Equatable {
    /// The task moved since the dialog opened; nothing was sent.
    case changedElsewhere
    /// The task is queued / preparing: its conversation may still change.
    case conversationStarting
    case noConversation
    case failed(String)
}

/// Where a write sends the user.
enum TaskNavigation: Equatable {
    case openConversation(conversationID: Int, taskID: Int)
    /// The task shown was deleted (by this client).
    case deleted(taskID: Int)
    case created(taskID: Int)
}

/// The board's writes for one screen — create, edit, delete, reorder,
/// schedule, start, cancel — and opening a task's conversation. Shared by the
/// board and the detail models.
///
/// Every write:
/// - is bound to the reading it was opened under (``TaskReading``): a request
///   for another server, token or version is never sent, and a late answer
///   for one is dropped;
/// - reads the task again (`work_task_get`) right before sending and compares
///   what the user saw (``TaskSnapshot``, sync plan §3.6) — on a mismatch the
///   dialog closes with `.changedElsewhere` and nothing is sent;
/// - pauses while the server's version isn't confirmed (plan §2.2 rule 3);
///   cancel adds `expectRunSeq` from 0.50.0 only, an edit the selection flags
///   from 0.48 only;
/// - is not applied ahead: the row stays, marked `pending`, until a read
///   issued after the acknowledgement says what happened.
@MainActor
@Observable
final class TaskWrites {
    private(set) var dialog: TaskDialog?
    private(set) var editor: TaskEditorState?
    /// Notices not shown yet, oldest first.
    private(set) var notices: [TaskNotice] = []
    /// Navigations not taken yet, oldest first.
    private(set) var navigations: [TaskNavigation] = []

    @ObservationIgnored private let capabilities: ServerCapabilities
    @ObservationIgnored private let backendFor: @MainActor (ServerIdentity) -> WorkTaskBackend
    /// A write landed: the rows should be read again.
    @ObservationIgnored private let onWritten: @MainActor () -> Void
    /// The newest list read of the rows (its stamp and reading), if any.
    @ObservationIgnored private let latestRead: @MainActor () -> (stamp: UInt64, reading: TaskReading)?
    /// Test hook: runs after the re-read compared clean, right before the request.
    @ObservationIgnored var beforeSend: (@MainActor (TaskAction) async -> Void)?

    private var inFlight: Set<Int> = []
    private struct Ack: Equatable { let stamp: UInt64; let reading: TaskReading }
    private var acked: [Int: Ack] = [:]
    @ObservationIgnored private var seq = 0

    init(
        capabilities: ServerCapabilities,
        backendFor: @escaping @MainActor (ServerIdentity) -> WorkTaskBackend = { CodegClient(baseURL: $0.baseURL, token: $0.token) },
        latestRead: @escaping @MainActor () -> (stamp: UInt64, reading: TaskReading)? = { nil },
        onWritten: @escaping @MainActor () -> Void = {}
    ) {
        self.capabilities = capabilities
        self.backendFor = backendFor
        self.latestRead = latestRead
        self.onWritten = onWritten
    }

    /// A store's rows as the latest read.
    convenience init(
        capabilities: ServerCapabilities,
        store: WorkTaskStore,
        backendFor: @escaping @MainActor (ServerIdentity) -> WorkTaskBackend = { CodegClient(baseURL: $0.baseURL, token: $0.token) },
        onWritten: (@MainActor () -> Void)? = nil
    ) {
        self.init(
            capabilities: capabilities,
            backendFor: backendFor,
            latestRead: { [weak store] in
                guard let store, let stamp = store.listedAt, let reading = store.reading else { return nil }
                return (stamp, reading)
            },
            onWritten: onWritten ?? { [weak store] in store?.refreshNow() }
        )
    }

    // MARK: State

    /// Writes are possible on the selected server now (a confirmed version,
    /// at least the board's minimum).
    var writable: CapabilityState { capabilities.state(.workTasks) }

    /// Tasks with a write out, or acknowledged and not yet seen in a read
    /// issued after it (in the same reading).
    var pending: Set<Int> {
        let current = capabilities.ticket()
        let read = latestRead()
        let unsettled = acked.filter { _, ack in
            guard ack.reading == current else { return false }
            if let read, read.reading == ack.reading, read.stamp > ack.stamp { return false }
            return true
        }
        return inFlight.union(unsettled.keys)
    }

    /// A read of the task(s) issued at `stamp` came back for `reading`: every
    /// write acknowledged before that is settled. A mark from another reading
    /// is dropped; those rows are gone.
    func onRead(issuedAt stamp: UInt64, reading: TaskReading?) {
        acked = acked.filter { _, ack in ack.reading == reading && ack.stamp > stamp }
    }

    func takeNotice() -> TaskNotice? { notices.isEmpty ? nil : notices.removeFirst() }

    func takeNavigation() -> TaskNavigation? { navigations.isEmpty ? nil : navigations.removeFirst() }

    private func tell(_ notice: TaskNotice) { notices.append(notice) }

    private func markAcked(_ id: Int, _ reading: TaskReading) {
        acked[id] = Ack(stamp: TaskClock.tick(), reading: reading)
    }

    /// Refuse unless `reading` is still the selected server at that version
    /// and the board can be written now.
    private func gate(_ reading: TaskReading) throws {
        try capabilities.verify(reading, for: [.workTasks], endpoint: nil)
    }

    private func isLive(_ reading: TaskReading) -> Bool {
        capabilities.isCurrent(reading.snapshot) && capabilities.version == reading.version
    }

    private static func message(_ error: Error) -> String {
        (error as? LocalizedError)?.errorDescription ?? error.localizedDescription
    }

    // MARK: Readings

    /// The capabilities' reading moved (another server or token, a version
    /// confirmed again). An open confirmation closes on any change; the
    /// editor closes on another server, and on the same server with a newly
    /// confirmed version re-checks its task and moves to the new reading —
    /// the draft kept as typed.
    func readingChanged() {
        let now = capabilities.ticket()
        if let open = dialog, open.reading != now, !open.sending { dialog = nil }
        guard let open = editor, let now else {
            if editor != nil { editor = nil }
            return
        }
        if open.reading.snapshot != now.snapshot {
            editor = nil
            return
        }
        guard open.reading != now, now.version != nil, !capabilities.isChecking, capabilities.failureReason == nil else { return }
        Task { await rebindEditor(open.id, to: now) }
    }

    /// Bind editor `id` to `reading` (same server), after checking its target
    /// there: the task it edits must still exist.
    private func rebindEditor(_ id: Int, to reading: TaskReading) async {
        guard let original = editor?.draft.original, editor?.id == id else {
            editEditor(id) { $0.reading = reading; $0.errorText = nil }
            return
        }
        var problem: String?
        do { _ = try await backendFor(reading.snapshot.identity).workTaskGet(id: original.id) }
        catch { problem = Self.message(error) }
        guard capabilities.ticket() == reading else { return }
        editEditor(id) { state in
            state.reading = reading
            state.errorText = problem
        }
    }

    // MARK: Confirmations

    @discardableResult
    func requestCancel(_ task: WorkTask, spelledOut: Bool = false) -> Bool {
        openDialog(spelledOut ? .cancelTask : .cancel, task)
    }

    @discardableResult
    func requestDelete(_ task: WorkTask) -> Bool { openDialog(.delete, task) }

    @discardableResult
    func requestSchedule(_ task: WorkTask) -> Bool {
        guard openDialog(.schedule, task) else { return false }
        dialog?.scheduledAt = task.scheduledAt
        return true
    }

    private func openDialog(_ kind: TaskDialog.Kind, _ task: WorkTask) -> Bool {
        guard let reading = capabilities.ticket() else { return false }
        seq += 1
        dialog = TaskDialog(id: seq, kind: kind, task: task, reading: reading)
        return true
    }

    /// Change the open dialog's fields (reason, checkbox, time) — not while it is sending.
    func editDialog(_ transform: (inout TaskDialog) -> Void) {
        guard var open = dialog, !open.sending else { return }
        transform(&open)
        dialog = open
    }

    func dismissDialog() {
        guard dialog?.sending != true else { return }
        dialog = nil
    }

    /// Whether the open dialog's confirm can go out now: a confirmed version
    /// (while it isn't, the dialog — reason, time, checkboxes — stays as typed).
    var canConfirmDialog: Bool { dialog.map { !$0.sending } == true && writable == .supported }

    /// Whether the editor's Save can go out now.
    var canSaveEditor: Bool { editor.map { !$0.saving } == true && writable == .supported }

    /// The version check's Retry from a board screen: re-read `/health`,
    /// then follow the reading it confirms — the open editor rebinds to it
    /// with its draft kept, and Save comes back.
    func retryVersionCheck() async {
        capabilities.refresh()
        await capabilities.fetchTask?.value
        let now = capabilities.ticket()
        if let open = dialog, open.reading != now, !open.sending { dialog = nil }
        guard let open = editor else { return }
        guard let now, open.reading.snapshot == now.snapshot else {
            editor = nil
            return
        }
        if open.reading != now, now.version != nil, !capabilities.isChecking, capabilities.failureReason == nil {
            await rebindEditor(open.id, to: now)
        }
    }

    /// Confirm the open dialog. A second tap while it is sending does nothing.
    /// Closed whatever happens — a refusal is told as a notice and the rows are
    /// read again — except a pause for the version check, which keeps it as
    /// typed for a confirm once the version is back.
    func confirmDialog() async {
        guard var open = dialog, !open.sending, writable == .supported else { return }
        open.sending = true
        dialog = open
        let d = open
        let outcome = await guarded(d.action, d.task, d.reading, pauseOnVersion: true) { backend, fresh in
            switch d.kind {
            case .cancel, .cancelTask:
                let reason = d.reason.trimmingCharacters(in: .whitespacesAndNewlines)
                try await backend.workTaskCancel(WorkTaskCancelBody(
                    id: d.task.id,
                    reason: reason.isEmpty ? nil : reason,
                    deleteWorktree: d.deleteWorktree && !fresh.isWorktreeGone,
                    expectRunSeq: try self.expectRunSeq(d.task)
                ))
            case .delete:
                try await backend.workTaskDelete(id: d.task.id, deleteWorktree: d.deleteWorktree && !fresh.isWorktreeGone)
            case .schedule:
                try await backend.workTaskSchedule(id: d.task.id, at: d.scheduledAt)
            }
        }
        if dialog?.id == d.id {
            if outcome == .paused {
                dialog?.sending = false
            } else {
                dialog = nil
            }
        }
        if outcome == .sent && d.kind == .delete { navigations.append(.deleted(taskID: d.task.id)) }
    }

    /// The round the dialog showed, for the routes that take it: from 0.50.0
    /// the server refuses a run started since; below that only the client's
    /// comparison guards it, and the field isn't sent.
    private func expectRunSeq(_ shown: WorkTask) throws -> Int? {
        switch capabilities.state(.workTaskExpectRunSeq) {
        case .supported: shown.runSeq
        case .unsupported: nil
        case .unknown: throw CapabilityGateError.versionUnknown
        }
    }

    // MARK: Direct actions

    /// Start a to-do — after checking it is still the to-do shown.
    func start(_ task: WorkTask) async {
        guard let reading = capabilities.ticket(), !pending.contains(task.id) else { return }
        _ = await guarded(.start, task, reading) { backend, _ in try await backend.workTaskStart(id: task.id) }
    }

    /// Move `task` one place up (`by` -1) or down (+1) among its folder's
    /// to-dos, sending the whole order of `todoColumn` (the column as shown:
    /// one folder, no search, any time) — after re-listing the folder and
    /// finding the column still exactly as shown. Not applied ahead: the rows
    /// keep their place, marked pending, until the server's order is read.
    func move(_ task: WorkTask, by: Int, todoColumn: [WorkTask]) async {
        guard let reading = capabilities.ticket(),
              let ids = reorderedTodoIDs(todoColumn, folderID: task.folderId, taskID: task.id, by: by)
        else { return }
        if !pending.isDisjoint(with: ids) { return }
        inFlight.formUnion(ids)
        defer { inFlight.subtract(ids) }
        do {
            try gate(reading)
            let backend = backendFor(reading.snapshot.identity)
            // The server renumbers exactly the rows it is given — one that left
            // the column meanwhile too — so the column is read again and must
            // still be the one shown.
            let fresh = try await backend.workTaskList(folderID: task.folderId)
            try gate(reading)
            let shown = todoColumn.filter { $0.folderId == task.folderId }
            guard sameTodoColumn(shown: shown, fresh: fresh, folderID: task.folderId) else {
                throw TaskChangedElsewhere(fields: [.runSeq, .status])
            }
            await beforeSend?(.edit)
            try gate(reading)
            try await backend.workTaskReorder(folderID: task.folderId, orderedIDs: ids)
            for id in ids { markAcked(id, reading) }
            onWritten()
        } catch is TaskChangedElsewhere {
            if isLive(reading) {
                tell(.changedElsewhere)
                onWritten()
            }
        } catch is CancellationError {
        } catch {
            if isLive(reading) || (error as? CapabilityGateError) == .identityChanged { tell(.failed(Self.message(error))) }
        }
    }

    private enum Outcome { case sent, paused, stopped }

    /// Read the task again, compare what `action` was decided on, then send.
    /// `pauseOnVersion`: a refusal because the version isn't confirmed right
    /// now is `.paused` (nothing told) rather than a failure.
    private func guarded(
        _ action: TaskAction,
        _ shown: WorkTask,
        _ reading: TaskReading,
        pauseOnVersion: Bool = false,
        send: (WorkTaskBackend, WorkTask) async throws -> Void
    ) async -> Outcome {
        inFlight.insert(shown.id)
        defer { inFlight.remove(shown.id) }
        do {
            try gate(reading)
            let backend = backendFor(reading.snapshot.identity)
            let fresh = try await backend.workTaskGet(id: shown.id)
            try gate(reading)
            let changed = TaskSnapshot(shown, action: action).changed(in: fresh)
            if !changed.isEmpty { throw TaskChangedElsewhere(fields: changed) }
            await beforeSend?(action)
            try gate(reading)
            try await send(backend, fresh)
            markAcked(shown.id, reading)
            onWritten()
            return .sent
        } catch is TaskChangedElsewhere {
            if isLive(reading) {
                tell(.changedElsewhere)
                onWritten()
            }
        } catch is CancellationError {
        } catch {
            if pauseOnVersion, (error as? CapabilityGateError) == .versionUnknown, isLive(reading) { return .paused }
            // A late failure for a reading that is gone isn't this screen's to
            // show — but a refusal because the connection changed is.
            if isLive(reading) || (error as? CapabilityGateError) == .identityChanged {
                tell(.failed(Self.message(error)))
                onWritten()
            }
        }
        return .stopped
    }

    // MARK: Conversation

    /// Open `task`'s conversation as it is bound NOW (desktop
    /// `use-open-task-conversation`): a fresh `work_task_get`; a task still
    /// starting has none to open yet; from 0.48 the server's
    /// `conversation_selection` names it (absent = none: deleted, or a run
    /// that will start a new one); an older server only has `conversation_id`.
    func openConversation(_ task: WorkTask) async {
        if task.status == .queued || task.status == .preparing {
            tell(.conversationStarting)
            return
        }
        guard let reading = capabilities.ticket() else { return }
        do {
            let fresh = try await backendFor(reading.snapshot.identity).workTaskGet(id: task.id)
            guard capabilities.isCurrent(reading.snapshot) else { return }
            if fresh.status == .queued || fresh.status == .preparing {
                tell(.conversationStarting)
                return
            }
            if let id = conversationToOpen(fresh, selection: capabilities.state(.workTaskSelection)) {
                navigations.append(.openConversation(conversationID: id, taskID: task.id))
            } else {
                tell(.noConversation)
            }
        } catch is CancellationError {
        } catch {
            if capabilities.isCurrent(reading.snapshot) { tell(.failed(Self.message(error))) }
        }
    }

    // MARK: Editor

    func openNew(folderID: Int?) {
        guard let reading = capabilities.ticket() else { return }
        let id = bindEditor(TaskDraft.forNew(folderID: folderID), reading)
        Task { await loadEditorLists(id) }
    }

    func openEdit(_ task: WorkTask) {
        guard let reading = capabilities.ticket() else { return }
        let id = bindEditor(TaskDraft.forEdit(task), reading)
        Task {
            await loadEditorLists(id)
            // The row as the server has it now: whether its agent is unlocked
            // (a legacy replacement).
            guard let fresh = try? await backendFor(reading.snapshot.identity).workTaskGet(id: task.id) else { return }
            editEditor(id) { $0.replacesConversation = fresh.conversationSelection?.replacesConversation == true }
        }
    }

    private func bindEditor(_ draft: TaskDraft, _ reading: TaskReading) -> Int {
        seq += 1
        editor = TaskEditorState(id: seq, reading: reading, draft: draft)
        return seq
    }

    /// The enabled agents and a fresh project list (a project added elsewhere
    /// shows up; one removed doesn't).
    private func loadEditorLists(_ id: Int) async {
        guard let reading = editor?.reading, editor?.id == id else { return }
        let backend = backendFor(reading.snapshot.identity)
        async let agents = try? backend.listAgents()
        async let folders = try? backend.listFolders()
        let (a, f) = await (agents, folders)
        editEditor(id) { state in
            if let a { state.agents = a.filter(\.enabled) }
            if let f { state.folders = projectFolders(f) }
        }
    }

    /// Change editor `id` (a late answer for a closed or replaced one is dropped).
    private func editEditor(_ id: Int, _ transform: (inout TaskEditorState) -> Void) {
        guard var open = editor, open.id == id else { return }
        transform(&open)
        editor = open
    }

    /// Change the draft (typing, picking). Refused — false, nothing changes —
    /// while a save or a reload is out: the fields are locked then, and what
    /// they show is always the draft a save sends.
    @discardableResult
    func updateDraft(_ transform: (TaskDraft) -> TaskDraft) -> Bool {
        guard var open = editor, !open.saving else { return false }
        open.draft = transform(open.draft)
        open.problem = nil
        editor = open
        return true
    }

    func closeEditor() { editor = nil }

    /// Close unless a save is out (it keeps the sheet until it answers).
    func dismissEditor() {
        guard editor?.saving != true else { return }
        editor = nil
    }

    func loadTemplates() async {
        guard let open = editor, !open.templatesLoading else { return }
        editEditor(open.id) { $0.templatesLoading = true }
        do {
            let list = try await backendFor(open.reading.snapshot.identity).workTaskTemplateList()
            editEditor(open.id) { $0.templatesLoading = false; $0.templates = list }
        } catch {
            editEditor(open.id) { $0.templatesLoading = false; $0.errorText = Self.message(error) }
        }
    }

    func applyTemplate(_ template: WorkTaskTemplate) {
        updateDraft { $0.with(template: template) }
    }

    /// Save the draft. A new task is created as typed; an edit is merged onto
    /// the row read right now (`TaskDraft.updateBody`) — refused, keeping the
    /// draft, when a field it changes was changed elsewhere or the task can no
    /// longer be edited.
    func saveEditor() async {
        guard var open = editor, !open.saving else { return }
        if let problem = open.draft.problem {
            editEditor(open.id) { $0.problem = problem }
            return
        }
        // The same server with its version confirmed again (a different one):
        // the save below re-reads its task anyway, so it goes out on that reading.
        if let now = capabilities.ticket(), now != open.reading, now.snapshot == open.reading.snapshot,
           now.version != nil, !capabilities.isChecking, capabilities.failureReason == nil {
            open.reading = now
        }
        let id = open.id
        let reading = open.reading
        let draft = open.draft
        editEditor(id) { state in
            state.reading = reading
            state.saving = true
            state.errorText = nil
            state.conflict = false
            state.problem = nil
        }
        do {
            try gate(reading)
            let backend = backendFor(reading.snapshot.identity)
            // A destination picked from a list read earlier: it must still be a live project.
            if draft.original == nil || draft.touched.contains(.folder) {
                let live = projectFolders(try await backend.listFolders())
                try gate(reading)
                editEditor(id) { $0.folders = live }
                if !live.contains(where: { $0.id == draft.folderID }) {
                    editEditor(id) { $0.saving = false; $0.problem = .folderGone }
                    onWritten()
                    return
                }
            }
            guard let original = draft.original else {
                let body = try draft.createBody()
                await beforeSend?(.edit)
                try gate(reading)
                let created = try await backend.workTaskCreate(body)
                if editor?.id == id { editor = nil }
                onWritten()
                navigations.append(.created(taskID: created.id))
                return
            }
            let fresh = try await backend.workTaskGet(id: original.id)
            try gate(reading)
            let flags: Bool
            switch capabilities.state(.workTaskSelection) {
            case .supported: flags = true
            case .unsupported: flags = false
            case .unknown: throw CapabilityGateError.versionUnknown
            }
            let replaces = fresh.conversationSelection?.replacesConversation == true
            let body = try draft.updateBody(fresh: fresh, selectionFlags: flags, replacesConversation: replaces)
            await beforeSend?(.edit)
            try gate(reading)
            _ = try await backend.workTaskUpdate(body)
            if editor?.id == id { editor = nil }
            markAcked(original.id, reading)
            onWritten()
        } catch {
            editEditor(id) { state in
                state.saving = false
                state.errorText = Self.message(error)
                state.conflict = error is TaskChangedElsewhere
            }
            if error is TaskChangedElsewhere { onWritten() }
        }
    }

    /// After "changed elsewhere": re-read the task and carry this draft's
    /// changes over onto it, so the next save applies them to what is there
    /// now — knowingly, since the user saw why.
    func reloadEditor() async {
        guard let open = editor, let original = open.draft.original, !open.saving else { return }
        editEditor(open.id) { $0.saving = true }
        do {
            let row = try await backendFor(open.reading.snapshot.identity).workTaskGet(id: original.id)
            let replaces = row.conversationSelection?.replacesConversation == true
            editEditor(open.id) { state in
                state.saving = false
                state.errorText = nil
                state.conflict = false
                // Rebuilt from the row as it is now; only edits to fields still editable on it carry over.
                state.draft = state.draft.rebased(on: row, replacesConversation: replaces)
                state.replacesConversation = replaces
            }
        } catch {
            editEditor(open.id) { $0.saving = false; $0.errorText = Self.message(error) }
        }
    }
}

/// Which conversation opening `fresh` leads to. From 0.48 (`selection`
/// supported) only the server's `conversation_selection` counts — absent
/// means there is none to open (it was deleted; the next run starts a new
/// one). Older, or not yet known: `conversation_id`, the only record.
func conversationToOpen(_ fresh: WorkTask, selection: CapabilityState) -> Int? {
    if let id = fresh.conversationSelection?.conversationId { return id }
    return selection == .supported ? nil : fresh.conversationId
}
