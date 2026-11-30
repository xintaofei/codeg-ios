import SwiftUI

/// The P3/P4 confirmations' fields (appendix E §E.4): retry / requeue with a
/// note, follow-up with an intent, stop waiting, merge, complete, delete the
/// worktree, and deliver to a pull request. Every field reads and writes the
/// dialog held by ``TaskWrites`` (a rebuilt sheet shows the same form), and
/// every confirm re-reads the task before sending.
struct TaskAcceptFields: View {
    let writes: TaskWrites
    let dialog: TaskDialog

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            switch dialog.kind {
            case .retry, .requeue: restart
            case .followUp: followUp
            case .stopWaiting:
                hint(Text("Settle the task now instead of waiting for its background work; whatever is still running is stopped"))
            case .merge: merge
            case .complete: complete
            case .removeWorktree:
                hint(Text("The worktree directory and its work branch are deleted for good. The task stays on the board, and its conversation moves to the project folder."))
            case .deliverPr: TaskDeliverFields(writes: writes, dialog: dialog)
            case .cancel, .cancelTask, .delete, .schedule: EmptyView()
            }
            if dialog.kind != .deliverPr { TaskDialogFailure(failure: dialog.failure) }
        }
    }

    private func edit(_ transform: @escaping (inout TaskDialog) -> Void) { writes.editDialog(transform) }

    // MARK: Retry, requeue

    @ViewBuilder
    private var restart: some View {
        let retry = dialog.kind == .retry
        hint(Text("Add a note for the agent (optional) — it reaches the prompt of the next run."))
        TextField(retry ? "Optional: what should it do differently? e.g. run pnpm install first"
                        : "Optional: why did you cancel it, and what should change this time?",
                  text: Binding(get: { dialog.note }, set: { v in edit { $0.note = v } }), axis: .vertical)
            .lineLimit(3...8)
            .textFieldStyle(.roundedBorder)
        noteImages
        if dialog.offerSession {
            VStack(alignment: .leading, spacing: 6) {
                Text("Session for the next run").font(.caption.weight(.medium)).foregroundStyle(Theme.textSecondary)
                TaskRadioRow(title: "Continue the canceled session", selected: dialog.continueSession) { edit { $0.continueSession = true } }
                TaskRadioRow(title: "Start over in a new session", selected: !dialog.continueSession) { edit { $0.continueSession = false } }
            }
        }
        if let duplicate = dialog.duplicate {
            Group {
                if let id = duplicate.id {
                    let who = duplicate.title.map { "#\(id) (\($0))" } ?? "#\(id)"
                    Text("\(who) is already active on the same work item — restarting this one would leave two live tasks on it.")
                } else {
                    Text("Another task is already active on the same work item — restarting this one would leave two live tasks on it.")
                }
            }
            .font(.subheadline)
            .foregroundStyle(Theme.danger)
        }
    }

    // MARK: Follow-up

    @ViewBuilder
    private var followUp: some View {
        hint(Text("Pick a scenario and say what you need — the agent picks the task back up in the same session, and the card moves to In progress."))
        Picker("Follow up", selection: Binding(get: { dialog.intent }, set: { v in edit { $0.intent = v } })) {
            ForEach(FollowUpIntent.allCases, id: \.self) { intent in
                Text(intent.label).tag(intent)
            }
        }
        .pickerStyle(.segmented)
        TextField(dialog.intent.placeholder, text: Binding(get: { dialog.text }, set: { v in edit { $0.text = v } }), axis: .vertical)
            .lineLimit(3...10)
            .textFieldStyle(.roundedBorder)
        noteImages
    }

    /// A note's images: shown, removable, and the picker; the confirm waits while they are prepared.
    @ViewBuilder
    private var noteImages: some View {
        if !dialog.images.isEmpty {
            TaskImageStrip(images: dialog.images) { index in writes.removeDialogImage(at: index) }
        }
        HStack(spacing: 10) {
            TaskImagePickerButton(remaining: AttachmentPrep.maxCount - dialog.images.count) { requested, prepare in
                writes.attachDialogImages(requested: requested, prepare: prepare)
            }
            if dialog.preparing > 0 {
                ProgressView().controlSize(.small)
                Text("Preparing images…").font(.caption).foregroundStyle(Theme.textTertiary)
            }
        }
        if dialog.imagesTrimmed {
            Text("Some images were left out: a to-do takes at most 10 images, and what it sends (its saved images included) must stay under the server’s 2 MB request limit.")
                .font(.caption)
                .foregroundStyle(Theme.danger)
        }
    }

    // MARK: Merge, complete

    @ViewBuilder
    private var merge: some View {
        hint(Text("Merge \(dialog.task.workBranch ?? "?") into \(dialog.task.baseBranch ?? "?"). Uncommitted changes in the worktree are committed first."))
        if dialog.anotherMerging {
            Text("Another task of this project is merging right now. This one joins the queue and starts on its own as soon as that one finishes.")
                .font(.subheadline)
                .foregroundStyle(Theme.warning)
        }
        labeled("Extra instructions (optional)") {
            TextField("e.g. prefer this branch's side on any conflict",
                      text: Binding(get: { dialog.instructions }, set: { v in edit { $0.instructions = v } }), axis: .vertical)
                .lineLimit(2...6)
                .textFieldStyle(.roundedBorder)
        }
        Toggle("Let the agent write the commit message", isOn: Binding(get: { dialog.autoMessage }, set: { v in edit { $0.autoMessage = v } }))
            .tint(Theme.accent)
        if !dialog.autoMessage {
            labeled("Commit message") {
                TextField("e.g. feat: add login validation", text: Binding(get: { dialog.message }, set: { v in edit { $0.message = v } }), axis: .vertical)
                    .lineLimit(1...4)
                    .textFieldStyle(.roundedBorder)
            }
        }
        worktreeToggle("Delete worktree after merge", enabled: dialog.seeded)
        TaskWritebackFields(writes: writes, dialog: dialog)
    }

    @ViewBuilder
    private var complete: some View {
        let gone = dialog.task.isWorktreeGone
        hint(gone
             ? Text("This task's worktree has been removed, so there is no merge to run — it is marked as done directly. A work branch that still holds unmerged commits is kept.")
             : Text("This task changed no files, so there is nothing to merge — it is marked as done directly."))
        if !gone { worktreeToggle("Delete the worktree after completing", enabled: dialog.seeded) }
        TaskWritebackFields(writes: writes, dialog: dialog)
    }

    // MARK: Pieces

    private func worktreeToggle(_ label: LocalizedStringKey, enabled: Bool) -> some View {
        HStack {
            Toggle(label, isOn: Binding(get: { dialog.deleteWorktree }, set: { v in edit { $0.answerWorktree(v) } }))
                .tint(Theme.accent)
                .disabled(!enabled)
            if !enabled { ProgressView().controlSize(.small) }
        }
    }

    private func hint(_ text: Text) -> some View {
        text.font(.subheadline).foregroundStyle(Theme.textSecondary)
    }

    private func labeled<Content: View>(_ label: LocalizedStringKey, @ViewBuilder _ content: () -> Content) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            Text(label).font(.caption.weight(.medium)).foregroundStyle(Theme.textSecondary)
            content()
        }
    }
}

/// Why the last confirm didn't go through, beside what was typed.
struct TaskDialogFailure: View {
    let failure: TaskDialog.Failure?

    var body: some View {
        switch failure {
        case .writebackChanged:
            Text("The comment changed elsewhere since you opened this — the latest is shown. Check it, then confirm again.")
                .font(.subheadline).foregroundStyle(Theme.warning)
        case .deliveryChanged:
            Text("Where this delivery goes, or what it commits, changed since you opened it — the latest is shown. Check it, then confirm again.")
                .font(.subheadline).foregroundStyle(Theme.warning)
        case .roundAdvanced:
            Text("The delivery failed and the to-do went back to review as a new round — the latest is shown. Check where it goes, the files and the comment, then confirm again.")
                .font(.subheadline).foregroundStyle(Theme.warning)
        case .failed(let message):
            Text(verbatim: message).font(.subheadline).foregroundStyle(Theme.danger)
        case nil:
            EmptyView()
        }
    }
}

/// A forge-sourced task's thread comment, as an acceptance stores it first:
/// whether it is posted, and each item's reply.
struct TaskWritebackFields: View {
    let writes: TaskWrites
    let dialog: TaskDialog

    var body: some View {
        if let comment = dialog.writeback {
            VStack(alignment: .leading, spacing: 8) {
                Toggle(isOn: Binding(
                    get: { comment.enabled },
                    set: { v in writes.editDialog { $0.writeback = $0.writeback?.with(enabled: v) } }
                )) {
                    comment.numbers.count > 1
                        ? Text("Comment in each issue's thread when the task finishes")
                        : Text("Comment in the item's thread when the task finishes")
                }
                .tint(Theme.accent)
                if comment.enabled {
                    ForEach(comment.numbers, id: \.self) { number in
                        VStack(alignment: .leading, spacing: 4) {
                            Text("Reply for #\(String(number))").font(.caption.weight(.medium)).foregroundStyle(Theme.textSecondary)
                            TextField("Leave blank to post only how the work was delivered.", text: Binding(
                                get: { writes.dialog?.writeback?.drafts[number] ?? comment.drafts[number] ?? "" },
                                set: { v in writes.editDialog { $0.writeback = $0.writeback?.with(draft: v, for: number) } }
                            ), axis: .vertical)
                            .lineLimit(2...8)
                            .textFieldStyle(.roundedBorder)
                        }
                    }
                    Text("Drafted by the agent — check it before it goes public. Codeg adds a line saying how the work was delivered, and the Codeg footer when it is on in the repository settings.")
                        .font(.caption)
                        .foregroundStyle(Theme.textTertiary)
                }
            }
        }
    }
}

/// Delivering a reviewed task: a new pull request (title, draft, the issues
/// it closes), a push back onto a pull request's branch, or into the one this
/// task opened; with what the worktree holds uncommitted (every file, and the
/// commit message), the worktree box and the thread comment.
struct TaskDeliverFields: View {
    let writes: TaskWrites
    let dialog: TaskDialog

    private func edit(_ transform: @escaping (inout TaskDialog) -> Void) { writes.editDialog(transform) }

    private var repo: String {
        dialog.task.sourceMeta?["owner_repo"]?.stringValue ?? dialog.task.delivery?["owner_repo"]?.stringValue
            ?? dialog.remote.remote?.ownerRepo ?? ""
    }

    var body: some View {
        let d = dialog
        let mr = d.mergeRequests
        VStack(alignment: .leading, spacing: 14) {
            description(d, mr: mr)
                .font(.subheadline)
                .foregroundStyle(d.remoteBlocked ? Theme.warning : Theme.textSecondary)
            if let destination = d.destination {
                VStack(alignment: .leading, spacing: 4) {
                    (d.pushBack || d.intoOpen
                        ? (mr ? Text("Merge request") : Text("Pull request"))
                        : Text("Destination"))
                        .font(.caption.weight(.medium)).foregroundStyle(Theme.textSecondary)
                    Text(verbatim: destination)
                        .font(.caption.monospaced())
                        .foregroundStyle(Theme.textPrimary)
                        .textSelection(.enabled)
                }
            }
            if d.opensOne {
                VStack(alignment: .leading, spacing: 6) {
                    (mr ? Text("Merge request title") : Text("Pull request title"))
                        .font(.caption.weight(.medium)).foregroundStyle(Theme.textSecondary)
                    TextField(d.task.title, text: Binding(get: { d.prTitle }, set: { v in edit { $0.prTitle = v } }))
                        .textFieldStyle(.roundedBorder)
                }
                Toggle("Open as a draft", isOn: Binding(get: { d.draft }, set: { v in edit { $0.draft = v } }))
                    .tint(Theme.accent)
            }
            if d.several { closes(d, mr: mr) }
            Toggle(isOn: Binding(get: { d.markDone }, set: { v in edit { $0.markDone = v } })) {
                d.pushBack ? Text("Mark the task as done after pushing") : Text("Mark the task as done after delivering")
            }
            .tint(Theme.accent)
            if d.markDone && !d.task.isWorktreeGone {
                HStack {
                    Toggle(isOn: Binding(get: { d.deleteWorktree }, set: { v in edit { $0.answerWorktree(v) } })) {
                        d.pushBack ? Text("Delete the worktree after pushing") : Text("Delete the worktree after delivering")
                    }
                    .tint(Theme.accent)
                    .disabled(!d.seeded)
                    if !d.seeded { ProgressView().controlSize(.small) }
                }
            }
            if !d.markDone {
                (mr ? Text("The task stays in review. After another round, delivering again pushes to the same merge request.")
                    : Text("The task stays in review. After another round, delivering again pushes to the same pull request."))
                    .font(.caption).foregroundStyle(Theme.textTertiary)
            }
            files(d)
            TaskWritebackFields(writes: writes, dialog: d)
            TaskDialogFailure(failure: d.failure)
        }
    }

    private func description(_ d: TaskDialog, mr: Bool) -> Text {
        let base = d.task.baseBranch ?? ""
        if d.pushBack {
            let number = d.task.sourceMeta?["number"]?.intValue.map(String.init) ?? ""
            let head = d.task.sourceMeta?["head_ref"]?.stringValue ?? ""
            return mr
                ? Text("Pushes this task's commits onto \(head), the source branch of \(repo)!\(number). Nothing new is opened — the review that is already there receives the work.")
                : Text("Pushes this task's commits onto \(head), the head branch of \(repo)#\(number). Nothing new is opened — the review that is already there receives the work.")
        }
        if d.intoOpen {
            let branch = d.task.workBranch ?? ""
            return mr
                ? Text("Pushes the latest commits on \(branch) to \(repo), updating the merge request this task opened.")
                : Text("Pushes the latest commits on \(branch) to \(repo), updating the pull request this task opened.")
        }
        if d.task.sourceKind == "forge_issue" {
            if d.several {
                return mr
                    ? Text("Pushes this task's branch to \(repo) and opens a merge request against \(base). Merging it closes the issues ticked below; the others are only referenced.")
                    : Text("Pushes this task's branch to \(repo) and opens a pull request against \(base). Merging it closes the issues ticked below; the others are only referenced.")
            }
            return mr
                ? Text("Pushes this task's branch to \(repo) and opens a merge request against \(base). The issue is linked automatically, so merging it closes the issue.")
                : Text("Pushes this task's branch to \(repo) and opens a pull request against \(base). The issue is linked automatically, so merging it closes the issue.")
        }
        if d.remoteBlocked {
            switch d.remote {
            case .failed: return Text("Could not read the project's remote. Try again in a moment.")
            case .ready: return Text("This project's origin is not on GitHub, GitLab or Gitea, so there is nowhere to open a pull request.")
            default: return Text("Reading the project's remote…")
            }
        }
        return mr
            ? Text("Pushes this task's branch to \(repo) and opens a merge request against \(base).")
            : Text("Pushes this task's branch to \(repo) and opens a pull request against \(base).")
    }

    /// The issues the pull request closes — editable only on the delivery
    /// that fixes them; otherwise the fixed list, shown.
    private func closes(_ d: TaskDialog, mr: Bool) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            Text("Closes when merged").font(.caption.weight(.medium)).foregroundStyle(Theme.textSecondary)
            ForEach(d.task.numberedSourceItems.compactMap(\.number), id: \.self) { number in
                let item = d.task.numberedSourceItems.first { $0.number == number }
                Toggle(isOn: Binding(
                    get: { d.closes.contains(number) },
                    set: { v in edit { if v { $0.closes.insert(number) } else { $0.closes.remove(number) } } }
                )) {
                    Text(verbatim: "#\(number)" + (item?.title.map { " \($0)" } ?? ""))
                        .lineLimit(1)
                }
                .tint(Theme.accent)
                .disabled(!d.closesEditable)
            }
            Group {
                if d.closesEditable {
                    Text("Untick an issue this work does not resolve — it is referenced instead. The list is fixed once the delivery starts.")
                } else if mr {
                    Text("Fixed at this task's first delivery — to change it, edit the merge request's description on the forge.")
                } else {
                    Text("Fixed at this task's first delivery — to change it, edit the pull request's description on the forge.")
                }
            }
            .font(.caption)
            .foregroundStyle(Theme.textTertiary)
        }
    }

    @ViewBuilder
    private func files(_ d: TaskDialog) -> some View {
        switch d.files {
        case .loading:
            HStack(spacing: 8) {
                ProgressView().controlSize(.small)
                Text("Checking the worktree for uncommitted files…").font(.subheadline).foregroundStyle(Theme.textSecondary)
            }
        case .failed(let message):
            VStack(alignment: .leading, spacing: 6) {
                Text("Couldn't check the worktree for uncommitted files: \(message)")
                    .font(.subheadline).foregroundStyle(Theme.danger)
                Button("Retry") { writes.retryUncommittedFiles() }
                    .disabled(d.sending)
            }
        case .ready(let leftovers) where !leftovers.isEmpty:
            VStack(alignment: .leading, spacing: 8) {
                Text("\(leftovers.count) file(s) still uncommitted in this task's worktree. They are committed to \(d.task.workBranch ?? "") first, then pushed with the rest.")
                    .font(.subheadline).foregroundStyle(Theme.textPrimary)
                // Every file the commit takes, scrollable — Confirm publishes all of them.
                ScrollView {
                    VStack(alignment: .leading, spacing: 3) {
                        ForEach(leftovers) { file in
                            Text(verbatim: "\(file.status)  \(file.file)")
                                .font(.caption.monospaced())
                                .foregroundStyle(Theme.textSecondary)
                                .frame(maxWidth: .infinity, alignment: .leading)
                        }
                    }
                }
                .frame(maxHeight: 180)
                VStack(alignment: .leading, spacing: 6) {
                    Text("Commit message").font(.caption.weight(.medium)).foregroundStyle(Theme.textSecondary)
                    TextField(d.task.title, text: Binding(get: { d.commitMessage }, set: { v in edit { $0.commitMessage = v } }))
                        .textFieldStyle(.roundedBorder)
                }
                Text("To have the agent commit them instead, cancel and send the task back for another round.")
                    .font(.caption).foregroundStyle(Theme.textTertiary)
            }
            .padding(10)
            .background(Theme.textTertiary.opacity(0.08), in: RoundedRectangle(cornerRadius: Theme.Radius.sm))
        default:
            EmptyView()
        }
    }
}

extension FollowUpIntent {
    var label: LocalizedStringKey {
        switch self {
        case .revise: "Rework"
        case .continue: "Keep going"
        case .question: "Ask"
        case .verify: "Double-check"
        }
    }

    var placeholder: LocalizedStringKey {
        switch self {
        case .revise: "What should the agent change? It continues in the same session."
        case .continue: "What's next? The work so far stays as it is."
        case .question: "What do you want to know? The agent answers without touching any file."
        case .verify: "Optional: anything it should look at closely?"
        }
    }
}
