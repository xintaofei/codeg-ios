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
                    .alert(templateAlertTitle(state.templateConfirm), isPresented: Binding(
                        get: { writes.editor?.templateConfirm != nil && !showTemplates },
                        set: { if !$0 { writes.dismissTemplateConfirm() } }
                    ), presenting: state.templateConfirm) { confirm in
                        Button(confirmLabel(confirm), role: .destructive) { writes.confirmTemplateInBackground() }
                        Button("Cancel", role: .cancel) { writes.dismissTemplateConfirm() }
                    } message: { confirm in
                        templateAlertMessage(confirm)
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
                                Text("This description has references or embedded files — edit it on the desktop")
                                    .font(.caption)
                                    .foregroundStyle(Theme.textTertiary)
                            }
                        }
                    }
                    if draft.descriptionEditable {
                        Divider().padding(.leading, 16)
                        images(state)
                    }
                    Divider().padding(.leading, 16)
                    HStack(spacing: 16) {
                        // A template replaces the description, which a locked one never is.
                        if !draft.descriptionLocked {
                            Button {
                                showTemplates = true
                                Task { await writes.loadTemplates() }
                            } label: {
                                Label("Templates", systemImage: "doc.on.doc")
                            }
                        }
                        Button {
                            Task { await writes.saveTemplate() }
                        } label: {
                            Label("Save as template", systemImage: "square.and.arrow.down")
                        }
                        .disabled(state.templateBusy || state.preparingImages > 0 || writes.writable != .supported)
                        if state.templateBusy { ProgressView().controlSize(.small) }
                        Spacer()
                    }
                    .font(.subheadline)
                    .tint(Theme.accent)
                    .padding(.horizontal, 16)
                    .padding(.vertical, 12)
                    if let error = state.templateError {
                        Text(verbatim: error)
                            .font(.caption)
                            .foregroundStyle(Theme.danger)
                            .padding(.horizontal, 16)
                            .padding(.bottom, 10)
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
                    // Images still being prepared would land after the rebuild.
                    .disabled(state.saving || state.preparingImages > 0)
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
        if !state.draft.pendingImages.isEmpty {
            VStack(alignment: .leading, spacing: 8) {
                Text("The description now holds references or embedded files, so it is edited on the desktop — the images you picked here were not added. Discard them to save your other changes.")
                    .font(.subheadline)
                    .foregroundStyle(Theme.textPrimary)
                TaskImageStrip(images: state.draft.pendingImages)
                Button("Discard these images", role: .destructive) {
                    writes.updateDraft { $0.discardingPendingImages() }
                }
                .disabled(state.saving)
            }
            .padding(12)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(Theme.warning.opacity(0.14), in: RoundedRectangle(cornerRadius: Theme.Radius.md))
        }
        if state.draft.imagesToReview {
            VStack(alignment: .leading, spacing: 8) {
                Text("Images were changed here and elsewhere; both changes are combined below. Check them before saving.")
                    .font(.subheadline)
                    .foregroundStyle(Theme.textPrimary)
                TaskImageStrip(images: state.draft.images)
                Button("Looks right") { writes.updateDraft { $0.imagesReviewed() } }
                    .buttonStyle(.bordered)
                    .disabled(state.saving)
            }
            .padding(12)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(Theme.warning.opacity(0.14), in: RoundedRectangle(cornerRadius: Theme.Radius.md))
        }
        if let problem = state.problem {
            Text(problem.text)
                .font(.subheadline)
                .foregroundStyle(Theme.danger)
        }
    }

    /// The description's images: the stored ones, then any picked here.
    private func images(_ state: TaskEditorState) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            if !state.draft.images.isEmpty {
                TaskImageStrip(images: state.draft.images) { index in
                    writes.updateDraft { draft in
                        var images = draft.images
                        if images.indices.contains(index) { images.remove(at: index) }
                        return draft.with(images: images)
                    }
                }
            }
            HStack(spacing: 10) {
                TaskImagePickerButton(remaining: AttachmentPrep.maxCount - state.draft.images.count) { requested, prepare in
                    writes.attachEditorImages(requested: requested, prepare: prepare)
                }
                if state.preparingImages > 0 {
                    ProgressView().controlSize(.small)
                    Text("Preparing images…").font(.caption).foregroundStyle(Theme.textTertiary)
                }
            }
            if state.imagesTrimmed {
                Text("Some images were left out: a to-do takes at most 10 images, and what it sends (its saved images included) must stay under the server’s 2 MB request limit.")
                    .font(.caption)
                    .foregroundStyle(Theme.danger)
            }
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 12)
    }

    private func templateAlertTitle(_ confirm: TemplateConfirm?) -> LocalizedStringKey {
        if case .overwrite = confirm { return "Replace template?" }
        return "Delete template?"
    }

    private func confirmLabel(_ confirm: TemplateConfirm) -> LocalizedStringKey {
        if case .overwrite = confirm { return "Replace" }
        return "Delete"
    }

    private func templateAlertMessage(_ confirm: TemplateConfirm) -> Text {
        switch confirm {
        case .overwrite(let t):
            Text("A template named “\(t.name)” already exists. Saving replaces it with this to-do's title and description.")
        case .delete(let t):
            Text("“\(t.name)” will be deleted. To-dos already made from it are not affected.")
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
        case .imagesToReview: "Images were changed here and elsewhere; both changes are combined below. Check them before saving."
        case .imagesPending: "The description now holds references or embedded files, so it is edited on the desktop — the images you picked here were not added. Discard them to save your other changes."
        case .imagesPreparing: "Preparing images…"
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
                            .swipeActions {
                                Button("Delete template", systemImage: "trash", role: .destructive) {
                                    writes.requestDeleteTemplate(template)
                                }
                            }
                            .contextMenu {
                                Button("Delete template", systemImage: "trash", role: .destructive) {
                                    writes.requestDeleteTemplate(template)
                                }
                            }
                        }
                    }
                } else {
                    LoadingView(label: "Loading…")
                }
            }
            .navigationTitle("Templates")
            .navigationBarTitleDisplayMode(.inline)
            // Asked here while the list is up (the editor asks once it is closed).
            .alert("Delete template?", isPresented: Binding(
                get: { if case .delete = writes.editor?.templateConfirm { true } else { false } },
                set: { if !$0 { writes.dismissTemplateConfirm() } }
            ), presenting: writes.editor?.templateConfirm) { confirm in
                Button("Delete", role: .destructive) { writes.confirmTemplateInBackground() }
                Button("Cancel", role: .cancel) { writes.dismissTemplateConfirm() }
            } message: { confirm in
                Text("“\(confirm.template.name)” will be deleted. To-dos already made from it are not affected.")
            }
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button("Cancel") { dismiss() } }
            }
        }
    }
}
