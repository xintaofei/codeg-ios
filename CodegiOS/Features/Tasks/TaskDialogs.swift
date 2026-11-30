import SwiftUI

extension View {
    /// Present `writes`' confirmations (every board action that asks), its
    /// bulk confirmations and its editor.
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
            .alert(bulkTitle, isPresented: Binding(
                // Hidden while it sends (the alert's own dismissal can't drop it then).
                get: { writes.bulk?.sending == false },
                set: { if !$0 { writes.dismissBulk() } }
            ), presenting: writes.bulk) { bulk in
                Button(bulk.kind == .archiveAll ? "Archive all" : "Start all") { writes.confirmBulkInBackground() }
                Button("Cancel", role: .cancel) { writes.dismissBulk() }
            } message: { bulk in
                bulk.kind == .archiveAll
                    ? Text("Archived to-dos leave the board; show them with the Show archived filter. One that changed elsewhere since is left as it is.")
                    : Text("Each starts as soon as its project's concurrency limit allows. A to-do planned for later keeps its time, and one added elsewhere since stops this.")
            }
            .sheet(item: Binding(get: { writes.editor.map(EditorToken.init) }, set: { if $0 == nil { writes.dismissEditor() } })) { _ in
                TaskEditorView(writes: writes, fallbackFolders: folders)
                    .interactiveDismissDisabled(writes.editor?.saving == true)
            }
            .onChange(of: capabilities.ticket()) { _, _ in writes.readingChanged() }
            .onChange(of: capabilities.isChecking) { _, _ in writes.readingChanged() }
    }

    private var bulkTitle: Text {
        guard let bulk = writes.bulk else { return Text(verbatim: "") }
        return bulk.kind == .archiveAll
            ? Text("Archive \(bulk.tasks.count) finished to-do(s)?")
            : Text("Start \(bulk.tasks.count) to-do(s)?")
    }

    /// The editor sheet's identity: the editor itself, not its every keystroke.
    private struct EditorToken: Identifiable {
        let id: Int
        init(_ state: TaskEditorState) { id = state.id }
    }
}

/// Every board confirmation, each asking about the row as shown.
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
                        Button(role: [.cancel, .cancelTask, .delete, .removeWorktree].contains(dialog.kind) ? .destructive : nil) {
                            Task { await writes.confirmDialog() }
                        } label: {
                            confirmLabel.fontWeight(.semibold)
                        }
                        .disabled(!writes.canConfirmDialog)
                    }
                }
            }
        }
    }

    private var title: Text {
        let d = current
        switch d.kind {
        case .cancel, .cancelTask: return Text("Cancel task?")
        case .delete: return Text("Delete to-do?")
        case .schedule: return Text("Schedule start")
        case .retry: return Text("Retry task")
        case .requeue: return Text("Requeue task")
        case .followUp: return Text("Follow up")
        case .stopWaiting: return Text("Stop waiting?")
        case .merge: return Text("Merge task")
        case .complete: return Text("Complete task")
        case .removeWorktree: return Text("Delete worktree?")
        case .deliverPr:
            let mr = d.mergeRequests
            if d.pushBack { return mr ? Text("Deliver back to the merge request") : Text("Deliver back to the pull request") }
            if d.intoOpen { return mr ? Text("Update the merge request") : Text("Update the pull request") }
            return mr ? Text("Deliver as a merge request") : Text("Deliver as a pull request")
        }
    }

    private var confirmLabel: Text {
        let d = current
        switch d.kind {
        case .cancel, .cancelTask: return Text("Cancel task")
        case .delete: return Text("Delete")
        case .schedule: return Text("Save")
        case .retry: return d.duplicate != nil ? Text("Restart anyway") : Text("Retry")
        case .requeue: return d.duplicate != nil ? Text("Restart anyway") : Text("Requeue")
        case .followUp: return Text("Send")
        case .stopWaiting: return Text("Stop waiting")
        case .merge: return d.anotherMerging ? Text("Add to merge queue") : Text("Merge")
        case .complete: return Text("Complete")
        case .removeWorktree: return Text("Delete worktree")
        case .deliverPr:
            if d.commits { return d.opensOne ? Text("Commit, push and open") : Text("Commit and push") }
            return d.opensOne ? Text("Push and open") : Text("Push")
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
        default:
            TaskAcceptFields(writes: writes, dialog: current)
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
