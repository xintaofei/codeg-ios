import Foundation

// MARK: - Request bodies

/// The board's request bodies (`web/handlers/work_task.rs`). Top-level keys
/// are camelCase (every handler's params are `rename_all = "camelCase"`);
/// the `draft` is snake_case (`WorkTaskDraft` has no rename). Built as raw
/// JSON so the config travels with every key exactly as it is held, and
/// encoded with sorted keys so a test can compare the text.
enum WorkTaskRequests {
    static func encode(_ object: [String: JSONValue]) -> Data {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        // A `JSONValue` always encodes.
        return (try? encoder.encode(JSONValue.object(object))) ?? Data("{}".utf8)
    }

    static func number(_ value: Int) -> JSONValue { .number(Double(value)) }

    /// `work_task_list`: every folder's tasks (archived included) for nil.
    static func list(folderID: Int?) -> Data {
        encode(folderID.map { ["folderId": number($0)] } ?? [:])
    }

    static func id(_ id: Int) -> Data { encode(["id": number(id)]) }

    static func events(taskID: Int, limit: Int = 500) -> Data {
        encode(["taskId": number(taskID), "limit": number(limit)])
    }

    static func diff(id: Int, file: String?) -> Data {
        var body: [String: JSONValue] = ["id": number(id)]
        if let file { body["file"] = .string(file) }
        return encode(body)
    }

    /// `WorkTaskDraft`: `{folder_id, title, config}`.
    static func draft(_ draft: WorkTaskDraftBody) -> JSONValue {
        .object([
            "folder_id": number(draft.folderID),
            "title": .string(draft.title),
            "config": .object(draft.config),
        ])
    }

    static func create(_ draft: WorkTaskDraftBody) -> Data {
        encode(["draft": Self.draft(draft)])
    }

    /// `work_task_update`. The selection flags go out only when set to a
    /// value (0.48+ — the caller leaves them nil below that).
    static func update(_ body: WorkTaskUpdateBody) -> Data {
        var object: [String: JSONValue] = ["id": number(body.id), "draft": draft(body.draft)]
        if let untouched = body.selectionUntouched { object["selectionUntouched"] = .bool(untouched) }
        if let reset = body.selectionReset { object["selectionReset"] = .bool(reset) }
        return encode(object)
    }

    static func delete(id: Int, deleteWorktree: Bool) -> Data {
        encode(["id": number(id), "deleteWorktree": .bool(deleteWorktree)])
    }

    static func reorder(folderID: Int, orderedIDs: [Int]) -> Data {
        encode(["folderId": number(folderID), "orderedIds": .array(orderedIDs.map(number))])
    }

    /// `work_task_schedule`: an RFC 3339 instant (UTC), or an explicit `null`
    /// to clear the plan.
    static func schedule(id: Int, at date: Date?) -> Data {
        encode(["id": number(id), "scheduledAt": date.map { .string(rfc3339($0)) } ?? .null])
    }

    /// `work_task_cancel`. `expectRunSeq` is 0.50.0+; nil leaves it out.
    static func cancel(_ body: WorkTaskCancelBody) -> Data {
        var object: [String: JSONValue] = ["id": number(body.id), "deleteWorktree": .bool(body.deleteWorktree)]
        if let reason = body.reason { object["reason"] = .string(reason) }
        if let seq = body.expectRunSeq { object["expectRunSeq"] = number(seq) }
        return encode(object)
    }

    /// `work_task_start_all`: the project's unplanned to-dos, or every
    /// project's (an explicit `null`).
    static func startAll(folderID: Int?) -> Data {
        encode(["folderId": folderID.map(number) ?? .null])
    }

    /// `work_task_retry` / `work_task_requeue`. `continueSession` (0.50.1+)
    /// goes out only when set.
    static func restart(_ body: WorkTaskRestartBody) -> Data {
        var object: [String: JSONValue] = [
            "id": number(body.id),
            "blocks": .array(body.blocks),
            "allowDuplicateSource": .bool(body.allowDuplicateSource),
        ]
        if let note = body.note { object["note"] = .string(note) }
        if let cont = body.continueSession { object["continueSession"] = .bool(cont) }
        return encode(object)
    }

    /// `work_task_return` (a follow-up).
    static func followUp(_ body: WorkTaskReturnBody) -> Data {
        encode([
            "id": number(body.id),
            "feedback": .string(body.feedback),
            "intent": .string(body.intent),
            "blocks": .array(body.blocks),
        ])
    }

    /// `work_task_merge`: `deleteWorktree` always; a nil `message` (the agent
    /// writes it), `instructions` and `expectRunSeq` (0.50.0+) left out.
    static func merge(_ body: WorkTaskMergeBody) -> Data {
        var object: [String: JSONValue] = ["id": number(body.id), "deleteWorktree": .bool(body.deleteWorktree)]
        if let message = body.message { object["message"] = .string(message) }
        if let instructions = body.instructions { object["instructions"] = .string(instructions) }
        if let seq = body.expectRunSeq { object["expectRunSeq"] = number(seq) }
        return encode(object)
    }

    /// `work_task_complete`: `deleteWorktree` is required.
    static func complete(id: Int, deleteWorktree: Bool) -> Data {
        encode(["id": number(id), "deleteWorktree": .bool(deleteWorktree)])
    }

    static func deferred(id: Int, deferred: Bool) -> Data {
        encode(["id": number(id), "deferred": .bool(deferred)])
    }

    static func archive(id: Int, archived: Bool) -> Data {
        encode(["id": number(id), "archived": .bool(archived)])
    }

    /// `work_task_set_writeback`: the round shown (`runSeq`, required since
    /// 0.44) and the replies by item number.
    static func setWriteback(_ body: WorkTaskSetWritebackBody) -> Data {
        encode([
            "id": number(body.id),
            "runSeq": number(body.runSeq),
            "writeback": .bool(body.writeback),
            "drafts": .object(body.drafts.mapValues(JSONValue.string)),
        ])
    }

    /// `work_task_deliver_pr`. `prTitle` only when it opens one, `closes` only
    /// on the delivery that fixes them, `commitMessage` only with something to
    /// commit, `expectRunSeq` 0.50.0+.
    static func deliverPr(_ body: WorkTaskDeliverPrBody) -> Data {
        var object: [String: JSONValue] = [
            "id": number(body.id),
            "draft": .bool(body.draft),
            "deleteWorktree": .bool(body.deleteWorktree),
            "markDone": .bool(body.markDone),
        ]
        if let title = body.prTitle { object["prTitle"] = .string(title) }
        if let closes = body.closes { object["closes"] = .array(closes.map(number)) }
        if let message = body.commitMessage { object["commitMessage"] = .string(message) }
        if let seq = body.expectRunSeq { object["expectRunSeq"] = number(seq) }
        return encode(object)
    }

    static func folder(_ folderID: Int) -> Data { encode(["folderId": number(folderID)]) }

    /// `work_task_settings_set`: the whole row.
    static func settingsSet(folderID: Int, settings: [String: JSONValue]) -> Data {
        encode(["folderId": number(folderID), "settings": .object(settings)])
    }

    /// `work_task_template_save` (`WorkTaskTemplateDraft`, no rename).
    static func templateSave(_ draft: WorkTaskTemplateDraftBody) -> Data {
        encode(["draft": .object(["name": .string(draft.name), "title": .string(draft.title), "config": .object(draft.config)])])
    }

    /// `forge_list_issues`: the folder (the repository is its own `origin`)
    /// and `ListFilters` (camelCase).
    static func forgeList(folderID: Int, query: ForgeListQuery) -> Data {
        var q: [String: JSONValue] = [
            "tab": .string(query.tab),
            "state": .string(query.state),
            "assignedMe": .bool(false),
            "labels": .array([]),
            "sort": .string("newest"),
            "page": number(query.page),
            "perPage": number(query.perPage),
        ]
        if let search = query.search { q["search"] = .string(search) }
        return encode(["folderId": number(folderID), "query": .object(q)])
    }

    /// `work_task_create_from_forge` (`ForgeTaskDraft`, snake_case): the item's
    /// coordinates and its list row's snapshot; `writeback` always sent.
    static func createFromForge(_ draft: ForgeTaskDraftBody) -> Data {
        var snapshot: [String: JSONValue] = ["title": .string(draft.snapshotTitle), "labels": .array(draft.labels.map(JSONValue.string))]
        if let body = draft.snapshotBody { snapshot["body"] = .string(body) }
        if let author = draft.author { snapshot["author"] = .string(author) }
        var object: [String: JSONValue] = [
            "folder_id": number(draft.folderID),
            "source": .object([
                "kind": .string(draft.kind),
                "provider": .string(draft.provider),
                "server_host": .string(draft.serverHost),
                "owner_repo": .string(draft.ownerRepo),
                "number": number(draft.number),
            ]),
            "snapshot": .object(snapshot),
            "scenario": .string(draft.scenario),
            "writeback": .bool(draft.writeback),
            "force": .bool(draft.force),
        ]
        if let instruction = draft.instruction { object["instruction"] = .string(instruction) }
        if let agent = draft.agentType { object["agent_type"] = .string(agent) }
        return encode(["draft": .object(object)])
    }

    static func rfc3339(_ date: Date) -> String {
        let formatter = ISO8601DateFormatter()
        formatter.formatOptions = [.withInternetDateTime]
        formatter.timeZone = TimeZone(identifier: "UTC")
        return formatter.string(from: date)
    }
}

/// `WorkTaskDraft`.
struct WorkTaskDraftBody: Equatable, Sendable {
    var folderID: Int
    var title: String
    var config: [String: JSONValue]
}

/// `work_task_update`'s body. The flags are nil below 0.48.
struct WorkTaskUpdateBody: Equatable, Sendable {
    var id: Int
    var draft: WorkTaskDraftBody
    var selectionUntouched: Bool?
    var selectionReset: Bool?
}

/// `work_task_cancel`'s body.
struct WorkTaskCancelBody: Equatable, Sendable {
    var id: Int
    var reason: String?
    var deleteWorktree: Bool
    var expectRunSeq: Int?
}

/// `work_task_retry` / `work_task_requeue`'s body. `continueSession` is
/// 0.50.1+ (nil leaves it out).
struct WorkTaskRestartBody: Equatable, Sendable {
    var id: Int
    var note: String?
    var blocks: [JSONValue] = []
    var allowDuplicateSource = false
    var continueSession: Bool?
}

/// `work_task_return`'s body: `intent` is `revise` / `continue` / `question` / `verify`.
struct WorkTaskReturnBody: Equatable, Sendable {
    var id: Int
    var feedback: String
    var intent: String
    var blocks: [JSONValue] = []
}

/// `work_task_merge`'s body. A nil `message` lets the agent write it.
struct WorkTaskMergeBody: Equatable, Sendable {
    var id: Int
    var message: String?
    var deleteWorktree: Bool
    var instructions: String?
    var expectRunSeq: Int?
}

/// `work_task_set_writeback`'s body; `drafts` by item number (as strings).
struct WorkTaskSetWritebackBody: Equatable, Sendable {
    var id: Int
    var runSeq: Int
    var writeback: Bool
    var drafts: [String: String]
}

/// `work_task_deliver_pr`'s body.
struct WorkTaskDeliverPrBody: Equatable, Sendable {
    var id: Int
    var prTitle: String?
    var draft = false
    var deleteWorktree: Bool
    var markDone: Bool
    var closes: [Int]?
    var commitMessage: String?
    var expectRunSeq: Int?
}

/// `work_task_template_save`'s draft.
struct WorkTaskTemplateDraftBody: Equatable, Sendable {
    var name: String
    var title: String
    var config: [String: JSONValue]
}

/// `forge_list_issues`' filters this client sets (open items, newest first).
struct ForgeListQuery: Equatable, Sendable {
    var tab: String
    var state = "open"
    var search: String?
    var page = 1
    var perPage = 30
}

/// `ForgeTaskDraft`, flattened.
struct ForgeTaskDraftBody: Equatable, Sendable {
    var folderID: Int
    /// `issue` / `pr`.
    var kind: String
    var provider: String
    var serverHost: String
    var ownerRepo: String
    var number: Int
    var snapshotTitle: String
    var snapshotBody: String?
    var labels: [String]
    var author: String?
    var scenario: String
    var instruction: String?
    var writeback: Bool
    var agentType: String?
    var force: Bool
}

// MARK: - Backend

extension WorkTaskBackend {
    /// The timeline as a task page shows it (the server's default 500 rows).
    func workTaskEvents(taskID: Int) async throws -> [WorkTaskEvent] {
        try await workTaskEvents(taskID: taskID, limit: 500)
    }
}

/// The board's server calls: `CodegClient` in the app, a server answered by
/// hand in tests.
protocol WorkTaskBackend: Sendable {
    func workTaskList(folderID: Int?) async throws -> [WorkTask]
    func workTaskGet(id: Int) async throws -> WorkTask
    /// The timeline, oldest first — the FIRST `limit` rows (the server
    /// orders before it limits).
    func workTaskEvents(taskID: Int, limit: Int) async throws -> [WorkTaskEvent]
    func workTaskChangedFiles(id: Int) async throws -> [WorkTaskChangedFile]
    func workTaskDiff(id: Int, file: String?) async throws -> String
    func workTaskTemplateList() async throws -> [WorkTaskTemplate]
    func workTaskCreate(_ draft: WorkTaskDraftBody) async throws -> WorkTask
    func workTaskUpdate(_ body: WorkTaskUpdateBody) async throws -> WorkTask
    func workTaskDelete(id: Int, deleteWorktree: Bool) async throws
    func workTaskReorder(folderID: Int, orderedIDs: [Int]) async throws
    func workTaskSchedule(id: Int, at date: Date?) async throws
    func workTaskStart(id: Int) async throws
    func workTaskCancel(_ body: WorkTaskCancelBody) async throws
    func listFolders() async throws -> [FolderDetail]
    func listAgents() async throws -> [AcpAgentInfo]
    // P3: run and accept.
    func workTaskStartAll(folderID: Int?) async throws -> Int
    func workTaskRetry(_ body: WorkTaskRestartBody) async throws
    func workTaskRequeue(_ body: WorkTaskRestartBody) async throws
    func workTaskReturn(_ body: WorkTaskReturnBody) async throws
    func workTaskStopBackgroundWait(id: Int) async throws
    /// True: it joined the project's merge queue.
    func workTaskMerge(_ body: WorkTaskMergeBody) async throws -> Bool
    func workTaskMergeUnqueue(id: Int) async throws
    func workTaskComplete(id: Int, deleteWorktree: Bool) async throws
    func workTaskDefer(id: Int, deferred: Bool) async throws
    func workTaskArchive(id: Int, archived: Bool) async throws
    func workTaskCleanup(id: Int) async throws
    func workTaskSettingsEffective(folderID: Int) async throws -> [String: JSONValue]
    // P4: delivery, settings, templates, forge.
    func workTaskUncommittedFiles(id: Int) async throws -> [WorkTaskUncommittedFile]
    func workTaskSetWriteback(_ body: WorkTaskSetWritebackBody) async throws
    /// The pull (merge) request's URL.
    func workTaskDeliverPr(_ body: WorkTaskDeliverPrBody) async throws -> String
    /// nil: the project has no `origin`.
    func folderForgeRemote(folderID: Int) async throws -> ForgeRemote?
    func workTaskSettingsGet(folderID: Int) async throws -> [String: JSONValue]
    /// nil while the folder follows the global defaults.
    func workTaskSettingsGetOwn(folderID: Int) async throws -> [String: JSONValue]?
    func workTaskSettingsSet(folderID: Int, settings: [String: JSONValue]) async throws
    func workTaskSettingsDelete(folderID: Int) async throws
    func workTaskTemplateSave(_ draft: WorkTaskTemplateDraftBody) async throws
    func workTaskTemplateDelete(id: Int) async throws
    func forgeListIssues(folderID: Int, query: ForgeListQuery) async throws -> ForgeIssueList
    func workTaskCreateFromForge(_ draft: ForgeTaskDraftBody) async throws -> ForgeCreateResult
}

/// Work tasks (`web/handlers/work_task.rs`). Every route is `POST /api/<name>`;
/// responses decode with the raw (non-converting) decoder.
extension CodegClient: WorkTaskBackend {
    private func rawDecode<T: Decodable>(_ type: T.Type, _ data: Data) throws -> T {
        do { return try CodegJSON.rawDecoder.decode(T.self, from: data) }
        catch { throw APIError.decoding(error.localizedDescription) }
    }

    func workTaskList(folderID: Int?) async throws -> [WorkTask] {
        try rawDecode([WorkTask].self, try await send("work_task_list", rawBody: WorkTaskRequests.list(folderID: folderID)))
    }

    func workTaskGet(id: Int) async throws -> WorkTask {
        try rawDecode(WorkTask.self, try await send("work_task_get", rawBody: WorkTaskRequests.id(id)))
    }

    func workTaskEvents(taskID: Int, limit: Int) async throws -> [WorkTaskEvent] {
        try rawDecode([WorkTaskEvent].self, try await send("work_task_events", rawBody: WorkTaskRequests.events(taskID: taskID, limit: limit)))
    }

    func workTaskChangedFiles(id: Int) async throws -> [WorkTaskChangedFile] {
        try rawDecode([WorkTaskChangedFile].self, try await send("work_task_changed_files", rawBody: WorkTaskRequests.id(id)))
    }

    func workTaskDiff(id: Int, file: String?) async throws -> String {
        let data = try await send("work_task_diff", rawBody: WorkTaskRequests.diff(id: id, file: file))
        if Self.isJSONNull(data) { return "" }
        return try rawDecode(String.self, data)
    }

    func workTaskTemplateList() async throws -> [WorkTaskTemplate] {
        try rawDecode([WorkTaskTemplate].self, try await send("work_task_template_list", rawBody: Data("{}".utf8)))
    }

    func workTaskCreate(_ draft: WorkTaskDraftBody) async throws -> WorkTask {
        try rawDecode(WorkTask.self, try await send("work_task_create", rawBody: WorkTaskRequests.create(draft)))
    }

    func workTaskUpdate(_ body: WorkTaskUpdateBody) async throws -> WorkTask {
        try rawDecode(WorkTask.self, try await send("work_task_update", rawBody: WorkTaskRequests.update(body)))
    }

    func workTaskDelete(id: Int, deleteWorktree: Bool) async throws {
        _ = try await send("work_task_delete", rawBody: WorkTaskRequests.delete(id: id, deleteWorktree: deleteWorktree))
    }

    func workTaskReorder(folderID: Int, orderedIDs: [Int]) async throws {
        _ = try await send("work_task_reorder", rawBody: WorkTaskRequests.reorder(folderID: folderID, orderedIDs: orderedIDs))
    }

    func workTaskSchedule(id: Int, at date: Date?) async throws {
        _ = try await send("work_task_schedule", rawBody: WorkTaskRequests.schedule(id: id, at: date))
    }

    func workTaskStart(id: Int) async throws {
        _ = try await send("work_task_start", rawBody: WorkTaskRequests.id(id))
    }

    func workTaskCancel(_ body: WorkTaskCancelBody) async throws {
        _ = try await send("work_task_cancel", rawBody: WorkTaskRequests.cancel(body))
    }

    /// A route that dispatches an agent turn (validation and spawn) or a push:
    /// it can take well past the default 30 s.
    static let dispatchSession: URLSession = {
        let cfg = URLSessionConfiguration.default
        cfg.timeoutIntervalForRequest = 330
        return URLSession(configuration: cfg)
    }()

    func workTaskStartAll(folderID: Int?) async throws -> Int {
        try rawDecode(Int.self, try await send("work_task_start_all", rawBody: WorkTaskRequests.startAll(folderID: folderID), session: Self.dispatchSession))
    }

    func workTaskRetry(_ body: WorkTaskRestartBody) async throws {
        _ = try await send("work_task_retry", rawBody: WorkTaskRequests.restart(body), session: Self.dispatchSession)
    }

    func workTaskRequeue(_ body: WorkTaskRestartBody) async throws {
        _ = try await send("work_task_requeue", rawBody: WorkTaskRequests.restart(body))
    }

    func workTaskReturn(_ body: WorkTaskReturnBody) async throws {
        _ = try await send("work_task_return", rawBody: WorkTaskRequests.followUp(body), session: Self.dispatchSession)
    }

    func workTaskStopBackgroundWait(id: Int) async throws {
        _ = try await send("work_task_stop_background_wait", rawBody: WorkTaskRequests.id(id))
    }

    func workTaskMerge(_ body: WorkTaskMergeBody) async throws -> Bool {
        try rawDecode(Bool.self, try await send("work_task_merge", rawBody: WorkTaskRequests.merge(body), session: Self.dispatchSession))
    }

    func workTaskMergeUnqueue(id: Int) async throws {
        _ = try await send("work_task_merge_unqueue", rawBody: WorkTaskRequests.id(id))
    }

    func workTaskComplete(id: Int, deleteWorktree: Bool) async throws {
        _ = try await send("work_task_complete", rawBody: WorkTaskRequests.complete(id: id, deleteWorktree: deleteWorktree),
                           session: Self.dispatchSession)
    }

    func workTaskDefer(id: Int, deferred: Bool) async throws {
        _ = try await send("work_task_defer", rawBody: WorkTaskRequests.deferred(id: id, deferred: deferred))
    }

    func workTaskArchive(id: Int, archived: Bool) async throws {
        _ = try await send("work_task_archive", rawBody: WorkTaskRequests.archive(id: id, archived: archived))
    }

    func workTaskCleanup(id: Int) async throws {
        _ = try await send("work_task_cleanup", rawBody: WorkTaskRequests.id(id), session: Self.dispatchSession)
    }

    func workTaskSettingsEffective(folderID: Int) async throws -> [String: JSONValue] {
        try rawDecode([String: JSONValue].self, try await send("work_task_settings_effective", rawBody: WorkTaskRequests.folder(folderID)))
    }

    func workTaskUncommittedFiles(id: Int) async throws -> [WorkTaskUncommittedFile] {
        try rawDecode([WorkTaskUncommittedFile].self, try await send("work_task_uncommitted_files", rawBody: WorkTaskRequests.id(id)))
    }

    func workTaskSetWriteback(_ body: WorkTaskSetWritebackBody) async throws {
        _ = try await send("work_task_set_writeback", rawBody: WorkTaskRequests.setWriteback(body))
    }

    func workTaskDeliverPr(_ body: WorkTaskDeliverPrBody) async throws -> String {
        try rawDecode(String.self, try await send("work_task_deliver_pr", rawBody: WorkTaskRequests.deliverPr(body), session: Self.dispatchSession))
    }

    func folderForgeRemote(folderID: Int) async throws -> ForgeRemote? {
        let data = try await send("folder_forge_remote", rawBody: WorkTaskRequests.folder(folderID))
        if Self.isJSONNull(data) { return nil }
        return try rawDecode(ForgeRemote.self, data)
    }

    func workTaskSettingsGet(folderID: Int) async throws -> [String: JSONValue] {
        try rawDecode([String: JSONValue].self, try await send("work_task_settings_get", rawBody: WorkTaskRequests.folder(folderID)))
    }

    func workTaskSettingsGetOwn(folderID: Int) async throws -> [String: JSONValue]? {
        let data = try await send("work_task_settings_get_own", rawBody: WorkTaskRequests.folder(folderID))
        if Self.isJSONNull(data) { return nil }
        return try rawDecode([String: JSONValue].self, data)
    }

    func workTaskSettingsSet(folderID: Int, settings: [String: JSONValue]) async throws {
        _ = try await send("work_task_settings_set", rawBody: WorkTaskRequests.settingsSet(folderID: folderID, settings: settings))
    }

    func workTaskSettingsDelete(folderID: Int) async throws {
        _ = try await send("work_task_settings_delete", rawBody: WorkTaskRequests.folder(folderID))
    }

    func workTaskTemplateSave(_ draft: WorkTaskTemplateDraftBody) async throws {
        _ = try await send("work_task_template_save", rawBody: WorkTaskRequests.templateSave(draft))
    }

    func workTaskTemplateDelete(id: Int) async throws {
        _ = try await send("work_task_template_delete", rawBody: WorkTaskRequests.id(id))
    }

    func forgeListIssues(folderID: Int, query: ForgeListQuery) async throws -> ForgeIssueList {
        try rawDecode(ForgeIssueList.self, try await send("forge_list_issues", rawBody: WorkTaskRequests.forgeList(folderID: folderID, query: query)))
    }

    func workTaskCreateFromForge(_ draft: ForgeTaskDraftBody) async throws -> ForgeCreateResult {
        let data = try await send("work_task_create_from_forge", rawBody: WorkTaskRequests.createFromForge(draft))
        do { return try ForgeCreateResult.decode(data) }
        catch let error as APIError { throw error }
        catch { throw APIError.decoding(error.localizedDescription) }
    }
}
