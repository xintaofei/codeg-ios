import Foundation

/// The fields of a task an action was decided on (sync plan §3.6). The
/// phone's row can be minutes old and the desktop may have moved the task
/// since; only `cancel`, `merge` and `deliver_pr` carry a server-side round
/// guard (`expectRunSeq`, 0.50.0+), so before every board action the client
/// reads the task again and compares what the user saw. A mismatch stops the
/// action — the dialog closes with "this to-do changed elsewhere" — and
/// nothing is sent.
enum TaskSnapshotField: Hashable, Sendable, CaseIterable {
    case runSeq
    case status
    /// The whole parked merge: a same-round queue from the desktop must not be overwritten.
    case mergeQueued
    case worktreeFolderID
    case worktreeMissing
    case cleanupState
    case archived
    case scheduledAt
    case conversationID
    case folderID
    /// Not a row field: a field the editor changed was changed elsewhere too (`TaskDraft`).
    case editedFields

    /// What each action compares — the §3.6 table, plus the P2 actions it doesn't list.
    static func fields(for action: TaskAction) -> Set<TaskSnapshotField> {
        let runAndStatus: Set<TaskSnapshotField> = [.runSeq, .status]
        let worktree: Set<TaskSnapshotField> = [.worktreeFolderID, .worktreeMissing, .cleanupState]
        switch action {
        case .cancel, .cancelTask:
            return runAndStatus
        // The same round can change under an open acceptance or restart
        // without its status moving: the desktop queues it for merge (a
        // follow-up or a delivery would clear that queue), or archives it (a
        // retry would revive it). Both are compared, besides the action still
        // being on offer for the row as it is now (`isStillOffered`).
        case .merge, .unqueueMerge, .deliverPr, .followUp, .complete, .defer, .undefer:
            return runAndStatus.union([.mergeQueued, .archived])
        case .retry, .requeue, .archive, .unarchive:
            return runAndStatus.union([.archived])
        case .removeWorktree, .retryCleanup:
            return runAndStatus.union(worktree)
        // A start of a to-do that was claimed, planned for later, or moved to
        // another project meanwhile (the desktop moves a pristine to-do without
        // touching its status, round or worktree) isn't what was asked.
        case .start:
            return runAndStatus.union([.folderID, .scheduledAt])
        // A plan over one set elsewhere since would replace it unseen; nor is
        // it this project's any more once moved.
        case .schedule:
            return runAndStatus.union([.scheduledAt, .folderID])
        // A delete cancels an active run first, and its "also delete the
        // worktree" was asked about the worktree shown — of the task in the
        // project shown.
        case .delete:
            return runAndStatus.union(worktree).union([.folderID])
        // An edit is merged field by field instead (`TaskDraft`); its run and status still gate it.
        case .edit, .stopWaiting:
            return runAndStatus
        case .respond, .viewSession, .openPr:
            return []
        }
    }

    /// The field's value on `task`, comparable by equality (raw JSON for the parked merge).
    func value(of task: WorkTask) -> AnyHashable? {
        switch self {
        case .runSeq: task.runSeq
        case .status: task.status.wire
        case .mergeQueued: task.mergeQueued
        case .worktreeFolderID: task.worktreeFolderId
        case .worktreeMissing: task.worktreeMissing
        case .cleanupState: task.cleanupState
        case .archived: task.archivedAt
        case .scheduledAt: task.scheduledAt
        case .conversationID: task.conversationId
        case .folderID: task.folderId
        case .editedFields: nil
        }
    }
}

/// The values of a set of fields a dialog was opened on.
struct TaskSnapshot: Equatable {
    let taskID: Int
    let values: [TaskSnapshotField: AnyHashable?]

    init(_ task: WorkTask, fields: Set<TaskSnapshotField>) {
        taskID = task.id
        values = Dictionary(uniqueKeysWithValues: fields.map { ($0, $0.value(of: task)) })
    }

    init(_ task: WorkTask, action: TaskAction) {
        self.init(task, fields: TaskSnapshotField.fields(for: action))
    }

    /// The fields whose value on `fresh` differs (empty: the action may go ahead).
    func changed(in fresh: WorkTask) -> Set<TaskSnapshotField> {
        if fresh.id != taskID { return Set(values.keys) }
        return Set(values.compactMap { field, value in field.value(of: fresh) == value ? nil : field })
    }

    func matches(_ fresh: WorkTask) -> Bool { changed(in: fresh).isEmpty }

    static func == (lhs: TaskSnapshot, rhs: TaskSnapshot) -> Bool {
        lhs.taskID == rhs.taskID && lhs.values == rhs.values
    }
}

/// The action was stopped before sending: the task moved since the dialog opened.
struct TaskChangedElsewhere: LocalizedError, Equatable {
    let fields: Set<TaskSnapshotField>

    var errorDescription: String? {
        String(localized: "This to-do changed elsewhere. Please try again.")
    }
}

/// Whether `action` is still on offer for `fresh` — the row as just re-read —
/// by the same rules the board decided it on. Stop-waiting is exempt (a
/// re-read never carries `background_wait`; the server answers for it), and a
/// cancel counts whichever of its two labels the row shows. A delivery is
/// judged as if the project's `origin` were a forge: that is checked on its own.
func isStillOffered(_ action: TaskAction, _ fresh: WorkTask) -> Bool {
    if action == .stopWaiting || action.isRead { return true }
    let offered = taskActions(fresh, folderRemoteSupported: true).all
    switch action {
    case .cancel, .cancelTask: return offered.contains(.cancel) || offered.contains(.cancelTask)
    default: return offered.contains(action)
    }
}
