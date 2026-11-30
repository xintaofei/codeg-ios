import Foundation
import Testing
@testable import Codeg

/// Regressions for the Android P3/P4 review rounds, built in from the start
/// here: same-round changes stop an open action, a reload keeps the desktop's
/// images (and waits for the phone's still being prepared), a save waits for
/// images being prepared, start all / archive all, images on a follow-up or
/// retry, an edit of a task archived or moved since. Names follow the Android
/// `TaskReviewFixesTest` and `TaskReviewRound2Test`.
@MainActor
@Suite struct TaskReviewFixesTests {
    let server = WorkTaskServer()

    private func writes() async -> TaskWrites {
        let caps = await BoardTest.capabilities("0.50.1")
        let server = self.server
        return TaskWrites(capabilities: caps, backendFor: { _ in server })
    }

    private static let queued: JSONValue = .object(["delete_worktree": .bool(true), "queued_at": .string("2026-11-29T03:00:00Z")])
    private static let picked = DescriptionBlocks.image(base64: "QUJD", mimeType: "image/png")

    // MARK: 1. Same-round changes

    @Test func aFollowUpIsNotSentOnceTheDesktopQueuedTheTaskForMergeInTheSameRound() async {
        let writes = await writes()
        var queued = TaskRunWritesTests.review
        queued.mergeQueued = Self.queued
        await server.set(queued)
        writes.requestFollowUp(TaskRunWritesTests.review)
        writes.editDialog { $0.text = "one more thing" }
        await writes.confirmDialog()
        #expect(await server.sentTo("work_task_return").isEmpty)
        #expect(writes.notices == [.changedElsewhere])
    }

    @Test func aRetryDoesNotReviveATaskArchivedAfterTheDialogOpened() async {
        let writes = await writes()
        let failed = TaskRunWritesTests.task(.failed)
        var archived = failed
        archived.archivedAt = BoardTest.date("2026-11-29T04:00:00Z")
        await server.set(archived)
        writes.requestRestart(failed, kind: .retry)
        await writes.confirmDialog()
        #expect(await server.sentTo("work_task_retry").isEmpty)
    }

    @Test func anActionNoLongerOnOfferForTheFreshRowIsNotSentACompleteOnceChangesAppeared() async {
        let writes = await writes()
        var empty = TaskRunWritesTests.review
        empty.filesChanged = 0
        var changed = empty
        changed.filesChanged = 3
        await server.set(changed)
        writes.requestComplete(empty)
        _ = await BoardTest.eventually { writes.dialog?.seeded == true }
        await writes.confirmDialog()
        #expect(await server.sentTo("work_task_complete").isEmpty)
        #expect(isStillOffered(.stopWaiting, TaskRunWritesTests.task(.running)))
        #expect(isStillOffered(.cancel, TaskRunWritesTests.task(.awaitingInput)))
        var parked = TaskRunWritesTests.review
        parked.mergeQueued = Self.queued
        #expect(!isStillOffered(.followUp, parked))
    }

    // MARK: Images in the editor

    private static func image(_ uri: String) -> JSONValue { .object(["type": .string("image"), "uri": .string(uri)]) }

    static func withImages(_ images: [JSONValue]) -> WorkTask {
        var t = TaskRunWritesTests.task(.failed)
        t.conversationId = nil
        t.config = ["prompt_blocks": .array([.object(["type": .string("text"), "text": .string("see")])] + images),
                    "display_text": .string("see")]
        return t
    }

    @Test func aReloadReAppliesThePhonesImageChangesToTheDesktopsListAndAsksForALook() throws {
        let opened = Self.withImages([Self.image("a"), Self.image("b")])
        // Phone: removed b, added c. Desktop meanwhile: added d.
        let draft = TaskDraft.forEdit(opened).with(images: [Self.image("a"), Self.image("c")])
        let fresh = Self.withImages([Self.image("a"), Self.image("b"), Self.image("d")])
        let rebased = draft.rebased(on: fresh)
        #expect(rebased.images == [Self.image("a"), Self.image("d"), Self.image("c")])
        #expect(rebased.imagesToReview)
        #expect(rebased.problem == .imagesToReview)
        let blocks = try rebased.imagesReviewed().updateBody(fresh: fresh, selectionFlags: true).draft.config["prompt_blocks"]?.arrayValue ?? []
        #expect(Array(blocks.dropFirst()) == [Self.image("a"), Self.image("d"), Self.image("c")])
        // Nothing changed elsewhere: no question.
        #expect(!draft.rebased(on: opened).imagesToReview)
    }

    @Test func saveAndSaveAsTemplateWaitWhilePickedImagesAreBeingPrepared() async {
        let writes = await writes()
        writes.openNew(folderID: 3)
        writes.updateDraft { $0.with(title: "T").with(description: "D") }
        let gate = Gate()
        writes.attachEditorImages(requested: 1) { await gate.wait(); return [Self.picked] }
        #expect(writes.editor?.preparingImages == 1)
        #expect(!writes.canSaveEditor)
        await writes.saveEditor()
        await writes.saveTemplate()
        #expect(await server.sentTo("work_task_create").isEmpty)
        #expect(await server.sentTo("work_task_template_list").isEmpty)
        #expect(writes.editor?.problem == .imagesPreparing)
        await gate.open()
        _ = await BoardTest.eventually { writes.editor?.preparingImages == 0 }
        await writes.saveEditor()
        #expect(await server.sentTo("work_task_create").first?.contains(#""data":"QUJD""#) == true)
    }

    // MARK: Start all, archive all, note images

    private static func todo(_ id: Int, folder: Int = 3, planned: Bool = false) -> WorkTask {
        WorkTask(id: id, folderId: folder, title: "T\(id)", status: .todo,
                 scheduledAt: planned ? BoardTest.date("2026-12-01T09:00:00Z") : nil)
    }

    @Test func startAllClaimsTheUnplannedToDosShownOnlyWhileTheProjectStillHoldsExactlyThose() async {
        let writes = await writes()
        let column = [Self.todo(1), Self.todo(2), Self.todo(3, planned: true)]
        await server.set(lists: [column, column + [Self.todo(4)]])
        await server.setStartAllCount(2)
        writes.requestStartAll(folderID: 3, todoColumn: column)
        #expect(writes.bulk?.tasks.map(\.id) == [1, 2])
        await writes.confirmBulk()
        #expect(await server.sentTo("work_task_start_all") == [#"{"folderId":3}"#])
        #expect(writes.notices.last == .startedAll(2))
        #expect(writes.bulk == nil)
        // A to-do added on the desktop since: nothing is started.
        writes.settleAll()
        writes.requestStartAll(folderID: 3, todoColumn: column)
        await writes.confirmBulk()
        #expect(await server.sentTo("work_task_start_all").count == 1)
        #expect(writes.notices.last == .changedElsewhere)
    }

    @Test func aGlobalStartAllStopsOnAToDoMovedToAnotherProjectMeanwhile() async {
        let writes = await writes()
        await server.set(lists: [[Self.todo(1, folder: 4)]])
        writes.requestStartAll(folderID: nil, todoColumn: [Self.todo(1)])
        await writes.confirmBulk()
        #expect(await server.sentTo("work_task_start_all").isEmpty)
        #expect(await server.sentTo("work_task_list") == ["{}"])
    }

    @Test func archiveAllArchivesTheFinishedRowsShownAndLeavesOneThatChanged() async {
        let writes = await writes()
        let done = WorkTask(id: 5, folderId: 3, status: .done)
        let canceled = WorkTask(id: 6, folderId: 3, status: .canceled)
        let deferredReview = WorkTask(id: 7, folderId: 3, status: .review, deferredAt: BoardTest.date("2026-11-29T04:00:00Z"))
        await server.set(done)
        // Task 6 was requeued on the desktop since: it is a to-do now.
        var requeued = canceled
        requeued.status = .todo
        await server.set(requeued)
        writes.requestArchiveAll(doneColumn: [done, canceled, deferredReview])
        #expect(writes.bulk?.tasks.map(\.id) == [5, 6])
        await writes.confirmBulk()
        #expect(await server.sentTo("work_task_archive") == [#"{"archived":true,"id":5}"#])
        #expect(writes.notices.last == .archivedAll(count: 1, skipped: 1))
    }

    @Test func aFollowUpAndARetryCarryTheirImagesAsBlocksAndWaitWhileTheyArePrepared() async {
        let writes = await writes()
        let review = TaskRunWritesTests.review
        await server.set(review)
        writes.requestFollowUp(review)
        let gate = Gate()
        writes.attachDialogImages(requested: 1) { await gate.wait(); return [Self.picked] }
        #expect(writes.dialog?.canConfirm == false)
        await gate.open()
        _ = await BoardTest.eventually { writes.dialog?.preparing == 0 }
        // An image alone is a follow-up (the server takes blocks without text).
        #expect(writes.dialog?.canConfirm == true)
        await writes.confirmDialog()
        #expect(await server.sentTo("work_task_return") == [
            #"{"blocks":[{"data":"QUJD","mime_type":"image/png","type":"image"}],"feedback":"","id":42,"intent":"revise"}"#,
        ])

        let failed = TaskRunWritesTests.task(.failed)
        await server.set(failed)
        writes.settleAll()
        writes.requestRestart(failed, kind: .retry)
        writes.attachDialogImages(requested: 1) { [Self.picked] }
        _ = await BoardTest.eventually { writes.dialog?.images.count == 1 }
        await writes.confirmDialog()
        #expect(await server.sentTo("work_task_retry").first?.contains(#""blocks":[{"data":"QUJD","mime_type":"image/png","type":"image"}]"#) == true)
    }

    // MARK: Round 2

    @Test func anEditOfATaskArchivedOrMovedSinceIsAConflictAndAReloadTakesTheNewProjectsValues() throws {
        let editable = WorkTask(id: 42, folderId: 3, title: "T", config: ["base_branch": .string("main")], status: .todo)
        var failed = editable
        failed.status = .failed
        var archived = failed
        archived.archivedAt = BoardTest.date("2026-11-29T04:00:00Z")
        #expect(TaskDraft.forEdit(failed).with(title: "x").conflicts(with: archived).contains(.status))
        var moved = editable
        moved.folderId = 4
        moved.config = ["base_branch": .string("develop")]
        let draft = TaskDraft.forEdit(editable).with(baseBranch: "release").with(agent: .inherit)
        #expect(!draft.conflicts(with: moved).isEmpty)
        // A title edit alone goes to the task where it is now.
        #expect(TaskDraft.forEdit(editable).with(title: "x").conflicts(with: moved).isEmpty)
        let rebased = draft.rebased(on: moved)
        #expect(rebased.projectChangedElsewhere)
        #expect(rebased.baseBranch == "develop")
        #expect(rebased.agent == .untouched)
        #expect(!rebased.touched.contains(.baseBranch))
        // An explicit agent is the project's to keep either way.
        let codex = AgentChoice.agent(wire: "codex", label: "Codex CLI")
        #expect(TaskDraft.forEdit(editable).with(agent: codex).rebased(on: moved).agent == codex)
    }

    @Test func pickedImagesWaitShownWhenAReloadFindsTheDescriptionNowHoldsAReference() throws {
        let opened = Self.withImages([])
        let draft = TaskDraft.forEdit(opened).with(images: [Self.image("phone")])
        var desktop = opened
        let ref: [JSONValue] = [.object(["type": .string("text"), "text": .string("see")]),
                                .object(["type": .string("resource_link"), "uri": .string("file:///a.kt"), "name": .string("a.kt")])]
        desktop.config["prompt_blocks"] = .array(ref)
        let rebased = draft.rebased(on: desktop)
        #expect(!rebased.descriptionEditable)
        #expect(rebased.pendingImages == [Self.image("phone")])
        #expect(rebased.problem == .imagesPending)
        // Discarded knowingly: the save goes ahead, the reference stays.
        let saved = rebased.discardingPendingImages()
        #expect(saved.problem == nil)
        #expect(try saved.updateBody(fresh: desktop, selectionFlags: true).draft.config["prompt_blocks"] == .array(ref))
    }

    // MARK: Round 3

    /// Reload waits for images still being prepared (they would land after
    /// the rebuild); one that lands on a description a reload locked waits,
    /// shown, with the pending ones — never in a list a save drops.
    @Test func reloadWaitsForImagesBeingPreparedAndLateImagesOnALockedDescriptionWaitShown() async throws {
        let writes = await writes()
        let opened = Self.withImages([])
        await server.set(opened)
        writes.openEdit(opened)
        writes.updateDraft { $0.with(title: "Renamed") }
        let gate = Gate()
        writes.attachEditorImages(requested: 1) { await gate.wait(); return [Self.picked] }
        var desktop = opened
        desktop.config["prompt_blocks"] = .array([.object(["type": .string("resource_link"), "uri": .string("file:///a.kt")])])
        await server.set(desktop)
        await writes.reloadEditor()
        // Refused while the image is out: the draft is still the opened row's.
        #expect(writes.editor?.draft.original == opened)
        await gate.open()
        _ = await BoardTest.eventually { writes.editor?.preparingImages == 0 }
        #expect(writes.editor?.draft.images == [Self.picked])
        await writes.reloadEditor()
        #expect(writes.editor?.draft.original == desktop)
        #expect(writes.editor?.draft.pendingImages == [Self.picked])
        // An image picked after the lock waits with them, never into the hidden list.
        writes.attachEditorImages(requested: 1) { [DescriptionBlocks.image(base64: "REVG", mimeType: "image/png")] }
        _ = await BoardTest.eventually { writes.editor?.draft.pendingImages.count == 2 }
        #expect(writes.editor?.draft.pendingImages.count == 2)
        #expect(writes.editor?.draft.images.isEmpty == true)
        #expect(writes.editor?.draft.problem == .imagesPending)
    }

    // MARK: Review fixes (Codex, iOS P3/P4)

    /// Round 1 fix 3: a description's images all stay when another is picked;
    /// round 2 fix 3: a pick is admitted only while the whole save request —
    /// saved inline images travel in it too — stays under the server's 2 MiB
    /// body limit (with a margin), else it is left out with the notice.
    @Test func addingAPhotoNeverDropsSavedImagesAndIsAdmittedOnlyWhileTheSaveRequestFitsTheServersLimit() async {
        func inline(_ kib: Int, _ fill: Character) -> JSONValue {
            DescriptionBlocks.image(base64: Data(repeating: UInt8(fill.asciiValue ?? 65), count: kib * 1024).base64EncodedString(), mimeType: "image/png")
        }
        let writes = await writes()
        // Two saved 400 KiB images and a 100 KiB pick: about 1.2 MB encoded — kept, and added.
        let small = [inline(400, "a"), inline(400, "b")]
        let opened = Self.withImages(small)
        await server.set(opened)
        writes.openEdit(opened)
        let c = inline(100, "c")
        writes.attachEditorImages(requested: 1) { [c] }
        _ = await BoardTest.eventually { writes.editor?.draft.images.count == 3 }
        #expect(writes.editor?.draft.images == small + [c])
        #expect(writes.editor?.imagesTrimmed == false)
        writes.closeEditor()

        // Two saved 600 KiB images and a 500 KiB pick: 2.32 MB encoded, past
        // the limit — the saved ones stay, the pick is left out and said.
        let big = [inline(600, "a"), inline(600, "b")]
        let heavy = Self.withImages(big)
        await server.set(heavy)
        writes.openEdit(heavy)
        let d = inline(500, "d")
        writes.attachEditorImages(requested: 1) { [d] }
        _ = await BoardTest.eventually { writes.editor?.preparingImages == 0 && writes.editor?.imagesTrimmed == true }
        #expect(writes.editor?.draft.images == big)
        #expect(writes.editor?.imagesTrimmed == true)
        // What is admitted always fits: the save request stays under the limit.
        #expect((writes.editor?.draft.saveRequestBytes(images: big) ?? .max) <= taskRequestByteLimit)
        #expect((writes.editor?.draft.saveRequestBytes(images: big + [d]) ?? 0) > taskRequestByteLimit)

        // The pure rule: existing images always stay, whatever their size or count.
        let many = (0..<12).map { Self.image("u\($0)") }
        #expect(addingImages([Self.picked], to: many) { _ in true } == many)
        #expect(addingImages([Self.picked], to: big) { _ in false } == big)
    }

    private static func inline(_ kib: Int, _ fill: Character) -> JSONValue {
        DescriptionBlocks.image(base64: Data(repeating: UInt8(fill.asciiValue ?? 65), count: kib * 1024).base64EncodedString(), mimeType: "image/png")
    }

    /// Round 3 fix (b): a pick that fit beside one saved 600 KiB image no
    /// longer does once the desktop saved a second and a reload merged them —
    /// the saved images stay, the pick is left out with the notice, and the
    /// save that follows fits the server's limit.
    @Test func aReloadThatBringsTheDesktopsNewImageLeavesOutThePickThatNoLongerFits() async {
        let writes = await writes()
        let a = Self.inline(600, "a"), b = Self.inline(600, "b"), c = Self.inline(500, "c")
        let opened = Self.withImages([a])
        await server.set(opened)
        writes.openEdit(opened)
        writes.attachEditorImages(requested: 1) { [c] }
        _ = await BoardTest.eventually { writes.editor?.draft.images.count == 2 }
        #expect(writes.editor?.draft.images == [a, c])
        #expect(writes.editor?.imagesTrimmed == false)
        let desktop = Self.withImages([a, b])
        await server.set(desktop)
        await writes.saveEditor()
        #expect(writes.editor?.conflict == true)
        await writes.reloadEditor()
        #expect(writes.editor?.draft.images == [a, b])
        #expect(writes.editor?.imagesTrimmed == true)
        writes.updateDraft { $0.imagesReviewed() }
        await writes.saveEditor()
        let sent = await server.sentTo("work_task_update")
        #expect(sent.count == 1)
        #expect((sent.first?.utf8.count ?? .max) <= taskRequestByteLimit)
        #expect(writes.editor == nil)
    }

    /// Round 3 fix (b): Save measures the request as it would go out — the
    /// row's config as it is now — and leaves out the picks that no longer
    /// fit (the saved images kept) instead of sending a body the server
    /// refuses with 413; the next save sends the rest.
    @Test func aSaveWhoseRequestGrewPastTheLimitLeavesOutThePicksAndSendsNothingUntilLookedAt() async {
        let writes = await writes()
        let a = Self.inline(600, "a"), c = Self.inline(500, "c")
        let opened = Self.withImages([a])
        await server.set(opened)
        writes.openEdit(opened)
        writes.attachEditorImages(requested: 1) { [c] }
        _ = await BoardTest.eventually { writes.editor?.draft.images.count == 2 }
        // The row grew elsewhere, outside the description (no conflict).
        var grown = opened
        grown.config["notes"] = .string(String(repeating: "n", count: 700 * 1024))
        await server.set(grown)
        await writes.saveEditor()
        #expect(await server.sentTo("work_task_update").isEmpty)
        #expect(writes.editor?.draft.images == [a])
        #expect(writes.editor?.imagesTrimmed == true)
        #expect(writes.editor?.saving == false)
        await writes.saveEditor()
        let sent = await server.sentTo("work_task_update")
        #expect(sent.count == 1)
        #expect((sent.first?.utf8.count ?? .max) <= taskRequestByteLimit)
        // The pure rule: picks go from the last back, saved ones never.
        #expect(droppingPicks([a, c, Self.picked], pickCount: 2) { $0.count <= 2 } == [a, c])
        #expect(droppingPicks([a, c], pickCount: 1) { _ in false } == [a])
    }

    // MARK: Round 4 — the last check before every write with images

    /// Five photos pass the pick-time check; text pasted afterwards takes the
    /// create request past the server's 2 MiB. Save sends nothing: the text
    /// stays, the newest pick comes out with the notice, and the next Save
    /// sends a request that fits.
    @Test func aNewToDoWhosePastedTextTakesItPastTheLimitLeavesOutTheNewestPickAndSendsNothing() async {
        let writes = await writes()
        writes.openNew(folderID: 3)
        writes.updateDraft { $0.with(title: "Shots").with(description: "see") }
        let photos = (0..<5).map { Self.inline(290, Character(UnicodeScalar(UInt8(97 + $0)))) }
        writes.attachEditorImages(requested: 5) { photos }
        _ = await BoardTest.eventually { writes.editor?.preparingImages == 0 && writes.editor?.draft.images.count == 5 }
        #expect(writes.editor?.draft.images == photos)
        #expect(writes.editor?.imagesTrimmed == false)
        let log = String(repeating: "log line\n", count: 160 * 1024 / 9)
        writes.updateDraft { $0.with(description: log) }
        await writes.saveEditor()
        #expect(await server.sentTo("work_task_create").isEmpty)
        #expect(writes.editor?.draft.images == Array(photos.prefix(4)))
        #expect(writes.editor?.draft.description == log)
        #expect(writes.editor?.imagesTrimmed == true)
        #expect(writes.editor?.saving == false)
        #expect(writes.editor?.errorText == nil)
        await writes.saveEditor()
        let sent = await server.sentTo("work_task_create")
        #expect(sent.count == 1)
        #expect((sent.first?.utf8.count ?? .max) <= taskRequestHardLimit)
    }

    /// A template's images are never picks: an edit whose template brings a
    /// request over the pick margin but under the hard limit is saved as it
    /// is — nothing left out.
    @Test func aTemplatesImagesAreNeverTrimmedOnlyPicksAndSaveChecksTheHardLimit() async {
        let writes = await writes()
        let opened = Self.withImages([])
        await server.set(opened)
        writes.openEdit(opened)
        let shot = DescriptionBlocks.image(base64: Data(repeating: 7, count: 1_540_000).base64EncodedString(), mimeType: "image/png")
        let template = WorkTaskTemplate(id: 9, name: "Shot", title: "Shot",
                                        config: ["prompt_blocks": .array([.object(["type": .string("text"), "text": .string("look")]), shot]),
                                                 "display_text": .string("look")])
        writes.applyTemplate(template)
        #expect(writes.editor?.draft.images == [shot])
        #expect(writes.editor?.draft.pickCount == 0)
        await writes.saveEditor()
        let sent = await server.sentTo("work_task_update")
        #expect(sent.count == 1)
        let size = sent.first?.utf8.count ?? 0
        #expect(size > taskRequestByteLimit && size <= taskRequestHardLimit)
        #expect(writes.editor == nil)
        // The pure rule: picks come out newest first; with none to leave out,
        // or still too large without them, nothing goes and nothing is left out.
        let over = Data(count: taskRequestHardLimit + 1)
        #expect(throws: RequestTooLarge()) { try checkPicksFit(over, images: [shot], pickCount: 0) { _ in over } }
        #expect(throws: PicksOverLimit(kept: [shot])) {
            try checkPicksFit(over, images: [shot, Self.picked], pickCount: 1) { $0.count == 1 ? Data() : over }
        }
        #expect(throws: RequestTooLarge()) {
            try checkPicksFit(over, images: [shot, Self.picked], pickCount: 1) { _ in over }
        }
    }

    /// A follow-up's text typed after its photos takes it past the limit: the
    /// newest photo comes out with the notice, nothing is sent, the text stays,
    /// and the next confirm sends the rest.
    @Test func aFollowUpWhoseTextTakesItPastTheLimitLeavesOutTheNewestPhotoAndSendsNothing() async {
        let writes = await writes()
        await server.set(TaskRunWritesTests.review)
        writes.requestFollowUp(TaskRunWritesTests.review)
        let first = Self.inline(700, "a"), second = Self.inline(700, "b")
        writes.attachDialogImages(requested: 2) { [first, second] }
        _ = await BoardTest.eventually { writes.dialog?.preparing == 0 && writes.dialog?.images.count == 2 }
        #expect(writes.dialog?.imagesTrimmed == false)
        let text = String(repeating: "x", count: 200 * 1024)
        writes.editDialog { $0.text = text }
        await writes.confirmDialog()
        #expect(await server.sentTo("work_task_return").isEmpty)
        #expect(writes.dialog?.images == [first])
        #expect(writes.dialog?.text == text)
        #expect(writes.dialog?.imagesTrimmed == true)
        #expect(writes.dialog?.failure == nil)
        #expect(writes.notices.isEmpty)
        writes.settleAll()
        await writes.confirmDialog()
        let sent = await server.sentTo("work_task_return")
        #expect(sent.count == 1)
        #expect((sent.first?.utf8.count ?? .max) <= taskRequestHardLimit)
    }

    /// The same for a retry's note (a requeue goes the same way).
    @Test func aRetryWhoseNoteTakesItPastTheLimitLeavesOutTheNewestPhotoAndSendsNothing() async {
        let writes = await writes()
        let failed = TaskRunWritesTests.task(.failed)
        await server.set(failed)
        writes.requestRestart(failed, kind: .retry)
        let first = Self.inline(700, "a"), second = Self.inline(700, "b")
        writes.attachDialogImages(requested: 2) { [first, second] }
        _ = await BoardTest.eventually { writes.dialog?.preparing == 0 && writes.dialog?.images.count == 2 }
        writes.editDialog { $0.note = String(repeating: "y", count: 200 * 1024) }
        await writes.confirmDialog()
        #expect(await server.sentTo("work_task_retry").isEmpty)
        #expect(writes.dialog?.images == [first])
        #expect(writes.dialog?.imagesTrimmed == true)
        writes.settleAll()
        await writes.confirmDialog()
        #expect(await server.sentTo("work_task_retry").count == 1)
    }

    // MARK: Round 5 — too large with nothing to leave out, picks by source

    /// A near-limit template in a fresh draft plus pasted diagnostics: there
    /// are no picks to leave out, so nothing is sent and nothing is dropped —
    /// the draft stays whole with the "too large" error.
    @Test func aRequestTooLargeWithNoPicksToLeaveOutIsNotSentAndKeepsTheWholeDraft() async {
        let writes = await writes()
        writes.openNew(folderID: 3)
        let shot = DescriptionBlocks.image(base64: Data(repeating: 7, count: 1_500_000).base64EncodedString(), mimeType: "image/png")
        writes.applyTemplate(WorkTaskTemplate(id: 9, name: "Shot", title: "Shot",
                                              config: ["prompt_blocks": .array([.object(["type": .string("text"), "text": .string("look")]), shot]),
                                                       "display_text": .string("look")]))
        let diagnostics = String(repeating: "trace\n", count: 120 * 1024 / 6)
        writes.updateDraft { $0.with(description: diagnostics) }
        await writes.saveEditor()
        #expect(await server.sentTo("work_task_create").isEmpty)
        #expect(writes.editor?.draft.images == [shot])
        #expect(writes.editor?.draft.description == diagnostics)
        #expect(writes.editor?.imagesTrimmed == false)
        #expect(writes.editor?.errorText == RequestTooLarge().errorDescription)
        #expect(writes.editor?.saving == false)
    }

    /// A note too large even without its photos: nothing is left out or sent; the reason is shown.
    @Test func aFollowUpTooLargeEvenWithoutItsPhotosKeepsThemAndSaysWhy() async {
        let writes = await writes()
        await server.set(TaskRunWritesTests.review)
        writes.requestFollowUp(TaskRunWritesTests.review)
        let photo = Self.inline(100, "a")
        writes.attachDialogImages(requested: 1) { [photo] }
        _ = await BoardTest.eventually { writes.dialog?.preparing == 0 && writes.dialog?.images.count == 1 }
        writes.editDialog { $0.text = String(repeating: "z", count: taskRequestHardLimit) }
        await writes.confirmDialog()
        #expect(await server.sentTo("work_task_return").isEmpty)
        #expect(writes.dialog?.images == [photo])
        #expect(writes.dialog?.imagesTrimmed == false)
        #expect(writes.dialog?.failure == .failed(RequestTooLarge().errorDescription ?? ""))
    }

    /// The same screenshot picked here and saved to the card from another
    /// editor: the reload keeps the saved copy, and it is no longer a pick —
    /// a later save too large says so instead of dropping the saved image.
    @Test func aScreenshotPickedHereAndSavedElsewhereIsTheSavedOneAfterAReloadNeverAPick() async {
        let writes = await writes()
        let a = Self.inline(300, "a"), shot = Self.inline(300, "s")
        let opened = Self.withImages([a])
        await server.set(opened)
        writes.openEdit(opened)
        writes.attachEditorImages(requested: 1) { [shot] }
        _ = await BoardTest.eventually { writes.editor?.draft.images.count == 2 }
        #expect(writes.editor?.draft.pickCount == 1)
        let desktop = Self.withImages([a, shot])
        await server.set(desktop)
        await writes.saveEditor()
        await writes.reloadEditor()
        #expect(writes.editor?.draft.images == [a, shot])
        #expect(writes.editor?.draft.pickCount == 0)
        writes.updateDraft { $0.imagesReviewed().with(description: String(repeating: "q", count: 1_400 * 1024)) }
        await writes.saveEditor()
        #expect(await server.sentTo("work_task_update").isEmpty)
        #expect(writes.editor?.draft.images == [a, shot])
        #expect(writes.editor?.errorText == RequestTooLarge().errorDescription)

        // By place, not content: the pick of a screenshot also saved is the
        // later copy; removing either leaves the other as what it was.
        var draft = TaskDraft.forEdit(Self.withImages([shot])).adding(picks: [shot])
        #expect(draft.pickedImages == [shot] && draft.images == [shot, shot])
        #expect(draft.removingImage(at: 1).pickCount == 0)
        #expect(draft.removingImage(at: 0).pickCount == 1)
        draft = draft.rebased(on: Self.withImages([shot]))
        #expect(draft.images == [shot] && draft.pickCount == 0)
    }

    /// A template — one saved from this very editor included — brings no
    /// picks: its screenshots are never left out.
    @Test func applyingATemplateSavedFromThisEditorClearsThePicks() async {
        let writes = await writes()
        writes.openNew(folderID: 3)
        writes.updateDraft { $0.with(title: "Shot").with(description: "look") }
        let shot = Self.inline(1_000, "s")
        writes.attachEditorImages(requested: 1) { [shot] }
        _ = await BoardTest.eventually { writes.editor?.draft.images.count == 1 }
        #expect(writes.editor?.draft.pickCount == 1)
        guard let body = writes.editor?.draft.templateBody() else { Issue.record("no editor"); return }
        writes.applyTemplate(WorkTaskTemplate(id: 11, name: body.name, title: body.title, config: body.config))
        #expect(writes.editor?.draft.images == [shot])
        #expect(writes.editor?.draft.pickCount == 0)
        writes.updateDraft { $0.with(description: String(repeating: "t", count: 1_000 * 1024)) }
        await writes.saveEditor()
        #expect(await server.sentTo("work_task_create").isEmpty)
        #expect(writes.editor?.draft.images == [shot])
        #expect(writes.editor?.errorText == RequestTooLarge().errorDescription)
    }

    /// A note's images too: a follow-up's pick that would push its request past the limit is left out.
    @Test func aNotesImageIsAdmittedOnlyWhileItsRequestFitsTheServersLimit() async {
        let writes = await writes()
        await server.set(TaskRunWritesTests.review)
        writes.requestFollowUp(TaskRunWritesTests.review)
        let large = DescriptionBlocks.image(base64: Data(repeating: 1, count: 1_000 * 1024).base64EncodedString(), mimeType: "image/png")
        writes.attachDialogImages(requested: 2) { [large, large] }
        _ = await BoardTest.eventually { writes.dialog?.preparing == 0 }
        #expect(writes.dialog?.images.count == 1)
        #expect(writes.dialog?.imagesTrimmed == true)
    }

}

/// A gate a test opens: `wait()` returns once `open()` was called.
actor Gate {
    private var isOpen = false
    private var waiters: [CheckedContinuation<Void, Never>] = []

    func wait() async {
        if isOpen { return }
        await withCheckedContinuation { waiters.append($0) }
    }

    func open() {
        isOpen = true
        waiters.forEach { $0.resume() }
        waiters = []
    }
}
