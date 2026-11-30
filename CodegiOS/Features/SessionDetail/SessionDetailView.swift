import SwiftUI
import Combine

/// The session detail transcript: header, live-streaming message transcript, and
/// a pinned compose bar. This is the app's showcase screen — the agent's reply
/// streams in token-by-token over a WebSocket and renders as it arrives.
///
/// Two entry modes share the screen: an existing conversation (loads the
/// transcript), and a brand-new task (fires the first prompt immediately and
/// adopts the conversation the server links). Initializer signatures are
/// contractually stable (constructed by the navigation layer); the view owns a
/// `@MainActor @Observable` model that does all the networking, streaming, and
/// event→UI mapping.
struct SessionDetailView: View {
    let server: ServerProfile
    let client: CodegClient
    /// Open a new draft session (used when the branch switcher resolves a branch
    /// to another worktree folder). `nil` where the host can't navigate.
    let onOpenSession: ((NewSessionRequest) -> Void)?
    /// The to-do this conversation was opened from (it drives it), if any.
    private var drivingTaskID: Int?

    @State private var model: SessionDetailViewModel

    @Environment(\.dismiss) private var dismiss
    @Environment(ServerCapabilities.self) private var taskCapabilities: ServerCapabilities?
    @Environment(WorkTaskStore.self) private var taskStore: WorkTaskStore?
    @State private var showRename = false
    @State private var renameText = ""
    @State private var showDetails = false
    @State private var showDeleteConfirm = false
    /// "…" → Convert to normal conversation, asking first.
    @State private var showConvertAsk = false
    /// What the project-trust sheet is showing, captured when it opens.
    @State private var piTrustSheet: PiTrustSheetInput?
    /// The message navigator ("…" → Messages).
    @State private var showMessages = false
    /// The conversation whose tags are being edited ("…" → Tags…), as it
    /// stood when the picker opened.
    @State private var tagging: ConversationSummary?
    /// The conversation being moved ("…" → Move to…).
    @State private var moving: ConversationSummary?
    /// The server's tag definitions, for the chips under the title.
    @State private var tagDefinitions = TagDefinitionsModel()

    init(server: ServerProfile, client: CodegClient, conversationID: Int,
         drivingTaskID: Int? = nil,
         onOpenSession: ((NewSessionRequest) -> Void)? = nil) {
        self.server = server
        self.client = client
        self.drivingTaskID = drivingTaskID
        self.onOpenSession = onOpenSession
        _model = State(initialValue: SessionDetailViewModel(client: client, conversationID: conversationID))
    }

    init(server: ServerProfile, client: CodegClient, newSession request: NewSessionRequest,
         onOpenSession: ((NewSessionRequest) -> Void)? = nil) {
        self.server = server
        self.client = client
        self.onOpenSession = onOpenSession
        _model = State(initialValue: SessionDetailViewModel(client: client, newSession: request))
    }

    /// Localized nav title: a real session title renders verbatim (user data,
    /// never localized); the unnamed / new-task / loading fallbacks localize.
    private var navTitle: Text {
        if let t = model.summary?.trimmedTitle { return Text(verbatim: t) }
        if model.summary != nil { return Text("Untitled session") }
        if model.isAskDraft { return Text("New question") }
        return model.isNewSession ? Text("New Task") : Text("Session")
    }

    /// The line under the title: what the agent waits on the user for — in
    /// view even when its card is scrolled out of mind — else that this is an
    /// ask conversation.
    private var headerSubtitle: TitleSubtitle? {
        if let kind = model.awaitingKind {
            return TitleSubtitle(text: Text(kind.label), icon: "hand.raised.fill", tint: Theme.awaiting)
        }
        if model.summary?.isAsk == true || model.isAskDraft {
            return TitleSubtitle(text: Text("Ask conversation"), icon: "questionmark.bubble", tint: Theme.textSecondary)
        }
        return nil
    }

    /// The chips under the title: the conversation's tags and branch, resolved
    /// as its Chats row resolves them. `summary.tagIds` follows every confirmed
    /// write (``SessionDetailViewModel/applyTagChange(_:)``) and the
    /// definitions follow every tag edit, so the header keeps up with the picker.
    private var headerTags: RowTags {
        guard let summary = model.summary else { return .none }
        return tagDefinitions.rowTags(for: summary)
    }

    /// Who the definitions are read from — a token edit re-reads them too.
    private var tagSource: String {
        "\(client.baseURL.absoluteString)|\(client.token)"
    }

    /// The principal title with the conversation's tag chips beneath it.
    private var titleWithTagsHeader: some View {
        TitleWithTagsHeader(
            title: navTitle,
            subtitle: headerSubtitle,
            tags: headerTags,
            onEditTags: model.canEditTags ? { tagging = model.summary } : nil
        )
    }

    var body: some View {
        ZStack {
            CodegBackground()
            content
        }
        .navigationTitle(navTitle)
        .navigationBarTitleDisplayMode(.inline)
        .safeAreaInset(edge: .top, spacing: 0) {
            if let drivingTaskID { TaskDrivenStrip(taskID: drivingTaskID) }
        }
        .toolbar {
            // A tagged conversation's title carries its chips beneath it (web
            // `ConversationHeaderTags`); an untagged one keeps the system title.
            if !headerTags.isEmpty || headerSubtitle != nil {
                // iOS 26 draws a shared glass plate behind toolbar items; the
                // chips sit on the bare bar. Earlier systems have no plate.
                if #available(iOS 26.0, *) {
                    ToolbarItem(placement: .principal) { titleWithTagsHeader }
                        .sharedBackgroundVisibility(.hidden)
                } else {
                    ToolbarItem(placement: .principal) { titleWithTagsHeader }
                }
            }
            // The agent avatar (formerly in the compose bar) sits to the right of
            // the title. Shown once loaded; for an editable draft its sheet also
            // hosts the Agent + Folder pickers, otherwise just Mode/config.
            if case .loaded = model.phase {
                ToolbarItem(placement: .topBarTrailing) {
                    AgentOptionsButton(
                        agentType: model.agentTypeForUI,
                        workingDir: model.folder?.path,
                        isBusy: model.isInFlight,
                        options: model.agentOptions,
                        newSession: model.isDraftEditable ? NewSessionAgentConfig(
                            availableAgents: model.availableAgents,
                            selectedAgent: model.agentTypeForUI,
                            onSelectAgent: { model.selectAgent($0) },
                            // An ask runs where the conversation it asks from does.
                            availableFolders: model.isAskDraft ? (model.folder.map { [$0] } ?? [])
                                                               : model.availableFolders,
                            selectedFolder: model.folder,
                            onSelectFolder: { model.selectFolder($0) }
                        ) : nil,
                        branch: SessionBranchConfig(
                            // Root repo name when this session lives in a worktree.
                            folderName: model.displayFolderName,
                            folderPath: model.folder?.path,
                            current: model.currentBranch,
                            load: { await model.loadBranches() },
                            switchTo: { await model.switchBranch($0, isRemote: $1) },
                            create: { await model.createBranch($0, from: $1) },
                            onOpenSession: { folderID in
                                onOpenSession?(NewSessionRequest(preselectedFolderID: folderID))
                            }
                        )
                    )
                }
                // A "…" actions menu sits just after the agent avatar, available
                // once the conversation is server-linked. Hosts rename / pin /
                // details / status / delete (mirrors codeg web's per-conversation
                // menu). The session banner used to carry this identity inline;
                // it now lives behind "Session Details".
                if model.canManageConversation {
                    ToolbarItem(placement: .topBarTrailing) {
                        SessionActionsMenu(
                            model: model,
                            onRename: {
                                renameText = model.summary?.title ?? ""
                                showRename = true
                            },
                            onShowDetails: { showDetails = true },
                            onDelete: { showDeleteConfirm = true },
                            onShowMessages: { showMessages = true },
                            onEditTags: { tagging = model.summary },
                            onMove: { moving = model.summary },
                            onConvertAsk: { showConvertAsk = true }
                        )
                    }
                }
            }
        }
        .alert("Rename Session", isPresented: $showRename) {
            TextField("Title", text: $renameText)
            Button("Cancel", role: .cancel) { }
            Button("Save") { Task { await model.rename(to: renameText) } }
        } message: {
            Text("Enter a new name for this session.")
        }
        .alert("Delete Session?", isPresented: $showDeleteConfirm) {
            Button("Cancel", role: .cancel) { }
            Button("Delete", role: .destructive) {
                Task { if await model.deleteConversation() { dismiss() } }
            }
        } message: {
            Text("“\(model.summary?.displayTitle ?? "This session")” will be permanently deleted. This can't be undone.")
        }
        .alert("Convert to a normal conversation?", isPresented: $showConvertAsk) {
            Button("Cancel", role: .cancel) { }
            Button("Convert") { Task { await model.convertAskToRegular() } }
        } message: {
            Text("“\(model.summary?.displayTitle ?? "This conversation")” will be unlinked from the conversation it was asked from and listed as a normal conversation. This can't be undone.")
        }
        .closesOnServerIdentityChange($showConvertAsk)
        .sheet(isPresented: $showDetails) {
            if let summary = model.summary {
                SessionDetailsSheet(summary: summary, stats: model.sessionStats, folder: model.folder,
                                    client: client, showsAsks: model.canAskFromHere && !summary.isAsk)
            }
        }
        .closesOnServerIdentityChange($showDetails)
        .sheet(isPresented: $showMessages) {
            MessageNavigatorSheet(model: model)
        }
        .sheet(item: $tagging) { conversation in
            TagPickerSheet(conversation: conversation, client: client)
        }
        .sheet(item: $moving) { conversation in
            MoveConversationSheet(conversation: conversation, client: client) { folder, label in
                model.move(to: folder, label: label)
            }
        }
        // The picker's writes land after it closes too: keep the row's tags
        // current, so reopening it starts from what the server now holds.
        .onReceive(NotificationCenter.default.publisher(for: .conversationTagsDidChange)) { note in
            if let change = note.object as? ConversationTagsChange { model.applyTagChange(change) }
        }
        // The definitions the header's chips resolve against: read here (a
        // late read only redraws chips), and again after any tag edit — a tag
        // created from the picker included.
        .modifier(TagDefinitionsLoader(definitions: tagDefinitions, client: client, source: tagSource))
        // Moved from the Chats list beside this screen (iPad).
        .onReceive(NotificationCenter.default.publisher(for: .conversationDidMove)) { note in
            if let change = note.object as? ConversationMovedChange { model.adoptMove(change) }
        }
        // Presented from a SNAPSHOT taken when it opens, not from the live
        // `piTrustNotice`: answering clears that notice, and a sheet whose body
        // is `if let notice` would then render empty — leaving the user staring
        // at a blank sheet exactly when it has something to tell them (that the
        // answer needs pi restarted). The snapshot keeps the project and its
        // resource list on screen until the sheet is dismissed.
        .sheet(item: $piTrustSheet) { input in
            PiTrustSheet(
                notice: input.notice,
                state: input.state,
                answered: model.piTrustNotice == nil,
                disabled: model.piTrustActionsDisabled,
                busy: model.piTrustApplying,
                onDecide: { trusted in
                    Task { await answerPiTrust { await model.decidePiTrust(trusted) } }
                },
                onKeep: {
                    Task { await answerPiTrust { await model.keepPiTrustGrant() } }
                },
                errorMessage: model.piTrustError,
                savedNotApplied: model.piTrustSavedNotApplied
            )
        }
        // A sub-agent's session is fetched by a tool card deep inside the
        // transcript, which has no business holding a client — publish the
        // capability instead, the same way the transcript publishes scrolling.
        .environment(\.agentSessionLoader, AgentSessionLoader(
            load: { agent, sessionId in try await model.agentSession(agentType: agent, sessionId: sessionId) },
            loadConversation: { id in try await model.delegatedConversation(id: id) }
        ))
        // Images in the transcript's Markdown: read through this server, with
        // relative paths resolved against the conversation's own folder.
        .markdownImages(client: client, root: model.folder?.path)
        // Mermaid diagrams (and HTML previews) open full screen from here, so
        // a recycled or settling row doesn't take an open viewer with it.
        .richBlockViewers()
        // "Fork from here" for the replies' footers, and its confirmation.
        .modifier(ReplyForkChrome(model: model))
        // "Edit message" and "Ask about this", their sheets, and the
        // conversation links an ask's mention makes.
        .modifier(EditAndAskChrome(model: model, onOpenSession: onOpenSession))
        // "Create to-do from message" for the messages' menus and the
        // replies' footers, and the to-do editor it opens over the conversation.
        .modifier(TaskFromMessageChrome(capabilities: taskCapabilities, store: taskStore, folderID: { [model] in model.folder?.id }))
        // `onAppear`/`onDisappear` are the lifetime pair: both run synchronously
        // and only when the view really appears/disappears — including when this
        // screen pushes another route over itself, which keeps the same `@State`
        // model.
        //
        // The load is started from inside `activate()` rather than from a `.task`
        // for the same reason: a `.task` cancelled before it ever started still
        // runs its body, so its body can begin *after* `teardown` and re-attach
        // the stream that had just been closed. Every transcript read this screen
        // asks for is owned by the model now, and none of them is spawned here.
        .onAppear { model.activate() }
        .onDisappear { model.teardown() }
        // Haptics — the app's marquee "felt" moments, all keyed off existing
        // @Observable state. Vocabulary: success = a reply completed, error = it
        // failed, warning = the agent needs you (a permission / question card
        // appeared), selection = pin / status toggles. The send impact lives in
        // ComposeBar (fired on the tap itself, for immediate feedback).
        .sensoryFeedback(.success, trigger: model.completedTurnTick)
        .sensoryFeedback(trigger: model.sendState) { _, new in
            if case .error = new { return .error }
            return nil
        }
        .sensoryFeedback(trigger: model.pendingPermission?.requestId) { _, new in
            new != nil ? .warning : nil
        }
        .sensoryFeedback(trigger: model.pendingQuestion?.questionId) { _, new in
            new != nil ? .warning : nil
        }
        .sensoryFeedback(trigger: model.pendingPlanApproval?.approvalId) { _, new in
            new != nil ? .warning : nil
        }
        .sensoryFeedback(.selection, trigger: model.userToggleTick)
    }

    /// Run a project-trust answer and decide whether the sheet has done its job.
    ///
    /// It closes only when the model says there is nothing left to ask AND the
    /// answer needs no restart. Closing on the first alone would hide the caveat
    /// that comes with every other answer — pi reads trust at startup, so one
    /// already running keeps the previous setting — and the sheet is where that
    /// is said.
    private func answerPiTrust(_ answer: () async -> Void) async {
        await answer()
        if model.piTrustNotice == nil, !model.piTrustSavedNotApplied {
            piTrustSheet = nil
        }
    }

    private var content: some View {
        // Cross-fade loading ↔ loaded ↔ error instead of a hard cut — after a
        // network round-trip the spinner dissolving into the transcript reads far
        // calmer than a single-frame swap.
        Group {
            switch model.phase {
            case .loading:
                LoadingView(label: "Loading session…")
            case .failed(let message):
                InlineErrorView(message: message) { model.retryLoad() }
            case .loaded:
                loadedBody
            }
        }
        .transition(.opacity)
        .animation(Theme.Motion.content, value: model.phase)
    }

    private var loadedBody: some View {
        TranscriptView(
            turns: model.turns,
            pendingUserTurns: model.pendingUserTurns,
            liveTurn: model.liveTurn,
            liveOwnsInFlightReply: model.liveTurnFromReattach,
            inFlightUserTurnId: model.inFlightUserTurnId,
            agent: model.agentTypeForUI,
            replyFolds: model.replyFolds,
            disclosures: model.disclosures,
            turnsVersion: model.turnsVersion,
            backgroundTurns: model.backgroundTurns,
            backgroundTurnsVersion: model.backgroundTurnsVersion,
            localTurnsStart: model.localTurnsStart,
            scrollTick: model.scrollTick,
            stickTick: model.stickTick,
            hasOlderTurns: model.hasOlderTurns,
            isLoadingOlderTurns: model.loadingOlderTurns,
            onLoadOlderTurns: { model.requestOlderTurns() },
            onPinnedChange: { model.setPinnedToBottom($0) },
            resetToken: model.transcriptResetTick,
            jumpRequest: model.jumpRequest
        ) {
            // No top banner on an existing session — its identity + stats now
            // live in the nav-bar "…" → Session Details, so messages start at
            // the top and pass under the frosted nav bar (ChatGPT-style). A
            // brand-new task still shows a compact setup card until the server
            // links a conversation.
            VStack(spacing: 12) {
                if model.summary == nil, model.isNewSession {
                    NewSessionHeaderCard(
                        agent: model.selectedAgent,
                        folder: model.folder,
                        isStarting: model.hasStartedFirstSend
                    )
                }
                if model.isEmptyTranscript {
                    EmptyStateView(
                        icon: "bubble.left.and.text.bubble.right",
                        title: "No messages yet",
                        message: "Send a message to start this session."
                    )
                    .frame(maxWidth: .infinity)
                    .padding(.top, 40)
                }
            }
            .padding(.top, 4)
            .padding(.bottom, 6)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        // What the connection knows that the transcript doesn't: the call a
        // permission request waits on, how the answered ones went, and who
        // took each delegated task and how it stands.
        .environment(\.activityLive, ActivityLive(awaitingToolCallId: model.pendingPermission?.toolCallId,
                                                  approvals: model.toolApprovals,
                                                  delegations: model.runs.delegationBindings,
                                                  childProgress: model.childWatch.progress))
        .environment(\.liveClocks, model.liveClocks)
        // Each running delegation's own connection, for how far it got.
        .onChange(of: model.runs.delegationBindings, initial: true) { model.syncDelegationChildren() }
        // A goal's Pause / Clear, sent on the live connection with the
        // adapter's own vocabulary (the transcript names the current goal).
        .environment(\.goalControl, GoalControl(
            onControl: model.runs.connectionID == nil ? nil : { model.goalControl($0, goalID: $1) },
            actions: model.runs.goalActions ?? [], currentGoalID: nil,
            pendingGoalID: model.pendingGoalControl))
        .animation(.snappy(duration: 0.28), value: model.pendingArrivals)
        .animation(.snappy(duration: 0.28), value: model.liveArrivals)
        .safeAreaInset(edge: .bottom) {
            // The "jump to latest" affordance sits in the compose-bar inset — not
            // as a `List` overlay — so it is reliably above the bar and tappable
            // (an overlay anchored to the scroll view's bottom rendered *under* the
            // compose bar, which silently ate the tap). It is horizontally centered
            // and only present while the user has scrolled up.
            VStack(spacing: 0) {
                // Interactive prompt cards sit above everything in the inset: the
                // agent has paused and the user's next action is to respond here.
                // Fade only (no geometry transition) so the buttons' hit regions
                // aren't offset mid-animation. `.id` resets per-card state when a
                // fresh request replaces a showing one.
                if let pending = model.pendingPermission {
                    PermissionRequestCard(pending: pending) { optionId in
                        await model.respondPermission(optionId: optionId)
                    }
                    .id(pending.requestId)
                    .transition(.opacity)
                    .zIndex(2)
                }
                if let question = model.pendingQuestion {
                    AskQuestionCard(pending: question) { answer in
                        await model.answerQuestion(answer)
                    }
                    .id(question.questionId)
                    .transition(.opacity)
                    .zIndex(2)
                }
                if let approval = model.pendingPlanApproval {
                    PlanApprovalCard(pending: approval) { decision, feedback in
                        await model.answerPlanApproval(decision: decision, feedback: feedback)
                    }
                    .id(approval.approvalId)
                    .transition(.opacity)
                    .zIndex(2)
                }
                // Below the prompt cards: pi's trust question is about the next
                // launch, not a turn that is blocked right now, so it must never
                // push a live request the agent is waiting on off screen.
                if let trust = model.piTrustNotice, let state = model.piTrustState {
                    PiTrustNoticeView(
                        notice: trust,
                        state: state,
                        disabled: model.piTrustActionsDisabled,
                        busy: model.piTrustApplying,
                        onReview: { piTrustSheet = PiTrustSheetInput(notice: trust, state: state) },
                        onDismiss: { model.dismissPiTrustNotice() }
                    )
                    .transition(.opacity)
                    .zIndex(2)
                }
                // Also about the next launch: the running agent is on settings
                // a later save changed. Reads `runs` in its own body.
                ConfigStaleBanner(
                    runs: model.runs,
                    turnRunning: model.isInFlight,
                    busy: model.isReapplyingConfig,
                    onReconnect: { Task { await model.reapplyConfig() } },
                    onDismiss: { model.dismissConfigStale() }
                )
                .zIndex(2)
                // What the session is doing about a failure right now: the
                // agent's own retry, or an incident it is reconnecting through.
                let dock = model.sessionFailureDock
                if model.turnRetry != nil || !dock.isEmpty {
                    SessionStatusStrips(
                        retry: model.turnRetry,
                        dock: dock,
                        onDismiss: { model.dismissSessionFailures($0) }
                    )
                    .padding(.horizontal, 12)
                    .padding(.bottom, 6)
                    .transition(.opacity)
                    .zIndex(2)
                }
                // A fork on its way, then the way to the original it left.
                ForkStatusStrip(model: model)
                    .zIndex(2)
                // What the user wrote that hasn't become a turn yet: notes sent
                // into the running one, and messages queued for the next.
                MidTurnStrips(model: model)
                    .zIndex(2)
                // What the connection runs beside the turn. It outlives the
                // turn, so the chip stays between turns too. Reads `runs` in its
                // own body: a running-list update re-renders the chip alone.
                LiveRunsChip(runs: model.runs, agentName: model.agentTypeForUI.label)
                    .zIndex(2)
                // Claude Code's Remote Control, for as long as its CLI runs.
                RemoteControlChip(
                    runs: model.runs,
                    turnRunning: model.isInFlight,
                    onTurnOff: { model.turnOffRemoteControl() }
                )
                .zIndex(2)
                if !model.isPinnedToBottom {
                    JumpToLatestButton { model.userTappedScrollToBottom() }
                        .padding(.bottom, 10)
                        // Fade only — a `.scale` transition is scaleEffect-backed
                        // and can leave a residual transform that offsets the
                        // button's hit region from its pixels (the tap then falls
                        // through to the message text behind it). `zIndex` keeps it
                        // above the compose bar's glass during the cross-fade.
                        .transition(.opacity)
                        .zIndex(1)
                }
                if let failure = model.sessionLoadFailure {
                    // In the composer's place: a send would only fail the same
                    // way. The draft is kept for after a Reload.
                    SessionLoadFailureBanner(
                        failure: failure,
                        onReload: { model.reloadAfterLoadFailure() },
                        onNewConversation: onOpenSession.map { open in
                            { open(NewSessionRequest(preselectedFolderID: model.folder?.id)) }
                        }
                    )
                    .transition(.opacity)
                } else {
                    ComposeBar(
                        text: $model.draft,
                        isInFlight: model.isInFlight,
                        notice: model.notice,
                        attachments: model.attachments,
                        canAttachMore: model.canAttachMore,
                        canAttachImages: model.canAttachImages,
                        onAddAttachments: { model.addAttachments($0) },
                        onRemoveAttachment: { model.removeAttachment($0) },
                        onNotice: { model.notice = $0 },
                        onSend: { model.send() },
                        onStop: { model.cancel() },
                        onDismissNotice: { model.notice = nil },
                        insertModel: model.insertModel,
                        canSteer: model.canSteer,
                        steerChannel: model.steerChannel,
                        isSteering: model.isSteering,
                        onSteer: { model.steerDraft() },
                        suggestion: model.promptSuggestionOffer,
                        onUseSuggestion: { model.usePromptSuggestion() },
                        suggestions: model.composer
                    )
                    // A fork re-points the session under the composer; an
                    // ask's parked question is being looked for.
                    .disabled(model.isForking || model.isRecoveringAsk)
                    .overlay(alignment: .top) {
                        if model.isRecoveringAsk {
                            HStack(spacing: 6) {
                                ProgressView().controlSize(.mini)
                                Text("Checking whether your question was sent…")
                                    .font(.caption2)
                                    .foregroundStyle(Theme.textSecondary)
                            }
                            .padding(.horizontal, 10)
                            .padding(.vertical, 4)
                            .codegGlassEffect(in: Capsule())
                            .offset(y: -26)
                            .transition(.opacity)
                        }
                    }
                }
            }
            .animation(.snappy(duration: 0.24), value: model.isPinnedToBottom)
            .animation(.snappy(duration: 0.26), value: model.pendingPermission?.id)
            .animation(.snappy(duration: 0.26), value: model.pendingQuestion?.id)
            .animation(.snappy(duration: 0.26), value: model.pendingPlanApproval?.id)
            .animation(.snappy(duration: 0.26), value: model.sessionLoadFailure)
        }
    }
}

/// Reads the tag definitions the header's chips resolve against, and again
/// after any tag edit. Its own modifier: the screen's chain is already as
/// long as the type checker takes in one expression.
private struct TagDefinitionsLoader: ViewModifier {
    let definitions: TagDefinitionsModel
    let client: CodegClient
    let source: String

    func body(content: Content) -> some View {
        content
            .task(id: source) { await definitions.load(client: client) }
            .onReceive(NotificationCenter.default.publisher(for: .conversationTagDefinitionsDidChange)) { _ in
                Task { await definitions.load(client: client) }
            }
    }
}

/// The nav bar title with the conversation's chips on a line under it (web
/// `ConversationHeaderTags`, which follows the title in the header row — a
/// phone's bar has no room beside it). The branch first, then as many tags as
/// fit — three, two, one — and the rest as "+N". Tapping the chips opens the
/// tag picker, as the web header's do.
/// A line under the nav-bar title.
private struct TitleSubtitle {
    let text: Text
    let icon: String
    let tint: Color
}

private struct TitleWithTagsHeader: View {
    let title: Text
    var subtitle: TitleSubtitle? = nil
    let tags: RowTags
    /// Nil where the tags can't be edited from here.
    let onEditTags: (() -> Void)?

    var body: some View {
        VStack(spacing: 2) {
            title
                .font(.headline)
                .foregroundStyle(Theme.textPrimary)
                .lineLimit(1)
                .truncationMode(.tail)
            if let subtitle {
                Label { subtitle.text } icon: { Image(systemName: subtitle.icon) }
                    .labelStyle(.titleAndIcon)
                    .font(.caption2.weight(.medium))
                    .foregroundStyle(subtitle.tint)
                    .lineLimit(1)
                    .accessibilityElement(children: .combine)
            }
            if tags.isEmpty {
                EmptyView()
            } else if let onEditTags {
                Button(action: onEditTags) { chips }
                    .buttonStyle(.plain)
                    .accessibilityLabel(Text("Edit tags"))
                    .accessibilityValue(Text(verbatim: names))
            } else {
                chips
                    .accessibilityElement(children: .combine)
            }
        }
    }

    private var chips: some View {
        ViewThatFits(in: .horizontal) {
            RowTagChips(decoration: tags, limit: 3)
            RowTagChips(decoration: tags, limit: 2)
            RowTagChips(decoration: tags, limit: 1)
        }
        .contentShape(Rectangle())
    }

    /// Every chip's name, the hidden ones included, for VoiceOver.
    private var names: String {
        ([tags.branch].compactMap { $0 } + tags.tags.map(\.name)).joined(separator: ", ")
    }
}

/// A floating glass affordance that re-pins the transcript to the newest message,
/// shown only while the user has scrolled up. Mirrors ChatGPT/Claude.
private struct JumpToLatestButton: View {
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            Image(systemName: "arrow.down")
                .font(.system(size: 15, weight: .bold))
                .foregroundStyle(Theme.accent)
                .frame(width: 40, height: 40)
                .codegGlassEffect(in: Circle())
                .hairlineBorder(20)
                // An explicit hit shape so the whole disc is tappable (and the
                // tap can't slip past its edge into the transcript underneath).
                .contentShape(Circle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel("Jump to latest")
    }
}

/// Identity card shown atop a new task before the server links a conversation
/// (the full `SessionHeaderView` takes over once the summary arrives). Reflects
/// the draft's chosen agent + folder, which are edited from the agent button in
/// the navigation bar until the first send.
private struct NewSessionHeaderCard: View {
    let agent: AgentType?
    let folder: FolderDetail?
    let isStarting: Bool

    var body: some View {
        GlassCard(cornerRadius: Theme.Radius.lg, padding: 14) {
            HStack(spacing: 10) {
                if let agent {
                    AgentBadge(agent: agent)
                }
                if let folder {
                    HStack(spacing: 4) {
                        Image(systemName: "folder")
                            .font(.system(size: 9, weight: .semibold))
                        Text(folder.name)
                            .font(.caption2.weight(.medium))
                            .lineLimit(1)
                    }
                    .foregroundStyle(Theme.textSecondary)
                    .padding(.horizontal, 8)
                    .padding(.vertical, 4)
                    .background(Color.primary.opacity(0.05), in: Capsule())
                }
                Spacer(minLength: 0)
                (isStarting ? Text("Starting…") : Text("Tap the agent avatar above to set up"))
                    .font(.caption2)
                    .foregroundStyle(Theme.textTertiary)
                    .lineLimit(1)
                    .layoutPriority(-1)
            }
        }
    }
}

// MARK: - Actions menu

/// The nav-bar "…" menu of per-conversation actions, mirroring codeg web's
/// per-conversation context menu: rename, pin, details, status, delete. Presented
/// just after the agent avatar once the conversation is server-linked.
private struct SessionActionsMenu: View {
    let model: SessionDetailViewModel
    @Environment(ServerCapabilities.self) private var capabilities: ServerCapabilities?
    let onRename: () -> Void
    let onShowDetails: () -> Void
    let onDelete: () -> Void
    /// Opens the message navigator.
    var onShowMessages: () -> Void = {}
    /// Opens the tag picker.
    var onEditTags: () -> Void = {}
    /// Opens "Move to…".
    var onMove: () -> Void = {}
    /// Asks before converting an ask to a normal conversation.
    var onConvertAsk: () -> Void = {}

    var body: some View {
        Menu {
            Button(action: onRename) {
                Label("Rename", systemImage: "pencil")
            }
            Button { Task { await model.togglePin() } } label: {
                if model.isPinned {
                    Label("Unpin", systemImage: "pin.slash")
                } else {
                    Label("Pin", systemImage: "pin")
                }
            }
            Button(action: onShowDetails) {
                Label("Session Details", systemImage: "info.circle")
            }
            Button(action: onShowMessages) {
                Label("Messages", systemImage: "list.number")
            }
            // A sub-session has no tags of its own in the lists.
            if model.canEditTags {
                Button(action: onEditTags) {
                    Label("Tags…", systemImage: "tag")
                }
            }
            Menu {
                ForEach(ConversationStatus.selectable, id: \.self) { status in
                    Button { Task { await model.setStatus(status) } } label: {
                        if model.currentStatus == status {
                            Label(status.label, systemImage: "checkmark")
                        } else {
                            Text(status.label)
                        }
                    }
                }
            } label: {
                Label("Change Status", systemImage: "circle.dashed")
            }
            // A sub-session moves with its parent; a running turn would only be
            // skipped as busy, so the item waits for the turn to end.
            if model.canMoveConversation {
                Button(action: onMove) {
                    Label("Move to…", systemImage: "folder")
                }
                .disabled(!model.canMoveNow)
            }
            // An ask conversation; closed in place by the server's 501.
            if model.canConvertAsk, capabilities?.shows(.askConversations) == true {
                Button(action: onConvertAsk) {
                    Label("Convert to normal conversation", systemImage: "arrow.up.right.square")
                }
                .disabled(model.isConvertingAsk)
            }
            Divider()
            Button(role: .destructive, action: onDelete) {
                Label("Delete", systemImage: "trash")
            }
        } label: {
            // A plain ellipsis (no enclosing circle) reads lighter next to the
            // round agent avatar; the system toolbar glass is the only container.
            Image(systemName: "ellipsis")
                .accessibilityLabel("Session actions")
        }
    }
}

// MARK: - Session details sheet

/// The session identity + stats that used to sit in a top banner, now presented
/// on demand from the actions menu. Reuses `SessionHeaderView` for the identity
/// card and adds workspace / timing metadata.
private struct SessionDetailsSheet: View {
    let summary: ConversationSummary
    let stats: SessionStats?
    let folder: FolderDetail?
    let client: CodegClient
    /// List the asks filed under this conversation (not from an ask or a
    /// sub-session).
    var showsAsks = false
    @Environment(\.dismiss) private var dismiss
    @Environment(\.openCodegConversation) private var openConversation

    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(alignment: .leading, spacing: 14) {
                    SessionHeaderView(summary: summary, stats: stats)
                    metadata
                    if showsAsks, let openConversation {
                        AskConversationsSection(client: client, conversationID: summary.id) { id in
                            dismiss()
                            openConversation(id)
                        }
                    }
                }
                .padding(16)
            }
            .scrollContentBackground(.hidden)
            .background(CodegBackground())
            .navigationTitle("Session Details")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .confirmationAction) {
                    Button("Done") { dismiss() }
                }
            }
        }
        .presentationDetents([.medium, .large])
    }

    private var metadata: some View {
        VStack(spacing: 0) {
            DetailRow(label: "Status", value: Text(summary.status.label))
            Divider().overlay(Theme.hairline)
            if let folder {
                DetailRow(label: "Folder", value: Text(verbatim: folder.name))
                Divider().overlay(Theme.hairline)
            }
            DetailRow(label: "Messages", value: Text(verbatim: "\(summary.messageCount)"))
            Divider().overlay(Theme.hairline)
            DetailRow(label: "Created", value: Text(verbatim: summary.createdAt.formatted(date: .abbreviated, time: .shortened)))
            Divider().overlay(Theme.hairline)
            DetailRow(label: "Updated", value: Text(verbatim: summary.updatedAt.formatted(date: .abbreviated, time: .shortened)))
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 4)
        .background(Color.primary.opacity(0.05), in: RoundedRectangle(cornerRadius: Theme.Radius.lg, style: .continuous))
        .hairlineBorder(Theme.Radius.lg)
    }
}

private struct DetailRow: View {
    let label: LocalizedStringKey
    /// A pre-built `Text` so callers can choose verbatim (dynamic data like folder
    /// names/dates) vs. localized (the status label) per row.
    let value: Text

    var body: some View {
        HStack(spacing: 12) {
            Text(label)
                .font(.subheadline)
                .foregroundStyle(Theme.textSecondary)
            Spacer(minLength: 8)
            value
                .font(.subheadline)
                .foregroundStyle(Theme.textPrimary)
                .multilineTextAlignment(.trailing)
                .lineLimit(2)
                .truncationMode(.middle)
        }
        .padding(.vertical, 10)
    }
}
