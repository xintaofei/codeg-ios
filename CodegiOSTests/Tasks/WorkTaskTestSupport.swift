import Foundation
import Testing
@testable import Codeg

/// Board fixtures (appendix E §E.7.1), named as the Android port's
/// `WorkTaskFixtures`: `task_v046` (an older server: no `background_wait`,
/// `conversation_selection`, PA fields or `agent_config_frozen`),
/// `task_v0501_full` (every field a 0.50.1 `work_task_get` can carry) and
/// `task_unknown_status`.
enum WorkTaskFixtures {
    static let taskV046 = #"""
    {
      "id": 7, "folder_id": 3, "title": "Add retries",
      "config": {"prompt_blocks":[{"type":"text","text":"Retry the upload"}],"display_text":"Retry the upload","agent_type":null,"mode_id":null,"config_values":{}},
      "status": "todo", "failure_reason": null, "last_error": null,
      "run_seq": 0, "sort_order": 2, "worktree_folder_id": null, "worktree_missing": false,
      "agent_type": "codex", "conversation_id": null, "connection_id": null,
      "base_branch": null, "base_sha": null, "work_branch": null, "cleanup_state": null,
      "verdict": null, "result_summary": null, "files_changed": null, "additions": null, "deletions": null,
      "merge_commit": null, "preflight": null, "merge_queued": null,
      "archived_at": null, "scheduled_at": null, "deferred_at": null,
      "compacting": false,
      "created_at": "2026-11-01T08:00:00Z", "updated_at": "2026-11-01T08:00:00.5Z",
      "started_at": null, "settled_at": null, "finished_at": null
    }
    """#

    static let configV0501 = #"""
    {"prompt_blocks":[{"type":"text","text":"Validate email on blur…"}],"display_text":"Validate email on blur…","agent_type":"claude_code","mode_id":null,"config_values":{"model":"opus","reasoning_effort":"high"},"label_snapshot":{"agent_label":"Claude Code","config_labels":{"model":"Opus"}},"base_branch":"main","executor_name":"Reviewer","agent_config_frozen":true,"deliverable":"report"}
    """#

    static let taskV0501Full = #"""
    {
      "id": 42, "folder_id": 3, "title": "Fix login validation",
      "config": \#(configV0501),
      "status": "running", "failure_reason": null, "last_error": null,
      "run_seq": 3, "sort_order": 0,
      "worktree_folder_id": 17, "worktree_missing": false,
      "agent_type": "claude_code",
      "conversation_id": 881, "connection_id": "c-7f",
      "base_branch": "main", "base_sha": "a1b2", "work_branch": "codeg/task-42",
      "cleanup_state": null, "verdict": null, "result_summary": null,
      "files_changed": 4, "additions": 120, "deletions": 8, "merge_commit": null,
      "completion_kind": "merged",
      "preflight": {"status":"passed","command":"pnpm test","exit_code":0,"run_id":"r1"},
      "merge_queued": {"message": null, "delete_worktree": true, "instructions": null, "queued_at": "2026-11-29T03:00:00Z"},
      "archived_at": null, "scheduled_at": null, "deferred_at": null,
      "source_kind": "forge_issue", "source_key": "github:owner/repo#12",
      "source_meta": {"provider":"github","owner_repo":"owner/repo","url":"https://github.com/owner/repo/issues/12","title":"Login breaks","number":12,"result_pr":null},
      "delivery": null,
      "personal_agent_dispatch_id": 9,
      "writeback_drafts": {"12": "Fixed in …"},
      "latest_progress": "Running unit tests",
      "compacting": false,
      "background_wait": {"since": "2026-11-29T03:10:00Z", "tasks": ["pnpm dev (port 3000)"]},
      "conversation_selection": {
        "conversation_id": 881, "folder_id": 17, "agent_type": "claude_code",
        "config_values": {"model": "opus", "reasoning_effort": "high"}, "legacy": false, "replaces_conversation": false
      },
      "created_at": "2026-11-29T02:00:00Z", "updated_at": "2026-11-29T03:10:00Z", "started_at": "2026-11-29T02:30:00Z", "settled_at": null, "finished_at": null
    }
    """#

    static let taskUnknownStatus = #"""
    {"id": 5, "folder_id": 3, "title": "Paused one", "config": {}, "status": "paused", "run_seq": 1, "sort_order": 0, "brand_new_field": {"x": 1}, "conversation_id": 12, "created_at": "2026-11-29T02:00:00Z", "updated_at": "2026-11-29T02:00:00Z"}
    """#

    static func decode(_ json: String) throws -> WorkTask { try WorkTask.decode(Data(json.utf8)) }

    static var v046: WorkTask { get throws { try decode(taskV046) } }
    static var full: WorkTask { get throws { try decode(taskV0501Full) } }

    static func folder(_ id: Int, name: String = "proj", parentId: Int? = nil, kind: FolderKind = .regular) -> FolderDetail {
        FolderDetail(id: id, name: name, path: "/p/\(id)", gitBranch: "main", defaultAgentType: nil,
                     lastOpenedAt: Date(timeIntervalSince1970: 0), sortOrder: 0, color: "#888888",
                     parentId: parentId, kind: kind)
    }
}

/// A server stand-in for the board: every request is recorded with the body
/// the app would send (encoded by `WorkTaskRequests`); `get` and `list` answer
/// whatever the test (another client) last set; a route can be held open.
actor WorkTaskServer: WorkTaskBackend {
    struct Sent: Equatable { let route: String; let body: String }

    private(set) var sent: [Sent] = []
    var rows: [Int: WorkTask] = [:]
    /// `work_task_list` answers, oldest first; the last one repeats.
    var lists: [[WorkTask]] = []
    var folders: [FolderDetail] = [WorkTaskFixtures.folder(3), WorkTaskFixtures.folder(4, name: "other")]
    var templates: [WorkTaskTemplate] = []
    var failures: [String: Error] = [:]
    private var held: Set<String> = []
    private var waiters: [String: [CheckedContinuation<Void, Never>]] = [:]

    func set(_ task: WorkTask) { rows[task.id] = task }
    func remove(_ id: Int) { rows[id] = nil }
    func set(lists: [[WorkTask]]) { self.lists = lists }
    func set(folders: [FolderDetail]) { self.folders = folders }
    func set(templates: [WorkTaskTemplate]) { self.templates = templates }
    func fail(_ route: String, with error: Error?) { failures[route] = error }
    func clear() { sent = [] }

    func hold(_ route: String) { held.insert(route) }
    func release(_ route: String) {
        held.remove(route)
        waiters.removeValue(forKey: route)?.forEach { $0.resume() }
    }
    func waiting(_ route: String) -> Int { waiters[route]?.count ?? 0 }

    func sentTo(_ route: String) -> [String] { sent.filter { $0.route == route }.map(\.body) }

    private func record(_ route: String, _ body: Data) async throws {
        sent.append(Sent(route: route, body: String(decoding: body, as: UTF8.self)))
        if held.contains(route) {
            await withCheckedContinuation { waiters[route, default: []].append($0) }
        }
        if let error = failures[route] { throw error }
    }

    func workTaskList(folderID: Int?) async throws -> [WorkTask] {
        try await record("work_task_list", WorkTaskRequests.list(folderID: folderID))
        let answer = lists.count > 1 ? lists.removeFirst() : (lists.first ?? Array(rows.values).sorted { $0.id < $1.id })
        return answer.filter { folderID == nil || $0.folderId == folderID }
    }

    func workTaskGet(id: Int) async throws -> WorkTask {
        try await record("work_task_get", WorkTaskRequests.id(id))
        guard let row = rows[id] else {
            throw APIError.server(status: 500, code: "database_error", message: "Database operation failed",
                                  detail: "not found: work task \(id)")
        }
        return row
    }

    func workTaskEvents(taskID: Int) async throws -> [WorkTaskEvent] {
        try await record("work_task_events", WorkTaskRequests.events(taskID: taskID))
        return []
    }

    func workTaskChangedFiles(id: Int) async throws -> [WorkTaskChangedFile] {
        try await record("work_task_changed_files", WorkTaskRequests.id(id))
        return []
    }

    func workTaskDiff(id: Int, file: String?) async throws -> String {
        try await record("work_task_diff", WorkTaskRequests.diff(id: id, file: file))
        return ""
    }

    func workTaskTemplateList() async throws -> [WorkTaskTemplate] {
        try await record("work_task_template_list", Data("{}".utf8))
        return templates
    }

    func workTaskCreate(_ draft: WorkTaskDraftBody) async throws -> WorkTask {
        try await record("work_task_create", WorkTaskRequests.create(draft))
        return WorkTask(id: 900, folderId: draft.folderID, title: draft.title, config: draft.config)
    }

    func workTaskUpdate(_ body: WorkTaskUpdateBody) async throws -> WorkTask {
        try await record("work_task_update", WorkTaskRequests.update(body))
        return rows[body.id] ?? WorkTask(id: body.id, folderId: body.draft.folderID)
    }

    func workTaskDelete(id: Int, deleteWorktree: Bool) async throws {
        try await record("work_task_delete", WorkTaskRequests.delete(id: id, deleteWorktree: deleteWorktree))
    }

    func workTaskReorder(folderID: Int, orderedIDs: [Int]) async throws {
        try await record("work_task_reorder", WorkTaskRequests.reorder(folderID: folderID, orderedIDs: orderedIDs))
    }

    func workTaskSchedule(id: Int, at date: Date?) async throws {
        try await record("work_task_schedule", WorkTaskRequests.schedule(id: id, at: date))
    }

    func workTaskStart(id: Int) async throws {
        try await record("work_task_start", WorkTaskRequests.id(id))
    }

    func workTaskCancel(_ body: WorkTaskCancelBody) async throws {
        try await record("work_task_cancel", WorkTaskRequests.cancel(body))
    }

    func listFolders() async throws -> [FolderDetail] {
        try await record("list_folders", Data("{}".utf8))
        return folders
    }

    func listAgents() async throws -> [AcpAgentInfo] {
        try await record("acp_list_agents", Data("{}".utf8))
        return []
    }
}

/// `/health` answered from a box the test changes (nil = failing).
actor HealthBox {
    var version: String?
    init(_ version: String?) { self.version = version }
    func set(_ version: String?) { self.version = version }
    func fetch() throws -> String {
        guard let version else { throw HealthFailed() }
        return version
    }
}

struct HealthFailed: LocalizedError {
    var errorDescription: String? { "Could not connect to the server." }
}

enum BoardTest {
    static let identity = ServerIdentity(profileID: UUID(), baseURL: URL(string: "http://10.0.0.2:3080")!, token: "t")

    /// Capabilities for `identity`, `/health` answering from `health`.
    @MainActor
    static func capabilities(_ health: HealthBox, identity: ServerIdentity = BoardTest.identity) async -> ServerCapabilities {
        let caps = ServerCapabilities(fetcher: { _ in try await health.fetch() })
        caps.setIdentity(identity)
        await caps.fetchTask?.value
        return caps
    }

    @MainActor
    static func capabilities(_ version: String?) async -> ServerCapabilities {
        await capabilities(HealthBox(version))
    }

    /// Wait (briefly) for `condition`, yielding to the tasks it waits on.
    @MainActor
    static func eventually(_ timeout: Duration = .seconds(2), _ condition: () async -> Bool) async -> Bool {
        let deadline = ContinuousClock.now + timeout
        while ContinuousClock.now < deadline {
            if await condition() { return true }
            try? await Task.sleep(for: .milliseconds(5))
        }
        return await condition()
    }

    static func date(_ text: String) -> Date { ISO8601.parse(text)! }
}
