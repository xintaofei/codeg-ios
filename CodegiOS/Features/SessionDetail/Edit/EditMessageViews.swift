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

/// The edit sheet over the screen's ``EditDraft``: the message's text to
/// change, a warning that everything after it is replaced, Cancel and Send.
/// Only a sent (or admitted) edit closes it on its own — a refusal or a
/// failure leaves the text where it is; an edit whose answer was lost waits
/// to be settled, with no Send until it is.
struct EditMessageSheet: View {
    let model: SessionDetailViewModel
    @Environment(\.dismiss) private var dismiss
    @FocusState private var focused: Bool

    private var draft: EditDraft? { model.editDraft }

    private var text: Binding<String> {
        Binding(get: { model.editDraft?.text ?? "" }, set: { model.setEditText($0) })
    }

    private var isEditing: Bool { draft?.phase == .editing }

    var body: some View {
        NavigationStack {
            VStack(alignment: .leading, spacing: 10) {
                TextEditor(text: text)
                    .focused($focused)
                    .font(Theme.Typography.messageBody)
                    .scrollContentBackground(.hidden)
                    .padding(8)
                    .background(Color.primary.opacity(0.05),
                                in: RoundedRectangle(cornerRadius: Theme.Radius.md, style: .continuous))
                    .frame(minHeight: 140)
                    .disabled(!isEditing)
                Label("Everything after this message is replaced", systemImage: "arrow.uturn.backward")
                    .font(.footnote)
                    .foregroundStyle(Theme.textSecondary)
                if let count = draft?.images.count, count > 0 {
                    Label {
                        if count == 1 {
                            Text("Its image is sent again with it")
                        } else {
                            Text("Its \(count) images are sent again with it")
                        }
                    } icon: {
                        Image(systemName: "photo")
                    }
                    .font(.footnote)
                    .foregroundStyle(Theme.textSecondary)
                }
                status
                Spacer(minLength: 0)
            }
            .padding(16)
            .background(CodegBackground())
            .navigationTitle("Edit message")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button(isEditing ? "Cancel" : "Close") {
                        model.cancelEdit()
                        dismiss()
                    }
                }
                ToolbarItem(placement: .confirmationAction) {
                    if case .sending? = draft?.phase {
                        ProgressView()
                    } else {
                        Button("Send") { model.submitEdit() }
                            .disabled(draft?.canSend != true)
                    }
                }
            }
        }
        .presentationDetents([.medium, .large])
        .interactiveDismissDisabled(!isEditing)
        .onAppear { focused = isEditing }
    }

    @ViewBuilder
    private var status: some View {
        if case .uncertain(_, let checking)? = draft?.phase {
            HStack(spacing: 8) {
                if checking {
                    ProgressView().controlSize(.small)
                    Text("Checking whether the edit went through…")
                } else {
                    Text(verbatim: draft?.failure ?? "")
                    Spacer(minLength: 4)
                    Button("Check again") { model.recheckEdit() }
                        .font(.footnote.weight(.semibold))
                }
            }
            .font(.footnote)
            .foregroundStyle(Theme.textSecondary)
        } else if let failure = draft?.failure {
            Text(verbatim: failure)
                .font(.footnote)
                .foregroundStyle(Theme.danger)
                .fixedSize(horizontal: false, vertical: true)
                .textSelection(.enabled)
        }
        if draft?.gone == true, isEditing {
            Button("Send as a new message") {
                model.sendEditAsMessage()
                dismiss()
            }
            .font(.footnote.weight(.semibold))
        }
    }
}
