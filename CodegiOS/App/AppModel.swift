import SwiftUI
import Observation

/// Top-level navigation + selection state shared by both shells. Owns the
/// server store, the compact shell's per-tab navigation paths, the regular
/// shell's sidebar/content/detail selection, and the app-wide activity poller
/// that feeds the Activity tab and its badge.
@MainActor
@Observable
final class AppModel {
    let serverStore: ServerStore

    /// App-wide pulse of the selected server (running sessions, recents,
    /// folders) — the poll-based stand-in for the future persistent event hub.
    let activity = ActivityModel()

    /// What the selected server can do, by its reported version (plan §3.1).
    /// Follows `serverIdentity` (RootView feeds it).
    let capabilities = ServerCapabilities()

    /// The selected server's global event socket (plan §3.3). RootView keeps it
    /// connected in the foreground; screens subscribe by channel.
    let events = ServerEventHub()

    /// The selected server's to-do board rows (appendix E §E.3.3), shared by
    /// every board view and task page; follows `capabilities`' reading.
    let taskBoard: WorkTaskStore

    // MARK: - Server selection

    private static let lastServerKey = "codeg.lastSelectedServerID"

    var selectedServerID: ServerProfile.ID? {
        didSet {
            guard oldValue != selectedServerID else { return }
            resetServerScopedState()
            UserDefaults.standard.set(selectedServerID?.uuidString, forKey: Self.lastServerKey)
        }
    }

    // MARK: - Regular-width (iPad) selection

    /// Detail-column selection. Mutually exclusive with `pendingNewSession`.
    var selectedConversationID: Int?
    /// A "new task" occupying the detail column before its conversation exists.
    var pendingNewSession: NewSessionRequest?
    var sidebarSection: SidebarSection? = .chats
    /// Pushes within the content column (project detail, a to-do's page).
    var contentPath: [Route] = []
    /// The to-do driving the conversation in the detail column, when it was
    /// opened from that to-do.
    var conversationDriver: (conversationID: Int, taskID: Int)?

    // MARK: - Compact-width (iPhone) navigation

    // Typed route stacks (not opaque `NavigationPath`s) so navigation stays
    // inspectable — `open(_:)` can no-op when the destination is already on
    // top (e.g. tapping the running bar inside that very conversation).
    var selectedTab: AppTab = .chats
    var paths: [AppTab: [Route]] = [:]

    /// The Settings tab's stack is value-driven over `SettingsLeaf` (its own
    /// typed path, separate from the `Route` stacks above) so settings sub-screens
    /// stay out of the global deep-link routing while remaining programmatically
    /// pushable (e.g. `codeg://settings/<slug>`).
    var settingsPath: [SettingsLeaf] = []

    /// Width class mirrored in by RootView so `open(_:)` can decide between a
    /// push (compact) and a column selection (regular).
    var isCompact = false

    // MARK: - Presentation

    var serversSheetPresented = false
    var settingsSheetPresented = false

    /// Counts the links that took the app somewhere (`handle(url:)`). A list
    /// presented over a tab's stack — a group's fullscreen list, which keeps a
    /// stack of its own — closes on each, so the place the link went is what
    /// shows rather than landing on the stack hidden under it.
    private(set) var linkArrivals = 0

    init(serverStore: ServerStore? = nil) {
        let store = serverStore ?? ServerStore()
        self.serverStore = store
        taskBoard = WorkTaskStore(capabilities: capabilities)
        // Restore the last-used server, falling back to the first. With servers
        // demoted out of the tab bar there is no "pick a server" landing screen
        // anymore — the app must come up already pointed at a server.
        let persisted = UserDefaults.standard.string(forKey: Self.lastServerKey).flatMap(UUID.init)
        self.selectedServerID = store.servers.first { $0.id == persisted }?.id ?? store.servers.first?.id
        // A reconnect may be a restarted — possibly upgraded — server.
        let capabilities = self.capabilities
        events.onReconnect = { capabilities.refresh() }
        events.onDisconnect = { capabilities.connectionLost(identity: $0) }
        taskBoard.attach(hub: events)
    }

    var selectedServer: ServerProfile? {
        guard let id = selectedServerID else { return nil }
        return serverStore.servers.first { $0.id == id }
    }

    /// The selected server as a capability reading is keyed: profile + URL +
    /// token. Observes the token revision so a token-only edit is a change.
    var serverIdentity: ServerIdentity? {
        _ = serverStore.tokenRevision
        guard let server = selectedServer,
              let baseURL = server.baseURL,
              let token = serverStore.token(for: server) else { return nil }
        return ServerIdentity(profileID: server.id, baseURL: baseURL, token: token)
    }

    /// HTTP client for the selected server, if its token resolves.
    func selectedClient() -> CodegClient? {
        guard let server = selectedServer else { return nil }
        return serverStore.client(for: server)
    }

    // MARK: - Routing

    /// Open a destination from any entry point. Compact pushes onto the current
    /// tab's stack; regular routes to the appropriate column.
    func open(_ route: Route) {
        if isCompact {
            push(route, on: selectedTab)
            return
        }
        switch route {
        case .conversation(let id):
            pendingNewSession = nil
            selectedConversationID = id
            conversationDriver = nil
        case .taskConversation(let id, let taskID):
            pendingNewSession = nil
            selectedConversationID = id
            conversationDriver = (id, taskID)
        case .workTask:
            if contentPath.last != route { contentPath.append(route) }
        case .newSession(let request):
            selectedConversationID = nil
            pendingNewSession = request
        case .project:
            sidebarSection = .projects
            if contentPath.last != route { contentPath.append(route) }
        }
    }

    private func push(_ route: Route, on tab: AppTab) {
        var path = paths[tab, default: []]
        // Already there (e.g. the running bar tapped inside that conversation).
        guard path.last != route else { return }
        path.append(route)
        paths[tab] = path
    }

    /// Handle a `codeg://` URL. `codeg://tab/<name>` switches tabs;
    /// `codeg://conversation/<id>` / `codeg://project/<id>` land on the owning
    /// tab with a fresh, predictable stack (so Back always returns to that
    /// tab's root, not to wherever the user happened to be).
    func handle(url: URL) {
        guard url.scheme?.lowercased() == "codeg" else { return }
        if url.host?.lowercased() == "tab",
           url.pathComponents.count > 1,
           let tab = AppTab(rawValue: url.pathComponents[1].lowercased()) {
            linkArrivals += 1
            select(tab: tab)
            return
        }
        // `codeg://settings/<slug>` jumps straight to a Settings sub-screen (used
        // for screenshot verification, and harmless in production). The leaf is
        // honored on BOTH shells: compact pushes it onto the Settings tab; regular
        // presents the Settings sheet already pushed to it (the sheet binds the
        // same `settingsPath`).
        if url.host?.lowercased() == "settings",
           url.pathComponents.count > 1,
           let leaf = SettingsLeaf(slug: url.pathComponents[1]) {
            linkArrivals += 1
            settingsPath = [leaf]
            if isCompact {
                selectedTab = .settings
            } else {
                settingsSheetPresented = true
            }
            return
        }
        guard let route = Route.from(url: url) else { return }
        linkArrivals += 1
        if isCompact {
            let owner: AppTab = switch route {
            case .project: .projects
            // The board lives under Activity's 待办 segment.
            case .workTask: .activity
            default: .chats
            }
            selectedTab = owner
            paths[owner] = [route]
        } else {
            switch route {
            case .project: contentPath = []
            case .workTask:
                sidebarSection = .tasks
                contentPath = []
            default: break
            }
            open(route)
        }
    }

    private func select(tab: AppTab) {
        if isCompact {
            selectedTab = tab
            return
        }
        switch tab {
        case .chats, .search: sidebarSection = .chats
        case .projects: sidebarSection = .projects
        case .activity: sidebarSection = .activity
        // Open Settings at its root (not whatever leaf a prior deep link left).
        case .settings: settingsPath = []; settingsSheetPresented = true
        }
    }

    // MARK: - Server-scoped resets

    /// Conversation, folder, and route identities are all endpoint-local.
    /// Dropped when the selected server changes…
    private func resetServerScopedState() {
        selectedConversationID = nil
        pendingNewSession = nil
        paths = [:]
        settingsPath = []
        contentPath = []
        conversationDriver = nil
        activity.reset()
        taskBoard.reset()
        // Custom-agent identity is endpoint-local: an agent registered on one
        // server doesn't exist on another, and showing the old server's name
        // under a new server's rows would be worse than the slug fallback.
        CustomAgentRegistry.shared.reset()
    }

    /// …and when the selected server is edited in place (same UUID, new
    /// URL/token) — the old endpoint's IDs may not exist on the new one.
    func selectedServerEndpointChanged() {
        resetServerScopedState()
    }
}
