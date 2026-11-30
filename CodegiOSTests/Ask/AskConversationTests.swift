import Foundation
import Testing
@testable import Codeg

/// Ask conversations (codeg 0.49): the composer's opening text (ported from
/// the desktop's `message-quote.test.ts` / `selection-ask-composer.test.tsx`),
/// the three routes' wire, the 501 that closes the feature in place, and the
/// `codeg://session/<id>` link.
@MainActor
@Suite struct AskConversationTests {
    private func encode(_ body: some Encodable) throws -> [String: Any] {
        let data = try CodegJSON.encoder.encode(body)
        return try #require(try JSONSerialization.jsonObject(with: data) as? [String: Any])
    }

    // MARK: Quote (desktop `buildQuotedMarkdown`)

    @Test func quotesEveryLine() {
        #expect(AskQuote.quotedMarkdown("hello world") == "> hello world")
        #expect(AskQuote.quotedMarkdown("first\nsecond\nthird") == "> first\n> second\n> third")
    }

    @Test func keepsInteriorBlankLinesInsideTheQuote() {
        #expect(AskQuote.quotedMarkdown("para one\n\npara two") == "> para one\n>\n> para two")
    }

    @Test func dropsLeadingAndTrailingBlankLines() {
        #expect(AskQuote.quotedMarkdown("\n\n  \nkept\n \n\n") == "> kept")
    }

    @Test func normalizesCRLFAndCR() {
        #expect(AskQuote.quotedMarkdown("a\r\nb\rc") == "> a\n> b\n> c")
    }

    @Test func dropsTrailingWhitespaceAndKeepsIndentation() {
        #expect(AskQuote.quotedMarkdown("a  \nb\t") == "> a\n> b")
        #expect(AskQuote.quotedMarkdown("fn main() {\n    let x = 1;\n}") == "> fn main() {\n>     let x = 1;\n> }")
        #expect(AskQuote.quotedMarkdown("# Title\n- item") == "> # Title\n> - item")
    }

    @Test func aBlankSelectionQuotesNothing() {
        #expect(AskQuote.quotedMarkdown("") == "")
        #expect(AskQuote.quotedMarkdown("   \n\t\n") == "")
    }

    // MARK: Composer text (desktop `buildAskComposerText`)

    @Test func quotesThenMentionsTheConversation() {
        #expect(AskQuote.composerText(selection: "first\nsecond", conversationID: 42, title: "Fix the parser")
                == "> first\n> second\n[Fix the parser](codeg://session/42) ")
    }

    @Test func escapesALabelThatWouldBreakTheLink() {
        #expect(AskQuote.composerText(selection: "x", conversationID: 3, title: "a [b] c")
                == "> x\n[a \\[b\\] c](codeg://session/3) ")
    }

    @Test func aBlankSelectionLeavesOnlyTheMention() {
        #expect(AskQuote.composerText(selection: " \n ", conversationID: 42, title: "Fix the parser")
                == "[Fix the parser](codeg://session/42) ")
    }

    @Test func anUntitledConversationIsMentionedByItsId() {
        #expect(AskQuote.mention(conversationID: 7, title: nil) == "[#7](codeg://session/7)")
        #expect(AskQuote.mention(conversationID: 7, title: "   ") == AskQuote.mention(conversationID: 7, title: nil))
    }

    // MARK: Wire

    @Test func theRequestBodiesAreCamelCase() throws {
        let create = try encode(CreateAskConversationBody(parentConversationId: 5, folderId: 2,
                                                          agentType: .claudeCode, title: "> why"))
        #expect(create.keys.sorted() == ["agentType", "folderId", "parentConversationId", "title"])
        #expect(create["agentType"] as? String == AgentType.claudeCode.rawValue)
        let untitled = try encode(CreateAskConversationBody(parentConversationId: 5, folderId: 2,
                                                            agentType: .codex, title: nil))
        #expect(untitled["title"] == nil)
        #expect(try encode(ParentConversationBody(parentConversationId: 5)).keys.sorted() == ["parentConversationId"])
        #expect(try encode(ConversationIdBody(conversationId: 11)).keys.sorted() == ["conversationId"])
    }

    /// The creation answer is camelCase; read raw. Asked from an ask, the
    /// server files it under the MAIN conversation — the answer rules.
    @Test func theCreationAnswerIsReadByItsWireNames() throws {
        let created = try CodegClient.askConversationCreated(from: Data(#"""
        {"conversationId":31,"folderId":4,"parentConversationId":12}
        """#.utf8))
        #expect(created == AskConversationCreated(conversationId: 31, folderId: 4, parentConversationId: 12))
        // Never the snake_case spelling.
        #expect(throws: APIError.self) {
            try CodegClient.askConversationCreated(from: Data(#"""
            {"conversation_id":31,"folder_id":4,"parent_conversation_id":12}
            """#.utf8))
        }
    }

    @Test func theAskListIsConversationRowsWithoutTheAssistantsWork() throws {
        let rows = try CodegClient.listedConversations(from: Data(#"""
        [{"id":31,"folder_id":4,"title":"> why","agent_type":"claude_code","status":"completed",
          "kind":"ask","parent_id":12,"message_count":2,
          "created_at":"2026-11-29T10:00:00Z","updated_at":"2026-11-29T10:01:00Z"},
         {"id":32,"folder_id":4,"title":"pa","agent_type":"claude_code","status":"completed",
          "kind":"ask","parent_id":12,"message_count":2,"source":"personal_agent",
          "created_at":"2026-11-29T10:00:00Z","updated_at":"2026-11-29T10:01:00Z"}]
        """#.utf8))
        #expect(rows.map(\.id) == [31])
        #expect(rows[0].isAsk)
        #expect(rows[0].parentId == 12)
        #expect(!rows[0].isMovable)
    }

    @Test func aSubsessionIsNotOneToAskOrEditFrom() throws {
        let delegate = try CodegJSON.decoder.decode(ConversationSummary.self, from: Data(#"""
        {"id":40,"folder_id":4,"agent_type":"codex","status":"completed","kind":"delegate","parent_id":12,
         "message_count":2,"created_at":"2026-11-29T10:00:00Z","updated_at":"2026-11-29T10:01:00Z"}
        """#.utf8))
        #expect(delegate.isSubsession)
        #expect(!delegate.isAsk)
    }

    // MARK: 501 closes the entry in place

    private func capabilities(at version: String) async -> ServerCapabilities {
        let caps = ServerCapabilities(fetcher: { _ in version })
        caps.setIdentity(ServerIdentity(profileID: UUID(), baseURL: URL(string: "http://10.0.0.2:3080")!, token: "t"))
        await caps.fetchTask?.value
        return caps
    }

    @Test func askConversationsAreVersionGated() async {
        #expect(await capabilities(at: "0.48.3").shows(.askConversations) == false)
        let current = await capabilities(at: "0.49.0")
        #expect(current.shows(.askConversations))
        #expect(current.state(.askConversations) == .supported)
    }

    @Test func codegsOwn501ClosesAskInPlace() async throws {
        let caps = await capabilities(at: "0.50.1")
        let sent = try caps.gate(.askConversations)
        let codeg501 = APIError.from(status: 501, body: Data(#"{"code":"not_implemented","message":"Not implemented"}"#.utf8))
        #expect(caps.markUnsupported(route: "list_ask_conversations", after: codeg501, sentUnder: sent))
        #expect(!caps.shows(.askConversations))
        #expect(caps.state(.askConversations) == .unsupported)
        #expect(throws: CapabilityGateError.self) { try caps.gate(.askConversations) }
    }

    @Test func aProxysBare501DoesNotCloseAsk() async throws {
        let caps = await capabilities(at: "0.50.1")
        let sent = try caps.gate(.askConversations)
        let bare = APIError.from(status: 501, body: Data("<html>Not Implemented</html>".utf8))
        #expect(!caps.markUnsupported(route: "create_ask_conversation", after: bare, sentUnder: sent))
        let wrongStatus = APIError.from(status: 500, body: Data(#"{"code":"not_implemented","message":"x"}"#.utf8))
        #expect(!caps.markUnsupported(route: "detach_ask_conversation", after: wrongStatus, sentUnder: sent))
        #expect(caps.shows(.askConversations))
    }

    // MARK: Links

    @Test func aSessionMentionOpensTheConversation() throws {
        #expect(Route.from(url: try #require(URL(string: "codeg://session/7"))) == .conversation(7))
        #expect(Route.from(url: try #require(URL(string: "codeg://conversation/7"))) == .conversation(7))
        #expect(Route.from(url: try #require(URL(string: "CODEG://Session/12"))) == .conversation(12))
        #expect(Route.conversationID(linkedBy: try #require(URL(string: "codeg://session/7"))) == 7)
        #expect(Route.from(url: try #require(URL(string: "codeg://session/abc"))) == nil)
        #expect(Route.from(url: try #require(URL(string: "codeg://session"))) == nil)
        #expect(Route.conversationID(linkedBy: try #require(URL(string: "codeg://project/3"))) == nil)
        #expect(Route.conversationID(linkedBy: try #require(URL(string: "https://example.com/session/7"))) == nil)
    }

    @Test func anAskDraftStartsInTheMainConversationsFolder() {
        let ask = AskDraft(parentConversationID: 12, folderID: 4, agentType: .codex, initialText: "> x\n")
        let request = NewSessionRequest(preselectedFolderID: 9, ask: ask)
        #expect(request.preselectedFolderID == 4)
        #expect(request.ask == ask)
        #expect(NewSessionRequest(preselectedFolderID: 9).preselectedFolderID == 9)
    }
}
