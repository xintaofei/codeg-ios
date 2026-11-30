import Foundation
import Testing
@testable import Codeg

/// Saving and deleting templates from the editor (desktop `saveTemplate`):
/// the draft's title and description, the agent only when one was picked,
/// never a base branch; a same-named template is replaced only after a yes, a
/// delete asks first. Names follow the Android `TaskTemplatesTest`.
@MainActor
@Suite struct TaskTemplatesTests {
    let server = WorkTaskServer()
    static let saved = WorkTaskTemplate(id: 5, name: "Lint", title: "Lint")

    private func writes() async -> TaskWrites {
        let caps = await BoardTest.capabilities("0.50.1")
        let server = self.server
        return TaskWrites(capabilities: caps, backendFor: { _ in server })
    }

    @Test func aNewTemplateIsTheDraftsTitleAndDescriptionItsPickedAgentAndNeverABaseBranch() async {
        let writes = await writes()
        writes.openNew(folderID: 3)
        writes.updateDraft {
            $0.with(title: " Lint ").with(description: "pnpm lint").with(baseBranch: "dev")
                .with(agent: .agent(wire: "codex", label: "Codex CLI"))
        }
        await writes.saveTemplate()
        #expect(await server.sentTo("work_task_template_save") == [
            #"{"draft":{"config":{"agent_type":"codex","config_values":{},"display_text":"pnpm lint","label_snapshot":{"agent_label":"Codex CLI"},"mode_id":null,"prompt_blocks":[{"text":"pnpm lint","type":"text"}]},"name":"Lint","title":"Lint"}}"#,
        ])
        #expect(writes.editor?.templateBusy == false)
        #expect(writes.editor?.templates != nil)
    }

    @Test func aTemplateOfTheSameNameIsReplacedOnlyAfterAYes() async {
        let writes = await writes()
        await server.set(templates: [Self.saved])
        writes.openNew(folderID: 3)
        writes.updateDraft { $0.with(title: "Lint").with(description: "new text") }
        await writes.saveTemplate()
        #expect(await server.sentTo("work_task_template_save").isEmpty)
        #expect(writes.editor?.templateConfirm == .overwrite(Self.saved))
        await writes.confirmTemplate()
        #expect(await server.sentTo("work_task_template_save").first?.contains(#""display_text":"new text""#) == true)
        #expect(writes.editor?.templateConfirm == nil)
    }

    @Test func deletingATemplateAsksFirstThenDropsItFromTheList() async {
        let writes = await writes()
        await server.set(templates: [Self.saved])
        writes.openNew(folderID: 3)
        await writes.loadTemplates()
        let template = writes.editor?.templates?.first
        #expect(template == Self.saved)
        writes.requestDeleteTemplate(Self.saved)
        #expect(await server.sentTo("work_task_template_delete").isEmpty)
        await writes.confirmTemplate()
        #expect(await server.sentTo("work_task_template_delete") == [#"{"id":5}"#])
        #expect(writes.editor?.templates?.isEmpty == true)
    }

    @Test func anEditedToDosUntouchedDescriptionGoesIntoTheTemplateAsStored() throws {
        let task = try WorkTaskFixtures.full
        let body = TaskDraft.forEdit(task).templateBody()
        #expect(body.config["prompt_blocks"] == task.promptBlocks.map(JSONValue.array))
        #expect(body.config["agent_type"] == .null)
        #expect(body.config["base_branch"] == nil)
    }
}
