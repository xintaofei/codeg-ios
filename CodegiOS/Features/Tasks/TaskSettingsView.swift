import SwiftUI

/// A project's (or the global) task settings (desktop `TaskSettingsDialog`):
/// whether the project follows the global defaults, the default agent,
/// auto-processing and its concurrency, compaction, the merge strategy and
/// auto-merge, the worktree default, location and commands, and per-stage
/// instructions. Every field edits the draft held by ``TaskSettingsEditor``;
/// Save re-reads the row and sends it whole with only the keys changed here.
struct TaskSettingsView: View {
    let editor: TaskSettingsEditor
    /// The project's name; nil for the global defaults.
    let folderName: String?
    @Environment(ServerCapabilities.self) private var capabilities

    var body: some View {
        NavigationStack {
            Group {
                if let state = editor.state {
                    if let draft = state.draft {
                        form(state, draft)
                    } else if let error = state.errorText {
                        InlineErrorView(message: error) { Task { await editor.reload() } }
                    } else {
                        LoadingView(label: "Loading…")
                    }
                }
            }
            .background(CodegBackground())
            .navigationTitle("Task settings")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Cancel") { editor.dismiss() }.disabled(editor.state?.saving == true)
                }
                ToolbarItem(placement: .confirmationAction) {
                    if editor.state?.saving == true {
                        ProgressView()
                    } else {
                        Button { Task { await editor.save() } } label: { Text("Save").fontWeight(.semibold) }
                            .disabled(editor.state?.draft == nil || editor.state?.loading == true
                                      || capabilities.state(.workTasks) != .supported)
                    }
                }
            }
        }
    }

    private func edit(_ transform: @escaping (TaskSettingsDraft) -> TaskSettingsDraft) { editor.edit(transform) }

    private func form(_ state: TaskSettingsState, _ draft: TaskSettingsDraft) -> some View {
        ScrollView {
            VStack(alignment: .leading, spacing: Theme.Layout.sectionSpacing) {
                ServerVersionNotice(capabilities: capabilities, scope: .all, retry: { capabilities.refresh() })
                if state.conflict {
                    VStack(alignment: .leading, spacing: 8) {
                        Text("These settings changed elsewhere since you opened them. Your changes are kept — reload to apply them over the latest version.")
                            .font(.subheadline)
                        Button("Reload") { Task { await editor.reload() } }
                            .buttonStyle(.borderedProminent)
                            .tint(Theme.accent)
                            .disabled(state.saving || state.loading)
                    }
                    .padding(12)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .background(Theme.warning.opacity(0.14), in: RoundedRectangle(cornerRadius: Theme.Radius.md))
                } else if let error = state.errorText {
                    Text(verbatim: error).font(.subheadline).foregroundStyle(Theme.danger)
                }
                Group {
                    if let folderName {
                        Text("Defaults for to-dos in \(folderName).")
                    } else {
                        Text("Folders without their own settings use these global defaults.")
                    }
                }
                .font(.subheadline)
                .foregroundStyle(Theme.textSecondary)
                if !draft.isGlobal {
                    VStack(alignment: .leading, spacing: 6) {
                        Picker("Task settings", selection: Binding(get: { draft.custom }, set: { v in edit { $0.with(custom: v) } })) {
                            Text("Global defaults").tag(false)
                            Text("Custom").tag(true)
                        }
                        .pickerStyle(.segmented)
                        (draft.custom
                            ? Text("Saves this folder's own settings; it stops following the global defaults.")
                            : Text("Follows the global task settings — changes there apply here automatically."))
                            .font(.caption)
                            .foregroundStyle(Theme.textTertiary)
                    }
                }
                if draft.custom {
                    sections(state, draft)
                        // Typed fields re-seed from a rebuilt (reloaded) draft.
                        .id(state.revision)
                }
            }
            .padding(.horizontal, Theme.Layout.screenHMargin)
            .padding(.vertical, 12)
            .disabled(state.saving || state.loading)
        }
        .scrollContentBackground(.hidden)
    }

    @ViewBuilder
    private func sections(_ state: TaskSettingsState, _ draft: TaskSettingsDraft) -> some View {
        group("General") {
            VStack(alignment: .leading, spacing: 6) {
                Text("Default agent").font(.caption.weight(.medium)).foregroundStyle(Theme.textSecondary)
                agentMenu(state, draft)
                Text("To-dos keep the agent and options they were created with — a change here applies to to-dos created afterwards. A picked agent runs with its own defaults; set its mode and options on the desktop.")
                    .font(.caption).foregroundStyle(Theme.textTertiary)
                if draft.resetsAgentOptions && draft.hasAgentOptions {
                    Text("Another agent runs these to-dos then: the mode and options set for the current one (model, effort…) are cleared when you save.")
                        .font(.caption).foregroundStyle(Theme.warning)
                }
            }
            toggle("Process automatically", hint: "To-dos start on their own, up to the concurrency limit.", .autoProcess, draft)
            Stepper(value: Binding(get: { draft.int(.maxConcurrent) }, set: { v in edit { $0.with(int: v, for: .maxConcurrent) } }), in: 0...32) {
                VStack(alignment: .leading, spacing: 2) {
                    Text("Max concurrent tasks: \(draft.int(.maxConcurrent))")
                    Text("0 = unlimited").font(.caption).foregroundStyle(Theme.textTertiary)
                }
            }
            Stepper(value: Binding(get: { draft.int(.autoCompactPercent) }, set: { v in edit { $0.with(int: v, for: .autoCompactPercent) } }),
                    in: 0...100, step: 5) {
                VStack(alignment: .leading, spacing: 2) {
                    Text("Auto-compact threshold (%): \(draft.int(.autoCompactPercent))")
                    Text("Before a follow-up, retry or merge round, compact the session when its context window is at least this full. 0 = off.")
                        .font(.caption).foregroundStyle(Theme.textTertiary)
                }
            }
            text("Compact command", hint: "Leave blank to use what the agent offers, or its known default.", .compactCommand, draft)
        }
        group("Merge") {
            Text("Default merge strategy").font(.caption.weight(.medium)).foregroundStyle(Theme.textSecondary)
            TaskRadioRow(title: "Combine into one commit", selected: draft.string(.mergeStrategy) != "merge") {
                edit { $0.with(.mergeStrategy, .string("squash")) }
            }
            TaskRadioRow(title: "Keep full history", selected: draft.string(.mergeStrategy) == "merge") {
                edit { $0.with(.mergeStrategy, .string("merge")) }
            }
            (draft.string(.mergeStrategy) == "merge"
                ? Text("Every commit made during the task is kept, plus one merge entry — each step stays traceable.")
                : Text("All the task's changes land in the main branch as a single history entry — a tidier history."))
                .font(.caption).foregroundStyle(Theme.textTertiary)
            toggle("Merge automatically", hint: "A task that reaches review with something to land merges as if you clicked Merge: the agent writes the commit message, and the worktree follows the default below. A red preflight or a failed merge leaves the task waiting for you.", .autoMerge, draft)
            toggle("Delete the worktree after merging", hint: "Pre-selects the option in the merge dialog; you can still change it there.", .deleteWorktreeDefault, draft)
        }
        group("Worktree") {
            text("Worktree location", hint: "Directory new task worktrees are created in — one per task. Leave it empty to keep them next to the project folder; \"~\" is your home directory, and a relative path resolves against the project folder.", .worktreeRoot, draft)
            text("Worktree init command", hint: "Runs inside a freshly created worktree before the agent starts.", .initCommand, draft)
            text("Preflight command", hint: "Runs in the worktree when a task reaches review.", .preflightCommand, draft)
        }
        group("Prompts") {
            Text("Each stage already sends a built-in prompt — the task itself, the worktree rules, and for merging the exact git steps. Text you add here is appended at the end as extra instructions: it refines those built-ins, it never replaces them.")
                .font(.caption).foregroundStyle(Theme.textTertiary)
            ForEach(promptStages, id: \.self) { stage in
                VStack(alignment: .leading, spacing: 4) {
                    Text(stageLabel(stage)).font(.caption.weight(.medium)).foregroundStyle(Theme.textSecondary)
                    SeededTextField(initial: draft.stagePrompt(stage), axis: .vertical) { value in
                        edit { $0.with(stage: stage, prompt: value) }
                    }
                }
            }
        }
    }

    private func agentMenu(_ state: TaskSettingsState, _ draft: TaskSettingsDraft) -> some View {
        let wire = draft.value(.defaultAgent).stringValue
        let agents = state.agents ?? []
        let display: String = wire.map { w in agents.first { $0.agentType.rawValue == w }?.name ?? AgentType(rawValue: w)?.displayName ?? w }
            ?? String(localized: "The project's default agent")
        return Menu {
            Button("The project's default agent") { edit { $0.with(agent: nil) } }
            Divider()
            ForEach(agents) { agent in
                Button { edit { $0.with(agent: agent.agentType.rawValue) } } label: { Text(verbatim: agent.name) }
            }
        } label: {
            HStack {
                Text(verbatim: display).foregroundStyle(Theme.textPrimary)
                Spacer()
                Image(systemName: "chevron.up.chevron.down").font(.caption).foregroundStyle(Theme.textTertiary)
            }
            .padding(10)
            .background(Theme.surface, in: RoundedRectangle(cornerRadius: Theme.Radius.sm))
        }
    }

    private func stageLabel(_ stage: String) -> LocalizedStringKey {
        switch stage {
        case "all": "All stages"
        case "work": "Task run"
        case "retry": "Retry run"
        case "return": "Follow-up"
        case "merge": "Merge"
        default: LocalizedStringKey(stage)
        }
    }

    private func group<Content: View>(_ title: LocalizedStringKey, @ViewBuilder _ content: () -> Content) -> some View {
        VStack(alignment: .leading, spacing: 12) {
            Text(title).textCase(.uppercase).font(.caption.weight(.semibold)).foregroundStyle(Theme.textTertiary)
            content()
        }
        .padding(12)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(Theme.bgElevated, in: RoundedRectangle(cornerRadius: Theme.Radius.md, style: .continuous))
    }

    private func toggle(_ label: LocalizedStringKey, hint: LocalizedStringKey, _ key: SettingKey, _ draft: TaskSettingsDraft) -> some View {
        VStack(alignment: .leading, spacing: 2) {
            Toggle(label, isOn: Binding(get: { draft.bool(key) }, set: { v in edit { $0.with(bool: v, for: key) } }))
                .tint(Theme.accent)
            Text(hint).font(.caption).foregroundStyle(Theme.textTertiary)
        }
    }

    private func text(_ label: LocalizedStringKey, hint: LocalizedStringKey, _ key: SettingKey, _ draft: TaskSettingsDraft) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            Text(label).font(.caption.weight(.medium)).foregroundStyle(Theme.textSecondary)
            SeededTextField(initial: draft.string(key)) { value in edit { $0.with(text: value, for: key) } }
            Text(hint).font(.caption).foregroundStyle(Theme.textTertiary)
        }
    }
}

/// A text field holding what is typed (spaces included) and reporting each
/// change; seeded once from `initial` (a rebuilt form seeds it again).
private struct SeededTextField: View {
    let initial: String
    var axis: Axis = .horizontal
    let onChange: (String) -> Void
    @State private var text: String

    init(initial: String, axis: Axis = .horizontal, onChange: @escaping (String) -> Void) {
        self.initial = initial
        self.axis = axis
        self.onChange = onChange
        _text = State(initialValue: initial)
    }

    var body: some View {
        TextField(String(), text: $text, axis: axis)
            .lineLimit(axis == .vertical ? 2...8 : 1...1)
            .textInputAutocapitalization(.never)
            .autocorrectionDisabled()
            .textFieldStyle(.roundedBorder)
            .onChange(of: text) { _, value in onChange(value) }
    }
}

/// One choice of a short list, with a check when picked.
struct TaskRadioRow: View {
    let title: LocalizedStringKey
    let selected: Bool
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            HStack(spacing: 10) {
                Image(systemName: selected ? "largecircle.fill.circle" : "circle")
                    .foregroundStyle(selected ? Theme.accent : Theme.textTertiary)
                Text(title).foregroundStyle(Theme.textPrimary)
                Spacer(minLength: 0)
            }
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityAddTraits(selected ? .isSelected : [])
    }
}
