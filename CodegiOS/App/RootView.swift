import SwiftUI

/// App shell. Adapts to width:
/// - **Compact** (iPhone): an iOS 26 Liquid Glass `TabView` — Chats · Folders
///   · Activity · Search · Settings, all in one glass capsule (Search is a plain
///   tab, not a detached search pill). Running tasks surface as a badge on the
///   Activity tab. The current server is switched from the Chats title menu;
///   opening a session pushes the detail (hiding the tab bar).
/// - **Regular** (iPad, landscape): a three-column `NavigationSplitView` whose
///   sidebar is the source list (Chats / Folders / Activity), with the same
///   server title menu and a gear that presents Settings as a sheet.
///
/// First launch with no saved servers shows the onboarding screen instead.
struct RootView: View {
    @State private var model = AppModel()
    @State private var appearance = AppearanceStore()
    @State private var language = LanguageStore()
    @State private var columnVisibility: NavigationSplitViewVisibility = .all
    /// "Render HTML in chat" (Settings → Appearance), handed to every
    /// transcript's Markdown below.
    @AppStorage(ChatHtmlPreference.key) private var chatHtmlRendering = false
    @Environment(\.horizontalSizeClass) private var horizontalSizeClass
    @Environment(\.scenePhase) private var scenePhase
    /// Set on entering the background, so the return to the foreground (and
    /// not every inactive → active flicker) re-reads the server version.
    @State private var wasInBackground = false

    var body: some View {
        Group {
            if model.serverStore.servers.isEmpty {
                OnboardingView(store: model.serverStore) { profile in
                    model.selectedServerID = profile.id
                }
            } else if horizontalSizeClass == .compact {
                compactShell
            } else {
                splitShell
            }
        }
        .tint(Theme.accent)
        // Theme: the accent palette flows through a bridged UIKit trait so every
        // `Theme.accent` recolors live; mode drives light/dark/system. The store
        // is also placed in the environment so the Settings screen can edit it.
        // Applied on the outermost Group so sheets and the activity `.task`
        // inherit it. No `.id(...)` — accent/mode changes must not tear down
        // live SessionDetail streams.
        .environment(\.codegAccent, appearance.accent)
        .environment(appearance)
        .environment(\.chatHtmlRendering, chatHtmlRendering)
        // App display language: overriding `\.locale` re-resolves every
        // `LocalizedStringKey` live (no `.id(...)` teardown, so live streams
        // survive). `.system` hands back the device locale (a no-op override).
        .environment(language)
        .environment(\.locale, language.locale)
        // Lets a screen open another conversation the same way every entry
        // point does (a fork's "open the original").
        .environment(\.openCodegConversation, OpenConversationAction { model.open(.conversation($0)) })
        // A to-do's conversation, opened from the to-do.
        .environment(\.openTaskConversation, OpenTaskConversationAction { model.open(.taskConversation(conversationID: $0, taskID: $1)) })
        // A to-do's page, as its `codeg://task/<id>` link opens it.
        .environment(\.openWorkTask, OpenWorkTaskAction { id in
            if let url = URL(string: "codeg://task/\(id)") { model.handle(url: url) }
        })
        // The selected server's capabilities, for every screen and sheet.
        .environment(model.capabilities)
        .environment(model.events)
        .environment(model.taskBoard)
        .preferredColorScheme(appearance.mode.colorScheme)
        .onOpenURL { model.handle(url: $0) }
        .onChange(of: horizontalSizeClass, initial: true) { _, size in
            model.isCompact = size == .compact
        }
        // If the selected server is edited in place (same UUID, new endpoint),
        // its conversation/folder IDs may no longer be valid — drop them.
        // (Switching servers is handled by AppModel.selectedServerID.didSet.)
        .onChange(of: model.selectedServer?.urlString) { _, _ in
            model.selectedServerEndpointChanged()
        }
        // Capabilities follow the selected server's identity (profile + URL +
        // token): a change turns every answer "unknown" at once and re-reads
        // `/health`. Coming back to the foreground re-reads it too.
        .onChange(of: model.serverIdentity, initial: true) { _, identity in
            model.capabilities.setIdentity(identity)
        }
        // The board's rows follow the capabilities' reading: another server
        // starts over, a newly confirmed version reads them again.
        .onChange(of: model.capabilities.ticket(), initial: true) { _, _ in
            model.taskBoard.readingChanged()
        }
        .onChange(of: scenePhase) { _, phase in
            switch phase {
            case .background:
                wasInBackground = true
            case .active where wasInBackground:
                wasInBackground = false
                model.capabilities.refresh()
            default:
                break
            }
        }
        // App-wide activity pulse: feeds the Activity tab, its sidebar badge,
        // and the bottom running bar. Restarts when the scene activates or the
        // server identity/endpoint changes; pauses in the background.
        .task(id: activityPulseID) {
            guard scenePhase == .active else { return }
            await model.activity.autoRefresh(client: model.selectedClient())
        }
        // The global event socket: open while the app is in the foreground
        // with a server selected; closed in the background, and reopened
        // against the new server when the identity changes.
        .task(id: EventHubKey(identity: model.serverIdentity, foreground: scenePhase != .background)) {
            guard scenePhase != .background, let identity = model.serverIdentity else { return }
            await model.events.maintain(identity)
        }
        .sheet(isPresented: $model.serversSheetPresented) {
            ManageServersSheet(store: model.serverStore, selectedServerID: $model.selectedServerID)
        }
    }

    /// Identity for the event hub's `.task`: the server it talks to, and
    /// whether the app is in the foreground.
    private struct EventHubKey: Equatable {
        let identity: ServerIdentity?
        let foreground: Bool
    }

    /// Identity for the activity poller's `.task` — composes everything that
    /// should restart the loop.
    private var activityPulseID: String {
        let server = model.selectedServerID?.uuidString ?? "none"
        let endpoint = model.selectedServer?.urlString ?? ""
        return "\(String(describing: scenePhase))|\(server)|\(endpoint)"
    }

    // MARK: - Compact width: bottom tab shell

    /// The tab bar lives in a view of its own, and each tab's page in one that
    /// holds only the model: switching tabs writes `selectedTab`, which redraws
    /// what reads the selection — the tab bar — while every page, its input
    /// unchanged, keeps what it drew. (Built inline here, each switch re-ran
    /// this body and with it every page, each handed fresh closures SwiftUI
    /// can't compare: all five redrawn, rows and all, on every tap.)
    private var compactShell: some View {
        CompactTabShell(model: model)
    }

    // MARK: - Regular width: three-column split

    private var splitShell: some View {
        NavigationSplitView(columnVisibility: $columnVisibility) {
            SplitSidebar(model: model)
        } content: {
            NavigationStack(path: $model.contentPath) {
                contentRoot
                    .navigationDestination(for: Route.self) { route in
                        RouteDestination(model: model, route: route)
                    }
            }
            .navigationSplitViewColumnWidth(min: 340, ideal: 400, max: 520)
        } detail: {
            detailColumn
        }
        .navigationSplitViewStyle(.balanced)
        .sheet(isPresented: $model.settingsSheetPresented) {
            SettingsSheet(
                store: model.serverStore,
                selectedServerID: $model.selectedServerID,
                path: $model.settingsPath
            )
        }
    }

    @ViewBuilder
    private var contentRoot: some View {
        switch model.sidebarSection {
        case .chats:
            if let server = model.selectedServer, let client = model.serverStore.client(for: server) {
                SessionListView(
                    server: server,
                    client: client,
                    selectedConversationID: $model.selectedConversationID,
                    linkArrivals: model.linkArrivals,
                    onNewSession: { model.open(.newSession(NewSessionRequest())) }
                )
                .id(server.id)
            } else {
                ColumnPlaceholder(
                    icon: "bubble.left.and.bubble.right",
                    title: "No Server Selected",
                    message: "Choose a server from the sidebar's title menu."
                )
            }
        case .projects:
            ProjectListView(
                activity: model.activity,
                client: model.selectedClient(),
                onOpenProject: { model.open(.project($0)) }
            )
            .id(model.selectedServerID)
        case .activity:
            ActivityView(
                activity: model.activity,
                client: model.selectedClient(),
                onOpen: { model.open(.conversation($0)) }
            )
        case .tasks:
            TaskBoardView(store: model.taskBoard, capabilities: model.capabilities)
                .background(CodegBackground())
                .navigationTitle("To-dos")
                .id(model.selectedServerID)
        case nil:
            ColumnPlaceholder(
                icon: "sidebar.left",
                title: "Nothing Selected",
                message: "Choose a section in the sidebar."
            )
        }
    }

    @ViewBuilder
    private var detailColumn: some View {
        if let server = model.selectedServer,
           let client = model.serverStore.client(for: server),
           let pending = model.pendingNewSession {
            SessionDetailView(server: server, client: client, newSession: pending,
                              onOpenSession: { model.open(.newSession($0)) })
                .id(pending.id)
        } else if let server = model.selectedServer,
                  let client = model.serverStore.client(for: server),
                  let conversationID = model.selectedConversationID {
            SessionDetailView(server: server, client: client, conversationID: conversationID,
                              drivingTaskID: model.conversationDriver.flatMap { $0.conversationID == conversationID ? $0.taskID : nil },
                              onOpenSession: { model.open(.newSession($0)) })
                // Recreate the stateful detail model when the conversation, the
                // server, or its token changes — so it never streams against a
                // stale CodegClient after an in-place server edit / token rotation.
                .id("\(server.id)|\(conversationID)|\(client.token.hashValue)")
        } else {
            ColumnPlaceholder(
                icon: "sparkles",
                title: "Select a Session",
                message: "Pick a session to view its messages and reply to the agent."
            )
        }
    }
}

// MARK: - Compact tab shell

/// The iPhone's tab bar. Reads the selection (and the Activity badge) and
/// nothing else, so a switch redraws only this: each tab's page is a view of
/// its own over the model alone, which SwiftUI sees unchanged and leaves be.
private struct CompactTabShell: View {
    @Bindable var model: AppModel

    var body: some View {
        // A plain, always-solid tab bar: no scroll-driven minimize and no bottom
        // accessory, so nothing ever reserves an empty platter above the tabs.
        // Running tasks surface as the Activity tab's badge instead.
        //
        // Search is a *plain* tab (no `role: .search`) so it lives inside the same
        // glass capsule as the others rather than detaching into its own floating
        // pill — five evenly-spaced tabs make the capsule span close to the
        // conversation-list width. Settings stays last (conventional).
        TabView(selection: $model.selectedTab) {
            // Linear (outline) glyphs throughout — see `LinearTabLabel`.
            Tab(value: AppTab.chats) {
                ChatsTab(model: model)
            } label: {
                LinearTabLabel(title: "Chats", systemImage: "message")
            }
            Tab(value: AppTab.projects) {
                ProjectsTab(model: model)
            } label: {
                LinearTabLabel(title: "Folders", systemImage: "folder")
            }
            Tab(value: AppTab.activity) {
                ActivityTab(model: model)
            } label: {
                LinearTabLabel(title: "Activity", systemImage: "waveform")
            }
            // Running-task count rides the Activity tab as a badge (0 auto-hides).
            .badge(model.activity.runningCount)
            Tab(value: AppTab.search) {
                SearchTab(model: model)
            } label: {
                LinearTabLabel(title: "Search", systemImage: "magnifyingglass")
            }
            Tab(value: AppTab.settings) {
                SettingsTab(model: model)
            } label: {
                LinearTabLabel(title: "Settings", systemImage: "gearshape")
            }
        }
    }
}

/// A tab label that keeps its SF Symbol in the **outline** variant. iOS 26's
/// tab bar otherwise auto-fills any symbol that has a `.fill` form — which
/// made `message`/`folder`/`gearshape` render as solid color blocks (the
/// stroke-only `waveform`/`magnifyingglass` were already linear). Overriding
/// `symbolVariants` to `.none` *on the icon itself* keeps the set linear in
/// every state; the same override on the enclosing `TabView` is ignored.
private struct LinearTabLabel: View {
    let title: LocalizedStringKey
    let systemImage: String

    var body: some View {
        Label {
            Text(title)
        } icon: {
            Image(systemName: systemImage)
                .environment(\.symbolVariants, .none)
        }
    }
}

extension AppModel {
    /// Binding into the per-tab typed route stack.
    func navPath(_ tab: AppTab) -> Binding<[Route]> {
        Binding(
            get: { self.paths[tab, default: []] },
            set: { self.paths[tab] = $0 }
        )
    }
}

private struct ChatsTab: View {
    let model: AppModel

    var body: some View {
        NavigationStack(path: model.navPath(.chats)) {
            ChatsRoot(model: model)
                .navigationDestination(for: Route.self) { route in
                    RouteDestination(model: model, route: route)
                }
        }
    }
}

private struct ChatsRoot: View {
    @Bindable var model: AppModel

    var body: some View {
        Group {
            if let server = model.selectedServer, let client = model.serverStore.client(for: server) {
                SessionListView(
                    server: server,
                    client: client,
                    selectedConversationID: $model.selectedConversationID,
                    onOpen: { model.open(.conversation($0)) },
                    // A group's fullscreen list keeps a stack of its own.
                    routeScreen: { route, open in
                        AnyView(RouteDestination(model: model, route: route, open: open))
                    },
                    linkArrivals: model.linkArrivals,
                    onNewSession: { model.open(.newSession(NewSessionRequest())) },
                    // The big left title IS the switcher (tappable in place), so
                    // SessionListView owns the title menu here; no inlineLarge +
                    // toolbarTitleMenu on this Group anymore.
                    serverSwitcher: .init(
                        servers: model.serverStore.servers,
                        selection: $model.selectedServerID,
                        onManage: { model.serversSheetPresented = true }
                    )
                )
                .id(server.id)
            } else if model.selectedServer != nil {
                ColumnPlaceholder(
                    icon: "key.slash",
                    title: "Server Unavailable",
                    message: "This server's token is missing. Edit the server to re-enter it.",
                    actionTitle: "Manage Servers",
                    action: { model.serversSheetPresented = true }
                )
                .navigationTitle(model.selectedServer?.name ?? "Codeg")
                .toolbarTitleDisplayMode(.inlineLarge)
                .toolbarTitleMenu { serverSwitcherMenu }
            } else {
                // No server selected (e.g. the active server was just deleted).
                // Server management now lives only in the title menu / this sheet
                // — Settings no longer lists servers — so offer it right here.
                ColumnPlaceholder(
                    icon: "bubble.left.and.bubble.right",
                    title: "No Server Selected",
                    message: "Choose a server, or add a new one.",
                    actionTitle: "Manage Servers",
                    action: { model.serversSheetPresented = true }
                )
                .navigationTitle("Codeg")
            }
        }
    }

    /// The title menu for the placeholder: pick among saved servers
    /// (checkmark via Picker) or open management.
    @ViewBuilder
    private var serverSwitcherMenu: some View {
        Picker("Server", selection: $model.selectedServerID) {
            ForEach(model.serverStore.servers) { server in
                Text(server.name).tag(Optional(server.id))
            }
        }
        Divider()
        // Plain text (no icon): menu button icons render on the trailing edge,
        // which would sit opposite the picker's leading checkmarks.
        Button("Manage Servers…") {
            model.serversSheetPresented = true
        }
    }
}

private struct ProjectsTab: View {
    let model: AppModel

    var body: some View {
        NavigationStack(path: model.navPath(.projects)) {
            ProjectListView(
                activity: model.activity,
                client: model.selectedClient(),
                onOpenProject: { model.open(.project($0)) }
            )
            .id(model.selectedServerID)
            .navigationDestination(for: Route.self) { route in
                RouteDestination(model: model, route: route)
            }
        }
    }
}

private struct ActivityTab: View {
    let model: AppModel

    var body: some View {
        NavigationStack(path: model.navPath(.activity)) {
            ActivityView(
                activity: model.activity,
                client: model.selectedClient(),
                onOpen: { model.open(.conversation($0)) }
            )
            .navigationDestination(for: Route.self) { route in
                RouteDestination(model: model, route: route)
            }
        }
    }
}

private struct SettingsTab: View {
    @Bindable var model: AppModel

    var body: some View {
        // Settings navigates over its own `SettingsLeaf` path (not the `Route`
        // stacks): `SettingsView` registers the `.navigationDestination(for:)`,
        // so value-based rows and `codeg://settings/<slug>` both push here.
        NavigationStack(path: $model.settingsPath) {
            SettingsView(store: model.serverStore, selectedServerID: $model.selectedServerID)
        }
    }
}

private struct SearchTab: View {
    let model: AppModel

    var body: some View {
        NavigationStack(path: model.navPath(.search)) {
            SearchView(
                client: model.selectedClient(),
                onOpen: { model.open(.conversation($0)) }
            )
            .id(model.selectedServerID)
            .navigationDestination(for: Route.self) { route in
                RouteDestination(model: model, route: route)
            }
        }
    }
}

// MARK: - Shared destinations

/// The single registry mapping `Route`s to screens — every stack (each
/// compact tab, the iPad content column) registers this, so deep links and
/// cross-tab opens behave identically everywhere. The tab-bar hide is a
/// harmless no-op outside a `TabView`.
private struct RouteDestination: View {
    let model: AppModel
    let route: Route
    /// Where what this screen opens goes: the app's own routing, unless the
    /// screen sits on a stack of its own (a group's fullscreen list).
    var open: ((Route) -> Void)?

    var body: some View {
        let open = self.open ?? { model.open($0) }
        if let server = model.selectedServer, let client = model.serverStore.client(for: server) {
            switch route {
            case .conversation(let id):
                SessionDetailView(server: server, client: client, conversationID: id,
                                  onOpenSession: { open(.newSession($0)) })
                    .id("\(server.id)|\(id)|\(client.token.hashValue)")
                    .toolbar(.hidden, for: .tabBar)
            case .taskConversation(let id, let taskID):
                SessionDetailView(server: server, client: client, conversationID: id, drivingTaskID: taskID,
                                  onOpenSession: { open(.newSession($0)) })
                    .id("\(server.id)|\(id)|\(client.token.hashValue)")
                    .toolbar(.hidden, for: .tabBar)
            case .newSession(let request):
                SessionDetailView(server: server, client: client, newSession: request,
                                  onOpenSession: { open(.newSession($0)) })
                    .id(request.id)
                    .toolbar(.hidden, for: .tabBar)
            case .workTask(let id):
                TaskDetailView(taskID: id, store: model.taskBoard, capabilities: model.capabilities)
                    .id("\(server.id)|task-\(id)")
            case .project(let id):
                ProjectDetailView(
                    client: client,
                    folderID: id,
                    activity: model.activity,
                    onNewSession: { open(.newSession(NewSessionRequest(preselectedFolderID: $0.id))) }
                )
                .id("\(server.id)|folder-\(id)")
            }
        } else {
            ColumnPlaceholder(
                icon: "key.slash",
                title: "Server Unavailable",
                message: "This server's token is missing. Edit the server to re-enter it."
            )
        }
    }
}

// MARK: - iPad sidebar

/// The split view's source list: Chats / Projects / Activity, the server title
/// menu, and a gear presenting Settings as a sheet. (Settings was previously
/// unreachable on iPad.)
private struct SplitSidebar: View {
    @Bindable var model: AppModel

    var body: some View {
        List(selection: $model.sidebarSection) {
            Label("Chats", systemImage: "message")
                .tag(SidebarSection.chats)
            Label("Folders", systemImage: "folder")
                .tag(SidebarSection.projects)
            Label("Activity", systemImage: "waveform")
                .tag(SidebarSection.activity)
                .badge(model.activity.runningCount)
            // The board's own row; its "needs you" count shows on the board, not here.
            Label("To-dos", systemImage: "checklist")
                .tag(SidebarSection.tasks)
        }
        .navigationTitle(model.selectedServer?.name ?? "Codeg")
        .navigationSplitViewColumnWidth(min: 220, ideal: 260, max: 320)
        .toolbarTitleMenu {
            Picker("Server", selection: $model.selectedServerID) {
                ForEach(model.serverStore.servers) { server in
                    Text(server.name).tag(Optional(server.id))
                }
            }
            Divider()
            Button("Manage Servers…") {
                model.serversSheetPresented = true
            }
        }
        .toolbar {
            ToolbarItem(placement: .topBarTrailing) {
                Button {
                    model.settingsPath = []
                    model.settingsSheetPresented = true
                } label: {
                    Image(systemName: "gearshape")
                }
                .tint(Theme.accent)
                .accessibilityLabel("Settings")
            }
        }
    }
}

// MARK: - Sheets

/// Server management presented from the title menu — `ServerListView` wrapped
/// in its own stack with a Done button.
private struct ManageServersSheet: View {
    let store: ServerStore
    @Binding var selectedServerID: ServerProfile.ID?
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        NavigationStack {
            ServerListView(store: store, selectedServerID: $selectedServerID)
                .toolbar {
                    ToolbarItem(placement: .confirmationAction) {
                        Button("Done") { dismiss() }
                            .fontWeight(.semibold)
                            .tint(Theme.accent)
                    }
                }
        }
    }
}

/// Settings presented as a sheet on iPad (compact has its own tab).
private struct SettingsSheet: View {
    let store: ServerStore
    @Binding var selectedServerID: ServerProfile.ID?
    /// Same `[SettingsLeaf]` path the compact tab uses, so a `codeg://settings/<slug>`
    /// deep link opens the sheet already pushed to that pane on iPad too.
    @Binding var path: [SettingsLeaf]
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        NavigationStack(path: $path) {
            SettingsView(store: store, selectedServerID: $selectedServerID)
                .toolbar {
                    ToolbarItem(placement: .confirmationAction) {
                        Button("Done") { dismiss() }
                            .fontWeight(.semibold)
                            .tint(Theme.accent)
                    }
                }
        }
    }
}

/// Empty-column backdrop with a centered hint, used when nothing is selected.
struct ColumnPlaceholder: View {
    let icon: String
    let title: LocalizedStringKey
    let message: LocalizedStringKey
    /// Optional call-to-action (e.g. "Manage Servers" when no server is selected).
    var actionTitle: LocalizedStringKey? = nil
    var action: (() -> Void)? = nil

    var body: some View {
        ZStack {
            CodegBackground()
            EmptyStateView(icon: icon, title: title, message: message, actionTitle: actionTitle, action: action)
        }
    }
}

#Preview {
    RootView().preferredColorScheme(.dark)
}
