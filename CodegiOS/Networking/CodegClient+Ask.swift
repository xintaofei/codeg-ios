import Foundation

/// Ask conversations (codeg 0.49, `web/handlers/conversations.rs`): a side
/// conversation opened from a passage of another one, linked to it (a
/// `parent_id`, kind `ask`) and listed under its Session Details rather than
/// in the lists — until it is converted to a normal conversation.
///
/// Gated by version (`ServerFeature.askConversations`); a server without the
/// routes answers codeg's own 501, which the caller records with
/// `ServerCapabilities.markUnsupported(route:after:sentUnder:)` so the entry
/// points close in place.
extension CodegClient {
    /// Create an ask conversation under `parentConversationId`, in `folderId`
    /// (the folder the ask's agent runs in — the main conversation's). Asked
    /// from an ask, the server files the new one under THAT ask's main
    /// conversation, so the answer's `parentConversationId` is the one to go by.
    func createAskConversation(
        parentConversationId: Int,
        folderId: Int,
        agentType: AgentType,
        title: String?
    ) async throws -> AskConversationCreated {
        let data = try await send("create_ask_conversation", body: CreateAskConversationBody(
            parentConversationId: parentConversationId,
            folderId: folderId,
            agentType: agentType,
            title: title
        ))
        return try Self.askConversationCreated(from: data)
    }

    /// `create_ask_conversation`'s answer. The server writes it camelCase
    /// (`#[serde(rename_all = "camelCase")]`), so it is read by its wire names,
    /// with no key conversion.
    static func askConversationCreated(from data: Data) throws -> AskConversationCreated {
        do { return try CodegJSON.rawDecoder.decode(AskConversationCreated.self, from: data) }
        catch { throw APIError.decoding(String(describing: error)) }
    }

    /// The ask conversations filed under `parentConversationId`, newest first
    /// (snake_case `DbConversationSummary` rows) — without the personal
    /// assistant's work, as every list.
    func listAskConversations(parentConversationId: Int) async throws -> [ConversationSummary] {
        let data = try await send("list_ask_conversations",
                                  body: ParentConversationBody(parentConversationId: parentConversationId),
                                  session: Self.readSession)
        return try Self.listedConversations(from: data)
    }

    /// Unlink an ask conversation: it becomes an ordinary root conversation
    /// (`regular`, or `chat` in a chat folder) and shows in the lists. A row
    /// that is no longer an ask is a quiet no-op server-side.
    func detachAskConversation(conversationId: Int) async throws {
        _ = try await send("detach_ask_conversation",
                           body: ConversationIdBody(conversationId: conversationId))
    }
}
