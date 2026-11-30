import Foundation

/// Everything a task can offer. The names follow the Android port's
/// `TaskAction` case for case, so the two state-machine tables read side by
/// side (`TaskActionsTests` ↔ `TaskActionsTest`).
enum TaskAction: String, CaseIterable, Hashable, Sendable {
    case unarchive
    case start
    case edit
    case schedule
    case cancel
    /// "Cancel task", spelled out beside "Respond".
    case cancelTask
    /// Open the conversation to answer a permission, question or plan approval.
    case respond
    case stopWaiting
    case viewSession
    case unqueueMerge
    case followUp
    case `defer`
    case undefer
    case complete
    case deliverPr
    case merge
    case retry
    case archive
    case requeue
    case openPr
    case retryCleanup
    case removeWorktree
    case delete

    /// Opening the conversation or the pull request only reads: never paused
    /// with the writes.
    var isRead: Bool { self == .viewSession || self == .respond || self == .openPr }
}

/// One task's actions: at most one `primary`, the `secondaries` in order,
/// then the "⋯" `menu`.
struct TaskActionSet: Equatable, Sendable {
    var primary: TaskAction?
    var secondaries: [TaskAction]
    var menu: [TaskAction]

    var all: [TaskAction] { (primary.map { [$0] } ?? []) + secondaries + menu }

    /// Only what this build implements, keeping the order (a filtered primary becomes none).
    func limited(to implemented: Set<TaskAction>) -> TaskActionSet {
        TaskActionSet(
            primary: primary.flatMap { implemented.contains($0) ? $0 : nil },
            secondaries: secondaries.filter(implemented.contains),
            menu: menu.filter(implemented.contains)
        )
    }

    /// The actions this build wires up: every one (P1–P4). Kept as a filter
    /// for a port that lags.
    static let implemented: Set<TaskAction> = Set(TaskAction.allCases)
}

/// The action set of `task` — appendix E §E.4's table: the desktop's
/// `buildTaskActions` (card) plus its detail sheet, plus the server's own
/// refusals (no delete while merging, archive only of finished tasks,
/// schedule only of to-dos, edit only of todo / failed / canceled).
///
/// The session viewer is always last among the secondaries once a session
/// exists, unless the primary already opens it ("Respond"). A failed worktree
/// cleanup adds "retry cleanup".
///
/// Delivering to a pull request is a second way to accept a reviewed task that
/// came from an issue, or delivered once already — or, given
/// `folderRemoteSupported` (the task page reads the project's `origin`), an
/// ordinary one; a pull request's own task has it as its primary.
func taskActions(_ task: WorkTask, folderRemoteSupported: Bool = false) -> TaskActionSet {
    var secondaries: [TaskAction] = []
    var menu: [TaskAction] = []
    var primary: TaskAction?
    var primaryOpensSession = false
    var deletable = true

    if task.archivedAt != nil {
        primary = .unarchive
    } else {
        switch task.status {
        case .todo:
            primary = .start
            secondaries += [.edit, .schedule]
        case .queued, .preparing, .running:
            primary = .cancel
        case .awaitingInput:
            if task.conversationId != nil {
                primary = .respond
                secondaries.append(.cancelTask)
                primaryOpensSession = true
            } else {
                primary = .cancel
            }
        case .review:
            if task.isMergeQueued {
                secondaries.append(.unqueueMerge)
            } else if task.isDeferred {
                primary = .followUp
                secondaries.append(.undefer)
            } else {
                primary = task.hasNothingToMerge ? .complete : task.mustDeliverToPr ? .deliverPr : .merge
                if !task.mustDeliverToPr && task.canDeliverToPr(remoteSupported: folderRemoteSupported) {
                    secondaries.append(.deliverPr)
                }
                if task.canDefer { secondaries.append(.defer) }
                secondaries.append(.followUp)
            }
        case .merging:
            deletable = false
        case .failed:
            primary = .retry
            secondaries.append(.edit)
            if task.isDeferred { secondaries.append(.undefer) } else if task.canDefer { secondaries.append(.defer) }
            secondaries.append(.archive)
        case .done:
            primary = .archive
            if task.pullRequestURL != nil { secondaries.append(.openPr) }
        case .canceled:
            primary = .requeue
            secondaries += [.archive, .edit]
        case .unknown:
            break
        }
    }
    // A turn held open for its background work: the way out when it never finishes by itself.
    if task.archivedAt == nil && task.backgroundWait != nil { secondaries.append(.stopWaiting) }
    if task.cleanupState == "failed" { secondaries.append(.retryCleanup) }
    if task.conversationId != nil && !primaryOpensSession { secondaries.append(.viewSession) }
    if task.archivedAt == nil && task.canRemoveWorktree { menu.append(.removeWorktree) }
    if deletable { menu.append(.delete) }
    return TaskActionSet(primary: primary, secondaries: secondaries, menu: menu)
}
