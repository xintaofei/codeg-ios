import SwiftUI

/// "Create to-do from message" as the session screen publishes it to the
/// messages deep inside the memoized transcript: absent unless the server's
/// board is confirmed writable (desktop `TaskFromMessageHost`).
struct TranscriptCreateTaskAction: Equatable {
    /// Open the to-do editor on a message's text.
    let request: (String) -> Void

    /// Every instance does the same thing (it reaches the same screen).
    static func == (lhs: Self, rhs: Self) -> Bool { true }
}

private struct TranscriptCreateTaskKey: EnvironmentKey {
    static let defaultValue: TranscriptCreateTaskAction? = nil
}

extension EnvironmentValues {
    var transcriptCreateTask: TranscriptCreateTaskAction? {
        get { self[TranscriptCreateTaskKey.self] }
        set { self[TranscriptCreateTaskKey.self] = newValue }
    }
}

/// "Create to-do from message" in a message's long-press menu.
struct CreateTaskMenuItem: View {
    let text: String
    @Environment(\.transcriptCreateTask) private var createTask

    var body: some View {
        if let createTask, !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            Button {
                createTask.request(text)
            } label: {
                Label("Create to-do from message", systemImage: "checklist")
            }
        }
    }
}

/// The same, in a settled reply's footer.
struct CreateTaskReplyButton: View {
    let text: String
    @Environment(\.transcriptCreateTask) private var createTask

    var body: some View {
        if let createTask, !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            Button {
                createTask.request(text)
            } label: {
                Image(systemName: "checklist")
                    .font(.system(size: 10, weight: .semibold))
                    .foregroundStyle(Theme.textTertiary)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityLabel("Create to-do from message")
        }
    }
}

/// What the session screen adds for making a to-do from a message: the action
/// the transcript reads, and the to-do editor over the conversation — filed
/// under the conversation's project (a worktree's under its project).
struct TaskFromMessageChrome: ViewModifier {
    /// The conversation's folder, as the screen has it now.
    let folderID: () -> Int?
    private let capabilities: ServerCapabilities?
    /// Held for the screen's life; nil where the host has no board (no
    /// capabilities or rows in its environment) — fixed per host, so the
    /// content's identity never flips.
    @State private var writes: TaskWrites?

    init(capabilities: ServerCapabilities?, store: WorkTaskStore?, folderID: @escaping () -> Int?) {
        self.capabilities = capabilities
        self.folderID = folderID
        _writes = State(initialValue: capabilities.flatMap { caps in store.map { TaskWrites(capabilities: caps, store: $0) } })
    }

    private var action: TranscriptCreateTaskAction? {
        guard let writes, capabilities?.state(.workTasks) == .supported else { return nil }
        let folderID = folderID
        return TranscriptCreateTaskAction { text in writes.openFromMessage(text, conversationFolderID: folderID()) }
    }

    func body(content: Content) -> some View {
        if let writes {
            content
                .environment(\.transcriptCreateTask, action)
                .taskWriteSheets(writes, folders: [])
                .taskNotices(writes)
        } else {
            content
        }
    }
}
