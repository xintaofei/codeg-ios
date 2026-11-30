import SwiftUI

extension View {
    /// Present `writes`' confirmation (cancel, delete, schedule) and its editor.
    /// Both close when the selected server changes.
    func taskWriteSheets(_ writes: TaskWrites, folders: [FolderDetail]) -> some View {
        modifier(TaskWriteSheets(writes: writes, folders: folders))
    }
}

private struct TaskWriteSheets: ViewModifier {
    let writes: TaskWrites
    let folders: [FolderDetail]
    @Environment(ServerCapabilities.self) private var capabilities

    func body(content: Content) -> some View {
        content
            .sheet(item: Binding(get: { writes.dialog }, set: { if $0 == nil { writes.dismissDialog() } })) { dialog in
                TaskDialogSheet(writes: writes, dialog: dialog)
                    .presentationDetents([.medium, .large])
                    .interactiveDismissDisabled(dialog.sending)
            }
            .sheet(item: Binding(get: { writes.editor.map(EditorToken.init) }, set: { if $0 == nil { writes.dismissEditor() } })) { _ in
                TaskEditorView(writes: writes, fallbackFolders: folders)
                    .interactiveDismissDisabled(writes.editor?.saving == true)
            }
            .onChange(of: capabilities.ticket()) { _, _ in writes.readingChanged() }
            .onChange(of: capabilities.isChecking) { _, _ in writes.readingChanged() }
    }

    /// The editor sheet's identity: the editor itself, not its every keystroke.
    private struct EditorToken: Identifiable {
        let id: Int
        init(_ state: TaskEditorState) { id = state.id }
    }
}

/// Cancel / delete / schedule, each asking about the row as shown.
private struct TaskDialogSheet: View {
    let writes: TaskWrites
    let dialog: TaskDialog
    @Environment(ServerCapabilities.self) private var capabilities

    /// The open dialog as it is now (the sheet's `dialog` is the one it opened on).
    private var current: TaskDialog { writes.dialog?.id == dialog.id ? (writes.dialog ?? dialog) : dialog }

    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(alignment: .leading, spacing: 16) {
                    // While the version is unconfirmed the confirm waits; what
                    // was typed here stays.
                    ServerVersionNotice(capabilities: capabilities, scope: .all, retry: { Task { await writes.retryVersionCheck() } })
                    content
                }
                .padding(Theme.Layout.screenHMargin)
                .disabled(current.sending)
            }
            .scrollContentBackground(.hidden)
            .background(CodegBackground())
            .navigationTitle(title)
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button(dialog.kind == .cancel || dialog.kind == .cancelTask ? "Never mind" : "Cancel") {
                        writes.dismissDialog()
                    }
                    .disabled(current.sending)
                }
                ToolbarItem(placement: .confirmationAction) {
                    if current.sending {
                        ProgressView()
                    } else {
                        Button(role: dialog.kind == .schedule ? nil : .destructive) {
                            Task { await writes.confirmDialog() }
                        } label: {
                            Text(confirmLabel).fontWeight(.semibold)
                        }
                        .disabled(!writes.canConfirmDialog)
                    }
                }
            }
        }
    }

    private var title: LocalizedStringKey {
        switch dialog.kind {
        case .cancel, .cancelTask: "Cancel task?"
        case .delete: "Delete to-do?"
        case .schedule: "Schedule start"
        }
    }

    private var confirmLabel: LocalizedStringKey {
        switch dialog.kind {
        case .cancel, .cancelTask: "Cancel task"
        case .delete: "Delete"
        case .schedule: "Save"
        }
    }

    @ViewBuilder
    private var content: some View {
        switch dialog.kind {
        case .cancel, .cancelTask:
            Text("The task moves to Canceled, and you can requeue it later.")
                .font(.subheadline)
                .foregroundStyle(Theme.textSecondary)
            VStack(alignment: .leading, spacing: 6) {
                Text("Reason (optional)").font(.caption.weight(.medium)).foregroundStyle(Theme.textSecondary)
                TextField("e.g. wrong approach — I'll rewrite the description", text: Binding(
                    get: { current.reason },
                    set: { value in writes.editDialog { $0.reason = value } }
                ), axis: .vertical)
                .lineLimit(2...5)
                .textFieldStyle(.roundedBorder)
            }
            if !dialog.task.isWorktreeGone {
                worktreeToggle("Also delete its worktree and work branch")
            }
        case .delete:
            Text("“\(dialog.task.title)” will be removed from the board. An active run is canceled first.")
                .font(.subheadline)
                .foregroundStyle(Theme.textSecondary)
            if !dialog.task.isWorktreeGone {
                worktreeToggle("Also delete its worktree")
            }
        case .schedule:
            TaskScheduleFields(writes: writes, dialog: current)
        }
    }

    private func worktreeToggle(_ label: LocalizedStringKey) -> some View {
        Toggle(label, isOn: Binding(
            get: { current.deleteWorktree },
            set: { value in writes.editDialog { $0.deleteWorktree = value } }
        ))
        .tint(Theme.accent)
    }
}

/// The planned start: a date and time, quick picks, or none.
private struct TaskScheduleFields: View {
    let writes: TaskWrites
    let dialog: TaskDialog

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            Text("The to-do stays in To do and starts on its own at the time you pick. The folder's concurrency limit still applies.")
                .font(.subheadline)
                .foregroundStyle(Theme.textSecondary)
            HStack(spacing: 8) {
                quick("In 1 hour") { Date().addingTimeInterval(3600) }
                quick("In 3 hours") { Date().addingTimeInterval(3 * 3600) }
                quick("Tomorrow 9:00") {
                    let calendar = Calendar.current
                    let tomorrow = calendar.date(byAdding: .day, value: 1, to: Date()) ?? Date()
                    return calendar.date(bySettingHour: 9, minute: 0, second: 0, of: tomorrow) ?? tomorrow
                }
            }
            if let at = dialog.scheduledAt {
                DatePicker("Start at", selection: Binding(
                    get: { at },
                    set: { value in writes.editDialog { $0.scheduledAt = value } }
                ))
                .tint(Theme.accent)
                if at < Date() {
                    Text("That time has passed — the to-do starts as soon as you save.")
                        .font(.caption)
                        .foregroundStyle(Theme.warning)
                }
                Button("Clear schedule", role: .destructive) {
                    writes.editDialog { $0.scheduledAt = nil }
                }
            } else {
                Text("Not scheduled").font(.subheadline).foregroundStyle(Theme.textTertiary)
                Button("Pick a time") {
                    writes.editDialog { $0.scheduledAt = Date().addingTimeInterval(3600) }
                }
            }
        }
    }

    private func quick(_ label: LocalizedStringKey, _ date: @escaping () -> Date) -> some View {
        Button(label) { writes.editDialog { $0.scheduledAt = date() } }
            .buttonStyle(.bordered)
            .controlSize(.small)
    }
}
