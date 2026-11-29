import Foundation
import Testing
@testable import Codeg

/// Plan U8: the personal assistant's dispatched work (`source:
/// "personal_agent"`, codeg ≥ 0.49) never lists — filtered once where every
/// list reads conversations — while a codeg-cli session and an ordinary one do.
@MainActor
@Suite struct AssistantWorkFilterTests {
    private static let list = #"""
    [{"id": 1, "folder_id": 10, "agent_type": "codex", "status": "completed", "message_count": 2,
      "created_at": "2026-11-29T00:00:00Z", "updated_at": "2026-11-29T00:00:00Z"},
     {"id": 2, "folder_id": 77, "agent_type": "claude_code", "status": "in_progress", "message_count": 1,
      "created_at": "2026-11-29T00:00:00Z", "updated_at": "2026-11-29T00:00:00Z", "kind": "chat",
      "source": "personal_agent", "bot_uid": "b-1", "assistant_name": "Ada"},
     {"id": 3, "folder_id": 10, "agent_type": "codex", "status": "completed", "message_count": 4,
      "created_at": "2026-11-29T00:00:00Z", "updated_at": "2026-11-29T00:00:00Z",
      "source": "personal_agent", "bot_uid": "b-1"},
     {"id": 4, "folder_id": 10, "agent_type": "codex", "status": "completed", "message_count": 1,
      "created_at": "2026-11-29T00:00:00Z", "updated_at": "2026-11-29T00:00:00Z", "source": "cli"}]
    """#

    @Test func sourceDecodes() throws {
        let rows = try CodegJSON.decoder.decode([ConversationSummary].self, from: Data(Self.list.utf8))
        #expect(rows.map(\.source) == [nil, "personal_agent", "personal_agent", "cli"])
        #expect(rows.map(\.isAssistantWork) == [false, true, true, false])
        #expect(rows[1].kind == .chat)
    }

    @Test func theListEntryPointDropsAssistantWorkOnly() throws {
        let listed = try CodegClient.listedConversations(from: Data(Self.list.utf8))
        #expect(listed.map(\.id) == [1, 4])
    }

    @Test func personalAndChatFoldersAreNotUserFolders() throws {
        let kinds = try CodegJSON.decoder.decode([FolderKind].self, from: Data(#"["regular","chat","personal","future"]"#.utf8))
        #expect(kinds == [.regular, .chat, .personal, .other])
        #expect(kinds.map(\.isUserFolder) == [true, false, false, true])
    }

    /// Before the open-folders read lands the groups fall back to the full
    /// folder set — without the assistant's folder or chat scratch folders,
    /// which would otherwise show as empty groups.
    @Test func fallbackGroupsSkipAssistantAndChatFolders() throws {
        let model = SessionListViewModel(client: CodegClient(baseURL: URL(string: "http://127.0.0.1:9")!, token: ""))
        let rows = try CodegClient.listedConversations(from: Data(Self.list.utf8))
        model.adopt(folders: [TagFixtures.folder(10), TagFixtures.folder(77, kind: .chat),
                              TagFixtures.folder(88, kind: .personal, name: "Personal agent")],
                    openFolders: nil, conversations: rows)
        let groups = model.folderGroups(searchText: "")
        #expect(groups.map(\.folder.id) == [10])
        #expect(groups.first?.conversations.map(\.id) == [4, 1] || groups.first?.conversations.map(\.id) == [1, 4])
        #expect(model.ungrouped(searchText: "").isEmpty)
    }
}
