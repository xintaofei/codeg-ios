import Foundation
import Observation

/// A board confirmation, opened on one row as shown — what its confirm is
/// checked against — and bound to the reading it was opened under. One flat
/// form for every kind; each kind reads only its own fields.
struct TaskDialog: Identifiable, Equatable {
    enum Kind: Equatable {
        case cancel
        /// "Cancel task" beside "Respond" — the same request.
        case cancelTask
        case delete
        case schedule
        case retry
        case requeue
        case followUp
        case stopWaiting
        case merge
        case complete
        case removeWorktree
        case deliverPr
    }

    /// Why the last confirm didn't go through, shown beside what was typed.
    enum Failure: Equatable {
        /// The thread comment changed on the server: the latest is shown.
        case writebackChanged
        /// Where the delivery goes, or what it commits, changed: the latest is shown.
        case deliveryChanged
        /// A failed delivery put the task back in review as a new round: its
        /// destination, files and comment are read again for a look.
        case roundAdvanced
        case failed(String)
    }

    let id: Int
    let kind: Kind
    /// The row as shown (a delivery that became an update adopts the fresh one).
    var task: WorkTask
    let reading: TaskReading
    /// Cancel's optional reason.
    var reason = ""
    /// Cancel / delete: also delete the worktree (off by default). Merge /
    /// complete / deliver: seeded from the folder's default once read.
    var deleteWorktree = false
    /// Schedule: the planned start; nil clears the plan.
    var scheduledAt: Date?
    var sending = false

    // Retry / requeue.
    /// A requeue on 0.50.1+ of a task with a session to continue.
    var offerSession = false
    var note = ""
    /// The requeue continues the canceled session (the default).
    var continueSession = true
    /// The guard refused: another live task holds the same item; the next
    /// confirm sends past it.
    var duplicate: DuplicateSource?

    // Follow-up.
    var intent: FollowUpIntent = .revise
    var text = ""

    // A note's images (retry / requeue / follow-up), as `image` blocks.
    var images: [JSONValue] = []
    /// Picked images still being prepared: the confirm waits.
    var preparing = 0
    /// Some picked images were left out (unreadable, or over the caps).
    var imagesTrimmed = false

    // Merge.
    var anotherMerging = false
    var autoMessage = true
    var message = ""
    var instructions = ""
    /// The user answered the worktree box (a default read late stays a default).
    var worktreeAnswered = false
    /// The folder's worktree default was read (the confirm waits for it).
    var seeded = false
    /// A forge-sourced task's thread comment, stored before the acceptance.
    var writeback: WritebackDraft?

    // Delivery.
    var prTitle = ""
    var draft = false
    var markDone = true
    var files: FilesRead = .notNeeded
    var commitMessage = ""
    var closes: Set<Int> = []
    var remote: RemoteRead = .notNeeded
    /// The round a delivery that reached the server failed in: the server
    /// starts a new round as it delivers, and puts a rejected one back in
    /// review at that round — the next confirm reviews it first.
    var failedDeliveryRound: Int?

    var failure: Failure?

    var action: TaskAction {
        switch kind {
        case .cancel: .cancel
        case .cancelTask: .cancelTask
        case .delete: .delete
        case .schedule: .schedule
        case .retry: .retry
        case .requeue: .requeue
        case .followUp: .followUp
        case .stopWaiting: .stopWaiting
        case .merge: .merge
        case .complete: .complete
        case .removeWorktree: .removeWorktree
        case .deliverPr: .deliverPr
        }
    }

    /// The box was answered by the user.
    mutating func answerWorktree(_ value: Bool) {
        deleteWorktree = value
        worktreeAnswered = true
    }

    // Delivery's derived state.
    var pushBack: Bool { task.mustDeliverToPr }
    var intoOpen: Bool { task.deliversIntoOpenPr }
    var opensOne: Bool { !pushBack && !intoOpen }
    var several: Bool { task.sourceKind == "forge_issue" && task.numberedSourceItems.count > 1 }
    var closesEditable: Bool { several && task.fixedCloses == nil && opensOne }
    var leftovers: [WorkTaskUncommittedFile]? {
        if case .ready(let files) = files { return files }
        return nil
    }
    var filesKnown: Bool {
        switch files {
        case .ready, .notNeeded: true
        case .loading, .failed: false
        }
    }
    var commits: Bool { !(leftovers ?? []).isEmpty }
    var remoteBlocked: Bool { task.deliversToFolderRemote && remote.remote?.supported != true }
    var mergeRequests: Bool { task.usesMergeRequests(folderProvider: remote.remote?.provider) }

    /// Where the delivery lands, shown: the pull request it pushes into, or
    /// the repository it opens one in — the project's `origin` as resolved
    /// now (web root and all), or the issue's repository.
    var destination: String? {
        if pushBack { return task.sourceURL }
        if intoOpen { return task.recordedPullRequest }
        if task.deliversToFolderRemote { return remote.remote.flatMap { $0.supported ? $0.destinationURL : nil } }
        guard let url = task.sourceURL else { return nil }
        for marker in ["/-/issues/", "/issues/"] {
            if let range = url.range(of: marker) { return String(url[..<range.lowerBound]) }
        }
        return url
    }

    /// Whether the confirm does anything now (a follow-up needs text unless
    /// it is a self-check, an acceptance waits for the folder's default, …).
    var canConfirm: Bool {
        guard !sending else { return false }
        switch kind {
        case .retry, .requeue: return preparing == 0
        case .followUp: return preparing == 0 && (!images.isEmpty || intent.accepts(text))
        case .merge: return seeded && (autoMessage || !message.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
        case .complete: return seeded
        case .deliverPr:
            return seeded && filesKnown && !remoteBlocked
                && !(commits && commitMessage.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
        default: return true
        }
    }
}

/// A bulk confirmation (appendix E §E.5 "全部开始 / 全部归档"), opened on the
/// column as shown: `tasks` are the rows it would act on.
struct BulkConfirm: Identifiable, Equatable {
    enum Kind: Equatable {
        /// Every unplanned to-do of the project (nil: of every project) — `work_task_start_all`.
        case startAll(folderID: Int?)
        /// Every finished to-do shown under Done (one `work_task_archive` each).
        case archiveAll
    }

    let id: Int
    let kind: Kind
    let tasks: [WorkTask]
    let reading: TaskReading
    var sending = false
}

/// A template action the editor asks about first.
enum TemplateConfirm: Equatable {
    /// Saving under `template`'s name replaces it.
    case overwrite(WorkTaskTemplate)
    case delete(WorkTaskTemplate)

    var template: WorkTaskTemplate {
        switch self {
        case .overwrite(let t), .delete(let t): t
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
    /// A template save or delete is out.
    var templateBusy = false
    /// A template action waiting for the user's yes.
    var templateConfirm: TemplateConfirm?
    var templateError: String?
    /// Picked images still being prepared: Save, Save as template and Reload wait.
    var preparingImages = 0
    /// Some picked images were left out (unreadable, or over the caps).
    var imagesTrimmed = false
    /// Opened from a chat message: the created to-do is said, not opened.
    var fromMessage = false
}

/// Something to tell the user once.
enum TaskNotice: Equatable {
    /// The task moved since the dialog opened; nothing was sent.
    case changedElsewhere
    /// The task is queued / preparing: its conversation may still change.
    case conversationStarting
    case noConversation
    case failed(String)
    /// The merge joined the project's queue: it starts once the current merge finishes.
    case mergeQueued
    /// "Start all" claimed this many to-dos.
    case startedAll(Int)
    /// "Archive all" archived `count`; `skipped` had changed since and were left as they are.
    case archivedAll(count: Int, skipped: Int)
    /// The delivery landed at `url` (a pull / merge request).
    case delivered(url: String, pushBack: Bool, intoOpen: Bool, mergeRequests: Bool)
    /// A to-do made from a chat message was created.
    case createdFromMessage(title: String)
}

/// Where a write sends the user.
enum TaskNavigation: Equatable {
    case openConversation(conversationID: Int, taskID: Int)
    /// The task shown was deleted (by this client).
    case deleted(taskID: Int)
    case created(taskID: Int)
}

/// The board's writes for one screen — create, edit, delete, reorder,
/// schedule, start, cancel (P2); retry, requeue, follow-up, stop waiting,
/// merge, unqueue, complete, defer, archive, worktree cleanup, start all and
/// archive all (P3); deliver to a pull request, templates, a to-do from a
/// chat message (P4) — and opening a task's conversation. Shared by the
/// board, the detail and the conversation screens.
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
    private(set) var bulk: BulkConfirm?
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
    /// The board's rows as last read (whether another task of a project is merging).
    @ObservationIgnored private let rows: @MainActor () -> [WorkTask]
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
        rows: @escaping @MainActor () -> [WorkTask] = { [] },
        onWritten: @escaping @MainActor () -> Void = {}
    ) {
        self.capabilities = capabilities
        self.backendFor = backendFor
        self.latestRead = latestRead
        self.rows = rows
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
            rows: { [weak store] in store?.tasks ?? [] },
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
        if let open = bulk, open.reading != now, !open.sending { bulk = nil }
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

    /// Retry (failed) or requeue (canceled); a requeue offers the session
    /// choice on 0.50.1+ only, for a task that has a session to continue.
    @discardableResult
    func requestRestart(_ task: WorkTask, kind: RestartKind) -> Bool {
        openDialog(kind == .retry ? .retry : .requeue, task) {
            $0.offerSession = kind == .requeue && self.offersSessionChoice(task)
        }
    }

    @discardableResult
    func requestFollowUp(_ task: WorkTask) -> Bool { openDialog(.followUp, task) }

    /// The desktop stops waiting directly; here it asks first (a stray tap).
    @discardableResult
    func requestStopWaiting(_ task: WorkTask) -> Bool { openDialog(.stopWaiting, task) }

    @discardableResult
    func requestRemoveWorktree(_ task: WorkTask) -> Bool { openDialog(.removeWorktree, task) }

    @discardableResult
    func requestMerge(_ task: WorkTask) -> Bool {
        let merging = isAnotherTaskMerging(rows(), task)
        guard openDialog(.merge, task, {
            $0.anotherMerging = merging
            $0.message = task.title
            $0.writeback = WritebackDraft.of(task)
        }) else { return false }
        seedWorktreeDefault()
        return true
    }

    @discardableResult
    func requestComplete(_ task: WorkTask) -> Bool {
        guard openDialog(.complete, task, { $0.writeback = WritebackDraft.of(task) }) else { return false }
        seedWorktreeDefault()
        return true
    }

    /// Deliver `task` to its forge. Reads what it needs on open: the folder's
    /// worktree default, what the worktree holds uncommitted, and — for an
    /// ordinary task's first delivery — the project's `origin`, fresh (a
    /// remembered one could name another repository than the push).
    @discardableResult
    func requestDeliver(_ task: WorkTask) -> Bool {
        guard openDialog(.deliverPr, task, {
            $0.prTitle = task.title
            $0.commitMessage = task.title
            $0.closes = task.defaultCloses
            $0.files = task.isWorktreeGone ? .notNeeded : .loading
            $0.remote = task.deliversToFolderRemote ? .loading : .notNeeded
            $0.writeback = WritebackDraft.of(task)
        }), let open = dialog else { return false }
        seedWorktreeDefault()
        if !task.isWorktreeGone { readUncommitted(open.id, task, open.reading) }
        if task.deliversToFolderRemote {
            let backend = backendFor(open.reading.snapshot.identity)
            Task {
                let read: RemoteRead
                do { read = .ready(try await backend.folderForgeRemote(folderID: task.folderId)) }
                catch { read = .failed }
                updateIfOpen(open.id) { $0.remote = read }
            }
        }
        return true
    }

    /// Read what the worktree holds uncommitted; a failure is said, with `retryUncommittedFiles`.
    private func readUncommitted(_ id: Int, _ task: WorkTask, _ reading: TaskReading) {
        let backend = backendFor(reading.snapshot.identity)
        Task {
            let read: FilesRead
            do { read = .ready(try await backend.workTaskUncommittedFiles(id: task.id)) }
            catch { read = .failed(Self.message(error)) }
            updateIfOpen(id) { if !$0.sending { $0.files = read } }
        }
    }

    /// Read the open delivery's uncommitted files again after a failed read.
    func retryUncommittedFiles() {
        guard let open = dialog, open.kind == .deliverPr, !open.sending, case .failed = open.files else { return }
        dialog?.files = .loading
        readUncommitted(open.id, open.task, open.reading)
    }

    /// Seed the open acceptance's "delete the worktree" box from the folder's
    /// effective default — true when it can't be read, as the desktop does.
    /// Lands only on the same dialog, and only on a box the user hasn't
    /// answered yet.
    private func seedWorktreeDefault() {
        guard let open = dialog else { return }
        let backend = backendFor(open.reading.snapshot.identity)
        Task {
            let settings = try? await backend.workTaskSettingsEffective(folderID: open.task.folderId)
            let value = deleteWorktreeDefault(settings)
            updateIfOpen(open.id) { d in
                d.seeded = true
                if !d.worktreeAnswered { d.deleteWorktree = value }
            }
        }
    }

    /// Apply a late read to dialog `id` if it is still the one open (even while it sends: reads only).
    private func updateIfOpen(_ id: Int, _ transform: (inout TaskDialog) -> Void) {
        guard var open = dialog, open.id == id else { return }
        transform(&open)
        dialog = open
    }

    /// Whether a requeue of `task` can continue its canceled session: it has
    /// one, and the server takes `continueSession` (0.50.1; an older one
    /// ignores it and always starts over).
    func offersSessionChoice(_ task: WorkTask) -> Bool {
        task.conversationId != nil && capabilities.state(.workTaskContinueSession) == .supported
    }

    /// Prepare images picked for the open note (retry / requeue / follow-up)
    /// off the main work; the confirm waits until they are in. `requested` is
    /// how many were picked; fewer coming back (unreadable, over the caps) is said.
    func attachDialogImages(requested: Int, prepare: @escaping @Sendable () async -> [JSONValue]) {
        guard let open = dialog, !open.sending, [.retry, .requeue, .followUp].contains(open.kind) else { return }
        updateIfOpen(open.id) { $0.preparing += 1 }
        Task {
            let blocks = await prepare()
            updateIfOpen(open.id) { d in
                // Added only while the request they go out in stays under the server's limit.
                let fit = addingImages(blocks, to: d.images) { images in
                    Self.noteRequestBytes(d, images: images) <= taskRequestByteLimit
                }
                d.preparing = max(0, d.preparing - 1)
                d.imagesTrimmed = blocks.count < requested || fit.count < d.images.count + blocks.count
                d.images = fit
            }
        }
    }

    /// The bytes the open note's request would send with `images`.
    private static func noteRequestBytes(_ d: TaskDialog, images: [JSONValue]) -> Int {
        switch d.kind {
        case .followUp:
            WorkTaskRequests.followUp(WorkTaskReturnBody(id: d.task.id, feedback: d.text, intent: d.intent.wire, blocks: images)).count
        default:
            WorkTaskRequests.restart(WorkTaskRestartBody(id: d.task.id, note: d.note, blocks: images, allowDuplicateSource: true,
                                                         continueSession: true)).count
        }
    }

    /// Drop the open note's image at `index`.
    func removeDialogImage(at index: Int) {
        editDialog { d in if d.images.indices.contains(index) { d.images.remove(at: index) } }
    }

    private func openDialog(_ kind: TaskDialog.Kind, _ task: WorkTask, _ setUp: (inout TaskDialog) -> Void = { _ in }) -> Bool {
        guard let reading = capabilities.ticket() else { return false }
        seq += 1
        var d = TaskDialog(id: seq, kind: kind, task: task, reading: reading)
        setUp(&d)
        dialog = d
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
    var canConfirmDialog: Bool { dialog?.canConfirm == true && writable == .supported }

    /// Whether the editor's Save can go out now (not while images are prepared).
    var canSaveEditor: Bool {
        editor.map { !$0.saving && !$0.templateBusy && $0.preparingImages == 0 } == true && writable == .supported
    }

    /// The version check's Retry from a board screen: re-read `/health`,
    /// then follow the reading it confirms — the open editor rebinds to it
    /// with its draft kept, and Save comes back.
    func retryVersionCheck() async {
        capabilities.refresh()
        await capabilities.fetchTask?.value
        let now = capabilities.ticket()
        if let open = dialog, open.reading != now, !open.sending { dialog = nil }
        if let open = bulk, open.reading != now, !open.sending { bulk = nil }
        guard let open = editor else { return }
        guard let now, open.reading.snapshot == now.snapshot else {
            editor = nil
            return
        }
        if open.reading != now, now.version != nil, !capabilities.isChecking, capabilities.failureReason == nil {
            await rebindEditor(open.id, to: now)
        }
    }

    /// What one confirm learned on the way, read after it settles.
    private final class ConfirmBox {
        var kept: TaskDialog?
        var queued = false
        var delivered: String?
        /// The delivery itself went out (the server may have started a round).
        var deliverSent = false
        /// What this confirm stored as the thread comment before its
        /// acceptance failed: the comment's new baseline.
        var savedComment: WorkTaskSetWritebackBody?
    }

    /// Confirm the open dialog. A second tap while it is sending does nothing.
    /// Closed whatever happens — a refusal is told as a notice and the rows are
    /// read again — except a pause for the version check (kept as typed for a
    /// confirm once the version is back), and a dialog holding typed text or a
    /// duplicate's override, kept open with the reason beside it.
    func confirmDialog() async {
        guard let first = dialog, first.canConfirm, writable == .supported else { return }
        // After a delivery that failed on the server: its new round first.
        if first.kind == .deliverPr, first.failedDeliveryRound != nil, await reviewAfterFailedDelivery(first) { return }
        guard var open = dialog, open.canConfirm, writable == .supported else { return }
        open.sending = true
        open.failure = nil
        dialog = open
        let d = open
        let box = ConfirmBox()
        let outcome = await guarded(d.action, d.task, d.reading, pauseOnVersion: true, onFailure: { error in
            box.kept = self.kept(d, after: error, savedComment: box.savedComment, deliverSent: box.deliverSent)
            return box.kept != nil || (d.kind == .stopWaiting && isNotWaitingForBackgroundWork(error))
        }) { backend, fresh in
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
            case .retry, .requeue:
                try await self.restart(backend, d)
            case .followUp:
                let body = WorkTaskReturnBody(
                    id: d.task.id,
                    feedback: d.text.trimmingCharacters(in: .whitespacesAndNewlines),
                    intent: d.intent.wire,
                    blocks: d.images
                )
                // A note's images are all picked here.
                try checkPicksFit(WorkTaskRequests.followUp(body), images: d.images, pickCount: d.images.count) { images in
                    var trimmed = body
                    trimmed.blocks = images
                    return WorkTaskRequests.followUp(trimmed)
                }
                try await backend.workTaskReturn(body)
            case .stopWaiting:
                try await backend.workTaskStopBackgroundWait(id: d.task.id)
            case .merge:
                let message = d.message.trimmingCharacters(in: .whitespacesAndNewlines)
                let instructions = d.instructions.trimmingCharacters(in: .whitespacesAndNewlines)
                let body = WorkTaskMergeBody(
                    id: d.task.id,
                    message: d.autoMessage ? nil : message,
                    deleteWorktree: d.deleteWorktree,
                    instructions: instructions.isEmpty ? nil : instructions,
                    expectRunSeq: try self.expectRunSeq(d.task)
                )
                try await self.accept(backend, d, fresh, box) { box.queued = try await backend.workTaskMerge(body) }
            case .complete:
                let deleteWorktree = d.deleteWorktree && !fresh.isWorktreeGone
                try await self.accept(backend, d, fresh, box) {
                    try await backend.workTaskComplete(id: d.task.id, deleteWorktree: deleteWorktree)
                }
            case .removeWorktree:
                try await backend.workTaskCleanup(id: d.task.id)
            case .deliverPr:
                box.delivered = try await self.deliver(backend, d, fresh, box)
            }
        }
        // Reconciled by the dialog's id, not its value: a late read may have replaced it.
        if dialog?.id == d.id {
            if outcome == .paused {
                dialog?.sending = false
            } else {
                dialog = box.kept
            }
        }
        guard outcome == .sent else { return }
        if d.kind == .delete { navigations.append(.deleted(taskID: d.task.id)) }
        if box.queued { tell(.mergeQueued) }
        if d.kind == .deliverPr, let url = box.delivered {
            tell(.delivered(url: url, pushBack: d.pushBack, intoOpen: d.intoOpen, mergeRequests: d.mergeRequests))
        }
    }

    /// The dialog to keep open after `error` — typed text and its reason, the
    /// server's thread comment or delivery to look at, a duplicate's override
    /// — or nil to close it.
    private func kept(_ d: TaskDialog, after error: Error, savedComment: WorkTaskSetWritebackBody?, deliverSent: Bool = false) -> TaskDialog? {
        var k = d
        k.sending = false
        let acceptance = d.kind == .merge || d.kind == .complete || d.kind == .deliverPr
        if let changed = error as? WritebackChanged, acceptance {
            // Nothing was written: the server's comment is shown, and the
            // next confirm sends what is on screen then.
            k.writeback = changed.updated
            k.failure = .writebackChanged
            return k
        }
        if let changed = error as? DeliveryChanged, d.kind == .deliverPr {
            if let fresh = changed.task {
                k.task = fresh
                // An update of the pull request the desktop opened closes what
                // that one fixed — possibly none — not what this dialog ticked.
                k.closes = fresh.defaultCloses
            }
            if let files = changed.leftovers { k.files = .ready(files) }
            if let remote = changed.remote { k.remote = remote }
            k.failure = .deliveryChanged
            return k
        }
        if let over = error as? PicksOverLimit {
            // Nothing sent: the picks that didn't fit are left out, said, for another look.
            k.images = over.kept
            k.imagesTrimmed = true
            return k
        }
        switch d.kind {
        case .retry, .requeue:
            if let duplicate = duplicateActiveSource(error) {
                k.duplicate = duplicate
                return k
            }
            k.failure = .failed(Self.message(error))
            return k
        case .followUp:
            k.failure = .failed(Self.message(error))
            return k
        case .merge, .complete, .deliverPr:
            // The form stays; what this attempt saved is the comment's new baseline.
            if let saved = savedComment { k.writeback = k.writeback?.saved(as: saved) }
            if d.kind == .deliverPr && deliverSent { k.failedDeliveryRound = d.task.runSeq }
            k.failure = .failed(Self.message(error))
            return k
        default:
            return nil
        }
    }

    /// `work_task_retry` / `work_task_requeue`. A requeue's `continueSession`
    /// travels on 0.50.1+ only — the choice made, or false when there was no
    /// session to offer; never below it.
    private func restart(_ backend: WorkTaskBackend, _ d: TaskDialog) async throws {
        let note = d.note.trimmingCharacters(in: .whitespacesAndNewlines)
        var body = WorkTaskRestartBody(id: d.task.id, note: note.isEmpty ? nil : note, blocks: d.images,
                                       allowDuplicateSource: d.duplicate != nil)
        if d.kind == .requeue {
            switch capabilities.state(.workTaskContinueSession) {
            case .supported: body.continueSession = d.offerSession && d.continueSession
            case .unsupported: body.continueSession = nil
            case .unknown: throw CapabilityGateError.versionUnknown
            }
        }
        // A note's images are all picked here.
        let full = body
        try checkPicksFit(WorkTaskRequests.restart(body), images: d.images, pickCount: d.images.count) { images in
            var trimmed = full
            trimmed.blocks = images
            return WorkTaskRequests.restart(trimmed)
        }
        if d.kind == .retry {
            try await backend.workTaskRetry(body)
        } else {
            try await backend.workTaskRequeue(body)
        }
    }

    /// Run `acceptance` after storing a forge-sourced task's thread comment
    /// (`work_task_set_writeback` with the round shown): an acceptance is what
    /// posts it. A task with no source thread sends no comment (the server
    /// would refuse it); one that failed to save, or changed on the server
    /// since it was shown (``WritebackChanged``), stops the acceptance.
    private func accept(_ backend: WorkTaskBackend, _ d: TaskDialog, _ fresh: WorkTask, _ box: ConfirmBox,
                        _ acceptance: () async throws -> Void) async throws {
        if let comment = d.writeback {
            let body = try comment.body(shown: d.task, fresh: fresh)
            try await backend.workTaskSetWriteback(body)
            box.savedComment = body
            try gate(d.reading)
        }
        try await acceptance()
    }

    /// `work_task_deliver_pr` of the round shown, after the thread comment.
    /// Neither the project's `origin` nor the worktree's leftovers move the
    /// round, so both are read again first and must still be what the dialog
    /// shows (``DeliveryChanged`` otherwise — nothing is written); nor does a
    /// pull request the desktop opened in the same round. A push into an
    /// existing pull request names nothing (no title, no draft); the closing
    /// list travels only on the delivery that fixes it; a commit message only
    /// when there is something to commit.
    private func deliver(_ backend: WorkTaskBackend, _ d: TaskDialog, _ fresh: WorkTask, _ box: ConfirmBox) async throws -> String {
        if DeliveryMode(fresh) != DeliveryMode(d.task) { throw DeliveryChanged(task: fresh) }
        let nowFiles = fresh.isWorktreeGone ? [] : try await backend.workTaskUncommittedFiles(id: d.task.id)
        let filesMoved = !sameFiles(nowFiles, d.leftovers ?? [])
        let nowRemote = d.task.deliversToFolderRemote ? try await backend.folderForgeRemote(folderID: d.task.folderId) : nil
        let remoteMoved = d.task.deliversToFolderRemote && !sameDestination(nowRemote, d.remote.remote)
        if filesMoved || remoteMoved {
            throw DeliveryChanged(leftovers: filesMoved ? nowFiles : nil, remote: remoteMoved ? .ready(nowRemote) : nil)
        }
        try gate(d.reading)
        let picked = d.task.numberedSourceItems.compactMap(\.number).filter { d.closes.contains($0) }
        let title = d.prTitle.trimmingCharacters(in: .whitespacesAndNewlines)
        let body = WorkTaskDeliverPrBody(
            id: d.task.id,
            prTitle: d.opensOne && !title.isEmpty ? title : nil,
            draft: d.opensOne && d.draft,
            deleteWorktree: !fresh.isWorktreeGone && d.markDone && d.deleteWorktree,
            markDone: d.markDone,
            closes: d.closesEditable ? picked : nil,
            commitMessage: d.commits ? d.commitMessage.trimmingCharacters(in: .whitespacesAndNewlines) : nil,
            expectRunSeq: try expectRunSeq(d.task)
        )
        var url = ""
        try await accept(backend, d, fresh, box) {
            box.deliverSent = true
            url = try await backend.workTaskDeliverPr(body)
        }
        return url
    }

    /// A confirm after a delivery that failed on the server. The server
    /// started a new round as it delivered (`run_seq` + 1) and put the
    /// rejected task back in review at it, so the form — bound to the old
    /// round — would be refused as stale. Instead the task is read again: the
    /// same round goes ahead as usual (false); a new one still to be delivered
    /// is adopted with its destination, uncommitted files and thread comment
    /// read again (the comment against what the failed attempt saved), and
    /// shown for an explicit look — the typed title and choices kept — before
    /// a confirm delivers that round (true: handled, nothing sent). One the
    /// timeline shows went through closes the form as delivered.
    private func reviewAfterFailedDelivery(_ d: TaskDialog) async -> Bool {
        updateIfOpen(d.id) { $0.sending = true; $0.failure = nil }
        do {
            try gate(d.reading)
            let backend = backendFor(d.reading.snapshot.identity)
            let fresh = try await backend.workTaskGet(id: d.task.id)
            try gate(d.reading)
            if fresh.runSeq == d.task.runSeq {
                updateIfOpen(d.id) { $0.sending = false; $0.failedDeliveryRound = nil }
                return false
            }
            // Only the round the failed attempt itself started: a later run
            // (sent back from the desktop, more commits) is another round to
            // look at from scratch, not this form's. And a delivery that went
            // through after all (its answer lost) is never offered again.
            var events: [WorkTaskEvent] = []
            if fresh.runSeq == d.task.runSeq + 1 {
                events = try await backend.workTaskEvents(taskID: fresh.id, limit: failedDeliveryEventLimit)
                try gate(d.reading)
            }
            switch readFailedDelivery(shownRound: d.task.runSeq, fresh: fresh, events: events) {
            case .published(let url):
                if dialog?.id == d.id { dialog = nil }
                if isLive(d.reading) {
                    tell(.delivered(url: url, pushBack: d.pushBack, intoOpen: d.intoOpen, mergeRequests: d.mergeRequests))
                }
                onWritten()
                return true
            case .elsewhere:
                throw TaskChangedElsewhere(fields: [.runSeq, .status])
            case .rejected:
                break
            }
            guard fresh.mergeQueued == nil, isStillOffered(.deliverPr, fresh) else {
                throw TaskChangedElsewhere(fields: [.runSeq, .status])
            }
            let files: FilesRead = fresh.isWorktreeGone ? .notNeeded : .ready(try await backend.workTaskUncommittedFiles(id: fresh.id))
            let remote: RemoteRead = fresh.deliversToFolderRemote ? .ready(try await backend.folderForgeRemote(folderID: fresh.folderId)) : .notNeeded
            try gate(d.reading)
            updateIfOpen(d.id) { k in
                // The server pins the issues a delivery closes before its
                // first push: once fixed, those are what it closes — shown, read-only.
                if let fixed = fresh.fixedCloses {
                    k.closes = fixed
                } else if DeliveryMode(fresh) != DeliveryMode(k.task) {
                    k.closes = fresh.defaultCloses
                }
                k.task = fresh
                k.files = files
                k.remote = remote
                if let comment = k.writeback, !comment.matches(fresh) { k.writeback = comment.rebased(on: fresh) }
                k.failedDeliveryRound = nil
                k.failure = .roundAdvanced
                k.sending = false
            }
            onWritten()
        } catch is TaskChangedElsewhere {
            if dialog?.id == d.id { dialog = nil }
            if isLive(d.reading) { tell(.changedElsewhere) }
            onWritten()
        } catch {
            updateIfOpen(d.id) { k in
                k.sending = false
                if (error as? CapabilityGateError) != .versionUnknown { k.failure = .failed(Self.message(error)) }
            }
        }
        return true
    }

    /// The round the dialog showed, for the routes that take it (cancel,
    /// merge, deliver): from 0.50.0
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

    /// The one-tap actions — archive / unarchive, handle later / back, leave
    /// the merge queue, retry a failed cleanup — each after checking the task
    /// is still the one shown.
    func act(_ task: WorkTask, _ action: TaskAction) async {
        let send: (WorkTaskBackend) async throws -> Void
        switch action {
        case .archive: send = { try await $0.workTaskArchive(id: task.id, archived: true) }
        case .unarchive: send = { try await $0.workTaskArchive(id: task.id, archived: false) }
        case .defer: send = { try await $0.workTaskDefer(id: task.id, deferred: true) }
        case .undefer: send = { try await $0.workTaskDefer(id: task.id, deferred: false) }
        case .unqueueMerge: send = { try await $0.workTaskMergeUnqueue(id: task.id) }
        case .retryCleanup: send = { try await $0.workTaskCleanup(id: task.id) }
        default: return
        }
        guard let reading = capabilities.ticket(), !pending.contains(task.id) else { return }
        _ = await guarded(action, task, reading) { backend, _ in try await send(backend) }
    }

    // MARK: Bulk

    /// Ask to start the to-dos of `todoColumn` (the column as shown, unfiltered
    /// by search or time) in `folderID` (nil: every project).
    func requestStartAll(folderID: Int?, todoColumn: [WorkTask]) {
        let targets = startAllTargets(todoColumn)
        if targets.isEmpty { return }
        openBulk(.startAll(folderID: folderID), targets)
    }

    /// Ask to archive the finished to-dos of `doneColumn` (as shown).
    func requestArchiveAll(doneColumn: [WorkTask]) {
        let targets = archiveAllTargets(doneColumn)
        if targets.isEmpty { return }
        openBulk(.archiveAll, targets)
    }

    private func openBulk(_ kind: BulkConfirm.Kind, _ tasks: [WorkTask]) {
        guard let reading = capabilities.ticket() else { return }
        seq += 1
        bulk = BulkConfirm(id: seq, kind: kind, tasks: tasks, reading: reading)
    }

    func dismissBulk() {
        guard bulk?.sending != true else { return }
        bulk = nil
    }

    func confirmBulk() async {
        guard let b = beginBulk() else { return }
        await runBulk(b)
    }

    /// The bulk confirm from an alert's button: marked sending at once (the
    /// alert's own dismissal can't drop it), run after.
    func confirmBulkInBackground() {
        guard let b = beginBulk() else { return }
        Task { await runBulk(b) }
    }

    private func beginBulk() -> BulkConfirm? {
        guard var open = bulk, !open.sending, writable == .supported else { return nil }
        open.sending = true
        bulk = open
        return open
    }

    private func runBulk(_ b: BulkConfirm) async {
        let ids = Set(b.tasks.map(\.id))
        inFlight.formUnion(ids)
        defer {
            inFlight.subtract(ids)
            if bulk?.id == b.id { bulk = nil }
            onWritten()
        }
        do {
            try gate(b.reading)
            let backend = backendFor(b.reading.snapshot.identity)
            switch b.kind {
            case .startAll(let folderID): try await startAll(backend, b, folderID: folderID)
            case .archiveAll: try await archiveAll(backend, b)
            }
        } catch is TaskChangedElsewhere {
            if isLive(b.reading) { tell(.changedElsewhere) }
        } catch is CancellationError {
        } catch {
            if isLive(b.reading) || (error as? CapabilityGateError) == .identityChanged { tell(.failed(Self.message(error))) }
        }
    }

    /// `work_task_start_all` claims every unplanned to-do of the scope the
    /// server finds, so the scope is listed again first and must still hold
    /// exactly the to-dos shown — one added on the desktop since would start
    /// unseen, and one moved to another project would start there.
    private func startAll(_ backend: WorkTaskBackend, _ b: BulkConfirm, folderID: Int?) async throws {
        let fresh = try await backend.workTaskList(folderID: folderID)
        try gate(b.reading)
        struct Key: Hashable { let id: Int; let folderID: Int; let status: String; let runSeq: Int }
        func key(_ t: WorkTask) -> Key { Key(id: t.id, folderID: t.folderId, status: t.status.wire, runSeq: t.runSeq) }
        let now = startAllTargets(fresh.filter { folderID == nil || $0.folderId == folderID })
        guard Set(now.map(key)) == Set(b.tasks.map(key)) else { throw TaskChangedElsewhere(fields: [.runSeq, .status]) }
        await beforeSend?(.start)
        try gate(b.reading)
        let count = try await backend.workTaskStartAll(folderID: folderID)
        for task in b.tasks { markAcked(task.id, b.reading) }
        tell(.startedAll(count))
    }

    /// One archive per row, each only while the row is still the one shown
    /// (re-read and compared like a single archive); a row that changed is
    /// left alone and counted.
    private func archiveAll(_ backend: WorkTaskBackend, _ b: BulkConfirm) async throws {
        var archived = 0
        var skipped = 0
        for task in b.tasks {
            let fresh = try? await backend.workTaskGet(id: task.id)
            try gate(b.reading)
            guard let fresh, TaskSnapshot(task, action: .archive).matches(fresh), isStillOffered(.archive, fresh) else {
                skipped += 1
                continue
            }
            do {
                try await backend.workTaskArchive(id: task.id, archived: true)
                archived += 1
                markAcked(task.id, b.reading)
            } catch is CancellationError {
                throw CancellationError()
            } catch {
                skipped += 1
            }
        }
        tell(.archivedAll(count: archived, skipped: skipped))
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
        /// A failure the caller answers itself (true): no notice is shown for it.
        onFailure: (Error) -> Bool = { _ in false },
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
            // The same round can stop offering it (changes appeared, the merge was queued).
            if !isStillOffered(action, fresh) { throw TaskChangedElsewhere(fields: [.status]) }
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
                if !(isLive(reading) && onFailure(error)) { tell(.failed(Self.message(error))) }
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

    /// A new to-do from a chat message (desktop `TaskFromMessageHost`): the
    /// text as its description, its first line as the title, in the
    /// conversation's project — resolved on a fresh folder list (a worktree's
    /// conversation goes to its project), unless the user picked one meanwhile.
    func openFromMessage(_ text: String, conversationFolderID: Int?) {
        guard let reading = capabilities.ticket(),
              !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return }
        let id = bindEditor(TaskDraft.fromMessage(text, folderID: nil), reading)
        editEditor(id) { $0.fromMessage = true }
        Task {
            await loadEditorLists(id)
            guard let folders = try? await backendFor(reading.snapshot.identity).listFolders(),
                  let project = projectFolderFor(conversationFolderID, folders: folders) else { return }
            editEditor(id) { state in
                if state.saving || state.draft.touched.contains(.folder) { return }
                state.draft.folderID = project
            }
        }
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

    /// Prepare images picked for the description off the main work: Save,
    /// Save as template and Reload wait while any are out. `requested` is how
    /// many were picked; fewer coming back (unreadable, over the caps) is said.
    func attachEditorImages(requested: Int, prepare: @escaping @Sendable () async -> [JSONValue]) {
        guard let open = editor, !open.saving else { return }
        editEditor(open.id) { $0.preparingImages += 1; $0.imagesTrimmed = false }
        Task {
            let blocks = await prepare()
            editEditor(open.id) { state in
                state.preparingImages = max(0, state.preparingImages - 1)
                if state.problem == .imagesPreparing { state.problem = nil }
                guard !blocks.isEmpty else {
                    state.imagesTrimmed = requested > 0
                    return
                }
                // The description may have become locked (a reload) meanwhile:
                // the images then wait, shown, with any already waiting —
                // never in a list a save drops.
                guard state.draft.descriptionEditable else {
                    for block in blocks where !state.draft.pendingImages.contains(block) {
                        state.draft.pendingImages.append(block)
                        state.draft.pendingPickCount += 1
                    }
                    state.imagesTrimmed = blocks.count < requested
                    return
                }
                // The images the description already has all stay; a new one
                // only while the save request — saved inline images included —
                // stays under the server's limit.
                let current = state.draft.images
                let draft = state.draft
                let fit = addingImages(blocks, to: current) { images in
                    draft.saveRequestBytes(images: images) <= taskRequestByteLimit
                }
                state.draft = state.draft.adding(picks: Array(fit.dropFirst(current.count)))
                state.imagesTrimmed = blocks.count < requested || fit.count < current.count + blocks.count
            }
        }
    }

    /// Save the draft as a template, named by its title. The list is read
    /// again first: a template of that name — someone else's, maybe made
    /// since — is replaced only after the user says so.
    func saveTemplate(overwrite: Bool = false) async {
        guard let open = editor, !open.saving, !open.templateBusy else { return }
        if open.preparingImages > 0 {
            editEditor(open.id) { $0.problem = .imagesPreparing }
            return
        }
        if let problem = open.draft.problem, [.title, .description, .imagesToReview, .imagesPending].contains(problem) {
            editEditor(open.id) { $0.problem = problem }
            return
        }
        let body = open.draft.templateBody()
        editEditor(open.id) { $0.templateBusy = true; $0.templateConfirm = nil; $0.templateError = nil }
        do {
            try gate(open.reading)
            let backend = backendFor(open.reading.snapshot.identity)
            let existing = try await backend.workTaskTemplateList()
            try gate(open.reading)
            if let clash = existing.first(where: { $0.name == body.name }), !overwrite {
                editEditor(open.id) { $0.templateBusy = false; $0.templates = existing; $0.templateConfirm = .overwrite(clash) }
                return
            }
            try await backend.workTaskTemplateSave(body)
            let list = try? await backend.workTaskTemplateList()
            editEditor(open.id) { $0.templateBusy = false; if let list { $0.templates = list } }
        } catch {
            editEditor(open.id) { $0.templateBusy = false; $0.templateError = Self.message(error) }
        }
    }

    func requestDeleteTemplate(_ template: WorkTaskTemplate) {
        guard let open = editor, !open.templateBusy else { return }
        editEditor(open.id) { $0.templateConfirm = .delete(template) }
    }

    func dismissTemplateConfirm() {
        guard let open = editor, !open.templateBusy else { return }
        editEditor(open.id) { $0.templateConfirm = nil }
    }

    /// Answer yes to the open template question.
    func confirmTemplate() async {
        guard let open = editor, let confirm = open.templateConfirm else { return }
        switch confirm {
        case .overwrite: await saveTemplate(overwrite: true)
        case .delete(let template): await deleteTemplate(open.id, template)
        }
    }

    /// The template question's yes from an alert's button: taken at once (the
    /// alert's own dismissal can't drop it), run after.
    func confirmTemplateInBackground() {
        guard let open = editor, let confirm = open.templateConfirm, !open.templateBusy else { return }
        editEditor(open.id) { $0.templateConfirm = nil }
        Task {
            switch confirm {
            case .overwrite: await saveTemplate(overwrite: true)
            case .delete(let template): await deleteTemplate(open.id, template)
            }
        }
    }

    private func deleteTemplate(_ id: Int, _ template: WorkTaskTemplate) async {
        guard let open = editor, open.id == id, !open.templateBusy else { return }
        editEditor(id) { $0.templateBusy = true; $0.templateConfirm = nil; $0.templateError = nil }
        do {
            try gate(open.reading)
            try await backendFor(open.reading.snapshot.identity).workTaskTemplateDelete(id: template.id)
            editEditor(id) { state in
                state.templateBusy = false
                state.templates = state.templates?.filter { $0.id != template.id }
            }
        } catch {
            editEditor(id) { $0.templateBusy = false; $0.templateError = Self.message(error) }
        }
    }

    /// Save the draft. A new task is created as typed; an edit is merged onto
    /// the row read right now (`TaskDraft.updateBody`) — refused, keeping the
    /// draft, when a field it changes was changed elsewhere or the task can no
    /// longer be edited.
    func saveEditor() async {
        guard var open = editor, !open.saving else { return }
        if open.preparingImages > 0 {
            editEditor(open.id) { $0.problem = .imagesPreparing }
            return
        }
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
                try checkPicksFit(WorkTaskRequests.create(body), images: draft.images, pickCount: draft.pickCount) { images in
                    WorkTaskRequests.create(try draft.with(images: images).createBody())
                }
                await beforeSend?(.edit)
                try gate(reading)
                let created = try await backend.workTaskCreate(body)
                if editor?.id == id { editor = nil }
                onWritten()
                navigations.append(.created(taskID: created.id))
                if open.fromMessage { tell(.createdFromMessage(title: created.title)) }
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
            // The request exactly as it would go out — the row's images and
            // the rest of its config as they are now — must fit the server.
            try checkPicksFit(WorkTaskRequests.update(body), images: draft.images, pickCount: draft.pickCount) { images in
                WorkTaskRequests.update(try draft.with(images: images)
                    .updateBody(fresh: fresh, selectionFlags: flags, replacesConversation: replaces))
            }
            await beforeSend?(.edit)
            try gate(reading)
            _ = try await backend.workTaskUpdate(body)
            if editor?.id == id { editor = nil }
            markAcked(original.id, reading)
            onWritten()
        } catch let over as PicksOverLimit {
            // Nothing sent: the picks that didn't fit are left out, said, for another look.
            editEditor(id) { state in
                state.saving = false
                state.draft = state.draft.leavingOutPicks(to: over.kept)
                state.imagesTrimmed = true
            }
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
        // Picked images still being prepared would land after the rebuild: wait for them.
        guard let open = editor, let original = open.draft.original, !open.saving, open.preparingImages == 0 else { return }
        editEditor(open.id) { $0.saving = true }
        do {
            let row = try await backendFor(open.reading.snapshot.identity).workTaskGet(id: original.id)
            let replaces = row.conversationSelection?.replacesConversation == true
            editEditor(open.id) { state in
                state.saving = false
                state.errorText = nil
                state.conflict = false
                // Rebuilt from the row as it is now; only edits to fields still editable on it carry over.
                var next = state.draft.rebased(on: row, replacesConversation: replaces)
                // The desktop's images joining the phone's may no longer fit
                // one request: its saved ones stay, the picks that don't fit go.
                let kept = droppingPicks(next.images, pickCount: next.pickCount) { next.saveRequestBytes(images: $0) <= taskRequestByteLimit }
                if kept != next.images {
                    next = next.leavingOutPicks(to: kept)
                    state.imagesTrimmed = true
                }
                state.draft = next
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
