import SwiftUI

/// Markdown skill files per agent. A pinned agent selector at the top (a dropdown
/// on a material strip) chooses whose skills to show; below it the selected agent's
/// skills grouped by scope, with an add/edit markdown sheet.
struct SkillsSettingsView: View {
    @State private var model: SkillsSettingsModel
    @State private var editorRoute: EditorRoute?
    @Environment(\.horizontalSizeClass) private var horizontalSizeClass
    @Environment(ServerEventHub.self) private var events: ServerEventHub?
    @Environment(ServerCapabilities.self) private var capabilities: ServerCapabilities?

    /// An editor, with the agent and the capability reading it opened on —
    /// every read and save goes to THAT agent, whatever the list shows by then.
    enum EditorRoute: Identifiable {
        case add(agent: AgentType, snapshot: CapabilitySnapshot)
        case edit(AgentSkillItem, agent: AgentType, snapshot: CapabilitySnapshot)
        var id: String {
            switch self {
            case .add(let agent, _): "add-\(agent.rawValue)"
            case .edit(let s, let agent, _): "edit-\(agent.rawValue)-\(s.scope.rawValue)-\(s.id)"
            }
        }
    }

    /// New and delete need codeg 0.46's `create` / two-step delete — never
    /// guessed: off while the version is unknown or below the minimum.
    private var canCreateAndDelete: Bool {
        capabilities?.state(.skillsCreateAndTwoStepDelete) == .supported
    }

    private func openNewSkill() {
        guard let agent = model.resultAgent ?? model.selectedAgent,
              let snapshot = try? capabilities?.gate(.skillsCreateAndTwoStepDelete) else { return }
        editorRoute = .add(agent: agent, snapshot: snapshot)
    }

    private func openEditor(_ skill: AgentSkillItem) {
        guard let agent = model.resultAgent, let snapshot = capabilities?.snapshot() else { return }
        editorRoute = .edit(skill, agent: agent, snapshot: snapshot)
    }

    init(client: CodegClient?) {
        _model = State(initialValue: SkillsSettingsModel(client: client))
    }

    var body: some View {
        ZStack {
            CodegBackground()
            content
        }
        // A standard large title (not the pinned `inlineLarge` other settings
        // pages use): on compact it sits big at the top and collapses to a
        // centered inline title as the skills list scrolls up. iPad keeps the
        // system default for a detail pane.
        .navigationTitle("Skills")
        .navigationBarTitleDisplayMode(horizontalSizeClass == .compact ? .large : .automatic)
        .toolbar {
            ToolbarItem(placement: .topBarTrailing) {
                if model.selectedAgent != nil, model.result?.supported == true {
                    Button { openNewSkill() } label: { Image(systemName: "plus") }
                        .tint(Theme.accent)
                        .disabled(!canCreateAndDelete)
                        .accessibilityLabel("New Skill")
                }
            }
        }
        .sheet(item: $editorRoute) { editorSheet($0) }
        .sheet(item: $model.deleteFlow) { flow in
            SkillDeleteSheet(
                flow: flow,
                confirm: { Task { if let capabilities { await model.confirmDelete(capabilities: capabilities) } } },
                cancel: { model.cancelDelete() }
            )
        }
        // Decided against the server shown when they opened.
        .closesOnServerIdentityChange($model.deleteFlow)
        .closesOnServerIdentityChange($editorRoute)
        .task { await model.load() }
        // Changed elsewhere (the desktop, another client): re-read while this
        // screen is up, and poll while the event socket is down. A reconnect
        // re-reads the agents too; a skills change only the shown agent's list.
        .task {
            guard let events else { return }
            for await event in events.events([ServerChannel.skillsChanged]) {
                if event == .refresh { await model.load() } else { await model.reloadCurrent() }
            }
        }
        .task { await events?.fallbackPoll { await model.reloadCurrent() } }
    }

    @ViewBuilder
    private var content: some View {
        switch model.phase {
        case .loading where model.agents.isEmpty:
            LoadingView(label: "Loading…")
        case .failed(let message) where model.agents.isEmpty:
            InlineErrorView(message: message) { Task { await model.load() } }
        default:
            // The agent selector rides a top safe-area inset so the skills list is
            // flush with the nav bar (letting the large title collapse) while the
            // selector stays pinned and the list scrolls beneath it.
            skillsArea
                .safeAreaInset(edge: .top, spacing: 0) {
                    if model.selectedAgent != nil { agentBar }
                }
        }
    }

    /// A pinned header strip holding the agent selector, on a material background
    /// with a bottom hairline (the app's pinned-bar pattern) so the skills list
    /// scrolls cleanly beneath it instead of refracting through stacked glass.
    private var agentBar: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(spacing: 0) {
                AgentSelectorPill(
                    agents: model.agents,
                    selected: model.selectedAgent,
                    onSelect: { agent in Task { await model.select(agent) } }
                )
                Spacer(minLength: 0)
            }
            // Why New and Delete are off: the version isn't known yet, can't be
            // read, or is below the minimum.
            if let capabilities, !canCreateAndDelete {
                ServerVersionNotice(capabilities: capabilities, scope: .all)
            }
        }
        .padding(.horizontal, Theme.Layout.screenHMargin)
        .padding(.vertical, 10)
        .background(.ultraThinMaterial)
        .overlay(alignment: .bottom) { Divider().overlay(Theme.hairline) }
    }

    @ViewBuilder
    private var skillsArea: some View {
        if model.skillsLoading && model.result == nil {
            LoadingView(label: "Loading skills…")
                .frame(maxWidth: .infinity, maxHeight: .infinity)
        } else if model.result == nil, let error = model.refreshError {
            // A failed read must not masquerade as an empty catalog.
            InlineErrorView(message: error) { Task { await model.reloadCurrent() } }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
        } else if let result = model.result, !result.supported {
            EmptyStateView(
                icon: "wand.and.stars.inverse",
                title: "Not Supported",
                message: LocalizedStringKey(stringLiteral: result.message ?? "This agent doesn’t support skills.")
            )
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        } else if model.grouped.isEmpty {
            EmptyStateView(
                icon: "wand.and.stars",
                title: "No Skills",
                message: "Create a skill to guide this agent.",
                actionTitle: canCreateAndDelete ? "New Skill" : nil,
                action: canCreateAndDelete ? { openNewSkill() } : nil
            )
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        } else {
            skillsList
        }
    }

    private var skillsList: some View {
        ScrollView {
            LazyVStack(alignment: .leading, spacing: 10) {
                if let error = model.refreshError {
                    RefreshErrorBanner(
                        message: error,
                        retry: { Task { await model.reloadCurrent() } },
                        dismiss: { model.refreshError = nil }
                    )
                }
                ForEach(model.grouped, id: \.scope) { group in
                    // Interpolate a localized `Text` (not a raw String) so the scope
                    // word translates; the format key becomes "%@ · %lld".
                    Text("\(group.scope == .global ? Text("GLOBAL") : Text("PROJECT")) · \(group.items.count)")
                        .font(.caption.weight(.semibold))
                        .foregroundStyle(Theme.textTertiary)
                        .tracking(0.5)
                        .padding(.top, 6)
                        .padding(.leading, 4)
                    ForEach(group.items) { skill in
                        SkillRow(skill: skill)
                            .contentShape(.rect)
                            .onTapGesture { openEditor(skill) }
                            .contextMenu {
                                Button { openEditor(skill) } label: {
                                    Label(skill.isEditable ? "Edit" : "View", systemImage: skill.isEditable ? "pencil" : "eye")
                                }
                                if skill.isDeletable, let agent = model.resultAgent {
                                    Divider()
                                    Button(role: .destructive) {
                                        guard let capabilities else { return }
                                        Task { await model.beginDelete(skill, agent: agent, capabilities: capabilities) }
                                    } label: {
                                        Label("Delete", systemImage: "trash")
                                    }
                                    .disabled(!canCreateAndDelete)
                                }
                            }
                    }
                }
            }
            .padding(.horizontal, Theme.Layout.screenHMargin)
            .padding(.top, 4)
            .padding(.bottom, 24)
        }
        .scrollContentBackground(.hidden)
        .refreshable { await model.reloadCurrent() }
    }

    @ViewBuilder
    private func editorSheet(_ route: EditorRoute) -> some View {
        // The agent and snapshot come from the route (captured when it opened),
        // never from the live list: a refresh may have swapped the shown agent.
        switch route {
        case .add(let agent, let snapshot):
            SkillEditorSheet(mode: .create, agent: agent, loadContent: { try await model.content(of: $0, agent: agent) }) { id, scope, content, layout in
                guard let capabilities else { throw CapabilityGateError.versionUnknown }
                try await model.create(skillId: id, scope: scope, content: content, layout: layout, agent: agent,
                                       snapshot: snapshot, capabilities: capabilities)
            }
        case .edit(let skill, let agent, let snapshot):
            SkillEditorSheet(mode: .edit(skill), agent: agent, loadContent: { try await model.content(of: $0, agent: agent) }) { id, scope, content, layout in
                guard let capabilities else { throw CapabilityGateError.versionUnknown }
                try await model.save(skillId: id, scope: scope, content: content, layout: layout, agent: agent,
                                     snapshot: snapshot, capabilities: capabilities)
            }
        }
    }
}

/// One skill card, matching the adjacent Experts row: a tinted layout-icon tile
/// (folder for a skill directory, document for a single markdown file), the skill
/// name (+ read-only badge), and its description, with a chevron hinting it opens.
/// The file path moved to the editor sheet to keep the row uncluttered.
private struct SkillRow: View {
    let skill: AgentSkillItem

    private var layoutIcon: String {
        skill.layout == .skillDirectory ? "folder.fill" : "doc.text.fill"
    }

    var body: some View {
        GlassCard(cornerRadius: Theme.Radius.md, padding: 13) {
            HStack(spacing: 13) {
                AccentIconTile(symbol: layoutIcon, size: 40)
                VStack(alignment: .leading, spacing: 3) {
                    HStack(spacing: 7) {
                        Text(skill.name.isEmpty ? skill.id : skill.name)
                            .font(.headline)
                            .foregroundStyle(Theme.textPrimary)
                            .lineLimit(1)
                        if !skill.isEditable { ReadOnlyBadge() }
                    }
                    if let note = skill.ownerNote {
                        Text(verbatim: note)
                            .font(.caption)
                            .foregroundStyle(Theme.textTertiary)
                            .lineLimit(1)
                    }
                    if let description = skill.description, !description.isEmpty {
                        Text(description)
                            .font(.subheadline)
                            .foregroundStyle(Theme.textSecondary)
                            .lineLimit(2)
                            .multilineTextAlignment(.leading)
                    }
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                Image(systemName: "chevron.right")
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(Theme.textTertiary)
            }
        }
        .contentShape(Rectangle())
    }
}

/// A small lock pill marking a built-in, read-only skill.
private struct ReadOnlyBadge: View {
    var body: some View {
        HStack(spacing: 3) {
            Image(systemName: "lock.fill").font(.system(size: 8, weight: .bold))
            Text("READ-ONLY").font(.caption2.weight(.bold)).tracking(0.3)
        }
        .foregroundStyle(Theme.textTertiary)
        .padding(.horizontal, 6)
        .padding(.vertical, 2)
        .background(Color.primary.opacity(0.06), in: Capsule())
        .fixedSize(horizontal: true, vertical: false)   // keep intrinsic width; let the name truncate first
    }
}

/// The agent selector: a pill showing the current agent's brand icon + name with a
/// dropdown chevron, opening a menu of all agents (the system checkmarks the
/// current one). With a single agent it degrades to a static pill — no chevron, no
/// menu. The closed pill uses the icon's original colors or configured agent tint;
/// the menu itself is a text list (iOS tints menu glyphs monochrome regardless).
private struct AgentSelectorPill: View {
    let agents: [AgentType]
    let selected: AgentType?
    let onSelect: (AgentType) -> Void

    var body: some View {
        if agents.count > 1 {
            Menu {
                // Empty title (like `SelectField`) so no stray header shows; the
                // inline picker renders the agents with an automatic checkmark.
                Picker("", selection: selectionBinding) {
                    ForEach(agents) { agent in
                        Text(agent.label).tag(Optional(agent))
                    }
                }
                .pickerStyle(.inline)
            } label: {
                pill(showsChevron: true)
            }
        } else {
            pill(showsChevron: false)
        }
    }

    /// Reads the model's selection; a pick routes through `onSelect` (which sets the
    /// selection synchronously before loading), so the checkmark updates at once.
    private var selectionBinding: Binding<AgentType?> {
        Binding(
            get: { selected },
            set: { if let agent = $0 { onSelect(agent) } }
        )
    }

    @ViewBuilder
    private func pill(showsChevron: Bool) -> some View {
        HStack(spacing: 8) {
            if let agent = selected {
                AgentIcon(agent: agent)
                    .frame(width: 18, height: 18)
                Text(agent.label)
                    .font(.subheadline.weight(.semibold))
                    .foregroundStyle(Theme.textPrimary)
                    .lineLimit(1)
            }
            if showsChevron {
                Image(systemName: "chevron.up.chevron.down")
                    .font(.caption2.weight(.bold))
                    .foregroundStyle(Theme.accent)
            }
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 8)
        .background(Theme.bgElevated, in: Capsule())
        .overlay(Capsule().strokeBorder(Theme.hairline, lineWidth: 1))
        .contentShape(Capsule())
    }
}

/// The two-step delete's confirmation: what the server says the delete would
/// reach (the entry, or only the link; who else reads the folder), confirmed
/// against a second preflight before anything is deleted.
private struct SkillDeleteSheet: View {
    let flow: SkillDeleteFlow
    let confirm: () -> Void
    let cancel: () -> Void

    private var skillName: String { flow.skill.id }

    var body: some View {
        NavigationStack {
            ZStack {
                CodegBackground()
                ScrollView {
                    VStack(alignment: .leading, spacing: 14) { content }
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .padding(.horizontal, 20)
                        .padding(.vertical, 16)
                }
            }
            .navigationTitle("Delete Skill")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button(isFailed ? "Close" : "Cancel") { cancel() }.tint(Theme.textSecondary)
                }
                if case .confirm = flow.phase {
                    ToolbarItem(placement: .confirmationAction) {
                        Button("Delete", role: .destructive) { confirm() }
                            .fontWeight(.semibold)
                            .tint(Theme.danger)
                    }
                }
            }
        }
        .presentationDetents([.medium, .large])
        .presentationDragIndicator(.visible)
        .interactiveDismissDisabled(flow.phase == .deleting)
    }

    private var isFailed: Bool {
        if case .failed = flow.phase { return true }
        return false
    }

    @ViewBuilder
    private var content: some View {
        switch flow.phase {
        case .checking:
            progress("Checking what this deletes…")
        case .deleting:
            progress("Deleting…")
        case .failed(let message):
            Label {
                Text(verbatim: message).fixedSize(horizontal: false, vertical: true)
            } icon: {
                Image(systemName: "exclamationmark.triangle.fill").foregroundStyle(Theme.warning)
            }
            .font(.subheadline)
            .foregroundStyle(Theme.textPrimary)
        case .confirm(let plan, let changed):
            Group {
                if plan.isLink {
                    Text("Remove the link “\(skillName)” from \(flow.agent.label)?")
                } else {
                    Text("Delete “\(skillName)” from \(flow.agent.label)?")
                }
            }
            .font(.headline)
            .foregroundStyle(Theme.textPrimary)
            .fixedSize(horizontal: false, vertical: true)
            if changed {
                Label("This skill changed elsewhere. Please confirm again.", systemImage: "arrow.triangle.2.circlepath")
                    .font(.subheadline.weight(.medium))
                    .foregroundStyle(Theme.warning)
                    .fixedSize(horizontal: false, vertical: true)
            }
            if plan.isLink {
                Text("Only the link is removed; what it points to is not touched.")
                    .font(.subheadline).foregroundStyle(Theme.textSecondary)
            } else {
                Text("The skill's folder or file is deleted:")
                    .font(.subheadline).foregroundStyle(Theme.textSecondary)
                Text(verbatim: plan.path)
                    .font(.mono(12))
                    .foregroundStyle(Theme.textSecondary)
                    .textSelection(.enabled)
            }
            if plan.sharedWith.isEmpty {
                Text("Only \(flow.agent.label) reads this folder.")
                    .font(.subheadline).foregroundStyle(Theme.textSecondary)
            } else {
                Label("This folder is shared: \(plan.sharedWith.map(\.label).joined(separator: ", ")) lose it too.",
                      systemImage: "exclamationmark.triangle.fill")
                    .font(.subheadline.weight(.medium))
                    .foregroundStyle(Theme.danger)
                    .fixedSize(horizontal: false, vertical: true)
            }
            Text("This cannot be undone.")
                .font(.footnote).foregroundStyle(Theme.textTertiary)
        }
    }

    private func progress(_ label: LocalizedStringKey) -> some View {
        HStack(spacing: 10) {
            ProgressView().controlSize(.small).tint(Theme.accent)
            Text(label).font(.subheadline).foregroundStyle(Theme.textSecondary)
        }
    }
}
