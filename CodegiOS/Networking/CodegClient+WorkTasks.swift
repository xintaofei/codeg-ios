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

// MARK: - Backend

/// The board's server calls: `CodegClient` in the app, a server answered by
/// hand in tests.
protocol WorkTaskBackend: Sendable {
    func workTaskList(folderID: Int?) async throws -> [WorkTask]
    func workTaskGet(id: Int) async throws -> WorkTask
    func workTaskEvents(taskID: Int) async throws -> [WorkTaskEvent]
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

    func workTaskEvents(taskID: Int) async throws -> [WorkTaskEvent] {
        try rawDecode([WorkTaskEvent].self, try await send("work_task_events", rawBody: WorkTaskRequests.events(taskID: taskID)))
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
}
