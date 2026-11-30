import SwiftUI

// MARK: - Words

extension WorkTaskStatus {
    var label: LocalizedStringKey {
        switch self {
        case .todo: "To do"
        case .queued: "Queued"
        case .preparing: "Setting up"
        case .running: "Running"
        case .awaitingInput: "Awaiting input"
        case .review: "To review"
        case .merging: "Merging"
        case .done: "Done"
        case .failed: "Failed"
        case .canceled: "Canceled"
        case .unknown(let raw): "Unknown (\(raw))"
        }
    }
}

extension WorkTask {
    /// The chip's words: "deferred" over the status, "interrupted" for a
    /// restart's failure, an unknown status by its raw name.
    var statusLabel: LocalizedStringKey {
        if isDeferred { return "Deferred" }
        if status == .failed && failureReason == "interrupted" { return "Interrupted" }
        return status.label
    }

    /// The chip's tint: live statuses accent, attention ones amber, done
    /// green, failed red.
    var statusTint: Color {
        if isDeferred { return Theme.textTertiary }
        switch status {
        case .queued, .preparing, .running, .merging: return Theme.accent
        case .awaitingInput, .review: return Theme.awaiting
        case .done: return DiffPalette.addText
        case .failed: return Theme.danger
        default: return Theme.textTertiary
        }
    }

    var statusIsLive: Bool {
        !isDeferred && (status == .queued || status == .preparing || status == .running || status == .merging)
    }
}

extension BoardColumn {
    var title: LocalizedStringKey {
        switch self {
        case .todo: "To do"
        case .inProgress: "In progress"
        case .attention: "Needs you"
        case .done: "Done"
        }
    }

    var emptyText: LocalizedStringKey {
        switch self {
        case .todo: "No to-dos yet"
        case .inProgress: "Nothing in progress"
        case .attention: "Nothing needs you right now"
        case .done: "Nothing done yet"
        }
    }
}

extension TaskTimeRange {
    var label: LocalizedStringKey {
        switch self {
        case .day: "Last 24 hours"
        case .week: "Last 7 days"
        case .month: "Last 30 days"
        case .all: "Any time"
        }
    }
}

extension TaskAction {
    var label: LocalizedStringKey {
        switch self {
        case .unarchive: "Unarchive"
        case .start: "Start"
        case .edit: "Edit"
        case .schedule: "Schedule"
        case .cancel: "Cancel"
        case .cancelTask: "Cancel task"
        case .respond: "Respond"
        case .stopWaiting: "Stop waiting"
        case .viewSession: "Open conversation"
        case .unqueueMerge: "Leave merge queue"
        case .followUp: "Follow up"
        case .defer: "Handle later"
        case .undefer: "Back to Needs you"
        case .complete: "Complete"
        case .deliverPr: "Push to the pull request"
        case .merge: "Merge"
        case .retry: "Retry"
        case .archive: "Archive"
        case .requeue: "Requeue"
        case .openPr: "Open pull request"
        case .retryCleanup: "Retry cleanup"
        case .removeWorktree: "Delete worktree"
        case .delete: "Delete"
        }
    }

    var systemImage: String {
        switch self {
        case .unarchive: "tray.and.arrow.up"
        case .start: "play.fill"
        case .edit: "pencil"
        case .schedule: "calendar.badge.clock"
        case .cancel, .cancelTask: "stop.circle"
        case .respond: "arrowshape.turn.up.left"
        case .stopWaiting: "timer"
        case .viewSession: "bubble.left.and.text.bubble.right"
        case .unqueueMerge, .followUp: "arrow.uturn.backward"
        case .defer: "clock"
        case .undefer: "tray"
        case .complete: "checkmark.circle"
        case .deliverPr, .openPr: "arrow.up.right.square"
        case .merge: "arrow.triangle.merge"
        case .retry, .requeue, .retryCleanup: "arrow.clockwise"
        case .archive: "archivebox"
        case .removeWorktree, .delete: "trash"
        }
    }

    /// The label on `task`: a delivery says what it does there (push back,
    /// update, open) and what the forge calls it.
    func label(for task: WorkTask, folderProvider: String? = nil) -> LocalizedStringKey {
        guard self == .deliverPr else { return label }
        let mr = task.usesMergeRequests(folderProvider: folderProvider)
        if task.mustDeliverToPr { return mr ? "Push to the merge request" : "Push to the pull request" }
        if task.deliversIntoOpenPr { return mr ? "Update merge request" : "Update pull request" }
        // Not "Open pull request": that key is the done task's link (打开 PR, not 创建 PR).
        return mr ? "Create merge request" : "Create pull request"
    }

    var isDestructive: Bool { self == .delete || self == .removeWorktree || self == .cancel || self == .cancelTask }
}

/// The words for a timeline entry's kind; nil for one this build doesn't
/// know (shown by its raw name).
func eventKindLabel(_ kind: String) -> LocalizedStringKey? {
    switch kind {
    case "created": "Created"
    case "status_changed": "Status changed"
    case "config_effective": "Launch config"
    case "init_command": "Init command"
    case "agent_progress": "Agent progress"
    case "agent_verdict": "Agent verdict"
    case "merge_attempt": "Merge started"
    case "merge_queued": "Queued to merge"
    case "deliver_attempt": "Delivery started"
    case "delivered_pr": "Delivered"
    case "merge_conflict": "Merge conflict"
    case "preflight_result": "Preflight"
    case "cleanup_failed": "Worktree cleanup failed"
    case "resume_fallback": "Session resume fell back to a new session"
    case "context_compact": "Context compaction"
    case "background_wait": "Waiting for background work"
    case "background_wait_end": "Background wait ended"
    case "user_action": "User action"
    case "diff_stat": "Change snapshot"
    case "forge_writeback": "Commented on the item"
    case "forge_writeback_failed": "Comment on the item failed"
    default: nil
    }
}

func completionKindLabel(_ kind: String) -> LocalizedStringKey? {
    switch kind {
    case "merged": "Merged"
    case "delivered_pr": "Delivered to a pull request"
    case "accepted_without_merge": "Accepted without merging"
    default: nil
    }
}

extension TaskNotice {
    var text: Text {
        switch self {
        case .changedElsewhere: Text("This to-do changed elsewhere. Please try again.")
        case .conversationStarting: Text("The task is starting — try again once it is running")
        case .noConversation: Text("No conversation to open right now")
        case .failed(let message): Text(verbatim: message)
        case .mergeQueued: Text("Added to the merge queue — it starts as soon as the current merge finishes.")
        case .startedAll(let count): Text("Started \(count) to-do(s)")
        case .archivedAll(let count, let skipped):
            skipped > 0
                ? Text("Archived \(count) to-do(s).") + Text(verbatim: " ") + Text("\(skipped) had changed elsewhere and were left as they are.")
                : Text("Archived \(count) to-do(s).")
        case .createdFromMessage(let title): Text("To-do created: \(title)")
        case .delivered(_, let pushBack, let intoOpen, let mr):
            if pushBack || intoOpen {
                mr ? Text("Pushed to the merge request") : Text("Pushed to the pull request")
            } else {
                mr ? Text("Merge request opened") : Text("Pull request opened")
            }
        }
    }
}

// MARK: - Chips

/// The status chip (desktop `StatusChip`).
struct TaskStatusChip: View {
    let task: WorkTask

    var body: some View {
        let tint = task.statusTint
        HStack(spacing: 4) {
            if task.statusIsLive {
                ProgressView().controlSize(.mini).tint(tint)
            } else if task.isDeferred {
                Image(systemName: "clock").font(.system(size: 9, weight: .semibold))
            } else if task.status == .done {
                Image(systemName: "checkmark").font(.system(size: 9, weight: .bold))
            }
            Text(task.statusLabel)
                .font(.caption2.weight(.semibold))
                .lineLimit(1)
        }
        .foregroundStyle(tint)
        .padding(.horizontal, 8)
        .padding(.vertical, 3)
        .background(tint.opacity(0.14), in: Capsule())
    }
}

/// A small gray capsule badge.
struct TaskBadge: View {
    let text: Text
    var systemImage: String?
    var tint: Color = Theme.textSecondary

    var body: some View {
        HStack(spacing: 3) {
            if let systemImage { Image(systemName: systemImage).font(.system(size: 9, weight: .semibold)) }
            text.font(.caption2.weight(.medium)).lineLimit(1)
        }
        .foregroundStyle(tint)
        .padding(.horizontal, 7)
        .padding(.vertical, 2)
        .background(tint.opacity(0.10), in: Capsule())
    }
}

// MARK: - Notices

extension View {
    /// Show `writes`' notices one at a time as a toast over the bottom edge.
    func taskNotices(_ writes: TaskWrites) -> some View {
        modifier(TaskNoticeToast(writes: writes))
    }
}

private struct TaskNoticeToast: ViewModifier {
    let writes: TaskWrites
    @State private var shown: TaskNotice?
    @State private var tick = 0

    func body(content: Content) -> some View {
        content
            .overlay(alignment: .bottom) {
                if let shown {
                    shown.text
                        .font(.caption.weight(.medium))
                        .foregroundStyle(Theme.textPrimary)
                        .multilineTextAlignment(.center)
                        .padding(.horizontal, 16)
                        .padding(.vertical, 11)
                        .codegGlassEffect(tint: Theme.accent.opacity(0.18), in: Capsule())
                        .padding(.horizontal, 24)
                        .padding(.bottom, 18)
                        .transition(.move(edge: .bottom).combined(with: .opacity))
                        .task(id: tick) {
                            try? await Task.sleep(for: .seconds(3.5))
                            if !Task.isCancelled { next() }
                        }
                        .onTapGesture { next() }
                }
            }
            .animation(.snappy(duration: 0.25), value: shown)
            .onChange(of: writes.notices, initial: true) { _, _ in
                if shown == nil { next() }
            }
    }

    private func next() {
        shown = writes.takeNotice()
        tick &+= 1
    }
}

// MARK: - Opening a to-do's conversation

/// Opens a to-do's conversation the way every entry point does, telling the
/// conversation page which to-do drives it.
struct OpenTaskConversationAction {
    let open: (_ conversationID: Int, _ taskID: Int) -> Void
    func callAsFunction(_ conversationID: Int, _ taskID: Int) { open(conversationID, taskID) }
}

private struct OpenTaskConversationKey: EnvironmentKey {
    static let defaultValue: OpenTaskConversationAction? = nil
}

extension EnvironmentValues {
    var openTaskConversation: OpenTaskConversationAction? {
        get { self[OpenTaskConversationKey.self] }
        set { self[OpenTaskConversationKey.self] = newValue }
    }
}

/// Opens a to-do's page from anywhere (a to-do made from a forge item, the
/// live one already handling it), the way a `codeg://task/<id>` link does.
struct OpenWorkTaskAction {
    let open: (_ taskID: Int) -> Void
    func callAsFunction(_ taskID: Int) { open(taskID) }
}

private struct OpenWorkTaskKey: EnvironmentKey {
    static let defaultValue: OpenWorkTaskAction? = nil
}

extension EnvironmentValues {
    var openWorkTask: OpenWorkTaskAction? {
        get { self[OpenWorkTaskKey.self] }
        set { self[OpenWorkTaskKey.self] = newValue }
    }
}

/// Said on a conversation opened from its to-do (appendix E §E.3.4): the
/// to-do drives it, so a message sent while it runs is refused, and chatting
/// while it waits for review can make its next run fail.
struct TaskDrivenStrip: View {
    let taskID: Int

    var body: some View {
        HStack(alignment: .top, spacing: 8) {
            Image(systemName: "checklist")
                .font(.caption.weight(.semibold))
                .foregroundStyle(Theme.accent)
            VStack(alignment: .leading, spacing: 2) {
                Text("This conversation is driven by to-do #\(taskID)")
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(Theme.textPrimary)
                Text("Messages sent here while the to-do runs are refused; chatting here while it waits for review can make its next run fail")
                    .font(.caption2)
                    .foregroundStyle(Theme.textSecondary)
            }
            .frame(maxWidth: .infinity, alignment: .leading)
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 8)
        .background(Theme.accent.opacity(0.10), in: RoundedRectangle(cornerRadius: Theme.Radius.sm, style: .continuous))
        .padding(.horizontal, 12)
        .padding(.top, 4)
    }
}
