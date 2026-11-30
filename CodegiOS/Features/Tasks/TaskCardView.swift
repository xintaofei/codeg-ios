import SwiftUI

/// One board card (desktop `task-card.tsx`, appendix E §E.2.2): agent, title
/// and status; `#id` · folder · updated · `+a −d`; one status line by
/// priority (the error, the merge queue, live progress, the planned start,
/// preflight); and the forge / cleanup / worktree badges. No PA badge.
struct TaskCardView: View {
    let task: WorkTask
    /// Shown only when the board spans all folders.
    let folderName: String?
    let mergeRank: Int?
    /// A write of this task is out or not yet seen in a fresh list.
    let pending: Bool

    @Environment(\.locale) private var locale

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(alignment: .firstTextBaseline, spacing: 8) {
                if let agent = task.agent {
                    AgentIcon(agent: agent).frame(width: 14, height: 14)
                        .alignmentGuide(.firstTextBaseline) { $0[.bottom] - 2 }
                }
                Text(verbatim: task.title.isEmpty ? "#\(task.id)" : task.title)
                    .font(Theme.Typography.cardTitle)
                    .foregroundStyle(Theme.textPrimary)
                    .lineLimit(2)
                    .frame(maxWidth: .infinity, alignment: .leading)
                if pending {
                    ProgressView().controlSize(.mini)
                }
                TaskStatusChip(task: task)
            }
            metaLine
            statusLine
            badges
        }
        .padding(12)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(Theme.bgElevated, in: RoundedRectangle(cornerRadius: Theme.Radius.md, style: .continuous))
        .overlay(RoundedRectangle(cornerRadius: Theme.Radius.md, style: .continuous).stroke(Theme.hairline, lineWidth: 1))
        .opacity(pending ? 0.6 : 1)
        .contentShape(RoundedRectangle(cornerRadius: Theme.Radius.md, style: .continuous))
    }

    private var metaLine: some View {
        HStack(spacing: 6) {
            Text(verbatim: "#\(task.id)")
            if let folderName {
                Text(verbatim: "·")
                Text(verbatim: folderName).lineLimit(1)
            }
            if let updated = task.updatedAt {
                Text(verbatim: "·")
                Text(verbatim: RelativeTime.string(from: updated, locale: locale))
            }
            if let files = task.filesChanged, files > 0 {
                Text(verbatim: "·")
                Text(verbatim: "+\(task.additions ?? 0)").foregroundStyle(DiffPalette.addText)
                Text(verbatim: "−\(task.deletions ?? 0)").foregroundStyle(DiffPalette.delText)
            }
        }
        .font(.caption2)
        .foregroundStyle(Theme.textTertiary)
        .lineLimit(1)
    }

    @ViewBuilder
    private var statusLine: some View {
        if task.status == .failed, let error = task.lastError?.split(separator: "\n").first, !error.isEmpty {
            Text(verbatim: String(error))
                .font(.caption)
                .foregroundStyle(Theme.danger)
                .lineLimit(2)
        } else if task.isMergeQueued {
            Group {
                if let mergeRank { Text("Queued to merge · #\(mergeRank)") } else { Text("Queued to merge") }
            }
            .font(.caption)
            .foregroundStyle(Theme.accent)
        } else if task.isLive, let progress = progressText {
            progress
                .font(.caption)
                .foregroundStyle(Theme.textSecondary)
                .lineLimit(2)
        } else if task.status == .todo, let at = task.scheduledAt {
            Label {
                Text("Starts \(at.formatted(date: .abbreviated, time: .shortened))")
            } icon: {
                Image(systemName: "calendar.badge.clock")
            }
            .font(.caption)
            .foregroundStyle(Theme.textSecondary)
        } else if let preflight = task.preflight?["status"]?.stringValue {
            Label {
                Text("Preflight · \(preflight)")
            } icon: {
                Image(systemName: preflight == "passed" ? "checkmark.circle" : "exclamationmark.triangle")
            }
            .font(.caption)
            .foregroundStyle(preflight == "passed" ? DiffPalette.addText : Theme.warning)
        }
    }

    private var progressText: Text? {
        if task.compacting { return Text("Compacting the session context…") }
        if let wait = task.backgroundWait {
            return Text("Waiting for \(wait.tasks.count) background task(s) to finish…")
        }
        if let progress = task.latestProgress, !progress.isEmpty { return Text(verbatim: progress) }
        return nil
    }

    @ViewBuilder
    private var badges: some View {
        let source = task.sourceLabel
        let cleanupFailed = task.cleanupState == "failed"
        let removed = task.worktreeWasRemoved && task.status != .todo
        if source != nil || cleanupFailed || removed {
            HStack(spacing: 6) {
                if let source {
                    TaskBadge(text: Text(verbatim: source), systemImage: "number")
                }
                if cleanupFailed {
                    TaskBadge(text: Text("Cleanup failed"), systemImage: "exclamationmark.triangle", tint: Theme.danger)
                }
                if removed {
                    TaskBadge(text: Text("Worktree removed"), systemImage: "folder.badge.minus")
                }
            }
        }
    }
}
