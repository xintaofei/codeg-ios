import Foundation
import Testing
@testable import Codeg

/// A to-do from a chat message (desktop `TaskFromMessageHost`): the text as
/// its description, the first line as its title, filed under the
/// conversation's project. Names follow the Android `TaskFromMessageTest`.
@MainActor
@Suite struct TaskFromMessageTests {
    static let folders = [
        WorkTaskFixtures.folder(3, name: "app"),
        WorkTaskFixtures.folder(17, name: "app-task-42", parentId: 3),
        WorkTaskFixtures.folder(9, name: "Chats", kind: .chat),
    ]

    @Test func aWorktreesConversationFilesItsToDoUnderTheProjectAChatFoldersUnderNone() {
        #expect(projectFolderFor(3, folders: Self.folders) == 3)
        #expect(projectFolderFor(17, folders: Self.folders) == 3)
        #expect(projectFolderFor(9, folders: Self.folders) == nil)
        #expect(projectFolderFor(nil, folders: Self.folders) == nil)
        #expect(projectFolderFor(404, folders: Self.folders) == nil)
    }

    @Test func aToDoFromAChatMessageTakesTheTextItsFirstLineAsTheTitle() {
        let d = TaskDraft.fromMessage("  Fix the login page\nIt breaks on Safari.  ", folderID: 3)
        #expect(d.title == "Fix the login page")
        #expect(d.description == "Fix the login page\nIt breaks on Safari.")
        #expect(d.folderID == 3)
    }

    @Test func theMessageOpensTheEditorAsANewToDoAndIsCreatedAsTypedInTheProject() async {
        let caps = await BoardTest.capabilities("0.50.1")
        let server = WorkTaskServer()
        await server.set(folders: Self.folders)
        let writes = TaskWrites(capabilities: caps, backendFor: { _ in server })
        writes.openFromMessage("Fix the login page\nIt breaks on Safari.", conversationFolderID: 17)
        _ = await BoardTest.eventually { writes.editor?.draft.folderID == 3 }
        #expect(writes.editor?.draft.folderID == 3)
        #expect(writes.editor?.draft.title == "Fix the login page")
        await writes.saveEditor()
        #expect(await server.sentTo("work_task_create") == [
            #"{"draft":{"config":{"agent_type":null,"base_branch":null,"config_values":{},"display_text":"Fix the login page\nIt breaks on Safari.","mode_id":null,"prompt_blocks":[{"text":"Fix the login page\nIt breaks on Safari.","type":"text"}]},"folder_id":3,"title":"Fix the login page"}}"#,
        ])
        #expect(writes.navigations == [.created(taskID: 900)])
        #expect(writes.notices == [.createdFromMessage(title: "Fix the login page")])
    }
}
