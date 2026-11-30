import Foundation
import Testing
@testable import Codeg

/// The editor's merge rules (appendix E §E.7.1 item 10, sync plan §3.6
/// "看板编辑"): only touched fields are written, onto the row read right
/// before saving; the untouched agent selection is never echoed back on
/// 0.48+ (`selectionUntouched: true`) and is the fresh row's own below it.
/// Names follow the Android `TaskDraftTest`.
@Suite struct TaskDraftTests {
    private var opened: WorkTask {
        get throws {
            var t = try WorkTaskFixtures.full
            t.status = .failed
            t.conversationId = nil
            t.conversationSelection = nil
            return t
        }
    }

    private func text(_ body: WorkTaskUpdateBody) -> String { String(decoding: WorkTaskRequests.update(body), as: UTF8.self) }

    private static let imageOnly: [JSONValue] = [.object(["type": .string("image"), "uri": .string("upload://1")])]

    @Test func onlyTheTitleChangedConfigGoesBackExactlyAsTheServerHasItWithSelectionUntouched() throws {
        let opened = try opened
        let body = try TaskDraft.forEdit(opened).with(title: "New title").updateBody(fresh: opened, selectionFlags: true)
        #expect(body.draft.title == "New title")
        #expect(body.draft.config == opened.config)
        #expect(body.selectionUntouched == true)
        #expect(body.selectionReset == false)
        #expect(text(body).contains(#""selectionUntouched":true"#))
    }

    @Test func untouchedSelectionIsTheFreshRowsNeverTheOneTheEditorOpenedOn() throws {
        let opened = try opened
        var fresh = opened
        // The desktop picked another model meanwhile.
        fresh.config["config_values"] = .object(["model": .string("sonnet")])
        let withFlags = try TaskDraft.forEdit(opened).with(title: "T").updateBody(fresh: fresh, selectionFlags: true)
        #expect(withFlags.draft.config["config_values"] == fresh.config["config_values"])
        // An older server stores what it gets: the fresh tuple, and no flags at all.
        let old = try TaskDraft.forEdit(opened).with(title: "T").updateBody(fresh: fresh, selectionFlags: false)
        #expect(old.draft.config["config_values"] == fresh.config["config_values"])
        #expect(old.selectionUntouched == nil)
        #expect(old.selectionReset == nil)
        #expect(!text(old).contains("selection"))
    }

    @Test func aDescriptionEditReplacesTheOneTextBlockOnly() throws {
        let opened = try opened
        let config = try TaskDraft.forEdit(opened).with(description: "  Validate on submit  ").updateBody(fresh: opened, selectionFlags: true).draft.config
        #expect(config["display_text"] == .string("Validate on submit"))
        #expect(config["prompt_blocks"] == .array([.object(["type": .string("text"), "text": .string("Validate on submit")])]))
        #expect(config["deliverable"] == opened.config["deliverable"])
        #expect(config["label_snapshot"] == opened.config["label_snapshot"])
    }

    @Test func aDescriptionWithAttachmentsIsReadOnlyAndItsBlocksGoBackVerbatim() throws {
        var withRef = try opened
        let blocks: [JSONValue] = [
            .object(["type": .string("text"), "text": .string("see")]),
            .object(["type": .string("resource_link"), "uri": .string("file:///src/a.kt"), "name": .string("a.kt")]),
        ]
        withRef.config["prompt_blocks"] = .array(blocks)
        let draft = TaskDraft.forEdit(withRef)
        #expect(!draft.descriptionEditable)
        let body = try draft.with(title: "T").updateBody(fresh: withRef, selectionFlags: true)
        #expect(body.draft.config["prompt_blocks"] == .array(blocks))
        #expect(TaskDraft.isPlainTextBlocks(nil))
        #expect(TaskDraft.isPlainTextBlocks([]))
    }

    @Test func aTouchedFieldChangedElsewhereStopsTheSaveAnUntouchedOneIsTakenFromTheServer() throws {
        let opened = try opened
        var renamed = opened
        renamed.title = "Desktop title"
        #expect(throws: TaskChangedElsewhere.self) {
            try TaskDraft.forEdit(opened).with(title: "Phone title").updateBody(fresh: renamed, selectionFlags: true)
        }
        do {
            _ = try TaskDraft.forEdit(opened).with(title: "Phone title").updateBody(fresh: renamed, selectionFlags: true)
        } catch let error as TaskChangedElsewhere {
            #expect(error.fields.contains(.editedFields))
        }
        // Editing only the base branch keeps the desktop's new title.
        let body = try TaskDraft.forEdit(opened).with(baseBranch: "dev").updateBody(fresh: renamed, selectionFlags: true)
        #expect(body.draft.title == "Desktop title")
        #expect(body.draft.config["base_branch"] == .string("dev"))
    }

    @Test func aTaskThatStartedMeanwhileCannotBeEdited() throws {
        let opened = try opened
        var running = opened
        running.status = .running
        running.runSeq += 1
        do {
            _ = try TaskDraft.forEdit(opened).with(title: "x").updateBody(fresh: running, selectionFlags: true)
            Issue.record("expected a conflict")
        } catch let error as TaskChangedElsewhere {
            #expect(error.fields.contains(.status))
        }
    }

    @Test func pickingAnAgentWritesItsOwnTupleInheritIsAResetOn048AndAnEmptyTupleBelow() throws {
        let opened = try opened
        let picked = try TaskDraft.forEdit(opened).with(agent: .agent(wire: "codex", label: "Codex")).updateBody(fresh: opened, selectionFlags: true)
        #expect(picked.draft.config["agent_type"] == .string("codex"))
        #expect(picked.draft.config["mode_id"] == .null)
        #expect(picked.draft.config["config_values"] == .object([:]))
        #expect(picked.draft.config["label_snapshot"] == .object(["agent_label": .string("Codex")]))
        #expect(picked.selectionUntouched == false)
        #expect(picked.selectionReset == false)

        let reset = try TaskDraft.forEdit(opened).with(agent: .inherit).updateBody(fresh: opened, selectionFlags: true)
        #expect(reset.selectionReset == true)
        #expect(reset.selectionUntouched == false)
        #expect(reset.draft.config["config_values"] == opened.config["config_values"])

        let old = try TaskDraft.forEdit(opened).with(agent: .inherit).updateBody(fresh: opened, selectionFlags: false)
        #expect(old.draft.config["agent_type"] == .null)
        #expect(old.draft.config["label_snapshot"] == nil)
        #expect(old.selectionReset == nil)

        // Picking the agent the task already has changes nothing.
        let same = try TaskDraft.forEdit(opened).with(agent: .agent(wire: "claude_code", label: "Claude Code")).updateBody(fresh: opened, selectionFlags: true)
        #expect(same.selectionUntouched == true)
        #expect(same.draft.config == opened.config)
    }

    @Test func aTaskBoundToAConversationKeepsItsAgent() throws {
        let opened = try opened
        var bound = opened
        bound.conversationId = 881
        #expect(TaskDraft.forEdit(bound).agentLocked())
        #expect(!TaskDraft.forEdit(bound).agentLocked(replacesConversation: true))
        // It got a conversation since the editor opened: a picked agent is refused.
        #expect(throws: TaskChangedElsewhere.self) {
            try TaskDraft.forEdit(opened).with(agent: .agent(wire: "codex", label: "Codex")).updateBody(fresh: bound, selectionFlags: true)
        }
    }

    @Test func createInheritTravelsAsAgentTypeNullATemplateBringsTitleAndDescriptionOnly() throws {
        let body = try TaskDraft.forNew(folderID: 3).with(title: " T ").with(description: "Do it").createBody()
        #expect(body.folderID == 3)
        #expect(body.title == "T")
        #expect(String(decoding: WorkTaskRequests.create(body), as: UTF8.self)
                == #"{"draft":{"config":{"agent_type":null,"base_branch":null,"config_values":{},"display_text":"Do it","mode_id":null,"prompt_blocks":[{"text":"Do it","type":"text"}]},"folder_id":3,"title":"T"}}"#)
        let template = WorkTaskTemplate(id: 1, name: "Lint", title: "Run lint",
                                        config: ["display_text": .string("pnpm lint"), "agent_type": .string("codex")])
        let fromTemplate = TaskDraft.forNew(folderID: 3).with(template: template)
        #expect(fromTemplate.title == "Run lint")
        #expect(fromTemplate.description == "pnpm lint")
        #expect(fromTemplate.agent == .inherit)
        #expect(TaskDraft.forNew(folderID: nil).with(title: "a").with(description: "b").problem == .folder)
        #expect(TaskDraft.forNew(folderID: 1).problem == .title)
    }

    @Test func folderAndBaseBranchAreFixedOnceTheTaskHasAWorktreeOrCameFromAForgeItem() throws {
        let v046 = try WorkTaskFixtures.v046
        #expect(TaskDraft.forEdit(v046).folderEditable)
        var forge = v046
        forge.sourceKind = "forge_issue"
        #expect(!TaskDraft.forEdit(forge).folderEditable)
        #expect(!TaskDraft.forEdit(try opened).folderEditable)
        #expect(!TaskDraft.forEdit(try opened).baseBranchEditable)
        #expect(TaskDraft.forEdit(v046).baseBranchEditable)
    }

    /// Review item 6.
    @Test func anAttachmentOnlyTaskCanBeEditedItsBlocksKept() throws {
        var shot = try opened
        shot.config["prompt_blocks"] = .array(Self.imageOnly)
        shot.config["display_text"] = .string("")
        let draft = TaskDraft.forEdit(shot).with(title: "Renamed")
        #expect(draft.problem == nil)
        let body = try draft.updateBody(fresh: shot, selectionFlags: true)
        #expect(body.draft.config["prompt_blocks"] == .array(Self.imageOnly))
        // Plain text blanked by hand is still no brief.
        #expect(TaskDraft.forEdit(try opened).with(description: "  ").problem == .description)
    }

    /// Review item 7.
    @Test func reloadAfterAConflictRebuildsOnTheFreshRowADescriptionThatGainedAnAttachmentIsLeftAlone() throws {
        let opened = try opened
        let draft = TaskDraft.forEdit(opened).with(title: "Phone title").with(description: "phone text")
        var fresh = opened
        fresh.title = "Desktop title"
        fresh.config["prompt_blocks"] = .array(Self.imageOnly)
        let rebased = draft.rebased(on: fresh)
        #expect(rebased.original == fresh)
        #expect(!rebased.descriptionEditable)
        #expect(!rebased.touched.contains(.description))
        #expect(rebased.title == "Phone title")
        let body = try rebased.updateBody(fresh: fresh, selectionFlags: true)
        #expect(body.draft.config["prompt_blocks"] == .array(Self.imageOnly))
        #expect(body.draft.title == "Phone title")
        // A description still plain text keeps the phone's edit.
        var plain = opened
        plain.title = "Desktop title"
        #expect(try draft.rebased(on: plain).updateBody(fresh: plain, selectionFlags: true).draft.config["display_text"] == .string("phone text"))
    }
}
