import Foundation

/// The five top-level tabs of the compact (iPhone) shell: four content tabs
/// plus the system search tab (rendered by iOS 26 as the separated glass
/// magnifier next to the tab bar). Regular width (iPad) maps the same
/// destinations onto the split view's sidebar instead.
enum AppTab: String, Hashable, CaseIterable {
    case chats
    case projects
    case activity
    case settings
    case search
}

/// iPad sidebar selection — the split view's "source list". Settings is
/// presented as a sheet on iPad (gear in the sidebar toolbar), and search rides
/// the content column, so neither needs a sidebar row.
enum SidebarSection: String, Hashable {
    case chats
    case projects
    case activity
    /// The to-do board (an extra sidebar row, not a sixth tab).
    case tasks
}

/// A pushable destination. Every entry point (list rows, search results,
/// activity, the running bar, deep links, future push notifications) converges
/// on this enum so navigation behaves identically regardless of origin.
enum Route: Hashable {
    case conversation(Int)
    case project(Int)
    /// The "start a new task" screen: a blank session detail. The agent, folder,
    /// and config are chosen in-page (from the nav-bar agent button), and the
    /// first send connects + prompts before a server conversation id exists
    /// (it adopts one on `conversation_linked`).
    case newSession(NewSessionRequest)
    /// A to-do's page (`codeg://task/<id>`).
    case workTask(Int)
    /// A to-do's conversation, opened from the to-do: the conversation page
    /// says the to-do drives it.
    case taskConversation(conversationID: Int, taskID: Int)
}

/// A draft new-task token. Carries only an optional preselected folder (e.g.
/// when launched from a project); the agent/folder/first message are all chosen
/// on the session screen itself, so this is just a stable identity for the
/// pushed/pending draft.
struct NewSessionRequest: Hashable, Identifiable {
    let id: UUID
    var preselectedFolderID: Int?
    /// Set when the draft is an ask conversation (codeg 0.49): its first send
    /// files it under `ask.parentConversationID` instead of as a root row.
    var ask: AskDraft?

    init(id: UUID = UUID(), preselectedFolderID: Int? = nil, ask: AskDraft? = nil) {
        self.id = id
        self.preselectedFolderID = ask?.folderID ?? preselectedFolderID
        self.ask = ask
    }
}

/// An ask conversation not created yet: the passage asked about, quoted with
/// a mention of the conversation it came from (``AskQuote``), waiting in a
/// draft session for the user's question. The row is created on the first
/// send — and only then (desktop `ask-conversation-drawer`).
struct AskDraft: Hashable, Sendable {
    /// The conversation it is asked from (the server may file it under that
    /// one's main conversation instead).
    let parentConversationID: Int
    /// Where the ask's agent runs: the main conversation's folder, fixed.
    let folderID: Int
    /// Starts on the asking conversation's agent; the user may pick another.
    let agentType: AgentType
    /// The composer's opening text (quote + mention).
    let initialText: String
}

extension Route {
    /// Parse a `codeg://` deep link: `codeg://conversation/<id>` (also spelled
    /// `codeg://session/<id>` — the mention link the desktop writes into a
    /// transcript, an ask's included), `codeg://project/<id>` and
    /// `codeg://task/<id>` (a to-do).
    /// (`codeg://tab/<name>` switches tabs rather than pushing, so
    /// `AppModel.handle(url:)` deals with it before calling this.) The ids are
    /// the selected server's: a link carries no server of its own.
    static func from(url: URL) -> Route? {
        guard url.scheme?.lowercased() == "codeg" else { return nil }
        let id = url.pathComponents.count > 1 ? Int(url.pathComponents[1]) : nil
        switch url.host?.lowercased() {
        case "conversation", "session": return id.map { .conversation($0) }
        case "project": return id.map { .project($0) }
        case "task": return id.map { .workTask($0) }
        default: return nil
        }
    }

    /// The conversation a transcript link opens, when it is one.
    static func conversationID(linkedBy url: URL) -> Int? {
        if case .conversation(let id)? = from(url: url) { return id }
        return nil
    }
}
