import SwiftUI
import UIKit

// MARK: - Ask action (environment)

/// "Ask about this" as the session screen publishes it to the messages deep
/// inside the memoized transcript: absent unless the server has ask
/// conversations (codeg 0.49, closed in place by its 501) and this is a
/// conversation of its own to ask from.
struct TranscriptAskAction: Equatable {
    /// Open the selection sheet on a message's text.
    let request: (String) -> Void

    /// Every instance does the same thing (it reaches the same screen).
    static func == (lhs: Self, rhs: Self) -> Bool { true }
}

private struct TranscriptAskKey: EnvironmentKey {
    static let defaultValue: TranscriptAskAction? = nil
}

extension EnvironmentValues {
    var transcriptAsk: TranscriptAskAction? {
        get { self[TranscriptAskKey.self] }
        set { self[TranscriptAskKey.self] = newValue }
    }
}

/// "Ask about this" in a settled reply's footer, beside Copy and Fork.
struct AskReplyButton: View {
    let text: String
    @Environment(\.transcriptAsk) private var ask

    var body: some View {
        if let ask, !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            Button {
                ask.request(text)
            } label: {
                Image(systemName: "questionmark.bubble")
                    .font(.system(size: 10, weight: .semibold))
                    .foregroundStyle(Theme.textTertiary)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityLabel("Ask about this")
        }
    }
}

/// "Ask about this" in a message's long-press menu.
struct AskMenuItem: View {
    let text: String
    @Environment(\.transcriptAsk) private var ask

    var body: some View {
        if let ask, !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            Button {
                ask.request(text)
            } label: {
                Label("Ask about this", systemImage: "questionmark.bubble")
            }
        }
    }
}

// MARK: - Selection sheet

/// The text an ask is about, picked before the question is written: the
/// message in a read-only, selectable text view, all of it selected to start
/// with. The selection's own menu has "Ask" (beside Copy), as does the button
/// below — SwiftUI's selectable text can't take an item of the app's own.
struct AskSelectionTarget: Identifiable, Equatable {
    let id = UUID()
    let text: String
    let conversationID: Int?
}

struct AskSelectionSheet: View {
    let target: AskSelectionTarget
    /// Called with the passage to ask about.
    let onAsk: (String) -> Void
    @Environment(\.dismiss) private var dismiss
    @State private var selection: String

    init(target: AskSelectionTarget, onAsk: @escaping (String) -> Void) {
        self.target = target
        self.onAsk = onAsk
        _selection = State(initialValue: target.text)
    }

    /// The selected passage, or the whole message when nothing is selected.
    private var passage: String {
        selection.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? target.text : selection
    }

    var body: some View {
        NavigationStack {
            VStack(alignment: .leading, spacing: 10) {
                Text("Select the part you're asking about")
                    .font(.footnote)
                    .foregroundStyle(Theme.textSecondary)
                SelectableTextView(text: target.text, selection: $selection) { picked in
                    ask(picked)
                }
                .background(Color.primary.opacity(0.05),
                            in: RoundedRectangle(cornerRadius: Theme.Radius.md, style: .continuous))
            }
            .padding(16)
            .background(CodegBackground())
            .navigationTitle("Ask about this")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Cancel") { dismiss() }
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button("Ask") { ask(passage) }
                }
            }
        }
        .presentationDetents([.medium, .large])
    }

    private func ask(_ text: String) {
        let picked = text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? target.text : text
        onAsk(picked)
        dismiss()
    }
}

/// A read-only `UITextView` whose selection is reported back, with "Ask" in
/// the selection's edit menu.
private struct SelectableTextView: UIViewRepresentable {
    let text: String
    @Binding var selection: String
    let onAsk: (String) -> Void

    func makeCoordinator() -> Coordinator { Coordinator(self) }

    func makeUIView(context: Context) -> UITextView {
        let view = UITextView()
        view.isEditable = false
        view.isSelectable = true
        view.backgroundColor = .clear
        view.font = UIFont.preferredFont(forTextStyle: .body)
        view.adjustsFontForContentSizeCategory = true
        view.textColor = .label
        view.textContainerInset = UIEdgeInsets(top: 12, left: 8, bottom: 12, right: 8)
        view.text = text
        view.delegate = context.coordinator
        // All of it to start with; the user narrows it down.
        DispatchQueue.main.async {
            view.becomeFirstResponder()
            view.selectedRange = NSRange(location: 0, length: (view.text as NSString).length)
        }
        return view
    }

    func updateUIView(_ view: UITextView, context: Context) {
        context.coordinator.parent = self
        if view.text != text { view.text = text }
    }

    final class Coordinator: NSObject, UITextViewDelegate {
        var parent: SelectableTextView

        init(_ parent: SelectableTextView) { self.parent = parent }

        func textViewDidChangeSelection(_ textView: UITextView) {
            parent.selection = Self.selectedText(of: textView)
        }

        func textView(_ textView: UITextView, editMenuForTextIn range: NSRange,
                      suggestedActions: [UIMenuElement]) -> UIMenu? {
            let ask = UIAction(title: String(localized: "Ask"),
                               image: UIImage(systemName: "questionmark.bubble")) { [weak self, weak textView] _ in
                guard let self, let textView else { return }
                self.parent.onAsk(Self.selectedText(of: textView))
            }
            return UIMenu(children: [ask] + suggestedActions)
        }

        private static func selectedText(of textView: UITextView) -> String {
            let range = textView.selectedRange
            guard range.location != NSNotFound, range.length > 0 else { return "" }
            return (textView.text as NSString).substring(with: range)
        }
    }
}

// MARK: - Session Details: the ask list

/// "Ask conversations" in Session Details (desktop `askConversations`): the
/// asks filed under this conversation, newest first; a row opens one. Read
/// when the sheet opens, bound to the server and conversation it was read
/// for — a late answer for another is dropped. Codeg's 501 closes the section
/// for this server; a bare proxy 501 is an ordinary failure.
struct AskConversationsSection: View {
    let client: CodegClient
    let conversationID: Int
    /// Close the sheet and open a conversation.
    let open: (Int) -> Void
    @Environment(ServerCapabilities.self) private var capabilities: ServerCapabilities?
    @State private var rows: [ConversationSummary]?
    @State private var failure: String?

    private var loadKey: String {
        "\(capabilities?.identityEpoch ?? -1)|\(client.baseURL.absoluteString)|\(conversationID)"
    }

    var body: some View {
        if capabilities?.shows(.askConversations) == true {
            VStack(alignment: .leading, spacing: 8) {
                HStack {
                    Text("Ask conversations")
                        .font(.subheadline.weight(.semibold))
                        .foregroundStyle(Theme.textPrimary)
                    if let rows {
                        Text(verbatim: "(\(rows.count))")
                            .font(.subheadline)
                            .foregroundStyle(Theme.textTertiary)
                    }
                    Spacer(minLength: 0)
                }
                content
            }
            .padding(14)
            .background(Color.primary.opacity(0.05),
                        in: RoundedRectangle(cornerRadius: Theme.Radius.lg, style: .continuous))
            .hairlineBorder(Theme.Radius.lg)
            .task(id: loadKey) { await load() }
        }
    }

    @ViewBuilder
    private var content: some View {
        if let failure {
            HStack(alignment: .firstTextBaseline, spacing: 8) {
                Text(verbatim: failure)
                    .font(.footnote)
                    .foregroundStyle(Theme.danger)
                    .fixedSize(horizontal: false, vertical: true)
                Spacer(minLength: 4)
                Button("Retry") { Task { await load() } }
                    .font(.footnote.weight(.semibold))
            }
        } else if let rows {
            if rows.isEmpty {
                Text("No ask conversations yet")
                    .font(.footnote)
                    .foregroundStyle(Theme.textTertiary)
                    .fixedSize(horizontal: false, vertical: true)
            } else {
                VStack(spacing: 0) {
                    ForEach(rows) { row in
                        Button { open(row.id) } label: {
                            HStack(spacing: 10) {
                                AgentAvatar(agent: row.agentType, size: 22)
                                (row.trimmedTitle.map { Text(verbatim: $0) } ?? Text("New question"))
                                    .font(.subheadline)
                                    .foregroundStyle(Theme.textPrimary)
                                    .lineLimit(1)
                                Spacer(minLength: 8)
                                Text(RelativeTime.compact(from: row.updatedAt))
                                    .font(.caption2)
                                    .foregroundStyle(Theme.textTertiary)
                                Image(systemName: "chevron.right")
                                    .font(.system(size: 10, weight: .semibold))
                                    .foregroundStyle(Theme.textTertiary)
                            }
                            .padding(.vertical, 8)
                            .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)
                        if row.id != rows.last?.id { Divider().overlay(Theme.hairline) }
                    }
                }
            }
        } else {
            ProgressView().frame(maxWidth: .infinity, alignment: .leading)
        }
    }

    private func load() async {
        guard let capabilities, let snapshot = capabilities.snapshot() else { return }
        let key = loadKey
        failure = nil
        do {
            let listed = try await client.listAskConversations(parentConversationId: conversationID)
            guard key == loadKey, capabilities.isCurrent(snapshot) else { return }
            rows = listed
        } catch {
            guard key == loadKey, !Task.isCancelled else { return }
            // Codeg's own 501 hides the section (`shows` turns false).
            if capabilities.markUnsupported(route: "list_ask_conversations", after: error, sentUnder: snapshot) { return }
            failure = (error as? LocalizedError)?.errorDescription ?? error.localizedDescription
        }
    }
}
