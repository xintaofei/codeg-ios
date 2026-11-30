import SwiftUI

/// "From an issue or pull request" (desktop `ForgeStartDialog`): a project's
/// open issues and pull requests as its `origin` names them, with search and
/// paging; then how to handle the picked item, an instruction, whether to
/// comment back, and an agent.
struct ForgeCreateView: View {
    let creator: ForgeTaskCreator
    let folders: [FolderDetail]
    /// Open a task's page (the one already handling the item).
    let onOpenTask: (Int) -> Void
    @Environment(ServerCapabilities.self) private var capabilities

    var body: some View {
        NavigationStack {
            Group {
                if let state = creator.state {
                    if let trigger = state.trigger {
                        triggerForm(state, trigger)
                    } else {
                        list(state)
                    }
                }
            }
            .background(CodegBackground())
            .navigationTitle("From an issue or pull request")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    if creator.state?.trigger != nil {
                        Button("Back") { creator.unpick() }.disabled(creator.state?.trigger?.creating == true)
                    } else {
                        Button("Cancel") { creator.dismiss() }
                    }
                }
            }
        }
    }

    // MARK: List

    private func list(_ state: ForgeCreateState) -> some View {
        let mr = state.forge.map { $0.provider == "gitlab" || $0.provider == "cnb" } ?? false
        return List {
            Section {
                Picker("Project", selection: Binding(get: { state.folderID }, set: { v in Task { await creator.selectFolder(v) } })) {
                    ForEach(folders) { folder in Text(verbatim: folder.name).tag(folder.id) }
                }
                switch state.remote {
                case .loading:
                    HStack { ProgressView(); Text("Loading…").foregroundStyle(Theme.textSecondary) }
                case .failed, .ready(nil):
                    Text("This project has no forge remote (origin) codeg can read — GitHub, GitLab or Gitea.")
                        .font(.subheadline).foregroundStyle(Theme.textSecondary)
                case .ready(let remote?) where !remote.supported:
                    Text("This project has no forge remote (origin) codeg can read — GitHub, GitLab or Gitea.")
                        .font(.subheadline).foregroundStyle(Theme.textSecondary)
                default:
                    EmptyView()
                }
            }
            if let forge = state.forge {
                Section {
                    Picker("Tab", selection: Binding(get: { state.tab }, set: { v in Task { await creator.selectTab(v) } })) {
                        Text("Issues").tag(ForgeTab.issues)
                        (mr ? Text("Merge requests") : Text("Pull requests")).tag(ForgeTab.prs)
                    }
                    .pickerStyle(.segmented)
                    TextField("Search title and description…", text: Binding(get: { state.query }, set: { creator.setQuery($0) }))
                        .submitLabel(.search)
                        .onSubmit { Task { await creator.load(reset: true) } }
                } footer: {
                    Text(verbatim: forge.ownerRepo)
                }
                Section {
                    if state.rows.isEmpty && !state.loading {
                        Text("Nothing here").foregroundStyle(Theme.textTertiary)
                    }
                    ForEach(state.rows) { row in
                        Button { creator.pick(row) } label: { rowLabel(row) }
                            .tint(Theme.textPrimary)
                    }
                    if state.loading {
                        HStack { Spacer(); ProgressView(); Spacer() }
                    } else if state.hasNext {
                        Button("Load more") { Task { await creator.load(reset: false) } }
                    }
                    if let error = state.errorText {
                        Text(verbatim: error).font(.caption).foregroundStyle(Theme.danger)
                    }
                }
            }
        }
        .scrollContentBackground(.hidden)
    }

    private func rowLabel(_ row: ForgeIssueRow) -> some View {
        VStack(alignment: .leading, spacing: 3) {
            HStack(spacing: 6) {
                Text(verbatim: "#\(row.number)").font(.caption.monospaced()).foregroundStyle(Theme.textTertiary)
                Text(verbatim: row.title).font(.subheadline.weight(.medium)).lineLimit(2)
            }
            HStack(spacing: 6) {
                if row.draft { Text("Draft").font(.caption2).foregroundStyle(Theme.warning) }
                if let author = row.author { Text(verbatim: author).font(.caption2).foregroundStyle(Theme.textTertiary) }
                ForEach(row.labels.prefix(3), id: \.name) { label in
                    Text(verbatim: label.name).font(.caption2).padding(.horizontal, 5).background(Theme.surface, in: Capsule())
                }
            }
        }
    }

    // MARK: Trigger

    private func triggerForm(_ state: ForgeCreateState, _ trigger: ForgeTrigger) -> some View {
        let folderName = folders.first { $0.id == state.folderID }?.name ?? ""
        let mr = state.forge.map { $0.provider == "gitlab" || $0.provider == "cnb" } ?? false
        return ScrollView {
            VStack(alignment: .leading, spacing: 16) {
                Text(verbatim: "#\(trigger.row.number) \(trigger.row.title)").font(.headline)
                Group {
                    if !trigger.row.isPR {
                        Text("Creates a to-do in \(folderName)'s folder — the agent works in its own worktree, you review before anything lands.")
                    } else if mr {
                        Text("Creates a to-do in \(folderName)'s folder, with its worktree checked out at this merge request's head — the agent's commits go on top of it and are pushed back to the same merge request once you accept.")
                    } else {
                        Text("Creates a to-do in \(folderName)'s folder, with its worktree checked out at this pull request's head — the agent's commits go on top of it and are pushed back to the same pull request once you accept.")
                    }
                }
                .font(.subheadline).foregroundStyle(Theme.textSecondary)

                VStack(alignment: .leading, spacing: 6) {
                    Text("How to handle it").font(.caption.weight(.medium)).foregroundStyle(Theme.textSecondary)
                    Picker("How to handle it", selection: Binding(get: { trigger.scenario }, set: { v in creator.editTrigger { $0.scenario = v } })) {
                        ForEach(forgeScenarios(isPR: trigger.row.isPR), id: \.self) { scenario in
                            Text(scenarioLabel(scenario)).tag(scenario)
                        }
                    }
                    .pickerStyle(.segmented)
                    Text(scenarioHint(trigger.scenario)).font(.caption).foregroundStyle(Theme.textTertiary)
                }
                TextField("Optional extra instruction for the agent…", text: Binding(get: { trigger.instruction }, set: { v in creator.editTrigger { $0.instruction = v } }), axis: .vertical)
                    .lineLimit(2...6)
                    .textFieldStyle(.roundedBorder)
                VStack(alignment: .leading, spacing: 2) {
                    Toggle("Comment the outcome back on this item", isOn: Binding(get: { trigger.writeback }, set: { v in creator.editTrigger { $0.writeback = v } }))
                        .tint(Theme.accent)
                    Text("When the task finishes, codeg posts one comment on this item: the reply the agent drafts (you review it when you accept the task) and how the work was delivered.")
                        .font(.caption).foregroundStyle(Theme.textTertiary)
                }
                agentMenu(state, trigger)
                if let existing = trigger.duplicate {
                    VStack(alignment: .leading, spacing: 8) {
                        Text("An active task already handles this item: \(existing.title) (#\(String(existing.id))). Create another one anyway?")
                            .font(.subheadline)
                        Button("View the existing task") {
                            creator.dismiss()
                            onOpenTask(existing.id)
                        }
                    }
                    .padding(12)
                    .background(Theme.warning.opacity(0.14), in: RoundedRectangle(cornerRadius: Theme.Radius.md))
                }
                if trigger.mismatch != nil || trigger.mismatchNoRemote {
                    let remote = trigger.mismatch?.ownerRepo ?? "—"
                    Text("This folder's remote is \(remote), not this item's repository — pick the matching folder.")
                        .font(.subheadline).foregroundStyle(Theme.danger)
                }
                if let error = trigger.errorText {
                    Text(verbatim: error).font(.subheadline).foregroundStyle(Theme.danger)
                }
                Button {
                    Task { await creator.create(force: trigger.duplicate != nil) }
                } label: {
                    HStack {
                        if trigger.creating { ProgressView().tint(.white) }
                        (trigger.duplicate != nil ? Text("Create anyway") : Text("Create task")).fontWeight(.semibold)
                    }
                    .frame(maxWidth: .infinity)
                }
                .buttonStyle(.borderedProminent)
                .tint(Theme.accent)
                .disabled(trigger.creating || capabilities.state(.workTasks) != .supported)
            }
            .padding(Theme.Layout.screenHMargin)
            .disabled(trigger.creating)
        }
    }

    private func agentMenu(_ state: ForgeCreateState, _ trigger: ForgeTrigger) -> some View {
        let agents = state.agents ?? []
        let display = trigger.agentType.map { w in agents.first { $0.agentType.rawValue == w }?.name ?? w }
            ?? String(localized: "Inherit project settings")
        return Menu {
            Button("Inherit project settings") { creator.editTrigger { $0.agentType = nil } }
            Divider()
            ForEach(agents) { agent in
                Button { creator.editTrigger { $0.agentType = agent.agentType.rawValue } } label: { Text(verbatim: agent.name) }
            }
        } label: {
            HStack {
                Text("Agent").foregroundStyle(Theme.textSecondary)
                Spacer()
                Text(verbatim: display).foregroundStyle(Theme.textPrimary)
                Image(systemName: "chevron.up.chevron.down").font(.caption).foregroundStyle(Theme.textTertiary)
            }
            .padding(10)
            .background(Theme.surface, in: RoundedRectangle(cornerRadius: Theme.Radius.sm))
        }
    }

    private func scenarioLabel(_ scenario: String) -> LocalizedStringKey {
        switch scenario {
        case "fix": "Fix / implement"
        case "plan_first": "Plan first"
        case "review_fix": "Review & fix"
        case "review_only": "Review only"
        default: LocalizedStringKey(scenario)
        }
    }

    private func scenarioHint(_ scenario: String) -> LocalizedStringKey {
        switch scenario {
        case "fix": "The agent first judges whether the report holds up, and only then fixes it — if it doesn't (can't reproduce, works as designed, already fixed…), it changes nothing, stops early and hands its finding back to you to decide."
        case "plan_first": "The agent first judges whether the report holds up, then delivers an implementation plan and stops — if it doesn't hold, it stops early with no plan and hands its finding back to you. Approve a plan by returning the task for implementation."
        case "review_fix": "The agent first judges whether the approach itself holds up, and only then fixes problems on top — if it doesn't, it commits nothing and hands the review back to you to decide. Accepted fixes go back to the branch."
        default: "A review report with findings and suggestions, no commits — return the task if you want fixes applied."
        }
    }
}
