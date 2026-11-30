import Foundation
import Testing
@testable import Codeg

/// The board's writes against a server stand-in (sync plan §3.6, §6.1
/// "看板跨轮确认" / "看板并发编辑", §2.2 rule 3): each re-reads its task and
/// compares before sending, carries the version-gated fields only where the
/// version is known to take them, pauses while it isn't, and never lands on a
/// server or reading other than the one it was opened on. Names follow the
/// Android `TaskWritesTest`.
@MainActor
@Suite struct TaskWritesTests {
    let server = WorkTaskServer()

    private func running(_ runSeq: Int) -> WorkTask {
        WorkTask(id: 42, folderId: 3, title: "Fix", status: .running, runSeq: runSeq, worktreeFolderId: 17, conversationId: 9)
    }

    private func todo(_ id: Int, folder: Int = 3) -> WorkTask {
        WorkTask(id: id, folderId: folder, title: "T\(id)", status: .todo, updatedAt: BoardTest.date("2026-11-29T03:00:00Z"))
    }

    private var editable: WorkTask {
        get throws {
            var t = try WorkTaskFixtures.full
            t.status = .failed
            t.conversationId = nil
            t.conversationSelection = nil
            return t
        }
    }

    private func writes(_ caps: ServerCapabilities, beforeSend: (@MainActor (TaskAction) async -> Void)? = nil,
                        written: (@MainActor () -> Void)? = nil) -> TaskWrites {
        let server = self.server
        let writes = TaskWrites(capabilities: caps, backendFor: { _ in server }, onWritten: written ?? {})
        writes.beforeSend = beforeSend
        return writes
    }

    // MARK: Cancel across rounds

    @Test(arguments: ["0.49.0", "0.50.0"])
    func cancelScenario1TheReReadShowsRoundNPlus1SoNoCancelIsSent(_ version: String) async {
        let caps = await BoardTest.capabilities(version)
        let writes = writes(caps)
        await server.set(running(4))
        #expect(writes.requestCancel(running(3)))
        await writes.confirmDialog()
        #expect(await server.sentTo("work_task_get").count == 1)
        #expect(await server.sentTo("work_task_cancel").isEmpty)
        #expect(writes.dialog == nil)
        #expect(writes.notices == [.changedElsewhere])
    }

    @Test(arguments: [("0.50.0", true), ("0.49.0", false)])
    func cancelScenario1CounterfactualTheSameRoundIsCanceledWithExpectRunSeqOnlyFrom0500(_ version: String, _ expect: Bool) async {
        let caps = await BoardTest.capabilities(version)
        let writes = writes(caps)
        await server.set(running(3))
        writes.requestCancel(running(3))
        writes.editDialog { $0.reason = " wrong approach " }
        await writes.confirmDialog()
        let body = await server.sentTo("work_task_cancel")
        #expect(body.count == 1)
        #expect(body.first?.contains(#""expectRunSeq":3"#) == expect)
        #expect(body.first?.contains(#""reason":"wrong approach""#) == true)
        #expect(body.first?.contains(#""deleteWorktree":false"#) == true)
        #expect(writes.notices.isEmpty)
    }

    /// The server would refuse it (`RAN_AGAIN`); the client's part is to name
    /// the round it showed.
    @Test func cancelScenario2ARoundStartedAfterTheCompareIsStillAskedForRoundN() async {
        let caps = await BoardTest.capabilities("0.50.0")
        let server = self.server
        let next = running(4)
        let writes = writes(caps, beforeSend: { _ in await server.set(next) })
        await server.set(running(3))
        writes.requestCancel(running(3))
        await writes.confirmDialog()
        #expect(await server.sentTo("work_task_cancel") == [#"{"deleteWorktree":false,"expectRunSeq":3,"id":42}"#])
    }

    @Test func aSecondTapWhileTheCancelIsOutSendsNothingMore() async {
        let caps = await BoardTest.capabilities("0.50.1")
        let writes = writes(caps)
        await server.set(running(3))
        await server.hold("work_task_get")
        writes.requestCancel(running(3))
        let first = Task { await writes.confirmDialog() }
        #expect(await BoardTest.eventually { await server.waiting("work_task_get") == 1 })
        await writes.confirmDialog()
        writes.dismissDialog()
        #expect(writes.dialog?.sending == true)
        await server.release("work_task_get")
        await first.value
        #expect(await server.sentTo("work_task_cancel").count == 1)
    }

    // MARK: Gating

    @Test func whileTheVersionIsUnknownNoBoardWriteIsSentAtAllNotEvenItsReRead() async {
        let caps = await BoardTest.capabilities(nil)
        #expect(caps.state(.workTasks) == .unknown)
        let writes = writes(caps)
        await server.set(running(3))
        writes.requestCancel(running(3))
        await writes.confirmDialog()
        var todo = running(3)
        todo.status = .todo
        await writes.start(todo)
        #expect(await server.sent.isEmpty)
        #expect(writes.notices.first == .failed(CapabilityGateError.versionUnknown.errorDescription!))
    }

    @Test func belowTheMinimumNothingIsSent() async {
        let caps = await BoardTest.capabilities("0.45.0")
        let writes = writes(caps)
        await server.set(running(3))
        writes.requestDelete(running(3))
        await writes.confirmDialog()
        #expect(await server.sent.isEmpty)
        #expect(writes.writable == .unsupported)
    }

    @Test func aNewServerClosesTheOpenConfirmationAndItsConfirmNeverReachesEitherServer() async {
        let caps = await BoardTest.capabilities("0.50.1")
        let writes = writes(caps)
        await server.set(running(3))
        writes.requestCancel(running(3))
        #expect(writes.dialog != nil)
        caps.setIdentity(ServerIdentity(profileID: UUID(), baseURL: URL(string: "https://b")!, token: "t"))
        writes.readingChanged()
        #expect(writes.dialog == nil)
        await writes.confirmDialog()
        #expect(await server.sent.isEmpty)
    }

    @Test func aServerChangeWhileTheReReadIsOutDropsItNoCancelIsSent() async {
        let caps = await BoardTest.capabilities("0.50.1")
        let writes = writes(caps)
        await server.set(running(3))
        await server.hold("work_task_get")
        writes.requestCancel(running(3))
        let confirm = Task { await writes.confirmDialog() }
        #expect(await BoardTest.eventually { await server.waiting("work_task_get") == 1 })
        caps.setIdentity(ServerIdentity(profileID: BoardTest.identity.profileID, baseURL: BoardTest.identity.baseURL, token: "rotated"))
        await server.release("work_task_get")
        await confirm.value
        #expect(await server.sentTo("work_task_cancel").isEmpty)
    }

    // MARK: Edit

    @Test func anEditOfTheTitleOnlySendsSelectionUntouchedTrueOn048AndNeverTheDisplayedSelection() async throws {
        let caps = await BoardTest.capabilities("0.48.0")
        let writes = writes(caps)
        let opened = try editable
        // The desktop changed the model since the phone opened the editor.
        var fresh = opened
        fresh.config["config_values"] = .object(["model": .string("sonnet")])
        await server.set(fresh)
        writes.openEdit(opened)
        writes.updateDraft { $0.with(title: "Renamed") }
        await writes.saveEditor()
        let body = try #require(await server.sentTo("work_task_update").first)
        #expect(body.contains(#""selectionUntouched":true"#))
        #expect(body.contains(#""selectionReset":false"#))
        #expect(body.contains(#""model":"sonnet""#))
        #expect(!body.contains(#""model":"opus""#))
        #expect(writes.editor == nil)
    }

    @Test func anEditOn047SendsNoSelectionFlags() async throws {
        let caps = await BoardTest.capabilities("0.47.0")
        let writes = writes(caps)
        let opened = try editable
        await server.set(opened)
        writes.openEdit(opened)
        writes.updateDraft { $0.with(title: "Renamed") }
        await writes.saveEditor()
        let body = try #require(await server.sentTo("work_task_update").first)
        #expect(!body.contains("selection"))
    }

    @Test func anEditWhoseFieldChangedElsewhereKeepsTheDraftAndSendsNothing() async throws {
        let caps = await BoardTest.capabilities("0.50.1")
        let writes = writes(caps)
        let opened = try editable
        var renamed = opened
        renamed.title = "Desktop title"
        await server.set(renamed)
        writes.openEdit(opened)
        writes.updateDraft { $0.with(title: "Phone title") }
        await writes.saveEditor()
        #expect(await server.sentTo("work_task_update").isEmpty)
        let state = try #require(writes.editor)
        #expect(state.conflict)
        #expect(state.draft.title == "Phone title")
        // Reload carries the change over onto what is there now; the next save is knowing.
        await writes.reloadEditor()
        await writes.saveEditor()
        #expect(await server.sentTo("work_task_update").first?.contains(#""title":"Phone title""#) == true)
    }

    /// Review item 4.
    @Test func typingIsRefusedWhileASaveIsOutAndARetrySendsExactlyWhatIsShown() async throws {
        let caps = await BoardTest.capabilities("0.50.1")
        let writes = writes(caps)
        let opened = try editable
        await server.set(opened)
        await server.hold("work_task_update")
        await server.fail("work_task_update", with: APIError.server(status: 500, code: "database_error", message: "x"))
        writes.openEdit(opened)
        #expect(writes.updateDraft { $0.with(title: "First") })
        let save = Task { await writes.saveEditor() }
        #expect(await BoardTest.eventually { await server.waiting("work_task_update") == 1 })
        #expect(writes.editor?.saving == true)
        #expect(!writes.updateDraft { $0.with(title: "Typed while saving") })
        writes.dismissEditor()
        #expect(writes.editor?.draft.title == "First")
        await server.release("work_task_update")
        await save.value
        // The save failed (a 500): the draft is as shown, and editable again.
        #expect(writes.editor?.saving == false)
        await server.fail("work_task_update", with: nil)
        #expect(writes.updateDraft { $0.with(title: "Second") })
        await writes.saveEditor()
        #expect(await server.sentTo("work_task_update").last?.contains(#""title":"Second""#) == true)
    }

    /// Review item 5: a `/health` lapse doesn't strand the open editor.
    @Test func aDraftSurvivesALapseInTheVersionCheckAndSavesOnTheReadingThatFollows() async throws {
        let health = HealthBox("0.50.1")
        let caps = await BoardTest.capabilities(health)
        let writes = writes(caps)
        let opened = try editable
        await server.set(opened)
        writes.openEdit(opened)
        writes.updateDraft { $0.with(title: "Kept") }
        // `/health` fails once (the version can't be trusted for writes)…
        await health.set(nil)
        caps.refresh()
        await caps.fetchTask?.value
        writes.readingChanged()
        await writes.saveEditor()
        #expect(await server.sentTo("work_task_update").isEmpty)
        #expect(writes.editor?.errorText == CapabilityGateError.versionUnknown.errorDescription)
        // …then answers again, as another version of the same server.
        await health.set("0.48.0")
        caps.refresh()
        await caps.fetchTask?.value
        writes.readingChanged()
        #expect(await BoardTest.eventually { writes.editor?.reading == caps.ticket() })
        #expect(writes.editor?.draft.title == "Kept")
        await writes.saveEditor()
        let body = try #require(await server.sentTo("work_task_update").first)
        #expect(body.contains(#""title":"Kept""#))
        #expect(body.contains(#""selectionUntouched":true"#))
        #expect(writes.editor == nil)
    }

    @Test func theSameVersionConfirmedAgainKeepsTheEditorBound() async throws {
        let health = HealthBox("0.50.1")
        let caps = await BoardTest.capabilities(health)
        let writes = writes(caps)
        let opened = try editable
        await server.set(opened)
        writes.openEdit(opened)
        writes.updateDraft { $0.with(title: "Kept") }
        caps.refresh()
        await caps.fetchTask?.value
        writes.readingChanged()
        await writes.saveEditor()
        #expect(await server.sentTo("work_task_update").count == 1)
    }

    /// Review item 8: a destination is checked against a fresh project list.
    @Test func aNewToDoAimedAtAProjectThatIsGoneIsNotCreated() async {
        let caps = await BoardTest.capabilities("0.50.1")
        let writes = writes(caps)
        await server.set(folders: [WorkTaskFixtures.folder(5, name: "other")])
        writes.openNew(folderID: 3)
        writes.updateDraft { $0.with(title: "T").with(description: "D") }
        await writes.saveEditor()
        #expect(await server.sentTo("work_task_create").isEmpty)
        #expect(writes.editor?.problem == .folderGone)
        #expect(writes.editor?.folders?.map(\.id) == [5])
        writes.updateDraft { $0.with(folderID: 5) }
        await writes.saveEditor()
        #expect(await server.sentTo("work_task_create").first?.contains(#""folder_id":5"#) == true)
        #expect(writes.navigations == [.created(taskID: 900)])
    }

    @Test func aMoveToAnotherProjectIsCheckedAgainstAFreshListToo() async throws {
        let caps = await BoardTest.capabilities("0.50.1")
        let writes = writes(caps)
        let opened = try WorkTaskFixtures.v046
        await server.set(opened)
        await server.set(folders: [WorkTaskFixtures.folder(3)])
        writes.openEdit(opened)
        writes.updateDraft { $0.with(folderID: 4) }
        await writes.saveEditor()
        #expect(await server.sentTo("work_task_update").isEmpty)
        #expect(writes.editor?.problem == .folderGone)
    }

    // MARK: Delete, start, conversation

    @Test func aDeleteKeepsTheRowMarkedPendingUntilANewerList() async {
        let caps = await BoardTest.capabilities("0.50.1")
        var listed: (stamp: UInt64, reading: TaskReading)?
        let server = self.server
        let writes = TaskWrites(capabilities: caps, backendFor: { _ in server }, latestRead: { listed })
        var todo = running(0)
        todo.status = .todo
        todo.worktreeFolderId = nil
        await server.set(todo)
        let before = TaskClock.tick()
        writes.requestDelete(todo)
        await writes.confirmDialog()
        #expect(await server.sentTo("work_task_delete") == [#"{"deleteWorktree":false,"id":42}"#])
        #expect(writes.pending.contains(42))
        #expect(writes.navigations == [.deleted(taskID: 42)])
        // A read issued before the ack doesn't settle it; one issued after it does.
        listed = (before, caps.ticket()!)
        #expect(writes.pending.contains(42))
        listed = (TaskClock.tick(), caps.ticket()!)
        #expect(!writes.pending.contains(42))
    }

    /// Review item 3 — the detail page's case: its actions stay off while the mark is up.
    @Test func aWritesPendingMarkSettlesOnAReadIssuedAfterItInItsOwnReadingOnly() async {
        let caps = await BoardTest.capabilities("0.50.1")
        let writes = writes(caps)
        var todo = running(0)
        todo.status = .todo
        await server.set(todo)
        let issuedBefore = TaskClock.tick()
        await writes.start(todo)
        #expect(writes.pending.contains(42))
        writes.onRead(issuedAt: issuedBefore, reading: caps.ticket())
        #expect(writes.pending.contains(42))
        writes.onRead(issuedAt: TaskClock.tick(), reading: caps.ticket())
        #expect(!writes.pending.contains(42))
        // A mark left from another reading is dropped, whatever its time.
        await writes.start(todo)
        #expect(writes.pending.contains(42))
        let other = TaskReading(snapshot: caps.snapshot()!, version: SemVer(0, 49, 0))
        writes.onRead(issuedAt: 0, reading: other)
        #expect(!writes.pending.contains(42))
    }

    // MARK: Reorder, moved to-dos

    /// Review item 1.
    @Test func aReorderReListsTheFolderAndSendsOnlyOverTheColumnAsShown() async {
        let caps = await BoardTest.capabilities("0.50.1")
        let writes = writes(caps)
        let column = [todo(1), todo(2), todo(3)]
        await server.set(lists: [column])
        await writes.move(column[1], by: -1, todoColumn: column)
        #expect(await server.sentTo("work_task_list") == [#"{"folderId":3}"#])
        #expect(await server.sentTo("work_task_reorder") == [#"{"folderId":3,"orderedIds":[2,1,3]}"#])
    }

    @Test func aReorderWhoseColumnChangedSinceATaskLeftItIsNotSentTheBoardIsReadAgain() async {
        let caps = await BoardTest.capabilities("0.50.1")
        var written = 0
        let writes = writes(caps, written: { written += 1 })
        let column = [todo(1), todo(2), todo(3)]
        var started = todo(2)
        started.status = .preparing
        started.runSeq = 1
        await server.set(lists: [[todo(1), started, todo(3)]])
        await writes.move(column[0], by: 1, todoColumn: column)
        #expect(await server.sentTo("work_task_reorder").isEmpty)
        #expect(writes.notices == [.changedElsewhere])
        #expect(written == 1)
        #expect(writes.pending.isEmpty)
    }

    /// Review item 2.
    @Test func startScheduleAndDeleteStopOnAToDoMovedToAnotherProjectMeanwhile() async {
        let caps = await BoardTest.capabilities("0.50.1")
        let writes = writes(caps)
        let shown = todo(42)
        var moved = shown
        moved.folderId = 4
        await server.set(moved)
        await writes.start(shown)
        writes.requestSchedule(shown)
        writes.editDialog { $0.scheduledAt = BoardTest.date("2026-12-01T09:00:00Z") }
        await writes.confirmDialog()
        writes.requestDelete(shown)
        await writes.confirmDialog()
        #expect(await server.sentTo("work_task_start").isEmpty)
        #expect(await server.sentTo("work_task_schedule").isEmpty)
        #expect(await server.sentTo("work_task_delete").isEmpty)
        #expect(writes.notices == [.changedElsewhere, .changedElsewhere, .changedElsewhere])
    }

    @Test func startStopsOnAToDoPlannedForLaterMeanwhile() async {
        let caps = await BoardTest.capabilities("0.50.1")
        let writes = writes(caps)
        let shown = todo(42)
        var planned = shown
        planned.scheduledAt = BoardTest.date("2026-12-01T09:00:00Z")
        await server.set(planned)
        await writes.start(shown)
        #expect(await server.sentTo("work_task_start").isEmpty)
    }

    @Test func startReReadsAndDoesNotStartAToDoClaimedMeanwhile() async {
        let caps = await BoardTest.capabilities("0.50.1")
        let writes = writes(caps)
        let shown = todo(42)
        var claimed = shown
        claimed.status = .queued
        claimed.runSeq = 1
        await server.set(claimed)
        await writes.start(shown)
        #expect(await server.sentTo("work_task_start").isEmpty)
        #expect(writes.notices == [.changedElsewhere])
    }

    @Test func aScheduleSendsThePickedInstantAndAClearIsAnExplicitNull() async {
        let caps = await BoardTest.capabilities("0.50.1")
        let writes = writes(caps)
        var planned = todo(42)
        planned.scheduledAt = BoardTest.date("2026-12-01T09:00:00Z")
        await server.set(planned)
        writes.requestSchedule(planned)
        #expect(writes.dialog?.scheduledAt == planned.scheduledAt)
        writes.editDialog { $0.scheduledAt = nil }
        await writes.confirmDialog()
        #expect(await server.sentTo("work_task_schedule") == [#"{"id":42,"scheduledAt":null}"#])
    }

    @Test func openingTheConversationFollowsTheServersCurrentBinding() async {
        let caps = await BoardTest.capabilities("0.48.0")
        let writes = writes(caps)
        var review = running(3)
        review.status = .review
        // 0.48+: no selection means none to open, whatever conversation_id still says.
        await server.set(review)
        await writes.openConversation(review)
        #expect(writes.notices == [.noConversation])
        var bound = review
        bound.conversationSelection = WorkTaskConversationSelection(conversationId: 77)
        await server.set(bound)
        await writes.openConversation(review)
        #expect(writes.navigations == [.openConversation(conversationID: 77, taskID: 42)])
        var preparing = running(3)
        preparing.status = .preparing
        await writes.openConversation(preparing)
        #expect(writes.notices.last == .conversationStarting)
    }

    @Test func below048TheConversationIsTheTasksConversationId() {
        let t = running(3)
        #expect(conversationToOpen(t, selection: .unsupported) == 9)
        #expect(conversationToOpen(t, selection: .unknown) == 9)
        #expect(conversationToOpen(t, selection: .supported) == nil)
    }

    // MARK: Review fixes

    /// Review fix 1, end to end: applying a template in the editor of a to-do
    /// whose description holds a reference sends its blocks back untouched.
    @Test func aTemplateAppliedToAToDoWithReferencesSavesItsReferences() async throws {
        let caps = await BoardTest.capabilities("0.50.1")
        let writes = writes(caps)
        var shot = try editable
        let ref = JSONValue.object(["type": .string("resource_link"), "uri": .string("file:///a.kt"), "name": .string("a.kt")])
        shot.config["prompt_blocks"] = .array([ref])
        shot.config["display_text"] = .string("")
        await server.set(shot)
        writes.openEdit(shot)
        writes.applyTemplate(WorkTaskTemplate(id: 1, name: "Lint", title: "Run lint", config: ["display_text": .string("pnpm lint")]))
        await writes.saveEditor()
        let body = try #require(await server.sentTo("work_task_update").first)
        #expect(body.contains(#""prompt_blocks":[{"name":"a.kt","type":"resource_link","uri":"file:///a.kt"}]"#))
        #expect(body.contains(#""title":"Run lint""#))
        #expect(!body.contains("pnpm lint"))
    }

    /// Review fix 2: `/health` fails while the socket stays up (so no
    /// reconnect will re-check it). The editor keeps its draft with Save off,
    /// a dialog keeps its typed reason with its confirm off — and the notice's
    /// Retry (`retryVersionCheck`, what it runs on these screens) brings both
    /// back once the endpoint answers again.
    @Test func aFailedVersionCheckLeavesTheOpenEditorAndDialogRecoverableByRetry() async throws {
        let health = HealthBox("0.50.1")
        let caps = await BoardTest.capabilities(health)
        let writes = writes(caps)
        let opened = try editable
        await server.set(opened)
        writes.openEdit(opened)
        writes.updateDraft { $0.with(title: "Kept") }
        #expect(writes.canSaveEditor)
        // Back from the background: the re-check fails.
        await health.set(nil)
        caps.refresh()
        await caps.fetchTask?.value
        writes.readingChanged()
        #expect(caps.failureReason != nil)
        #expect(!writes.canSaveEditor)
        await writes.saveEditor()
        #expect(await server.sentTo("work_task_update").isEmpty)
        #expect(writes.editor?.draft.title == "Kept")
        // The endpoint recovers; nothing re-checks it by itself.
        await health.set("0.50.1")
        try? await Task.sleep(for: .milliseconds(30))
        #expect(!writes.canSaveEditor)
        await writes.retryVersionCheck()
        #expect(writes.canSaveEditor)
        await writes.saveEditor()
        #expect(await server.sentTo("work_task_update").first?.contains(#""title":"Kept""#) == true)

        // A confirmation keeps what was typed while the version is out.
        await server.set(running(3))
        await health.set(nil)
        caps.refresh()
        await caps.fetchTask?.value
        writes.requestCancel(running(3))
        writes.editDialog { $0.reason = "typed" }
        #expect(!writes.canConfirmDialog)
        await writes.confirmDialog()
        #expect(writes.dialog?.reason == "typed")
        #expect(await server.sentTo("work_task_cancel").isEmpty)
        await health.set("0.50.1")
        await writes.retryVersionCheck()
        #expect(writes.canConfirmDialog)
        await writes.confirmDialog()
        #expect(await server.sentTo("work_task_cancel").first?.contains(#""reason":"typed""#) == true)
    }

    /// Review fix 2, the version moved while it was out: Retry rebinds the
    /// open editor to the version confirmed, and the save speaks it.
    @Test func aRetryThatConfirmsAnotherVersionRebindsTheEditor() async throws {
        let health = HealthBox("0.50.1")
        let caps = await BoardTest.capabilities(health)
        let writes = writes(caps)
        let opened = try editable
        await server.set(opened)
        writes.openEdit(opened)
        writes.updateDraft { $0.with(title: "Kept") }
        await health.set(nil)
        caps.refresh()
        await caps.fetchTask?.value
        await health.set("0.47.0")
        await writes.retryVersionCheck()
        #expect(writes.editor?.reading == caps.ticket())
        #expect(writes.canSaveEditor)
        await writes.saveEditor()
        let body = try #require(await server.sentTo("work_task_update").first)
        #expect(body.contains(#""title":"Kept""#))
        #expect(!body.contains("selection"))
    }

    /// Review fix 4 through the editor: the desktop moved the to-do to
    /// another project before Save; the branch typed for the first isn't sent.
    @Test func aBaseBranchTypedForOneProjectIsNotSavedOntoAnother() async throws {
        let caps = await BoardTest.capabilities("0.50.1")
        let writes = writes(caps)
        let opened = try WorkTaskFixtures.v046
        await server.set(opened)
        writes.openEdit(opened)
        writes.updateDraft { $0.with(baseBranch: "release-a") }
        var moved = opened
        moved.folderId = 4
        await server.set(moved)
        await writes.saveEditor()
        #expect(await server.sentTo("work_task_update").isEmpty)
        #expect(writes.editor?.conflict == true)
        await writes.reloadEditor()
        #expect(writes.editor?.draft.projectChangedElsewhere == true)
        #expect(writes.editor?.draft.baseBranch == "")
    }
}
