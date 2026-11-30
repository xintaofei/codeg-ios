import Foundation
import Testing
@testable import Codeg

/// P4 delivery (sync plan §3.6 "看板 P4：交付 PR", §6.1): a task with a source
/// thread stores its comment first — `work_task_set_writeback` with the round
/// shown — and is delivered only once that landed, with `expectRunSeq` from
/// 0.50.0; a task without one sends no writeback at all. The comment carries
/// only what the user changed over what the server has now. Names follow the
/// Android `TaskDeliverWritesTest` (and its review rounds).
@MainActor
@Suite struct TaskDeliverWritesTests {
    let server = WorkTaskServer()

    /// A pull request's task in review: its only acceptance is delivering back.
    static var prTask: WorkTask {
        WorkTask(id: 42, folderId: 3, title: "Review #12", status: .review, runSeq: 3, worktreeFolderId: 17,
                 baseBranch: "main", workBranch: "codeg/task-42", filesChanged: 2, sourceKind: "forge_pr",
                 sourceMeta: .object(["provider": .string("github"), "owner_repo": .string("o/r"), "number": .number(12),
                                      "head_ref": .string("feat"), "writeback": .bool(true)]),
                 writebackDrafts: ["12": "Fixed the null check"])
    }

    /// An ordinary task delivered once and kept in review: no thread, pushes into its pull request.
    static var ordinary: WorkTask {
        var t = prTask
        t.sourceKind = nil
        t.sourceMeta = nil
        t.writebackDrafts = nil
        t.delivery = .object(["provider": .string("github"), "owner_repo": .string("o/r"), "pr_url": .string("https://github.com/o/r/pull/5")])
        return t
    }

    static let remoteA = ForgeRemote(serverHost: "github.com", ownerRepo: "o/r")

    private func writes(_ version: String) async -> TaskWrites {
        let caps = await BoardTest.capabilities(version)
        let server = self.server
        await server.set(effective: ["delete_worktree_default": .bool(true)])
        return TaskWrites(capabilities: caps, backendFor: { _ in server })
    }

    /// Open the delivery, wait for its reads, edit it and confirm.
    private func deliver(_ writes: TaskWrites, _ task: WorkTask, _ edit: (inout TaskDialog) -> Void = { _ in }) async {
        writes.requestDeliver(task)
        await ready(writes)
        writes.editDialog(edit)
        await writes.confirmDialog()
        writes.settleAll()
    }

    private func ready(_ writes: TaskWrites) async {
        _ = await BoardTest.eventually {
            guard let d = writes.dialog else { return true }
            return d.seeded && d.filesKnown && d.remote != .loading
        }
    }

    private func index(_ route: String) async -> Int { await server.routes().firstIndex(of: route) ?? -1 }

    private static func dbError(_ detail: String) -> APIError {
        APIError.server(status: 500, code: "database_error", message: "Database operation failed", detail: detail)
    }

    @Test func aTaskWithASourceThreadStoresItsCommentForTheRoundShownThenDeliversItWithExpectRunSeq() async {
        let writes = await writes("0.50.0")
        await server.set(Self.prTask)
        await deliver(writes, Self.prTask)
        let save = await index("work_task_set_writeback"), push = await index("work_task_deliver_pr")
        #expect(save >= 0 && save < push)
        // Untouched: the switch and the reply go back as the server has them.
        #expect(await server.sentTo("work_task_set_writeback") == [#"{"drafts":{"12":"Fixed the null check"},"id":42,"runSeq":3,"writeback":true}"#])
        // A push back names nothing; the worktree goes with a delivery that finishes the task.
        #expect(await server.sentTo("work_task_deliver_pr") == [#"{"deleteWorktree":true,"draft":false,"expectRunSeq":3,"id":42,"markDone":true}"#])
        #expect(writes.dialog == nil)
        #expect(writes.notices == [.delivered(url: "https://github.com/o/r/pull/12", pushBack: true, intoOpen: false, mergeRequests: false)])
    }

    @Test func below0500TheDeliveryCarriesNoExpectRunSeq() async {
        let writes = await writes("0.49.0")
        await server.set(Self.prTask)
        await deliver(writes, Self.prTask)
        #expect(await server.sentTo("work_task_deliver_pr").first?.contains("expectRunSeq") == false)
        #expect(await server.sentTo("work_task_set_writeback").first?.contains(#""runSeq":3"#) == true)
    }

    @Test func anEditedReplyAndAClosedCommentGoOutAsTheUserLeftThem() async {
        let writes = await writes("0.50.1")
        await server.set(Self.prTask)
        await deliver(writes, Self.prTask) { $0.writeback = $0.writeback?.with(draft: "  Rewritten reply  ", for: 12) }
        #expect(await server.sentTo("work_task_set_writeback").last == #"{"drafts":{"12":"Rewritten reply"},"id":42,"runSeq":3,"writeback":true}"#)
        await deliver(writes, Self.prTask) { $0.writeback = $0.writeback?.with(enabled: false) }
        #expect(await server.sentTo("work_task_set_writeback").last == #"{"drafts":{"12":"Fixed the null check"},"id":42,"runSeq":3,"writeback":false}"#)
    }

    @Test func aFailedWritebackDeliversNothingAndKeepsTheDialog() async {
        let writes = await writes("0.50.1")
        await server.set(Self.prTask)
        await server.fail("work_task_set_writeback", with: Self.dbError("validation error: the task changed since this dialog opened"))
        await deliver(writes, Self.prTask) { $0.writeback = $0.writeback?.with(draft: "mine", for: 12) }
        #expect(await server.sentTo("work_task_set_writeback").count == 1)
        #expect(await server.sentTo("work_task_deliver_pr").isEmpty)
        #expect(writes.dialog?.failure != nil)
        #expect(writes.dialog?.writeback?.drafts[12] == "mine")
    }

    @Test func aCommentTheDesktopChangedSinceItWasShownIsNotWrittenTheDialogShowsTheServersAndAsksAgain() async {
        let writes = await writes("0.50.1")
        var desktop = Self.prTask
        desktop.writebackDrafts = ["12": "Desktop's reply"]
        await server.set(desktop)
        await deliver(writes, Self.prTask) { $0.writeback = $0.writeback?.with(draft: "phone reply", for: 12) }
        #expect(await server.sentTo("work_task_set_writeback").isEmpty)
        #expect(await server.sentTo("work_task_deliver_pr").isEmpty)
        #expect(writes.dialog?.failure == .writebackChanged)
        // The server's reply is what is shown now (the phone's edit was to the same reply).
        #expect(writes.dialog?.writeback?.drafts[12] == "Desktop's reply")
        #expect(writes.notices.isEmpty)
        // Confirmed again, what is on screen goes out.
        await writes.confirmDialog()
        #expect(await server.sentTo("work_task_set_writeback").first?.contains("Desktop's reply") == true)
        #expect(await server.sentTo("work_task_deliver_pr").count == 1)
    }

    @Test func aSwitchTheDesktopTurnedOnSinceIsShownBeforeAnythingIsPostedEvenUntouchedHere() async {
        let writes = await writes("0.50.1")
        var off = Self.prTask
        off.sourceMeta = .object(["provider": .string("github"), "owner_repo": .string("o/r"), "number": .number(12),
                                  "head_ref": .string("feat"), "writeback": .bool(false)])
        await server.set(Self.prTask)
        await deliver(writes, off)
        #expect(await server.sentTo("work_task_set_writeback").isEmpty)
        #expect(await server.sentTo("work_task_deliver_pr").isEmpty)
        #expect(writes.dialog?.writeback?.enabled == true)
    }

    @Test func aDeliveryThatFailsAfterItsCommentSavedKeepsTheFormAndTheRetryIsNotTakenForAChangeElsewhere() async {
        let writes = await writes("0.50.1")
        var saved = Self.prTask
        saved.writebackDrafts = ["12": "Rewritten reply"]
        // The guard's read, then every read after the save.
        await server.set(gets: [Self.prTask, saved])
        await server.failNext("work_task_deliver_pr", [Self.dbError("validation error: push rejected"), nil])
        await deliver(writes, Self.prTask) { $0.writeback = $0.writeback?.with(draft: "Rewritten reply  ", for: 12) }
        #expect(writes.dialog?.failure == .failed("push rejected (database_error, HTTP 500)"))
        #expect(writes.dialog?.writeback?.drafts[12] == "Rewritten reply  ")
        await writes.confirmDialog()
        #expect(await server.sentTo("work_task_set_writeback").count == 2)
        #expect(await server.sentTo("work_task_deliver_pr").count == 2)
        #expect(writes.dialog == nil)
    }

    @Test func aCompleteWhoseCommentFailedToSaveKeepsTheTypedReply() async {
        let writes = await writes("0.50.1")
        var empty = Self.prTask
        empty.sourceKind = "forge_issue"
        empty.filesChanged = 0
        await server.set(empty)
        await server.fail("work_task_set_writeback", with: Self.dbError("validation error: the task changed since this dialog opened"))
        writes.requestComplete(empty)
        await ready(writes)
        writes.editDialog { $0.writeback = $0.writeback?.with(draft: "typed", for: 12) }
        await writes.confirmDialog()
        #expect(await server.sentTo("work_task_complete").isEmpty)
        #expect(writes.dialog?.writeback?.drafts[12] == "typed")
        #expect(writes.dialog?.failure != nil)
    }

    @Test func theUncommittedFilesCheckMustAnswerBeforeTheDeliveryCanBeConfirmedAndAFailedOneCanBeRetried() async {
        let writes = await writes("0.50.1")
        await server.failNext("work_task_uncommitted_files", [Self.dbError("database error: git status failed"), nil])
        writes.requestDeliver(Self.prTask)
        _ = await BoardTest.eventually { if case .failed = writes.dialog?.files { true } else { false } }
        #expect(writes.dialog?.canConfirm == false)
        writes.retryUncommittedFiles()
        _ = await BoardTest.eventually { writes.dialog?.canConfirm == true }
        #expect(writes.dialog?.canConfirm == true)
        await server.hold("work_task_uncommitted_files")
        writes.dismissDialog()
        writes.requestDeliver(Self.prTask)
        _ = await BoardTest.eventually { await server.waiting("work_task_uncommitted_files") == 1 && writes.dialog?.seeded == true }
        #expect(writes.dialog?.canConfirm == false)
        await server.release("work_task_uncommitted_files")
        _ = await BoardTest.eventually { writes.dialog?.canConfirm == true }
        #expect(writes.dialog?.canConfirm == true)
    }

    @Test func filesTheAgentLeftSinceTheDialogOpenedOrAnotherOriginAreShownBeforeAnythingIsWritten() async {
        let writes = await writes("0.50.1")
        await server.set(Self.prTask)
        await server.set(uncommitted: [[], [WorkTaskUncommittedFile(file: "new.kt", status: "A")]])
        await deliver(writes, Self.prTask)
        #expect(await server.sentTo("work_task_set_writeback").isEmpty)
        #expect(await server.sentTo("work_task_deliver_pr").isEmpty)
        #expect(writes.dialog?.failure == .deliveryChanged)
        #expect(writes.dialog?.leftovers?.map(\.file) == ["new.kt"])
        #expect(writes.dialog?.commits == true)

        writes.dismissDialog()
        await server.clear()
        var first = Self.ordinary
        first.delivery = nil
        await server.set(first)
        await server.set(uncommitted: [[]])
        await server.set(remotes: [Self.remoteA, ForgeRemote(serverHost: "github.com", ownerRepo: "o/fork")])
        await deliver(writes, first)
        #expect(await server.sentTo("work_task_deliver_pr").isEmpty)
        #expect(writes.dialog?.remote.remote?.ownerRepo == "o/fork")
    }

    @Test func aTaskWithoutASourceThreadSendsNoWritebackAndAPushIntoItsPullRequestNamesNothing() async {
        let writes = await writes("0.50.1")
        await server.set(Self.ordinary)
        await deliver(writes, Self.ordinary) { $0.markDone = false }
        #expect(await server.sentTo("work_task_set_writeback").isEmpty)
        #expect(await server.sentTo("work_task_deliver_pr") == [#"{"deleteWorktree":false,"draft":false,"expectRunSeq":3,"id":42,"markDone":false}"#])
    }

    @Test func aRoundReviewedAgainSinceIsNotDelivered() async {
        let writes = await writes("0.50.1")
        var again = Self.prTask
        again.runSeq = 4
        await server.set(again)
        await deliver(writes, Self.prTask)
        #expect(await server.sentTo("work_task_set_writeback").isEmpty)
        #expect(await server.sentTo("work_task_deliver_pr").isEmpty)
    }

    static var issues: WorkTask {
        var t = prTask
        t.sourceKind = "forge_issue"
        t.sourceMeta = .object(["provider": .string("github"), "owner_repo": .string("o/r"), "writeback": .bool(false),
                                "items": .array([.object(["number": .number(3), "title": .string("A")]),
                                                 .object(["number": .number(4), "title": .string("B")])])])
        t.writebackDrafts = nil
        return t
    }

    @Test func anIssueTaskOpensOnePullRequestTitleLeftoversCommittedClosesOnlyOnItsFirstDelivery() async {
        let writes = await writes("0.50.1")
        await server.set(Self.issues)
        await server.set(uncommitted: [[WorkTaskUncommittedFile(file: "a.kt", status: "M")]])
        writes.requestDeliver(Self.issues)
        await ready(writes)
        let d = writes.dialog
        #expect(d?.opensOne == true && d?.several == true && d?.closesEditable == true && d?.commits == true)
        writes.editDialog { $0.closes = [4]; $0.commitMessage = " " }
        #expect(writes.dialog?.canConfirm == false)
        writes.editDialog { $0.commitMessage = "chore: leftovers"; $0.prTitle = "Fix A and B" }
        await writes.confirmDialog()
        #expect(await server.sentTo("work_task_set_writeback") == [#"{"drafts":{},"id":42,"runSeq":3,"writeback":false}"#])
        #expect(await server.sentTo("work_task_deliver_pr") == [
            #"{"closes":[4],"commitMessage":"chore: leftovers","deleteWorktree":true,"draft":false,"expectRunSeq":3,"id":42,"markDone":true,"prTitle":"Fix A and B"}"#,
        ])
    }

    @Test func anOrdinaryTasksFirstDeliveryWaitsForAForgeOrigin() async {
        let writes = await writes("0.50.1")
        var first = Self.ordinary
        first.delivery = nil
        await server.set(remotes: [ForgeRemote(serverHost: "git.example.com", ownerRepo: "o/r", supported: false)])
        writes.requestDeliver(first)
        await ready(writes)
        #expect(writes.dialog?.remoteBlocked == true)
        #expect(writes.dialog?.canConfirm == false)
        #expect(await server.sentTo("folder_forge_remote") == [#"{"folderId":3}"#])
    }

    @Test func aMergeOfAnIssueTaskStoresItsCommentFirstAMergeOfAnOrdinaryOneDoesNot() async {
        let writes = await writes("0.50.1")
        var issue = Self.prTask
        issue.sourceKind = "forge_issue"
        await server.set(issue)
        writes.requestMerge(issue)
        await ready(writes)
        await writes.confirmDialog()
        let save = await index("work_task_set_writeback"), merge = await index("work_task_merge")
        #expect(save >= 0 && save < merge)

        await server.clear()
        writes.settleAll()
        var plain = issue
        plain.sourceKind = nil
        plain.sourceMeta = nil
        await server.set(plain)
        writes.requestMerge(plain)
        await ready(writes)
        await writes.confirmDialog()
        #expect(await server.sentTo("work_task_set_writeback").isEmpty)
        #expect(await server.sentTo("work_task_merge").count == 1)
    }

    @Test func deliveringIsOfferedBesideTheMergeForAnIssueTaskAndForAnOrdinaryOneOnlyOnAForgeOrigin() {
        var issue = Self.prTask
        issue.sourceKind = "forge_issue"
        #expect(taskActions(issue).secondaries.contains(.deliverPr))
        #expect(taskActions(issue).primary == .merge)
        var plain = issue
        plain.sourceKind = nil
        plain.sourceMeta = nil
        #expect(!taskActions(plain).secondaries.contains(.deliverPr))
        #expect(taskActions(plain, folderRemoteSupported: true).secondaries.contains(.deliverPr))
        // Nothing to land and no pull request yet: nothing to deliver.
        var empty = issue
        empty.filesChanged = 0
        #expect(!taskActions(empty).secondaries.contains(.deliverPr))
        #expect(taskActions(Self.prTask).primary == .deliverPr)
        #expect(!taskActions(Self.prTask).secondaries.contains(.deliverPr))
    }

    // MARK: Review rounds (Android `TaskReviewRound2Test` 1, 3 and round 3)

    @Test func aPullRequestTheDesktopOpenedInTheSameRoundTurnsTheDialogIntoAnUpdateOfItNothingIsWrittenFirst() async {
        let writes = await writes("0.50.1")
        var issue = Self.issues
        issue.sourceMeta = .object(["provider": .string("github"), "owner_repo": .string("o/r"), "writeback": .bool(true),
                                    "items": .array([.object(["number": .number(3)]), .object(["number": .number(4)])])])
        var delivered = issue
        // The desktop opened it closing #3 only — and the next one closing none.
        delivered.sourceMeta = .object(["provider": .string("github"), "owner_repo": .string("o/r"), "writeback": .bool(true),
                                        "items": .array([.object(["number": .number(3)]), .object(["number": .number(4)])]),
                                        "result_pr": .string("https://github.com/o/r/pull/9"), "result_pr_number": .number(9),
                                        "pr_closes": .array([.number(3)])])
        await server.set(delivered)
        await deliver(writes, issue)
        #expect(await server.sentTo("work_task_set_writeback").isEmpty)
        #expect(await server.sentTo("work_task_deliver_pr").isEmpty)
        let kept = writes.dialog
        #expect(kept?.failure == .deliveryChanged)
        #expect(kept?.intoOpen == true && kept?.opensOne == false)
        #expect(kept?.task.recordedPullRequest == "https://github.com/o/r/pull/9")
        // The (disabled) boxes show what that pull request closes.
        #expect(kept?.closes == [3])
        #expect(kept?.closesEditable == false)
        // Confirmed again: an update of that pull request, naming nothing.
        await writes.confirmDialog()
        let sent = await server.sentTo("work_task_deliver_pr")
        #expect(sent.count == 1)
        #expect(sent.first?.contains("prTitle") == false)
        #expect(sent.first?.contains("closes") == false)
    }

    @Test func anUpdateOfAPullRequestThatClosesNothingShowsNoBoxTicked() async {
        let writes = await writes("0.50.1")
        var delivered = Self.issues
        delivered.sourceMeta = .object(["provider": .string("github"), "owner_repo": .string("o/r"), "writeback": .bool(false),
                                        "items": .array([.object(["number": .number(3)]), .object(["number": .number(4)])]),
                                        "result_pr": .string("https://github.com/o/r/pull/9"), "result_pr_number": .number(9),
                                        "pr_closes": .array([])])
        await server.set(delivered)
        await deliver(writes, Self.issues)
        #expect(writes.dialog?.failure == .deliveryChanged)
        #expect(writes.dialog?.closes == [])
    }

    @Test func afterAFailedDeliveryAReplyTheDesktopSavedSinceIsAConflictNotTheNewBaseline() async {
        let writes = await writes("0.50.1")
        var issue = Self.prTask
        issue.sourceKind = "forge_issue"
        issue.title = "Fix #12"
        var desktop = issue
        desktop.writebackDrafts = ["12": "Desktop's newer reply"]
        await server.set(gets: [issue, desktop])
        await server.fail("work_task_deliver_pr", with: Self.dbError("validation error: push rejected"))
        await deliver(writes, issue) { $0.writeback = $0.writeback?.with(draft: "Mine\r\nsecond line ", for: 12) }
        // Sent as the server stores it.
        #expect(await server.sentTo("work_task_set_writeback").first?.contains(#""12":"Mine\nsecond line""#) == true)
        await writes.confirmDialog()
        #expect(await server.sentTo("work_task_set_writeback").count == 1)
        #expect(await server.sentTo("work_task_deliver_pr").count == 1)
        #expect(writes.dialog?.failure == .writebackChanged)
        #expect(writes.dialog?.writeback?.drafts[12] == "Desktop's newer reply")
    }

    @Test func aReplyIsNormalizedAsTheServerStoresIt() {
        #expect(normalizeReply("  a\r\nb\u{0} ") == "a\nb")
        #expect(normalizeReply(" \r\n ") == nil)
        #expect(normalizeReply(String(repeating: "x", count: 8005)) == String(repeating: "x", count: 8000) + "\n\n…")
        // Characters as Rust counts them (Unicode scalars), not UTF-16 units.
        #expect(normalizeReply(String(repeating: "é", count: 8001)) == String(repeating: "é", count: 8000) + "\n\n…")
    }

    // MARK: Review fixes (Codex, iOS P3/P4)

    /// Fix 1: the push goes to `{web_origin}/{owner_repo}` of the account the
    /// server resolves now — a mirror re-pointed to another port (or mount
    /// path) with the same host and slug is another destination.
    @Test func theDestinationIsTheWholeResolvedAddressAndAChangedWebOriginIsShownBeforeAnythingIsWritten() async {
        let a = ForgeRemote(serverHost: "git.local", ownerRepo: "o/r", webOrigin: "http://git.local:3000/", provider: "gitea")
        let b = ForgeRemote(serverHost: "git.local", ownerRepo: "o/r", webOrigin: "http://git.local:3001", provider: "gitea")
        let mounted = ForgeRemote(serverHost: "git.local", ownerRepo: "o/r", webOrigin: "http://git.local:3000/gitea", provider: "gitea")
        #expect(a.destinationURL == "http://git.local:3000/o/r")
        #expect(!a.sameDestination(as: b))
        #expect(!a.sameDestination(as: mounted))
        #expect(a.sameDestination(as: ForgeRemote(serverHost: "git.local", ownerRepo: "o/r", webOrigin: "HTTP://GIT.LOCAL:3000", provider: "gitea")))
        #expect(sameDestination(nil, nil) && !sameDestination(a, nil))

        let writes = await writes("0.50.1")
        var first = Self.ordinary
        first.delivery = nil
        await server.set(first)
        await server.set(remotes: [a, b])
        writes.requestDeliver(first)
        await ready(writes)
        #expect(writes.dialog?.destination == "http://git.local:3000/o/r")
        await writes.confirmDialog()
        #expect(await server.sentTo("work_task_deliver_pr").isEmpty)
        #expect(writes.dialog?.failure == .deliveryChanged)
        #expect(writes.dialog?.destination == "http://git.local:3001/o/r")
        // Confirmed again on what is shown now, it goes out.
        writes.settleAll()
        await writes.confirmDialog()
        #expect(await server.sentTo("work_task_deliver_pr").count == 1)
    }

    @Test func anUpdateShowsThePullRequestItPushesIntoAndAPushBackItsPullRequest() async {
        let writes = await writes("0.50.1")
        await server.set(Self.ordinary)
        writes.requestDeliver(Self.ordinary)
        await ready(writes)
        #expect(writes.dialog?.destination == "https://github.com/o/r/pull/5")
        writes.dismissDialog()
        var pr = Self.prTask
        pr.sourceMeta = .object(["provider": .string("github"), "owner_repo": .string("o/r"), "number": .number(12),
                                 "url": .string("https://github.com/o/r/pull/12"), "head_ref": .string("feat")])
        writes.requestDeliver(pr)
        #expect(writes.dialog?.destination == "https://github.com/o/r/pull/12")
        writes.dismissDialog()
        var issue = Self.issues
        issue.sourceMeta = .object(["provider": .string("github"), "owner_repo": .string("o/r"),
                                    "items": .array([.object(["number": .number(3), "url": .string("https://github.com/o/r/issues/3")])])])
        writes.requestDeliver(issue)
        #expect(writes.dialog?.destination == "https://github.com/o/r")
    }

    /// Fix 2: the server starts a new round as it delivers and puts a
    /// rejected push back in review at it. The form survives: the next
    /// confirm reads the new round, shows it with its destination, files and
    /// comment for a look — the typed title kept — and the one after delivers it.
    @Test func aRejectedPushKeepsTheFormReviewsTheNewRoundAndThenDeliversIt() async {
        let writes = await writes("0.50.1")
        var round4 = Self.issues
        round4.runSeq = 4
        await server.set(gets: [Self.issues, round4])
        await server.set(events: Self.failedAttempt(from: 1), for: 42)
        await server.failNext("work_task_deliver_pr", [Self.dbError("validation error: push rejected"), nil])
        await deliver(writes, Self.issues) { $0.prTitle = "Mine"; $0.draft = true; $0.closes = [4] }
        #expect(writes.dialog?.failedDeliveryRound == 3)
        #expect(writes.dialog?.prTitle == "Mine")

        // The next confirm sends nothing: it shows the new round.
        await writes.confirmDialog()
        #expect(await server.sentTo("work_task_deliver_pr").count == 1)
        #expect(await server.sentTo("work_task_set_writeback").count == 1)
        let reviewed = writes.dialog
        #expect(reviewed?.failure == .roundAdvanced)
        #expect(reviewed?.task.runSeq == 4)
        #expect(reviewed?.prTitle == "Mine" && reviewed?.draft == true && reviewed?.closes == [4])
        #expect(reviewed?.failedDeliveryRound == nil)

        // Confirmed on it: that round is delivered.
        writes.settleAll()
        await writes.confirmDialog()
        #expect(await server.sentTo("work_task_set_writeback").last?.contains(#""runSeq":4"#) == true)
        let sent = await server.sentTo("work_task_deliver_pr")
        #expect(sent.count == 2)
        #expect(sent.last?.contains(#""expectRunSeq":4"#) == true)
        #expect(sent.last?.contains(#""prTitle":"Mine""#) == true)
        #expect(sent.last?.contains(#""closes":[4]"#) == true)
        #expect(writes.dialog == nil)
    }

    @Test func aRejectedPushWhoseTaskLeftReviewClosesTheDialogAsChangedElsewhere() async {
        let writes = await writes("0.50.1")
        var failed = Self.issues
        failed.runSeq = 4
        failed.status = .failed
        await server.set(gets: [Self.issues, failed])
        await server.fail("work_task_deliver_pr", with: Self.dbError("validation error: push rejected"))
        await deliver(writes, Self.issues)
        await writes.confirmDialog()
        #expect(writes.dialog == nil)
        #expect(writes.notices.last == .changedElsewhere)
        #expect(await server.sentTo("work_task_deliver_pr").count == 1)
    }


    // MARK: Round 2 review fixes

    /// The events a failed delivery leaves: the attempt, review → merging, merging → review.
    private static func failedAttempt(from id: Int) -> [WorkTaskEvent] {
        [WorkTaskEvent(id: id, taskId: 42, kind: "deliver_attempt", actor: "user"),
         WorkTaskEvent(id: id + 1, taskId: 42, kind: "status_changed", actor: "user",
                       payload: .object(["from": .string("review"), "to": .string("merging")])),
         WorkTaskEvent(id: id + 2, taskId: 42, kind: "status_changed", actor: "engine",
                       payload: .object(["from": .string("merging"), "to": .string("review"), "error": .string("push rejected")]))]
    }

    /// Fix 1: a later review — the desktop sent it back and the agent
    /// committed more after the rejected push — isn't the failed attempt's
    /// round: the form isn't rebound to it.
    @Test func aRetryAfterARejectedPushDoesNotAdoptALaterAgentRun() async {
        let writes = await writes("0.50.1")
        var later = Self.issues
        later.runSeq = 5
        await server.set(gets: [Self.issues, later])
        await server.set(events: Self.failedAttempt(from: 10) + [
            WorkTaskEvent(id: 13, taskId: 42, kind: "user_action", actor: "user", payload: .object(["action": .string("return")])),
            WorkTaskEvent(id: 14, taskId: 42, kind: "status_changed", payload: .object(["from": .string("review"), "to": .string("running")])),
            WorkTaskEvent(id: 15, taskId: 42, kind: "status_changed", payload: .object(["from": .string("running"), "to": .string("review")])),
        ], for: 42)
        await server.fail("work_task_deliver_pr", with: Self.dbError("validation error: push rejected"))
        await deliver(writes, Self.issues) { $0.prTitle = "Mine" }
        await writes.confirmDialog()
        #expect(writes.dialog == nil)
        #expect(writes.notices.last == .changedElsewhere)
        #expect(await server.sentTo("work_task_deliver_pr").count == 1)
    }

    @Test func onlyTheRoundTheFailedAttemptStartedWithNothingRunSinceIsTheFormsToReview() {
        var next = Self.issues
        next.runSeq = 4
        #expect(readFailedDelivery(shownRound: 3, fresh: next, events: Self.failedAttempt(from: 1)) == .rejected)
        // A round further on, even with the same trail.
        var further = next
        further.runSeq = 5
        #expect(.elsewhere == readFailedDelivery(shownRound: 3, fresh: further, events: Self.failedAttempt(from: 1)))
        // A run since (the desktop sent it back), even at the expected round.
        let rerun = Self.failedAttempt(from: 1) + [
            WorkTaskEvent(id: 4, taskId: 42, kind: "status_changed", payload: .object(["from": .string("review"), "to": .string("queued")])),
        ]
        #expect(.elsewhere == readFailedDelivery(shownRound: 3, fresh: next, events: rerun))
        let verdict = Self.failedAttempt(from: 1) + [WorkTaskEvent(id: 4, taskId: 42, kind: "agent_verdict")]
        #expect(.elsewhere == readFailedDelivery(shownRound: 3, fresh: next, events: verdict))
        // Nothing proves it: no attempt recorded, or a timeline cut short.
        #expect(.elsewhere == readFailedDelivery(shownRound: 3, fresh: next, events: []))
        let long = (0..<failedDeliveryEventLimit).map { WorkTaskEvent(id: $0, kind: "agent_progress") }
        #expect(.elsewhere == readFailedDelivery(shownRound: 3, fresh: next, events: long))
    }

    /// The events a delivery that reached its pull request and kept the task
    /// in review leaves: the attempt, review → merging, `delivered_pr`,
    /// merging → review with no error.
    private static func keptInReview(from id: Int, url: String = "https://github.com/o/r/pull/31") -> [WorkTaskEvent] {
        [WorkTaskEvent(id: id, taskId: 42, kind: "deliver_attempt", actor: "user"),
         WorkTaskEvent(id: id + 1, taskId: 42, kind: "status_changed", actor: "user",
                       payload: .object(["from": .string("review"), "to": .string("merging")])),
         WorkTaskEvent(id: id + 2, taskId: 42, kind: "delivered_pr", actor: "engine",
                       payload: .object(["pr_url": .string(url), "kept_in_review": .bool(true)])),
         WorkTaskEvent(id: id + 3, taskId: 42, kind: "status_changed", actor: "engine",
                       payload: .object(["from": .string("merging"), "to": .string("review"), "pr_url": .string(url)]))]
    }

    /// Round 3 fix (a): a return to review is the rejected push's only when
    /// it carries the delivery's error; a `delivered_pr` since the attempt
    /// proves it was published — whatever the status went to.
    @Test func aDeliveryIsRetriedOnlyOnAReturnCarryingItsErrorAndOneRecordedAsDeliveredIsPublished() {
        var next = Self.issues
        next.runSeq = 4
        #expect(readFailedDelivery(shownRound: 3, fresh: next, events: Self.keptInReview(from: 1))
                == .published(url: "https://github.com/o/r/pull/31"))
        var done = next
        done.status = .done
        let finished = Array(Self.keptInReview(from: 1).prefix(3)) + [
            WorkTaskEvent(id: 4, taskId: 42, kind: "status_changed", actor: "engine",
                          payload: .object(["from": .string("merging"), "to": .string("done")])),
        ]
        #expect(readFailedDelivery(shownRound: 3, fresh: done, events: finished) == .published(url: "https://github.com/o/r/pull/31"))
        // The same two moves without an error (or with a null one): not a rejected push.
        var bare = Self.failedAttempt(from: 1)
        bare[2] = WorkTaskEvent(id: 3, taskId: 42, kind: "status_changed", actor: "engine",
                                payload: .object(["from": .string("merging"), "to": .string("review")]))
        #expect(readFailedDelivery(shownRound: 3, fresh: next, events: bare) == .elsewhere)
        bare[2] = WorkTaskEvent(id: 3, taskId: 42, kind: "status_changed", actor: "engine",
                                payload: .object(["from": .string("merging"), "to": .string("review"), "error": .null]))
        #expect(readFailedDelivery(shownRound: 3, fresh: next, events: bare) == .elsewhere)
    }

    /// Round 4: an earlier update went through and kept the task in review;
    /// the phone's later delivery was refused before it started while the
    /// desktop sent the task back. That old `delivered_pr` isn't this
    /// delivery's: it lies outside the latest attempt's span once the status
    /// moved on — the form closes as changed elsewhere, never "delivered".
    @Test func anEarlierDeliverysRecordIsNotTakenForThisOneOnceTheStatusMovedOn() async {
        var shown = Self.ordinary
        shown.runSeq = 4
        var running = shown
        running.runSeq = 5
        running.status = .running
        let trail = Self.keptInReview(from: 1, url: "https://github.com/o/r/pull/5") + [
            WorkTaskEvent(id: 5, taskId: 42, kind: "user_action", actor: "user", payload: .object(["action": .string("return")])),
            WorkTaskEvent(id: 6, taskId: 42, kind: "status_changed", actor: "user",
                          payload: .object(["from": .string("review"), "to": .string("queued")])),
        ]
        #expect(readFailedDelivery(shownRound: 4, fresh: running, events: trail) == .elsewhere)
        // Nor a rejection's error from an earlier attempt once the status moved on.
        var review5 = shown
        review5.runSeq = 5
        let rejectedThenRun = Self.failedAttempt(from: 1) + [
            WorkTaskEvent(id: 4, taskId: 42, kind: "status_changed", payload: .object(["from": .string("review"), "to": .string("running")])),
            WorkTaskEvent(id: 5, taskId: 42, kind: "status_changed", payload: .object(["from": .string("running"), "to": .string("review")])),
        ]
        #expect(readFailedDelivery(shownRound: 4, fresh: review5, events: rejectedThenRun) == .elsewhere)

        let writes = await writes("0.50.1")
        await server.set(gets: [shown, running])
        await server.set(events: trail, for: 42)
        await server.failNext("work_task_deliver_pr", [Self.dbError("validation error: the task moved on")])
        await deliver(writes, shown) { $0.markDone = false }
        #expect(writes.dialog?.failedDeliveryRound == 4)
        await writes.confirmDialog()
        #expect(writes.dialog == nil)
        #expect(writes.notices.last == .changedElsewhere)
        #expect(!writes.notices.contains { if case .delivered = $0 { true } else { false } })
        #expect(await server.sentTo("work_task_deliver_pr").count == 1)
    }

    /// Round 3 fix (a): a pull request update that went through with "Mark
    /// done" unticked, its answer lost: the next round has the same pull
    /// request and the same moves, but the server recorded the delivery — the
    /// form closes as delivered and nothing is sent again.
    @Test func anUpdateThatWentThroughWithItsAnswerLostIsReportedDeliveredNotOfferedAgain() async {
        let writes = await writes("0.50.1")
        var round4 = Self.ordinary
        round4.runSeq = 4
        await server.set(gets: [Self.ordinary, round4])
        await server.set(events: Self.keptInReview(from: 7, url: "https://github.com/o/r/pull/5"), for: 42)
        await server.failNext("work_task_deliver_pr", [URLError(.networkConnectionLost)])
        await deliver(writes, Self.ordinary) { $0.markDone = false }
        #expect(writes.dialog?.failedDeliveryRound == 3)
        await writes.confirmDialog()
        #expect(writes.dialog == nil)
        #expect(writes.notices.last == .delivered(url: "https://github.com/o/r/pull/5", pushBack: false, intoOpen: true, mergeRequests: false))
        #expect(await server.sentTo("work_task_deliver_pr").count == 1)
    }

    /// Fix 2: the server pins the issues a delivery closes before its first
    /// push — the reviewed round shows those, read-only, whatever was ticked.
    @Test func aRetriedDeliveryShowsTheIssuesTheServerPinnedNotTheOnesTicked() async {
        let writes = await writes("0.50.1")
        var round4 = Self.issues
        round4.runSeq = 4
        round4.sourceMeta = .object(["provider": .string("github"), "owner_repo": .string("o/r"), "writeback": .bool(false),
                                     "items": .array([.object(["number": .number(3), "title": .string("A")]),
                                                      .object(["number": .number(4), "title": .string("B")])]),
                                     "pr_closes": .array([.number(3)])])
        await server.set(gets: [Self.issues, round4])
        await server.set(events: Self.failedAttempt(from: 1), for: 42)
        await server.failNext("work_task_deliver_pr", [Self.dbError("validation error: push rejected"), nil])
        await deliver(writes, Self.issues) { $0.closes = [4] }
        await writes.confirmDialog()
        #expect(writes.dialog?.failure == .roundAdvanced)
        #expect(writes.dialog?.closes == [3])
        #expect(writes.dialog?.closesEditable == false)
        writes.settleAll()
        await writes.confirmDialog()
        // A fixed list isn't the client's to send again.
        #expect(await server.sentTo("work_task_deliver_pr").last?.contains("closes") == false)
    }

}
