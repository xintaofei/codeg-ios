import SwiftUI

/// A dialog's review and result (the desktop's `mcp-plan.tsx`): the headline,
/// then every agent's own part — its status, the files written (new ones and
/// plugin switches marked), each op's effect, what stops it, what to know —
/// and, for a file left changed after a failed save (`restore_skipped` /
/// `restore_failed`) or any write, where the copy from before is. `mcp_apply`
/// is all-or-nothing only in its checks: writes go file by file, so a later
/// failure can leave an earlier file changed, and this is where that shows.
struct McpPlanSection: View {
    @Bindable var flow: McpFlow

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            if flow.notice == .changedElsewhere {
                note(Text("A file changed after it was read. This is what would be written now."), icon: "arrow.clockwise", tint: Theme.warning)
            }
            if let failure = flow.failure {
                note(Text(verbatim: failure), icon: "exclamationmark.octagon.fill", tint: Theme.danger)
            }
            switch flow.step {
            case .review where flow.preflight == nil && flow.failure == nil:
                HStack(spacing: 8) {
                    ProgressView().controlSize(.small)
                    Text("Checking what will be written…").font(.caption).foregroundStyle(Theme.textSecondary)
                }
            case .saving:
                HStack(spacing: 8) {
                    ProgressView().controlSize(.small)
                    Text("Saving…").font(.caption).foregroundStyle(Theme.textSecondary)
                }
            default:
                EmptyView()
            }
            if let result = flow.step == .result ? flow.result : flow.preflight {
                McpResultView(result: result, committed: flow.step == .result)
            }
        }
    }

    private func note(_ text: Text, icon: String, tint: Color) -> some View {
        Label { text.fixedSize(horizontal: false, vertical: true) } icon: { Image(systemName: icon) }
            .font(.caption)
            .foregroundStyle(tint)
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(12)
            .background(tint.opacity(0.08), in: RoundedRectangle(cornerRadius: Theme.Radius.sm))
    }
}

/// One `mcp_apply` answer, agent by agent.
struct McpResultView: View {
    let result: McpApplyResult
    let committed: Bool

    private var headline: McpHeadline { McpHeadline(result) }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Label {
                Text(verbatim: McpText.headline(headline, committed: committed))
                    .fixedSize(horizontal: false, vertical: true)
            } icon: {
                Image(systemName: headlineIcon)
            }
            .font(.subheadline.weight(.medium))
            .foregroundStyle(headlineTint)
            ForEach(Array(result.agents.enumerated()), id: \.offset) { _, agent in
                agentCard(agent)
            }
        }
    }

    private var headlineIcon: String {
        switch headline {
        case .ready, .saved: "checkmark.circle.fill"
        case .busy, .changedElsewhere: "clock.arrow.circlepath"
        default: "exclamationmark.triangle.fill"
        }
    }

    private var headlineTint: Color {
        switch headline {
        case .ready, .saved: DiffPalette.addText
        case .busy, .changedElsewhere: Theme.warning
        default: Theme.danger
        }
    }

    private func agentCard(_ agent: McpAgentResult) -> some View {
        GlassCard(cornerRadius: Theme.Radius.md, padding: 12) {
            VStack(alignment: .leading, spacing: 7) {
                HStack(spacing: 8) {
                    McpAgentGlyph(agent: agent.agent, size: 22)
                    Text(verbatim: McpText.agent(agent.agent)).font(.subheadline.weight(.semibold))
                        .foregroundStyle(Theme.textPrimary)
                    Spacer(minLength: 6)
                    Text(verbatim: McpText.status(agent.status))
                        .font(.caption.weight(.semibold))
                        .foregroundStyle(agent.isFine ? DiffPalette.addText : Theme.danger)
                }
                ForEach(Array(agent.ops.enumerated()), id: \.offset) { _, op in
                    Text(verbatim: "\(McpText.effect(op.effect)) · \(op.key)")
                        .font(.caption).foregroundStyle(Theme.textSecondary)
                }
                ForEach(Array(agent.writes.enumerated()), id: \.offset) { _, write in
                    HStack(alignment: .firstTextBaseline, spacing: 6) {
                        Image(systemName: write.role == "plugin_gate" ? "switch.2" : "doc")
                            .font(.caption2).foregroundStyle(Theme.textTertiary)
                        Text(verbatim: write.path).font(.mono(11)).foregroundStyle(Theme.textSecondary)
                            .lineLimit(2).truncationMode(.middle).textSelection(.enabled)
                        if write.creates { tag(Text("New file")) }
                        if write.role == "plugin_gate" { tag(Text("Plugin switch")) }
                    }
                }
                ForEach(Array(agent.issues.enumerated()), id: \.offset) { _, issue in
                    issueRow(issue, tint: Theme.danger, context: .op)
                }
                ForEach(Array(agent.warnings.enumerated()), id: \.offset) { _, issue in
                    issueRow(issue, tint: Theme.warning, context: .warning)
                }
                if !agent.backupPaths.isEmpty {
                    VStack(alignment: .leading, spacing: 3) {
                        Text("The copy from before the save is here:")
                            .font(.caption).foregroundStyle(Theme.textSecondary)
                        ForEach(agent.backupPaths, id: \.self) { path in
                            Text(verbatim: path).font(.mono(11)).foregroundStyle(Theme.textPrimary)
                                .textSelection(.enabled)
                        }
                    }
                }
            }
        }
    }

    private func tag(_ text: Text) -> some View {
        text.font(.caption2.weight(.semibold)).foregroundStyle(Theme.accent)
            .padding(.horizontal, 5).padding(.vertical, 1)
            .background(Theme.accent.opacity(0.12), in: Capsule())
    }

    private func issueRow(_ issue: McpOpIssue, tint: Color, context: McpText.Context) -> some View {
        VStack(alignment: .leading, spacing: 2) {
            Text(verbatim: (issue.key.map { "\($0): " } ?? "") + McpText.issue(issue, context))
                .font(.caption).foregroundStyle(tint)
                .fixedSize(horizontal: false, vertical: true)
            // Never the raw detail: a parser's source excerpt can quote a
            // secret from the file; only its line and column (`McpText.shownDetail`).
            if let detail = McpText.shownDetail(code: issue.code, issue.detail) {
                Text(verbatim: detail).font(.mono(10)).foregroundStyle(Theme.textTertiary)
                    .lineLimit(3).textSelection(.enabled)
            }
        }
    }
}

/// The agent's avatar, or a neutral glyph for one this build doesn't know.
struct McpAgentGlyph: View {
    let agent: McpAppType
    var size: CGFloat = 24

    var body: some View {
        if let type = agent.agentType {
            AgentAvatar(agent: type, size: size)
        } else {
            Image(systemName: "questionmark.circle")
                .font(.system(size: size * 0.7))
                .foregroundStyle(Theme.textTertiary)
                .frame(width: size, height: size)
        }
    }
}

/// The review / save / done buttons a dialog's footer offers for its flow.
struct McpFlowButtons: View {
    @Bindable var flow: McpFlow
    let canReview: Bool
    let review: () -> Void
    let commit: () -> Void
    let done: () -> Void

    var body: some View {
        HStack(spacing: 10) {
            switch flow.step {
            case .input:
                Button("Review changes", action: review)
                    .codegGlassButtonStyle().tint(Theme.accent).disabled(!canReview)
            case .review:
                Button("Back") { flow.backToInput() }.codegGlassButtonStyle().tint(Theme.textSecondary)
                if flow.preflight?.ok == false || flow.preflight?.outcome == "busy" || flow.failure != nil {
                    Button("Check again", action: review).codegGlassButtonStyle().tint(Theme.accent)
                } else {
                    Button("Save", action: commit).codegGlassButtonStyle().tint(Theme.accent).disabled(!flow.canCommit)
                }
            case .saving:
                ProgressView()
            case .result:
                if flow.result?.isSaved == true {
                    Button("Done", action: done).codegGlassButtonStyle().tint(Theme.accent)
                } else {
                    Button("Back to editing") { flow.backToInput() }.codegGlassButtonStyle().tint(Theme.textSecondary)
                    if flow.canCommit {
                        Button("Retry", action: commit).codegGlassButtonStyle().tint(Theme.accent)
                    }
                }
            }
        }
        .frame(maxWidth: .infinity, alignment: .trailing)
    }
}
