import Foundation

/*
 * Delivering a reviewed task to a forge and its thread comment, ported from
 * the desktop (`task-acceptance.ts`, `task-deliver-pr-dialog.tsx`,
 * `task-thread-comment.tsx`) as the Android port has them (`TaskDelivery.kt`).
 */

extension WorkTask {
    /// The next delivery pushes INTO a pull request this task already opened
    /// (an issue's task with the number beside the link, or an ordinary task
    /// with a delivery record) rather than opening one.
    var deliversIntoOpenPr: Bool {
        guard status == .review else { return false }
        if sourceKind == "forge_issue" {
            return sourceMeta?["result_pr"]?.stringValue != nil && sourceMeta?["result_pr_number"]?.intValue != nil
        }
        return sourceKind == nil && delivery != nil
    }

    /// Whether a reviewed task can be delivered (`canDeliverToPr`): into the
    /// pull request it opened while its worktree is there; otherwise only with
    /// something to land, and somewhere to go — forge provenance, or a project
    /// `origin` the server recognizes (`remoteSupported`).
    func canDeliverToPr(remoteSupported: Bool) -> Bool {
        guard status == .review else { return false }
        if deliversIntoOpenPr { return !isWorktreeGone }
        if hasNothingToMerge { return false }
        return sourceKind == "forge_issue" || sourceKind == "forge_pr" || remoteSupported
    }

    /// An ordinary task not delivered yet: it goes to the project's `origin`, read fresh.
    var deliversToFolderRemote: Bool { sourceKind == nil && delivery == nil }

    /// The forge calls a proposed change a merge request (GitLab, CNB) — wording only.
    func usesMergeRequests(folderProvider: String? = nil) -> Bool {
        let provider = sourceMeta?["provider"]?.stringValue ?? delivery?["provider"]?.stringValue ?? folderProvider
        return provider == "gitlab" || provider == "cnb"
    }

    /// The issues a several-issues task's pull request closes, once fixed at its first delivery.
    var fixedCloses: Set<Int>? {
        sourceMeta?["pr_closes"]?.arrayValue.map { Set($0.compactMap(\.intValue)) }
    }

    /// The forge items a forge-sourced task handles, numbered ones only.
    var numberedSourceItems: [SourceItem] {
        sourceMeta.map { sourceItems($0).filter { $0.number != nil } } ?? []
    }

    /// What a delivery dialog ticks to close: the fixed list, else every item.
    var defaultCloses: Set<Int> { fixedCloses ?? Set(numberedSourceItems.compactMap(\.number)) }

    /// `source_meta.writeback`: whether a comment is posted when the task finishes.
    var writebackEnabled: Bool { sourceMeta?["writeback"]?.boolValue == true }

    /// The stored draft replies by item number.
    var storedWritebackDrafts: [Int: String] {
        var out: [Int: String] = [:]
        for (key, value) in writebackDrafts ?? [:] { if let n = Int(key) { out[n] = value } }
        return out
    }

    /// The pull request this task delivered into before, if it did.
    var recordedPullRequest: String? {
        sourceMeta?["result_pr"]?.stringValue ?? delivery?["pr_url"]?.stringValue
    }
}

/// What a delivery of `task` does and where: back onto a pull request's
/// branch, into the pull request it recorded (which one), or a new one. The
/// desktop can deliver in the same round without finishing the task — the
/// round stays, this changes.
struct DeliveryMode: Equatable {
    let pushBack: Bool
    let intoOpen: Bool
    let recorded: String?

    init(_ task: WorkTask) {
        pushBack = task.mustDeliverToPr
        intoOpen = task.deliversIntoOpenPr
        recorded = task.recordedPullRequest
    }
}

/// The thread comment of a forge-sourced task, as an acceptance dialog edits
/// it: whether one is posted when the task finishes, and the reply for each
/// item. Sent before every acceptance of such a task
/// (`work_task_set_writeback`, with the round shown).
///
/// What goes out is only ever what the dialog shows: the switch and replies as
/// the user left them over the values it was opened on (`openedEnabled`,
/// `openedDrafts`). If the server's comment differs from those at confirmation
/// — the desktop saved another answer in the same round — nothing is written:
/// `body` throws ``WritebackChanged`` carrying this comment rebuilt on the
/// server's values (the user's edits kept where the server didn't change that
/// reply), for the user to look at and confirm again.
struct WritebackDraft: Equatable, Sendable {
    var items: [SourceItem]
    var openedEnabled: Bool
    var openedDrafts: [Int: String]
    var enabled: Bool
    var drafts: [Int: String]
    var touchedEnabled = false
    var touchedItems: Set<Int> = []

    init(items: [SourceItem], openedEnabled: Bool, openedDrafts: [Int: String]) {
        self.items = items
        self.openedEnabled = openedEnabled
        self.openedDrafts = openedDrafts
        enabled = openedEnabled
        drafts = openedDrafts
    }

    /// The comment of `task`, or nil when it came from no issue or pull request (no thread).
    static func of(_ task: WorkTask) -> WritebackDraft? {
        guard task.sourceKind != nil, task.sourceMeta != nil else { return nil }
        return WritebackDraft(items: task.numberedSourceItems, openedEnabled: task.writebackEnabled, openedDrafts: task.storedWritebackDrafts)
    }

    var numbers: [Int] { items.compactMap(\.number) }

    func with(enabled value: Bool) -> WritebackDraft {
        var next = self; next.enabled = value; next.touchedEnabled = true; return next
    }

    func with(draft text: String, for number: Int) -> WritebackDraft {
        var next = self; next.drafts[number] = text; next.touchedItems.insert(number); return next
    }

    /// Whether the server's comment on `fresh` is still the one this dialog was opened on.
    func matches(_ fresh: WorkTask) -> Bool {
        let freshDrafts = fresh.storedWritebackDrafts
        return fresh.writebackEnabled == openedEnabled && numbers.allSatisfy { freshDrafts[$0] == openedDrafts[$0] }
    }

    /// This comment over `fresh`'s values: the server's wherever it changed, the user's edits elsewhere.
    func rebased(on fresh: WorkTask) -> WritebackDraft {
        let freshDrafts = fresh.storedWritebackDrafts
        let keepEnabled = touchedEnabled && fresh.writebackEnabled == openedEnabled
        let kept = touchedItems.filter { freshDrafts[$0] == openedDrafts[$0] }
        var next = self
        next.openedEnabled = fresh.writebackEnabled
        next.openedDrafts = freshDrafts
        next.enabled = keepEnabled ? enabled : fresh.writebackEnabled
        var shown: [Int: String] = [:]
        for n in numbers { if let text = kept.contains(n) ? drafts[n] : freshDrafts[n] { shown[n] = text } }
        next.drafts = shown
        next.touchedEnabled = keepEnabled
        next.touchedItems = kept
        return next
    }

    /// `work_task_set_writeback` for the round `shown` was opened on, after
    /// checking `fresh` still holds what was shown. Replies go out as the
    /// server stores them (``normalizeReply(_:)``), so what was saved is known
    /// exactly.
    func body(shown: WorkTask, fresh: WorkTask) throws -> WorkTaskSetWritebackBody {
        if !matches(fresh) { throw WritebackChanged(updated: rebased(on: fresh)) }
        var kept: [String: String] = [:]
        for n in numbers { if let text = normalizeReply(drafts[n] ?? "") { kept[String(n)] = text } }
        return WorkTaskSetWritebackBody(id: shown.id, runSeq: shown.runSeq, writeback: enabled, drafts: kept)
    }

    /// After this comment was saved (and the acceptance that followed failed):
    /// what this attempt stored — `saved`, as the server normalizes it — is the
    /// new baseline, so a retry doesn't take its own save for a change made
    /// elsewhere, while anything else on the server later is one. The form
    /// stays as typed.
    func saved(as saved: WorkTaskSetWritebackBody) -> WritebackDraft {
        var next = self
        next.openedEnabled = saved.writeback
        var drafts: [Int: String] = [:]
        for (key, value) in saved.drafts { if let n = Int(key) { drafts[n] = value } }
        next.openedDrafts = drafts
        return next
    }
}

/// A reply's cap, in characters (`thread_reply::REPLY_CAP`).
private let replyCap = 8000

/// A reply as the server stores it (`normalize_user_reply`): line breaks as
/// `\n`, no NULs, trimmed, cut at 8000 characters (Unicode scalars, Rust's
/// `char`) with a trailing `…`; nil when nothing is left.
func normalizeReply(_ body: String) -> String? {
    var scalars: [Unicode.Scalar] = []
    let input = Array(body.unicodeScalars)
    var i = 0
    while i < input.count {
        let s = input[i]
        if s == "\r" {
            scalars.append("\n")
            if i + 1 < input.count, input[i + 1] == "\n" { i += 1 }
        } else if s != "\u{0}" {
            scalars.append(s)
        }
        i += 1
    }
    let space = CharacterSet.whitespacesAndNewlines
    while let first = scalars.first, space.contains(first) { scalars.removeFirst() }
    while let last = scalars.last, space.contains(last) { scalars.removeLast() }
    if scalars.isEmpty { return nil }
    if scalars.count <= replyCap { return String(String.UnicodeScalarView(scalars)) }
    var cut = Array(scalars.prefix(replyCap))
    while let last = cut.last, space.contains(last) { cut.removeLast() }
    return String(String.UnicodeScalarView(cut)) + "\n\n…"
}

/// The thread comment changed on the server since it was shown; `updated`
/// shows the server's. Nothing was written.
struct WritebackChanged: LocalizedError {
    let updated: WritebackDraft
    var errorDescription: String? {
        String(localized: "The comment changed elsewhere since you opened this — the latest is shown. Check it, then confirm again.")
    }
}

/// Where a delivery goes, or what it would commit, changed since the dialog
/// showed it: `leftovers` / `remote` are what the server reports now (nil:
/// that part is unchanged); `task` the row when what the delivery does changed
/// (it now pushes into a pull request recorded since). Nothing was written.
struct DeliveryChanged: LocalizedError {
    var leftovers: [WorkTaskUncommittedFile]?
    var remote: RemoteRead?
    var task: WorkTask?
    var errorDescription: String? {
        String(localized: "Where this delivery goes, or what it commits, changed since you opened it — the latest is shown. Check it, then confirm again.")
    }
}

/// How a delivery dialog reads the project's `origin` (an ordinary task's first delivery only).
enum RemoteRead: Equatable, Sendable {
    case notNeeded
    case loading
    case ready(ForgeRemote?)
    case failed

    var remote: ForgeRemote? {
        if case .ready(let remote) = self { return remote }
        return nil
    }
}

/// What a delivery dialog read of the worktree's uncommitted files.
enum FilesRead: Equatable, Sendable {
    /// No worktree: nothing to commit, nothing to read.
    case notNeeded
    case loading
    case ready([WorkTaskUncommittedFile])
    case failed(String)
}

/// The same files to commit, in whatever order git listed them.
func sameFiles(_ a: [WorkTaskUncommittedFile], _ b: [WorkTaskUncommittedFile]) -> Bool {
    Set(a) == Set(b)
}

/// The same destination: the repository and forge a push would go to (none
/// is the same as none).
func sameDestination(_ a: ForgeRemote?, _ b: ForgeRemote?) -> Bool {
    switch (a, b) {
    case (nil, nil): true
    case let (x?, y?): x.sameDestination(as: y)
    default: false
    }
}

/// The most events a failed delivery's check reads; a timeline that long
/// can't be proven complete, so the check fails.
let failedDeliveryEventLimit = 100_000

/// What the timeline says became of a delivery the phone sent from round
/// `shownRound` when it didn't hear back as a success.
enum FailedDeliveryReading: Equatable {
    /// The push was rejected and the task put back in review at the round
    /// the attempt started, with nothing run since: the form is rebound to it.
    case rejected
    /// The delivery went through (a response lost, say): the server recorded
    /// the pull request it reached. Never to be offered again.
    case published(url: String)
    /// Anything else: the task moved elsewhere.
    case elsewhere
}

/// Read the delivery the phone sent from round `shownRound` off `fresh` and
/// its timeline. The server bumps the round as a delivery begins (recording
/// `deliver_attempt` and review → merging) and settles it with one move out
/// of merging. Only that attempt's own span counts — from its
/// `deliver_attempt` to that terminal move, which must still be the latest
/// status change: an older delivery's record, or one followed by a
/// follow-up, a retry or a new run, says nothing about this one. Within it, a
/// `delivered_pr` proves the delivery reached its pull request — whether it
/// then finished the task (merging → done) or kept it in review (merging →
/// review, no error). A rejected push is a terminal merging → review carrying
/// the delivery's error, with nothing done since (a user action, an agent's
/// result). Anything else, or a round further on, means the task moved
/// elsewhere: the form isn't rebound to it.
func readFailedDelivery(shownRound: Int, fresh: WorkTask, events: [WorkTaskEvent]) -> FailedDeliveryReading {
    guard fresh.runSeq == shownRound + 1, events.count < failedDeliveryEventLimit else { return .elsewhere }
    let ordered = events.sorted { $0.id < $1.id }
    guard let attempt = ordered.lastIndex(where: { $0.kind == "deliver_attempt" }) else { return .elsewhere }
    let since = ordered[(attempt + 1)...]
    let moves = since.filter { $0.kind == "status_changed" }
    func move(_ event: WorkTaskEvent) -> (from: String?, to: String?) {
        (event.payload?["from"]?.stringValue, event.payload?["to"]?.stringValue)
    }
    // This attempt's pair — review → merging as it began, then its one move
    // out of merging — and nothing has moved the status since.
    guard moves.count == 2, move(moves[0]) == ("review", "merging"), move(moves[1]).from == "merging" else {
        return .elsewhere
    }
    let terminal = moves[1]
    let span = since.filter { $0.id < terminal.id }
    if let published = span.first(where: { $0.kind == "delivered_pr" }) {
        return .published(url: published.payload?["pr_url"]?.stringValue ?? fresh.recordedPullRequest ?? "")
    }
    guard move(terminal).to == "review", fresh.status == .review, fresh.archivedAt == nil,
          let error = terminal.payload?["error"]?.stringValue,
          !error.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
          !since.contains(where: { $0.kind == "user_action" || $0.kind == "agent_verdict" || $0.kind == "agent_progress" })
    else { return .elsewhere }
    return .rejected
}
