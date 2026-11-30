import Foundation

// MARK: - Status

/// A work task's status (Rust `WorkTaskStatus`, snake_case on the wire). A
/// value this build doesn't know — a newer server's — is kept verbatim in
/// `.unknown`: never folded onto a known one, which would file a new state
/// under the wrong column and offer actions it doesn't allow.
enum WorkTaskStatus: Hashable, Sendable {
    case todo
    case queued
    case preparing
    case running
    case awaitingInput
    case review
    case merging
    case done
    case failed
    case canceled
    case unknown(String)

    /// Every status this build knows, in board order.
    static let known: [WorkTaskStatus] = [
        .todo, .queued, .preparing, .running, .awaitingInput, .review, .merging, .failed, .done, .canceled,
    ]

    init(wire: String) {
        self = Self.known.first { $0.wire == wire } ?? .unknown(wire)
    }

    var wire: String {
        switch self {
        case .todo: "todo"
        case .queued: "queued"
        case .preparing: "preparing"
        case .running: "running"
        case .awaitingInput: "awaiting_input"
        case .review: "review"
        case .merging: "merging"
        case .done: "done"
        case .failed: "failed"
        case .canceled: "canceled"
        case .unknown(let raw): raw
        }
    }

    var isUnknown: Bool {
        if case .unknown = self { return true }
        return false
    }
}

// MARK: - Task

/// One work task (Rust `WorkTaskInfo`, `models/work_task.rs`).
///
/// Decoded with ``CodegJSON/rawDecoder`` and explicit snake_case keys — never
/// with the converting decoder: `config` is written back on an edit with only
/// the edited keys replaced, so every key in it (`config_values`'
/// `reasoning_effort`, `deliverable`, the frozen marker, keys a newer server
/// adds) has to come back exactly as the server wrote it. The opaque blocks
/// (`preflight`, `merge_queued`, `source_meta`, `delivery`) are kept raw too.
///
/// Fields newer than the oldest supported server decode as absent:
/// `conversation_selection` is only stamped by `work_task_get` (0.48+);
/// `latest_progress` / `compacting` / `background_wait` only by
/// `work_task_list`. PA-only fields (`personal_agent_dispatch_id`,
/// `config.executor_name`) are deliberately not read.
struct WorkTask: Decodable, Hashable, Sendable, Identifiable {
    let id: Int
    var folderId: Int
    var title: String
    /// The opaque `WorkTaskConfig` snapshot, raw.
    var config: [String: JSONValue]
    var status: WorkTaskStatus
    var failureReason: String?
    var lastError: String?
    var runSeq: Int
    var sortOrder: Int
    var worktreeFolderId: Int?
    var worktreeMissing: Bool
    /// The agent that runs (or ran) it, as the server resolved it.
    var agentType: String?
    var conversationId: Int?
    var connectionId: String?
    var baseBranch: String?
    var baseSha: String?
    var workBranch: String?
    var cleanupState: String?
    var verdict: String?
    var resultSummary: String?
    var filesChanged: Int?
    var additions: Int?
    var deletions: Int?
    var mergeCommit: String?
    var completionKind: String?
    var preflight: JSONValue?
    /// The parked merge (`WorkTaskQueuedMerge`), raw — compared whole.
    var mergeQueued: JSONValue?
    var archivedAt: Date?
    var scheduledAt: Date?
    var deferredAt: Date?
    var sourceKind: String?
    var sourceKey: String?
    var sourceMeta: JSONValue?
    var delivery: JSONValue?
    /// The agent's draft thread replies by item number (keys are numbers as strings).
    var writebackDrafts: [String: String]?
    var latestProgress: String?
    var compacting: Bool
    var backgroundWait: WorkTaskBackgroundWait?
    var conversationSelection: WorkTaskConversationSelection?
    var createdAt: Date?
    var updatedAt: Date?
    var startedAt: Date?
    var settledAt: Date?
    var finishedAt: Date?

    enum CodingKeys: String, CodingKey {
        case id
        case folderId = "folder_id"
        case title, config, status
        case failureReason = "failure_reason"
        case lastError = "last_error"
        case runSeq = "run_seq"
        case sortOrder = "sort_order"
        case worktreeFolderId = "worktree_folder_id"
        case worktreeMissing = "worktree_missing"
        case agentType = "agent_type"
        case conversationId = "conversation_id"
        case connectionId = "connection_id"
        case baseBranch = "base_branch"
        case baseSha = "base_sha"
        case workBranch = "work_branch"
        case cleanupState = "cleanup_state"
        case verdict
        case resultSummary = "result_summary"
        case filesChanged = "files_changed"
        case additions, deletions
        case mergeCommit = "merge_commit"
        case completionKind = "completion_kind"
        case preflight
        case mergeQueued = "merge_queued"
        case archivedAt = "archived_at"
        case scheduledAt = "scheduled_at"
        case deferredAt = "deferred_at"
        case sourceKind = "source_kind"
        case sourceKey = "source_key"
        case sourceMeta = "source_meta"
        case delivery
        case writebackDrafts = "writeback_drafts"
        case latestProgress = "latest_progress"
        case compacting
        case backgroundWait = "background_wait"
        case conversationSelection = "conversation_selection"
        case createdAt = "created_at"
        case updatedAt = "updated_at"
        case startedAt = "started_at"
        case settledAt = "settled_at"
        case finishedAt = "finished_at"
    }

    init(
        id: Int, folderId: Int, title: String = "", config: [String: JSONValue] = [:],
        status: WorkTaskStatus = .todo, failureReason: String? = nil, lastError: String? = nil,
        runSeq: Int = 0, sortOrder: Int = 0, worktreeFolderId: Int? = nil, worktreeMissing: Bool = false,
        agentType: String? = nil, conversationId: Int? = nil, connectionId: String? = nil,
        baseBranch: String? = nil, baseSha: String? = nil, workBranch: String? = nil,
        cleanupState: String? = nil, verdict: String? = nil, resultSummary: String? = nil,
        filesChanged: Int? = nil, additions: Int? = nil, deletions: Int? = nil,
        mergeCommit: String? = nil, completionKind: String? = nil, preflight: JSONValue? = nil,
        mergeQueued: JSONValue? = nil, archivedAt: Date? = nil, scheduledAt: Date? = nil,
        deferredAt: Date? = nil, sourceKind: String? = nil, sourceKey: String? = nil,
        sourceMeta: JSONValue? = nil, delivery: JSONValue? = nil, writebackDrafts: [String: String]? = nil,
        latestProgress: String? = nil, compacting: Bool = false, backgroundWait: WorkTaskBackgroundWait? = nil,
        conversationSelection: WorkTaskConversationSelection? = nil, createdAt: Date? = nil,
        updatedAt: Date? = nil, startedAt: Date? = nil, settledAt: Date? = nil, finishedAt: Date? = nil
    ) {
        self.id = id
        self.folderId = folderId
        self.title = title
        self.config = config
        self.status = status
        self.failureReason = failureReason
        self.lastError = lastError
        self.runSeq = runSeq
        self.sortOrder = sortOrder
        self.worktreeFolderId = worktreeFolderId
        self.worktreeMissing = worktreeMissing
        self.agentType = agentType
        self.conversationId = conversationId
        self.connectionId = connectionId
        self.baseBranch = baseBranch
        self.baseSha = baseSha
        self.workBranch = workBranch
        self.cleanupState = cleanupState
        self.verdict = verdict
        self.resultSummary = resultSummary
        self.filesChanged = filesChanged
        self.additions = additions
        self.deletions = deletions
        self.mergeCommit = mergeCommit
        self.completionKind = completionKind
        self.preflight = preflight
        self.mergeQueued = mergeQueued
        self.archivedAt = archivedAt
        self.scheduledAt = scheduledAt
        self.deferredAt = deferredAt
        self.sourceKind = sourceKind
        self.sourceKey = sourceKey
        self.sourceMeta = sourceMeta
        self.delivery = delivery
        self.writebackDrafts = writebackDrafts
        self.latestProgress = latestProgress
        self.compacting = compacting
        self.backgroundWait = backgroundWait
        self.conversationSelection = conversationSelection
        self.createdAt = createdAt
        self.updatedAt = updatedAt
        self.startedAt = startedAt
        self.settledAt = settledAt
        self.finishedAt = finishedAt
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        id = try c.decode(Int.self, forKey: .id)
        folderId = try c.decode(Int.self, forKey: .folderId)
        title = try c.decodeIfPresent(String.self, forKey: .title) ?? ""
        // A config that isn't an object is nothing this client can edit.
        config = (try? c.decodeIfPresent([String: JSONValue].self, forKey: .config)) ?? [:]
        status = WorkTaskStatus(wire: try c.decodeIfPresent(String.self, forKey: .status) ?? "todo")
        failureReason = try c.decodeIfPresent(String.self, forKey: .failureReason)
        lastError = try c.decodeIfPresent(String.self, forKey: .lastError)
        runSeq = try c.decodeIfPresent(Int.self, forKey: .runSeq) ?? 0
        sortOrder = try c.decodeIfPresent(Int.self, forKey: .sortOrder) ?? 0
        worktreeFolderId = try c.decodeIfPresent(Int.self, forKey: .worktreeFolderId)
        worktreeMissing = try c.decodeIfPresent(Bool.self, forKey: .worktreeMissing) ?? false
        agentType = try c.decodeIfPresent(String.self, forKey: .agentType)
        conversationId = try c.decodeIfPresent(Int.self, forKey: .conversationId)
        connectionId = try c.decodeIfPresent(String.self, forKey: .connectionId)
        baseBranch = try c.decodeIfPresent(String.self, forKey: .baseBranch)
        baseSha = try c.decodeIfPresent(String.self, forKey: .baseSha)
        workBranch = try c.decodeIfPresent(String.self, forKey: .workBranch)
        cleanupState = try c.decodeIfPresent(String.self, forKey: .cleanupState)
        verdict = try c.decodeIfPresent(String.self, forKey: .verdict)
        resultSummary = try c.decodeIfPresent(String.self, forKey: .resultSummary)
        filesChanged = try c.decodeIfPresent(Int.self, forKey: .filesChanged)
        additions = try c.decodeIfPresent(Int.self, forKey: .additions)
        deletions = try c.decodeIfPresent(Int.self, forKey: .deletions)
        mergeCommit = try c.decodeIfPresent(String.self, forKey: .mergeCommit)
        completionKind = try c.decodeIfPresent(String.self, forKey: .completionKind)
        preflight = Self.present(try c.decodeIfPresent(JSONValue.self, forKey: .preflight))
        mergeQueued = Self.present(try c.decodeIfPresent(JSONValue.self, forKey: .mergeQueued))
        archivedAt = try c.decodeIfPresent(Date.self, forKey: .archivedAt)
        scheduledAt = try c.decodeIfPresent(Date.self, forKey: .scheduledAt)
        deferredAt = try c.decodeIfPresent(Date.self, forKey: .deferredAt)
        sourceKind = try c.decodeIfPresent(String.self, forKey: .sourceKind)
        sourceKey = try c.decodeIfPresent(String.self, forKey: .sourceKey)
        sourceMeta = Self.present(try c.decodeIfPresent(JSONValue.self, forKey: .sourceMeta))
        delivery = Self.present(try c.decodeIfPresent(JSONValue.self, forKey: .delivery))
        writebackDrafts = try? c.decodeIfPresent([String: String].self, forKey: .writebackDrafts)
        latestProgress = try c.decodeIfPresent(String.self, forKey: .latestProgress)
        compacting = try c.decodeIfPresent(Bool.self, forKey: .compacting) ?? false
        backgroundWait = try? c.decodeIfPresent(WorkTaskBackgroundWait.self, forKey: .backgroundWait)
        conversationSelection = try? c.decodeIfPresent(WorkTaskConversationSelection.self, forKey: .conversationSelection)
        createdAt = try c.decodeIfPresent(Date.self, forKey: .createdAt)
        updatedAt = try c.decodeIfPresent(Date.self, forKey: .updatedAt)
        startedAt = try c.decodeIfPresent(Date.self, forKey: .startedAt)
        settledAt = try c.decodeIfPresent(Date.self, forKey: .settledAt)
        finishedAt = try c.decodeIfPresent(Date.self, forKey: .finishedAt)
    }

    /// `null` is absent.
    private static func present(_ value: JSONValue?) -> JSONValue? {
        if case .null? = value { return nil }
        return value
    }

    // MARK: Config accessors

    /// `config.display_text`: the description as the user wrote it.
    var displayText: String { config["display_text"]?.stringValue ?? "" }

    /// `config.base_branch`: the branch the task was asked to start from.
    var requestedBaseBranch: String? { config["base_branch"]?.stringValue }

    /// `config.agent_type`: the task's own agent override; nil = it inherits.
    var configAgentType: String? { config["agent_type"]?.stringValue }

    /// `config.prompt_blocks`, raw.
    var promptBlocks: [JSONValue]? { config["prompt_blocks"]?.arrayValue }

    /// When it joined its project's merge queue (`merge_queued.queued_at`).
    var mergeQueuedAt: Date? { mergeQueued?["queued_at"]?.stringValue.flatMap(ISO8601.parse) }

    var agent: AgentType? { agentType.flatMap(AgentType.init(rawValue:)) }

    /// Decode one row as the server sends it.
    static func decode(_ data: Data) throws -> WorkTask {
        try CodegJSON.rawDecoder.decode(WorkTask.self, from: data)
    }
}

/// A run held open past its turn for background work (`WorkTaskBackgroundWait`).
struct WorkTaskBackgroundWait: Decodable, Hashable, Sendable {
    var since: String?
    var tasks: [String]

    init(since: String? = nil, tasks: [String] = []) {
        self.since = since
        self.tasks = tasks
    }

    enum CodingKeys: String, CodingKey { case since, tasks }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        since = try c.decodeIfPresent(String.self, forKey: .since)
        tasks = try c.decodeIfPresent([String].self, forKey: .tasks) ?? []
    }
}

/// The bound conversation's own selection (`WorkTaskConversationSelection`,
/// 0.48+, `work_task_get` only).
struct WorkTaskConversationSelection: Decodable, Hashable, Sendable {
    var conversationId: Int
    var folderId: Int?
    var agentType: String?
    /// Option values by option id, keys verbatim.
    var configValues: [String: String]
    var legacy: Bool
    var replacesConversation: Bool

    init(conversationId: Int, folderId: Int? = nil, agentType: String? = nil,
         configValues: [String: String] = [:], legacy: Bool = false, replacesConversation: Bool = false) {
        self.conversationId = conversationId
        self.folderId = folderId
        self.agentType = agentType
        self.configValues = configValues
        self.legacy = legacy
        self.replacesConversation = replacesConversation
    }

    enum CodingKeys: String, CodingKey {
        case conversationId = "conversation_id"
        case folderId = "folder_id"
        case agentType = "agent_type"
        case configValues = "config_values"
        case legacy
        case replacesConversation = "replaces_conversation"
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        conversationId = try c.decode(Int.self, forKey: .conversationId)
        folderId = try c.decodeIfPresent(Int.self, forKey: .folderId)
        agentType = try c.decodeIfPresent(String.self, forKey: .agentType)
        configValues = (try? c.decodeIfPresent([String: String].self, forKey: .configValues)) ?? [:]
        legacy = try c.decodeIfPresent(Bool.self, forKey: .legacy) ?? false
        replacesConversation = try c.decodeIfPresent(Bool.self, forKey: .replacesConversation) ?? false
    }
}

/// One timeline entry (`WorkTaskEventInfo`). Unknown kinds show by raw name.
struct WorkTaskEvent: Decodable, Hashable, Sendable, Identifiable {
    let id: Int
    var taskId: Int
    var kind: String
    var actor: String
    var payload: JSONValue?
    var createdAt: Date?

    init(id: Int, taskId: Int = 0, kind: String, actor: String = "", payload: JSONValue? = nil, createdAt: Date? = nil) {
        self.id = id
        self.taskId = taskId
        self.kind = kind
        self.actor = actor
        self.payload = payload
        self.createdAt = createdAt
    }

    enum CodingKeys: String, CodingKey {
        case id
        case taskId = "task_id"
        case kind, actor, payload
        case createdAt = "created_at"
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        id = try c.decode(Int.self, forKey: .id)
        taskId = try c.decodeIfPresent(Int.self, forKey: .taskId) ?? 0
        kind = try c.decodeIfPresent(String.self, forKey: .kind) ?? ""
        actor = try c.decodeIfPresent(String.self, forKey: .actor) ?? ""
        payload = try c.decodeIfPresent(JSONValue.self, forKey: .payload)
        createdAt = try c.decodeIfPresent(Date.self, forKey: .createdAt)
    }
}

/// One changed file of a task's worktree vs its base (`WorkTaskChangedFile`).
struct WorkTaskChangedFile: Decodable, Hashable, Sendable, Identifiable {
    var file: String
    var additions: Int
    var deletions: Int
    var id: String { file }

    init(file: String, additions: Int = 0, deletions: Int = 0) {
        self.file = file
        self.additions = additions
        self.deletions = deletions
    }

    enum CodingKeys: String, CodingKey { case file, additions, deletions }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        file = try c.decode(String.self, forKey: .file)
        additions = try c.decodeIfPresent(Int.self, forKey: .additions) ?? 0
        deletions = try c.decodeIfPresent(Int.self, forKey: .deletions) ?? 0
    }
}

/// A saved template (`WorkTaskTemplateInfo`); mobile only applies one.
struct WorkTaskTemplate: Decodable, Hashable, Sendable, Identifiable {
    let id: Int
    var name: String
    var title: String
    var config: [String: JSONValue]

    init(id: Int, name: String = "", title: String = "", config: [String: JSONValue] = [:]) {
        self.id = id
        self.name = name
        self.title = title
        self.config = config
    }

    enum CodingKeys: String, CodingKey { case id, name, title, config }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        id = try c.decode(Int.self, forKey: .id)
        name = try c.decodeIfPresent(String.self, forKey: .name) ?? ""
        title = try c.decodeIfPresent(String.self, forKey: .title) ?? ""
        config = (try? c.decodeIfPresent([String: JSONValue].self, forKey: .config)) ?? [:]
    }

    var displayText: String { config["display_text"]?.stringValue ?? "" }
    var promptBlocks: [JSONValue]? { config["prompt_blocks"]?.arrayValue }
}

// MARK: - task://changed

/// A `task://changed` payload (`WorkTaskChange`, unchanged since 0.44).
enum WorkTaskChange: Equatable, Sendable {
    case upsert(id: Int)
    case deleted(id: Int)
    case settings(folderID: Int?)
    case refresh
    /// A kind this build doesn't know: treated as a refresh.
    case other(kind: String?)

    init(payload: JSONValue?) {
        guard let payload, payload.isObject else {
            self = .other(kind: nil)
            return
        }
        let kind = payload["kind"]?.stringValue
        let id = payload["id"]?.intValue
        switch kind {
        case "upsert": self = id.map { .upsert(id: $0) } ?? .other(kind: kind)
        case "deleted": self = id.map { .deleted(id: $0) } ?? .other(kind: kind)
        case "settings": self = .settings(folderID: payload["folder_id"]?.intValue)
        case "refresh": self = .refresh
        default: self = .other(kind: kind)
        }
    }
}

extension JSONValue {
    /// A whole number, or nil.
    var intValue: Int? {
        guard case .number(let n) = self, n.rounded() == n, abs(n) < 9.0e15 else { return nil }
        return Int(n)
    }

    var boolValue: Bool? {
        if case .bool(let b) = self { return b }
        return nil
    }

    var doubleValue: Double? {
        if case .number(let n) = self { return n }
        return nil
    }
}
