import SwiftUI

/// What the session screen adds for editing a sent message and asking about
/// a passage (codeg 0.49): the actions the transcript's messages read, the
/// sheets they open, and the conversation links an ask's mention makes.
///
/// - Edit is offered only where the live connection said it rewinds
///   (``SessionDetailViewModel/offersEdit``) — never by version.
/// - Ask is version-gated and closes in place on codeg's 501
///   (`ServerCapabilities.shows(.askConversations)`).
/// - Both sheets close when the selected server's identity changes; the
///   editor also when the screen's conversation does.
struct EditAndAskChrome: ViewModifier {
    let model: SessionDetailViewModel
    /// Opens a new draft session (an ask's); nil where the host can't navigate.
    let onOpenSession: ((NewSessionRequest) -> Void)?
    @Environment(ServerCapabilities.self) private var capabilities: ServerCapabilities?
    @Environment(\.openCodegConversation) private var openConversation
    /// The editor is up (its draft lives in the view model, so closing and
    /// reopening the sheet finds it as it was).
    @State private var editorShown = false
    @State private var asking: AskSelectionTarget?
    /// The ask picked in the selection sheet, opened once the sheet is gone
    /// (a push under a closing sheet is not reliable) — and only on the
    /// server it was picked on.
    @State private var pickedAsk: (draft: AskDraft, epoch: Int?)?

    private var editAction: TranscriptEditAction? {
        guard model.offersEdit else { return nil }
        return TranscriptEditAction(
            firstUserTurnID: model.firstUserTurnID,
            hold: model.editHold,
            request: { turn in if model.beginEdit(turn) { editorShown = true } }
        )
    }

    private var askAction: TranscriptAskAction? {
        guard onOpenSession != nil, capabilities?.shows(.askConversations) == true, model.canAskFromHere
        else { return nil }
        return TranscriptAskAction { text in
            asking = AskSelectionTarget(text: text, conversationID: model.conversationID)
        }
    }

    func body(content: Content) -> some View {
        content
            .environment(\.transcriptEdit, editAction)
            .environment(\.transcriptAsk, askAction)
            // A conversation link in the transcript (an ask's mention of the
            // conversation it came from, the desktop's `@` session mentions)
            // opens that conversation here, on top of this one.
            .environment(\.openURL, OpenURLAction { url in
                if let id = Route.conversationID(linkedBy: url), let openConversation {
                    if id != model.conversationID { openConversation(id) }
                    return .handled
                }
                return .systemAction
            })
            .sheet(isPresented: editorPresented, onDismiss: { model.editorClosed() }) {
                EditMessageSheet(model: model)
            }
            .sheet(item: $asking, onDismiss: openPickedAsk) { target in
                AskSelectionSheet(target: target) { passage in
                    // The screen may have moved on while the sheet was up.
                    guard target.conversationID == model.conversationID,
                          let draft = model.askDraft(about: passage) else { return }
                    pickedAsk = (draft, capabilities?.identityEpoch)
                }
            }
            .closesOnServerIdentityChange($editorShown)
            .closesOnServerIdentityChange($asking)
            .onAppear { model.capabilities = capabilities }
            .onChange(of: capabilities?.identityEpoch) { _, _ in model.capabilities = capabilities }
    }

    /// Up while asked for AND there is a draft: an edit the server admitted
    /// closes it.
    private var editorPresented: Binding<Bool> {
        Binding(get: { editorShown && model.editDraft != nil }, set: { editorShown = $0 })
    }

    private func openPickedAsk() {
        guard let picked = pickedAsk else { return }
        pickedAsk = nil
        guard picked.epoch == capabilities?.identityEpoch,
              picked.draft.parentConversationID == model.conversationID else { return }
        onOpenSession?(NewSessionRequest(ask: picked.draft))
    }
}
