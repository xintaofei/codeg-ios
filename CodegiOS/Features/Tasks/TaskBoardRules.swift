import Foundation

/*
 * The board's pure rules, ported from the desktop (`board-columns.ts`,
 * `task-acceptance.ts`, `task-search.ts`, `tasks-time-filter.ts`) — the same
 * rules as the Android port (`TaskBoard.kt`), so the three clients file and
 * find a task the same way.
 */

/// The four board columns.
enum BoardColumn: String, CaseIterable, Hashable, Sendable, Identifiable {
    case todo, inProgress, attention, done
    var id: String { rawValue }
}

/// Status → column (`columnForStatus`). An unknown status waits under Done,
/// where nothing is asked of it.
func columnForStatus(_ status: WorkTaskStatus) -> BoardColumn {
    switch status {
    case .todo, .queued: .todo
    case .preparing, .running: .inProgress
    // A merge stays in the review column rather than bouncing across the board.
    case .awaitingInput, .review, .merging, .failed: .attention
    case .done, .canceled, .unknown: .done
    }
}

extension WorkTask {
    /// The statuses a task can be put aside in (`DEFERRABLE_STATUSES`).
    private var isDeferrableStatus: Bool { status == .review || status == .failed }

    /// Put aside to handle later — read off the status too, so a stale mark
    /// never hides a live task.
    var isDeferred: Bool { deferredAt != nil && isDeferrableStatus }

    /// Whether "handle later" is on offer (`set_deferred`'s conditions).
    var canDefer: Bool { isDeferrableStatus && deferredAt == nil && archivedAt == nil && mergeQueued == nil }

    /// The column it is filed in: its status's, except a deferred one waits under Done.
    var column: BoardColumn { isDeferred ? .done : columnForStatus(status) }

    /// The worktree is gone: never minted, detached, or missing.
    var isWorktreeGone: Bool { worktreeFolderId == nil || worktreeMissing }

    /// It HAD a worktree that has since been removed.
    var worktreeWasRemoved: Bool { (workBranch != nil || worktreeFolderId != nil) && isWorktreeGone }

    /// A settled task still on its checkout: "delete worktree" on its own.
    var canRemoveWorktree: Bool {
        (status == .done || status == .canceled) && !isWorktreeGone && cleanupState != "failed"
    }

    /// A reviewed task with nothing to merge: no changes (only `0` counts) or no worktree.
    var hasNothingToMerge: Bool { status == .review && (filesChanged == 0 || isWorktreeGone) }

    /// Waiting in its project's merge queue.
    var isMergeQueued: Bool { status == .review && mergeQueued != nil }

    /// A pull-request task's only acceptance is delivering back to it.
    var mustDeliverToPr: Bool { sourceKind == "forge_pr" }

    /// A live run's status (the card's progress line shows only for these).
    var isLive: Bool { status == .preparing || status == .running || status == .awaitingInput || status == .merging }

    /// The pull request its work went into, if any (`taskPullRequestUrl`).
    var pullRequestURL: String? {
        guard let url = sourceMeta?["result_pr"]?.stringValue ?? delivery?["pr_url"]?.stringValue else { return nil }
        if status == .done && completionKind == nil { return nil }
        return url
    }

    /// Waiting on the user: what the "needs you" count holds (`work_task_attention_count`).
    var needsAttention: Bool {
        (status == .awaitingInput || status == .review || status == .failed) && archivedAt == nil && !isDeferred
    }

    /// `owner/repo#12` for the lead item of a forge task, or nil.
    var sourceLabel: String? {
        guard let meta = sourceMeta, let repo = meta["owner_repo"]?.stringValue else { return nil }
        if let number = sourceItems(meta).first?.number { return "\(repo)#\(number)" }
        return repo
    }

    /// The lead forge item's URL.
    var sourceURL: String? {
        guard let meta = sourceMeta else { return nil }
        return sourceItems(meta).first?.url ?? meta["url"]?.stringValue
    }
}

/// Place in line (1-based) of every queued merge, per project: oldest first,
/// id breaking a tie.
func mergeQueueRanks(_ tasks: [WorkTask]) -> [Int: Int] {
    var ranks: [Int: Int] = [:]
    let queued = Dictionary(grouping: tasks.filter(\.isMergeQueued), by: \.folderId)
    for bucket in queued.values {
        let sorted = bucket.sorted {
            let a = $0.mergeQueuedAt ?? .distantPast, b = $1.mergeQueuedAt ?? .distantPast
            return a == b ? $0.id < $1.id : a < b
        }
        for (index, task) in sorted.enumerated() { ranks[task.id] = index + 1 }
    }
    return ranks
}

/// The tasks of each column, freshest first. Canceled ones only with
/// `showCanceled`, archived ones only with `showArchived`. The sort is stable,
/// so equal `updated_at` keep the server's order (`sort_order, id`) — which is
/// what makes a persisted reorder show.
func groupByColumn(_ tasks: [WorkTask], showCanceled: Bool, showArchived: Bool) -> [BoardColumn: [WorkTask]] {
    var grouped: [BoardColumn: [(Int, WorkTask)]] = Dictionary(uniqueKeysWithValues: BoardColumn.allCases.map { ($0, []) })
    for (index, task) in tasks.enumerated() {
        if task.status == .canceled && !showCanceled { continue }
        if task.archivedAt != nil && !showArchived { continue }
        grouped[task.column, default: []].append((index, task))
    }
    return grouped.mapValues { rows in
        rows.sorted { a, b in
            let ua = a.1.updatedAt ?? .distantPast, ub = b.1.updatedAt ?? .distantPast
            return ua == ub ? a.0 < b.0 : ua > ub
        }.map(\.1)
    }
}

/// The board's update-time windows (pure client-side; every server).
enum TaskTimeRange: String, CaseIterable, Codable, Hashable, Sendable {
    case day, week, month, all

    var window: TimeInterval? {
        switch self {
        case .day: 24 * 3600
        case .week: 7 * 24 * 3600
        case .month: 30 * 24 * 3600
        case .all: nil
        }
    }
}

extension WorkTask {
    func matches(_ range: TaskTimeRange, now: Date) -> Bool {
        guard let window = range.window else { return true }
        guard let at = updatedAt else { return false }
        return at >= now.addingTimeInterval(-window)
    }
}

/// The query as lower-cased terms; every term has to match.
func searchTerms(_ query: String) -> [String] {
    query.lowercased().split(whereSeparator: \.isWhitespace).map(String.init)
}

/// One forge item a task handles.
struct SourceItem: Equatable, Sendable {
    let number: Int?
    let url: String?
    let title: String?
}

/// Every item of a forge-sourced task, lead first (`sourceItems`).
func sourceItems(_ meta: JSONValue) -> [SourceItem] {
    let items = (meta["items"]?.arrayValue ?? []).compactMap { item -> SourceItem? in
        guard item.isObject else { return nil }
        return SourceItem(number: item["number"]?.intValue, url: item["url"]?.stringValue, title: item["title"]?.stringValue)
    }
    if !items.isEmpty { return items }
    return [SourceItem(number: meta["number"]?.intValue, url: meta["url"]?.stringValue, title: meta["title"]?.stringValue)]
}

/// Whether `task` matches every term (`taskMatchesSearch`): its title, `#id`,
/// branches, folder, agent and — for a task someone wrote — description; a
/// forge task's item instead of its boilerplate description. `#12` is an
/// exact number: the task's id or one of its items'.
func taskMatchesSearch(_ task: WorkTask, terms: [String], folderName: String?) -> Bool {
    if terms.isEmpty { return true }
    let text = searchableText(task, folderName: folderName)
    return terms.allSatisfy { term in
        if term.count > 1, term.first == "#", term.dropFirst().allSatisfy(\.isASCIIDigitChar), let wanted = Int(term.dropFirst()) {
            return task.id == wanted || (task.sourceMeta.map { sourceItems($0).contains { $0.number == wanted } } ?? false)
        }
        return text.contains(term)
    }
}

private extension Character {
    var isASCIIDigitChar: Bool { isASCII && isNumber }
}

private func searchableText(_ task: WorkTask, folderName: String?) -> String {
    var parts: [String?] = [task.title, "#\(task.id)", task.workBranch, task.baseBranch, folderName, task.agentType]
    if let meta = task.sourceMeta {
        let repo = meta["owner_repo"]?.stringValue
        parts.append(repo)
        for item in sourceItems(meta) {
            if let repo, let number = item.number { parts.append("\(repo)#\(number)") }
            parts.append(item.title)
            parts.append(item.url)
        }
    } else {
        parts.append(task.displayText)
    }
    return parts.compactMap { $0 }.filter { !$0.isEmpty }.joined(separator: "\n").lowercased()
}

/// What the board is narrowed to. Kept per server profile (folder ids are a
/// server's own).
struct TaskBoardFilter: Codable, Hashable, Sendable {
    /// One project folder, or nil for all.
    var folderID: Int?
    var time: TaskTimeRange = .all
    var showCanceled = false
    var showArchived = false

    static let `default` = TaskBoardFilter()

    var isNarrowed: Bool { time != .all || showCanceled || showArchived }
}

/// The folders a task can belong to: project roots only (never worktrees,
/// chat or assistant folders) — the desktop's `parent_id == null && kind == "regular"`.
func projectFolders(_ folders: [FolderDetail]) -> [FolderDetail] {
    folders.filter { $0.parentId == nil && $0.kind == .regular }
}

/// The board's columns after every filter. A filter folder that no longer
/// exists falls back to all folders (`effectiveFolder`); `fixedFolderID` (a
/// project's own tab) always applies.
struct BoardView: Equatable, Sendable {
    let columns: [BoardColumn: [WorkTask]]
    /// The folder actually filtered on (nil = all).
    let effectiveFolder: Int?
    /// Whether the to-do column can be reordered right now (one folder, no search, any time).
    let reorderable: Bool

    func tasks(in column: BoardColumn) -> [WorkTask] { columns[column] ?? [] }

    var attentionCount: Int { tasks(in: .attention).filter(\.needsAttention).count }

    static let empty = BoardView(columns: [:], effectiveFolder: nil, reorderable: false)
}

func buildBoardView(
    tasks: [WorkTask],
    filter: TaskBoardFilter,
    query: String,
    folderNames: [Int: String],
    fixedFolderID: Int?,
    now: Date
) -> BoardView {
    let folder = fixedFolderID ?? filter.folderID.flatMap { folderNames[$0] == nil ? nil : $0 }
    let terms = searchTerms(query)
    let visible = tasks.filter { task in
        (folder == nil || task.folderId == folder)
            && task.matches(filter.time, now: now)
            && taskMatchesSearch(task, terms: terms, folderName: folderNames[task.folderId])
    }
    return BoardView(
        columns: groupByColumn(visible, showCanceled: filter.showCanceled, showArchived: filter.showArchived),
        effectiveFolder: folder,
        reorderable: folder != nil && terms.isEmpty && filter.time == .all
    )
}

/// The count the 待办 segment shows: every task needing the user (optionally of one folder).
func attentionCount(_ tasks: [WorkTask], folderID: Int? = nil) -> Int {
    tasks.filter { (folderID == nil || $0.folderId == folderID) && $0.needsAttention }.count
}

/// The column to open first: "needs you" when it has anything, else "in progress".
func defaultColumn(_ view: BoardView) -> BoardColumn {
    view.tasks(in: .attention).isEmpty ? .inProgress : .attention
}

/// The ids of `folderID`'s to-do column with `taskID` moved by `by` places,
/// or nil when it can't move.
func reorderedTodoIDs(_ todoColumn: [WorkTask], folderID: Int, taskID: Int, by: Int) -> [Int]? {
    var ids = todoColumn.filter { $0.folderId == folderID }.map(\.id)
    guard let from = ids.firstIndex(of: taskID) else { return nil }
    let to = from + by
    guard ids.indices.contains(to) else { return nil }
    ids.insert(ids.remove(at: from), at: to)
    return ids
}

/// Whether `fresh` (the folder's tasks as just listed) still has `folderID`'s
/// to-do column exactly as `shown`: the same tasks, in the same order, each in
/// the same status and round. A reorder is sent only then — the server
/// renumbers whatever ids it is given.
func sameTodoColumn(shown: [WorkTask], fresh: [WorkTask], folderID: Int) -> Bool {
    struct Key: Equatable { let id: Int; let status: String; let runSeq: Int }
    let now = groupByColumn(fresh.filter { $0.folderId == folderID }, showCanceled: true, showArchived: false)[.todo] ?? []
    func key(_ t: WorkTask) -> Key { Key(id: t.id, status: t.status.wire, runSeq: t.runSeq) }
    return shown.filter { $0.folderId == folderID }.map(key) == now.map(key)
}
