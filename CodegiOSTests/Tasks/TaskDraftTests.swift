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

    @Test func aDescriptionWithReferencesIsReadOnlyAndItsBlocksGoBackVerbatim() throws {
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

    private static func image(_ uri: String) -> JSONValue { .object(["type": .string("image"), "uri": .string(uri)]) }

    private var withImage: WorkTask {
        get throws {
            var t = try opened
            t.config["prompt_blocks"] = .array([.object(["type": .string("text"), "text": .string("see")]), Self.image("upload://1")])
            t.config["display_text"] = .string("see")
            return t
        }
    }

    @Test func aDescriptionWithImagesIsEditedHereTheTextReplacedTheImagesKeptAddedOrRemoved() throws {
        let withImage = try withImage
        let draft = TaskDraft.forEdit(withImage)
        #expect(draft.descriptionEditable)
        #expect(draft.images == [Self.image("upload://1")])
        // Only the text: the stored image stays, after the new prose.
        let text = try draft.with(description: "look here").updateBody(fresh: withImage, selectionFlags: true).draft.config
        #expect(text["prompt_blocks"] == .array([.object(["type": .string("text"), "text": .string("look here")]), Self.image("upload://1")]))
        // A picked image goes after the stored one, as its own block; the text is untouched.
        let picked = DescriptionBlocks.image(base64: "QUJD", mimeType: "image/png")
        let added = try draft.with(images: draft.images + [picked]).updateBody(fresh: withImage, selectionFlags: true).draft.config
        #expect(added["prompt_blocks"] == .array([.object(["type": .string("text"), "text": .string("see")]), Self.image("upload://1"), picked]))
        #expect(added["display_text"] == .string("see"))
        // Removing the only image leaves plain text.
        let removed = try draft.with(images: []).updateBody(fresh: withImage, selectionFlags: true).draft.config
        #expect(removed["prompt_blocks"] == .array([.object(["type": .string("text"), "text": .string("see")])]))
        // An image-only brief has no empty text block in front, and is a brief.
        let only = try draft.with(description: "").updateBody(fresh: withImage, selectionFlags: true).draft.config
        #expect(only["prompt_blocks"] == .array([Self.image("upload://1")]))
        #expect(draft.with(description: "").problem == nil)
        #expect(draft.with(description: "").with(images: []).problem == .description)
    }

    @Test func anImageChangeOverADescriptionTheDesktopChangedSinceStopsTheSaveAndAReloadKeepsTheDesktopsImages() throws {
        let withImage = try withImage
        var desktop = withImage
        desktop.config["prompt_blocks"] = .array((withImage.promptBlocks ?? []) + [Self.image("upload://2")])
        let draft = TaskDraft.forEdit(withImage).with(description: "phone text")
        do {
            _ = try draft.updateBody(fresh: desktop, selectionFlags: true)
            Issue.record("expected a conflict")
        } catch let error as TaskChangedElsewhere {
            #expect(error.fields.contains(.editedFields))
        }
        // The text carries over knowingly; the image set the phone didn't touch is the desktop's.
        let blocks = try draft.rebased(on: desktop).updateBody(fresh: desktop, selectionFlags: true).draft.config["prompt_blocks"]?.arrayValue ?? []
        #expect(blocks.first?["text"]?.stringValue == "phone text")
        #expect(Array(blocks.dropFirst()) == [Self.image("upload://1"), Self.image("upload://2")])
    }

    @Test func aTemplateWithImagesBringsThemAsTheDescriptionsImages() throws {
        let template = WorkTaskTemplate(id: 1, name: "Shot", title: "Fix the layout",
                                        config: ["display_text": .string("like this"), "prompt_blocks": .array(try withImage.promptBlocks ?? [])])
        let d = TaskDraft.forNew(folderID: 3).with(template: template)
        #expect(d.templateBlocks == nil)
        #expect(d.images == [Self.image("upload://1")])
        #expect(try d.createBody().config["prompt_blocks"] == .array([.object(["type": .string("text"), "text": .string("like this")]), Self.image("upload://1")]))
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

    private static let reference: [JSONValue] = [
        .object(["type": .string("text"), "text": .string("see")]),
        .object(["type": .string("resource_link"), "uri": .string("file:///a.kt"), "name": .string("a.kt")]),
    ]

    /// Review item 7 (Android `reload after a conflict rebuilds on the fresh
    /// row - the desktop's new image and reference stay`).
    @Test func reloadAfterAConflictRebuildsOnTheFreshRowTheDesktopsNewImageAndReferenceStay() throws {
        let opened = try opened
        let draft = TaskDraft.forEdit(opened).with(title: "Phone title").with(description: "phone text")
        var fresh = opened
        fresh.title = "Desktop title"
        fresh.config["prompt_blocks"] = .array(Self.imageOnly)
        let rebased = draft.rebased(on: fresh)
        #expect(rebased.original == fresh)
        #expect(rebased.title == "Phone title")
        let body = try rebased.updateBody(fresh: fresh, selectionFlags: true)
        // The phone's text over the desktop's new image, which stays.
        #expect(body.draft.config["prompt_blocks"]?.arrayValue?.last == Self.imageOnly[0])
        #expect(body.draft.title == "Phone title")
        // A description that gained a reference is left as the server has it.
        var withRef = opened
        withRef.title = "Desktop title"
        withRef.config["prompt_blocks"] = .array(Self.reference)
        let locked = draft.rebased(on: withRef)
        #expect(!locked.descriptionEditable)
        #expect(!locked.touched.contains(.description))
        #expect(try locked.updateBody(fresh: withRef, selectionFlags: true).draft.config["prompt_blocks"] == .array(Self.reference))
        // A description still plain text keeps the phone's edit.
        var plain = opened
        plain.title = "Desktop title"
        #expect(try draft.rebased(on: plain).updateBody(fresh: plain, selectionFlags: true).draft.config["display_text"] == .string("phone text"))
    }

    /// Review fix 1 / Android round 2 item 5: a template over a description
    /// with references brings its title only, and the builder never rewrites one.
    @Test func aTemplateBringsOnlyItsTitleOntoADescriptionWithReferencesAndTheBuilderNeverRewritesOne() throws {
        var task = try opened
        task.config["prompt_blocks"] = .array(Self.reference)
        task.config["display_text"] = .string("see")
        let template = WorkTaskTemplate(id: 1, name: "Lint", title: "Run lint",
                                        config: ["display_text": .string("pnpm lint"), "prompt_blocks": .array([.object(["type": .string("text"), "text": .string("pnpm lint")])])])
        let draft = TaskDraft.forEdit(task).with(template: template)
        #expect(draft.descriptionLocked)
        #expect(draft.title == "Run lint")
        #expect(!draft.touched.contains(.description))
        #expect(draft.with(description: "typed") == draft)
        #expect(try draft.updateBody(fresh: task, selectionFlags: true).draft.config["prompt_blocks"] == .array(Self.reference))
        // Even a draft that claims a description edit can't rewrite it.
        var forced = TaskDraft.forEdit(task)
        forced.description = "plain"
        forced.touched.insert(.description)
        #expect(try forced.updateBody(fresh: task, selectionFlags: true).draft.config["prompt_blocks"] == .array(Self.reference))
    }

    /// Review fix 4: a branch (or "inherit project settings") picked for one
    /// project doesn't follow the to-do into another one moved to elsewhere.
    @Test func aBaseBranchOrInheritEditStopsWhenTheToDoMovedToAnotherProject() throws {
        let opened = try WorkTaskFixtures.v046
        var moved = opened
        moved.folderId = 4
        do {
            _ = try TaskDraft.forEdit(opened).with(baseBranch: "release-a").updateBody(fresh: moved, selectionFlags: true)
            Issue.record("expected a conflict")
        } catch let error as TaskChangedElsewhere {
            #expect(error.fields.contains(.editedFields))
        }
        #expect(throws: TaskChangedElsewhere.self) {
            try TaskDraft.forEdit(opened).with(agent: .inherit).updateBody(fresh: moved, selectionFlags: true)
        }
        // A title edit isn't project-bound, and goes over the move.
        let title = try TaskDraft.forEdit(opened).with(title: "Renamed").updateBody(fresh: moved, selectionFlags: true)
        #expect(title.draft.folderID == 4)
        // Reload: the fields show the new project's, and the editor says why.
        let rebased = TaskDraft.forEdit(opened).with(baseBranch: "release-a").with(agent: .inherit).with(title: "T").rebased(on: moved)
        #expect(rebased.projectChangedElsewhere)
        #expect(rebased.baseBranch == "")
        #expect(!rebased.touched.contains(.baseBranch))
        #expect(rebased.agent == .untouched)
        #expect(rebased.title == "T")
        let body = try rebased.updateBody(fresh: moved, selectionFlags: true)
        #expect(body.draft.folderID == 4)
        #expect(body.draft.config["base_branch"] == nil)
        #expect(body.selectionUntouched == true)
    }
}
