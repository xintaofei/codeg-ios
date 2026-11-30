import SwiftUI

// MARK: - Edit action (environment)

/// "Edit message" as the session screen publishes it to the user messages
/// deep inside the memoized transcript (the same reasoning as
/// ``TranscriptForkAction``): absent unless the live connection said it
/// rewinds. Equal by its flags alone.
struct TranscriptEditAction: Equatable {
    /// The conversation's first user message, while knowable — never editable.
    let firstUserTurnID: String?
    /// Why an edit can't go out right now (a turn, queued messages): the entry
    /// greys out and says so instead of disappearing.
    let hold: EditResend.Outcome?
    /// Open the editor for a message.
    let request: (MessageTurn) -> Void

    static func == (lhs: Self, rhs: Self) -> Bool {
        lhs.firstUserTurnID == rhs.firstUserTurnID && lhs.hold == rhs.hold
    }

    func blocker(for turn: MessageTurn) -> EditResend.Blocker? {
        EditResend.blocker(for: turn, firstUserTurnID: firstUserTurnID)
    }
}

private struct TranscriptEditKey: EnvironmentKey {
    static let defaultValue: TranscriptEditAction? = nil
}

extension EnvironmentValues {
    var transcriptEdit: TranscriptEditAction? {
        get { self[TranscriptEditKey.self] }
        set { self[TranscriptEditKey.self] = newValue }
    }
}

// MARK: - Menu entry

/// The user message's long-press entry: "Edit message", greyed with the
/// reason when the message can't go again as it is (its images weren't kept —
/// plan U10) or not right now. Nothing at all where no edit is possible.
struct EditMessageMenuItem: View {
    let turn: MessageTurn
    @Environment(\.transcriptEdit) private var edit

    var body: some View {
        if let edit {
            let blocker = edit.blocker(for: turn)
            if EditResend.showsEntry(despite: blocker) {
                Button {
                    edit.request(turn)
                } label: {
                    Label {
                        Text("Edit message")
                        if blocker == .imagesNotStored {
                            Text("Its images weren't saved, so it can't be sent again")
                        } else if edit.hold == .busy {
                            Text("Wait for the reply to finish to edit")
                        } else if edit.hold == .queued {
                            Text("Send or remove the queued messages first")
                        }
                    } icon: {
                        Image(systemName: "pencil")
                    }
                }
                .disabled(blocker != nil || edit.hold != nil)
            }
        }
    }
}

// MARK: - Editor sheet

/// What the editor is open on: the message, as it was when the editor opened,
/// and the conversation it belongs to.
struct EditMessageTarget: Identifiable, Equatable {
    let turn: MessageTurn
    let conversationID: Int?
    var id: String { turn.id }
}

/// The edit sheet: the message's text to change, a warning that everything
/// after it is replaced, Cancel and Send. Only a sent edit closes it — a
/// refusal, a running turn or a failure leaves the text where it is.
struct EditMessageSheet: View {
    let target: EditMessageTarget
    let model: SessionDetailViewModel
    @Environment(\.dismiss) private var dismiss
    @State private var text: String
    @State private var sending = false
    @State private var failure: String?
    @FocusState private var focused: Bool

    init(target: EditMessageTarget, model: SessionDetailViewModel) {
        self.target = target
        self.model = model
        _text = State(initialValue: EditResend.originalText(of: target.turn))
    }

    private var imageCount: Int { EditResend.images(of: target.turn).count }

    private var canSend: Bool {
        !sending && !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }

    var body: some View {
        NavigationStack {
            VStack(alignment: .leading, spacing: 10) {
                TextEditor(text: $text)
                    .focused($focused)
                    .font(Theme.Typography.messageBody)
                    .scrollContentBackground(.hidden)
                    .padding(8)
                    .background(Color.primary.opacity(0.05),
                                in: RoundedRectangle(cornerRadius: Theme.Radius.md, style: .continuous))
                    .frame(minHeight: 140)
                    .disabled(sending)
                Label("Everything after this message is replaced", systemImage: "arrow.uturn.backward")
                    .font(.footnote)
                    .foregroundStyle(Theme.textSecondary)
                if imageCount > 0 {
                    Label {
                        if imageCount == 1 {
                            Text("Its image is sent again with it")
                        } else {
                            Text("Its \(imageCount) images are sent again with it")
                        }
                    } icon: {
                        Image(systemName: "photo")
                    }
                    .font(.footnote)
                    .foregroundStyle(Theme.textSecondary)
                }
                if let failure {
                    Text(verbatim: failure)
                        .font(.footnote)
                        .foregroundStyle(Theme.danger)
                        .fixedSize(horizontal: false, vertical: true)
                        .textSelection(.enabled)
                }
                Spacer(minLength: 0)
            }
            .padding(16)
            .background(CodegBackground())
            .navigationTitle("Edit message")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Cancel") { dismiss() }
                        .disabled(sending)
                }
                ToolbarItem(placement: .confirmationAction) {
                    if sending {
                        ProgressView()
                    } else {
                        Button("Send") { send() }
                            .disabled(!canSend)
                    }
                }
            }
        }
        .presentationDetents([.medium, .large])
        .interactiveDismissDisabled(sending)
        .onAppear { focused = true }
        // The editor belongs to the conversation it opened on.
        .onChange(of: model.conversationID) { _, id in
            if id != target.conversationID { dismiss() }
        }
    }

    private func send() {
        guard canSend else { return }
        sending = true
        failure = nil
        Task {
            let outcome = await model.editUserTurn(turnID: target.turn.id, text: text)
            sending = false
            if outcome == .sent {
                dismiss()
            } else {
                failure = outcome.message
            }
        }
    }
}
