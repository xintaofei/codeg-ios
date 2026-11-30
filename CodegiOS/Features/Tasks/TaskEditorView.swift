import SwiftUI

/// The new / edit to-do sheet (appendix E §E.2.2): title, description,
/// project, base branch, agent and templates. Every field reads and writes
/// the draft held by ``TaskWrites`` — what shows is exactly what a save sends,
/// a rebuilt sheet shows the same draft, and nothing can be typed while a
/// save or a reload is out.
struct TaskEditorView: View {
    let writes: TaskWrites
    /// The board's project list, until the editor's own fresh list arrives.
    let fallbackFolders: [FolderDetail]

    @State private var showTemplates = false
    @Environment(ServerCapabilities.self) private var capabilities

    var body: some View {
        NavigationStack {
            if let state = writes.editor {
                form(state)
                    .navigationTitle(state.draft.isEdit ? "Edit to-do" : "New to-do")
                    .navigationBarTitleDisplayMode(.inline)
                    .toolbar { toolbar(state) }
                    .sheet(isPresented: $showTemplates) {
                        TaskTemplatePicker(writes: writes)
                            .presentationDetents([.medium, .large])
                    }
            }
        }
    }

    @ToolbarContentBuilder
    private func toolbar(_ state: TaskEditorState) -> some ToolbarContent {
        ToolbarItem(placement: .cancellationAction) {
            Button("Cancel") { writes.dismissEditor() }
                .disabled(state.saving)
        }
        ToolbarItem(placement: .confirmationAction) {
            if state.saving {
                ProgressView()
            } else {
                Button {
                    Task { await writes.saveEditor() }
                } label: {
                    Text("Save").fontWeight(.semibold)
                }
                .disabled(!writes.canSaveEditor)
            }
        }
    }

    private func binding<T>(_ get: @escaping (TaskDraft) -> T, _ set: @escaping (TaskDraft, T) -> TaskDraft) -> Binding<T> {
        Binding(
            get: { writes.editor.map { get($0.draft) } ?? get(TaskDraft.forNew(folderID: nil)) },
            set: { value in writes.updateDraft { set($0, value) } }
        )
    }

    private func form(_ state: TaskEditorState) -> some View {
        let draft = state.draft
        let folders = state.folders ?? projectFolders(fallbackFolders)
        return ScrollView {
            VStack(alignment: .leading, spacing: Theme.Layout.sectionSpacing) {
                notices(state)

                EditorSection(title: "Title") {
                    FieldRow(label: "Title") {
                        TextField("What needs to be done?", text: binding({ $0.title }, { $0.with(title: $1) }))
                    }
                }

                EditorSection(title: "Description") {
                    FieldRow(label: "Description") {
                        if draft.descriptionEditable {
                            TextField("Describe the task for the agent",
                                      text: binding({ $0.description }, { $0.with(description: $1) }),
                                      axis: .vertical)
                            .lineLimit(4...14)
                        } else {
                            VStack(alignment: .leading, spacing: 6) {
                                Text(verbatim: draft.description.isEmpty ? "—" : draft.description)
                                    .foregroundStyle(Theme.textSecondary)
                                Text("This description has attachments or references — edit it on the desktop")
                                    .font(.caption)
                                    .foregroundStyle(Theme.textTertiary)
                            }
                        }
                    }
                    // A template replaces the description, which a locked one never is.
                    if !draft.descriptionLocked {
                        Divider().padding(.leading, 16)
                        Button {
                            showTemplates = true
                            Task { await writes.loadTemplates() }
                        } label: {
                            Label("Templates", systemImage: "doc.on.doc")
                                .frame(maxWidth: .infinity, alignment: .leading)
                                .padding(.horizontal, 16)
                                .padding(.vertical, 12)
                        }
                        .tint(Theme.accent)
                    }
                }

                EditorSection(title: "Project") {
                    FieldRow(label: "Project") {
                        if draft.folderEditable {
                            SelectBox(display: folders.first { $0.id == draft.folderID }?.name ?? "",
                                      placeholder: "Select a folder") {
                                Picker("Project", selection: binding({ $0.folderID ?? -1 }, { $0.with(folderID: $1) })) {
                                    ForEach(folders) { folder in
                                        Text(verbatim: folder.name).tag(folder.id)
                                    }
                                }
                                .pickerStyle(.inline)
                            }
                        } else {
                            VStack(alignment: .leading, spacing: 6) {
                                Text(verbatim: folders.first { $0.id == draft.folderID }?.name ?? (draft.folderID.map { "#\($0)" } ?? "—"))
                                Text("A to-do that already ran, or came from a forge item, stays in its project")
                                    .font(.caption)
                                    .foregroundStyle(Theme.textTertiary)
                            }
                        }
                    }
                    Divider().padding(.leading, 16)
                    FieldRow(label: "Base branch") {
                        if draft.baseBranchEditable {
                            TextField("Current branch when the task starts",
                                      text: binding({ $0.baseBranch }, { $0.with(baseBranch: $1) }))
                                .textInputAutocapitalization(.never)
                                .autocorrectionDisabled()
                        } else {
                            VStack(alignment: .leading, spacing: 6) {
                                Text(verbatim: draft.baseBranch.isEmpty ? "—" : draft.baseBranch)
                                Text("The branch is recorded once the to-do has a worktree")
                                    .font(.caption)
                                    .foregroundStyle(Theme.textTertiary)
                            }
                        }
                    }
                }

                EditorSection(title: "Agent", footer: "A picked agent runs with its own defaults; set its mode and options on the desktop.") {
                    FieldRow(label: "Agent") {
                        if draft.agentLocked(replacesConversation: state.replacesConversation) {
                            VStack(alignment: .leading, spacing: 6) {
                                Text(verbatim: draft.original?.agent?.label ?? draft.original?.agentType ?? "—")
                                Text("Agent is fixed: this to-do already has a conversation")
                                    .font(.caption)
                                    .foregroundStyle(Theme.textTertiary)
                            }
                        } else {
                            agentPicker(state)
                        }
                    }
                }
            }
            .padding(.horizontal, Theme.Layout.screenHMargin)
            .padding(.vertical, 12)
            .disabled(state.saving)
        }
        .scrollContentBackground(.hidden)
        .background(CodegBackground())
    }

    @ViewBuilder
    private func notices(_ state: TaskEditorState) -> some View {
        // The draft waits as typed; Retry brings Save back once the version is.
        ServerVersionNotice(capabilities: capabilities, scope: .all, retry: { Task { await writes.retryVersionCheck() } })
        if state.conflict {
            VStack(alignment: .leading, spacing: 8) {
                Text("This to-do changed elsewhere since you opened it. Your edits are kept — reload to apply them over the latest version.")
                    .font(.subheadline)
                    .foregroundStyle(Theme.textPrimary)
                Button("Reload") { Task { await writes.reloadEditor() } }
                    .buttonStyle(.borderedProminent)
                    .tint(Theme.accent)
                    .disabled(state.saving)
            }
            .padding(12)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(Theme.warning.opacity(0.14), in: RoundedRectangle(cornerRadius: Theme.Radius.md))
        } else if let error = state.errorText {
            Text(verbatim: error)
                .font(.subheadline)
                .foregroundStyle(Theme.danger)
        }
        if state.draft.projectChangedElsewhere {
            Text("This to-do moved to another project elsewhere — check its base branch and agent against that project.")
                .font(.subheadline)
                .foregroundStyle(Theme.warning)
        }
        if let problem = state.problem {
            Text(problem.text)
                .font(.subheadline)
                .foregroundStyle(Theme.danger)
        }
    }

    /// Untouched (as saved) / inherit / one of the enabled agents.
    private func agentPicker(_ state: TaskEditorState) -> some View {
        let draft = state.draft
        let agents = state.agents ?? []
        let display: String = switch draft.agent {
        // English keys: `SelectBox` looks a display string up in the catalog.
        case .untouched: draft.isEdit ? "As saved with this to-do" : "Inherit project settings"
        case .inherit: "Inherit project settings"
        case .agent(_, let label): label
        }
        return SelectBox(display: display) {
            if draft.isEdit {
                Button("As saved with this to-do") { writes.updateDraft { var d = $0; d.agent = .untouched; d.touched.remove(.agent); return d } }
            }
            Button("Inherit project settings") { writes.updateDraft { $0.with(agent: .inherit) } }
            Divider()
            ForEach(agents) { agent in
                Button {
                    writes.updateDraft { $0.with(agent: .agent(wire: agent.agentType.rawValue, label: agent.name)) }
                } label: {
                    Text(verbatim: agent.name)
                }
            }
        }
    }
}

extension DraftProblem {
    var text: LocalizedStringKey {
        switch self {
        case .title: "Title is required"
        case .description: "Task description is required"
        case .folder: "Select a folder"
        case .folderGone: "This project is no longer on the server — pick another"
        }
    }
}

/// The saved templates; applying one brings its title and description only.
private struct TaskTemplatePicker: View {
    let writes: TaskWrites
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        NavigationStack {
            Group {
                if let templates = writes.editor?.templates {
                    if templates.isEmpty {
                        EmptyStateView(icon: "doc.on.doc", title: "Templates", message: "No templates yet.")
                    } else {
                        List(templates) { template in
                            Button {
                                writes.applyTemplate(template)
                                dismiss()
                            } label: {
                                VStack(alignment: .leading, spacing: 3) {
                                    Text(verbatim: template.name).font(.body.weight(.medium))
                                    if !template.title.isEmpty {
                                        Text(verbatim: template.title).font(.caption).foregroundStyle(Theme.textSecondary)
                                    }
                                }
                            }
                            .tint(Theme.textPrimary)
                        }
                    }
                } else {
                    LoadingView(label: "Loading…")
                }
            }
            .navigationTitle("Templates")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button("Cancel") { dismiss() } }
            }
        }
    }
}
