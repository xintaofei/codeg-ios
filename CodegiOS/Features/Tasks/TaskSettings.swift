import Foundation
import Observation

/// The global-defaults row's folder id (`GLOBAL_SETTINGS_FOLDER_ID`).
let globalTaskSettings = 0

/// A `WorkTaskFolderSettings` key this app edits. Every other key of the row
/// is carried over as read.
enum SettingKey: String, CaseIterable, Hashable, Sendable {
    case defaultAgent = "default_agent_type"
    case autoProcess = "auto_process"
    case maxConcurrent = "max_concurrent"
    case mergeStrategy = "merge_strategy"
    case autoMerge = "auto_merge"
    case deleteWorktreeDefault = "delete_worktree_default"
    case worktreeRoot = "worktree_root"
    case preflightCommand = "preflight_command"
    case initCommand = "init_command"
    case autoCompactPercent = "auto_compact_percent"
    case compactCommand = "compact_command"
    case stagePrompts = "stage_prompts"

    var wire: String { rawValue }

    /// The value of a key absent from the row (the server's `Default`).
    var builtIn: JSONValue {
        switch self {
        case .autoProcess, .autoMerge: .bool(false)
        case .maxConcurrent: .number(2)
        case .mergeStrategy: .string("squash")
        case .deleteWorktreeDefault: .bool(true)
        case .autoCompactPercent: .number(0)
        case .stagePrompts: .object([:])
        default: .null
        }
    }
}

/// The launch stages a folder can add instructions to, `all` first (the engine's stage ids).
let promptStages = ["all", "work", "retry", "return", "merge"]

/// A folder's (or the global) task settings as the sheet edits them (sync
/// plan §3.6 "看板 P4：文件夹级任务设置"). The server replaces the whole row
/// with a full struct, so the row is round-tripped as raw JSON: a save
/// re-reads it and replaces **only** the keys the user changed — a key the
/// desktop changed meanwhile (a new `preflight_command`), or one this build
/// doesn't know, goes back as the server has it now. A changed key that was
/// changed elsewhere too stops the save instead.
///
/// Folder scope only: `custom` says whether the folder keeps its own row
/// (`ownOpened` non-nil) or follows the global defaults; switching to custom
/// starts from the global row, as the desktop does.
struct TaskSettingsDraft: Equatable, Sendable {
    let folderID: Int
    let ownOpened: [String: JSONValue]?
    let globalOpened: [String: JSONValue]
    var custom: Bool
    var edits: [SettingKey: JSONValue] = [:]
    /// Per-stage instruction edits ("" clears the stage) — each stage is its own key.
    var stageEdits: [String: String] = [:]
    /// The project's own default agent, which a null `default_agent_type`
    /// falls back to (with this row's mode and options); nil for the global
    /// scope, where each project has its own.
    let folderDefaultAgent: String?

    init(folderID: Int, own: [String: JSONValue]?, global: [String: JSONValue], folderDefaultAgent: String? = nil) {
        self.folderID = folderID
        ownOpened = own
        globalOpened = global
        custom = folderID == globalTaskSettings || own != nil
        self.folderDefaultAgent = folderDefaultAgent
    }

    var isGlobal: Bool { folderID == globalTaskSettings }

    /// What the form starts from: the folder's own row, else the global one.
    var base: [String: JSONValue] { ownOpened ?? globalOpened }

    func value(_ key: SettingKey) -> JSONValue { edits[key] ?? base[key.wire] ?? key.builtIn }

    func string(_ key: SettingKey) -> String { value(key).stringValue ?? "" }
    func bool(_ key: SettingKey) -> Bool { value(key).boolValue ?? false }
    func int(_ key: SettingKey) -> Int { value(key).intValue ?? 0 }

    private static func stages(_ row: [String: JSONValue]) -> [String: JSONValue] {
        row[SettingKey.stagePrompts.wire]?.objectValue ?? [:]
    }

    func stagePrompt(_ stage: String) -> String {
        stageEdits[stage] ?? Self.stages(base)[stage]?.stringValue ?? ""
    }

    func with(_ key: SettingKey, _ value: JSONValue) -> TaskSettingsDraft {
        var next = self; next.edits[key] = value; return next
    }

    /// A text key; blank is `null` (the server's "not set").
    func with(text: String, for key: SettingKey) -> TaskSettingsDraft {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        return with(key, trimmed.isEmpty ? .null : .string(trimmed))
    }

    func with(bool: Bool, for key: SettingKey) -> TaskSettingsDraft { with(key, .bool(bool)) }
    func with(int: Int, for key: SettingKey) -> TaskSettingsDraft { with(key, .number(Double(int))) }
    func with(agent wire: String?) -> TaskSettingsDraft { with(.defaultAgent, wire.map(JSONValue.string) ?? .null) }
    func with(custom value: Bool) -> TaskSettingsDraft { var next = self; next.custom = value; return next }

    /// One stage's instructions; a blank one is dropped (the desktop doesn't store "" either).
    func with(stage: String, prompt: String) -> TaskSettingsDraft {
        var next = self
        next.stageEdits[stage] = prompt.trimmingCharacters(in: .whitespacesAndNewlines)
        return next
    }

    /// This draft's changes carried onto `fresh` (a reload): the same keys and stages, nothing else.
    func carried(onto fresh: TaskSettingsDraft) -> TaskSettingsDraft {
        var next = fresh
        next.custom = custom
        next.edits = edits
        next.stageEdits = stageEdits
        return next
    }

    /// The agent tasks run with before and after saving this pick over `row`
    /// (a null value: `projectDefault`).
    private func effectiveAgents(_ row: [String: JSONValue], _ projectDefault: String?) -> [String?] {
        let before = row[SettingKey.defaultAgent.wire]?.stringValue ?? projectDefault
        let after = (edits[.defaultAgent] ?? .null).stringValue ?? projectDefault
        return [before, after]
    }

    /// Whether saving the agent picked here over `row` changes the agent tasks
    /// run with — a null value falls back to `projectDefault` — and so drops
    /// the mode and options (model, effort…) the row holds for the old one.
    /// Picking "the project's default" when that is the same agent changes neither.
    private func resets(_ row: [String: JSONValue], _ projectDefault: String?) -> Bool {
        guard let picked = edits[.defaultAgent] else { return false }
        let before = row[SettingKey.defaultAgent.wire]?.stringValue
        let after = picked.stringValue
        if before == after { return false }
        let a = before ?? projectDefault
        let b = after ?? projectDefault
        return a == nil || b == nil || a != b
    }

    /// What the sheet says before the save: the agent change clears the mode and options.
    var resetsAgentOptions: Bool { resets(base, folderDefaultAgent) }

    /// The row holds a mode or options that an agent change would drop.
    var hasAgentOptions: Bool {
        base["mode_id"]?.stringValue != nil || !(base["config_values"]?.objectValue ?? [:]).isEmpty
    }

    /// The agent tuple an agent change clears, or keeps.
    private static func agentOptions(_ row: [String: JSONValue]) -> [JSONValue?] {
        [row["mode_id"], row["config_values"], row["label_snapshot"]]
    }

    /// What saving does, against the row(s) read right now.
    enum Save: Equatable {
        /// Nothing changed: close.
        case nothing
        /// Drop the folder's own row: it follows the global defaults again.
        case followGlobal
        /// `work_task_settings_set` with this whole row.
        case set([String: JSONValue])
    }

    /// The save over `freshOwn` (the folder's own row now; for the global
    /// scope the global row) and `freshGlobal`. Throws ``TaskChangedElsewhere``
    /// when the row the sheet opened on changed under a key it changed, the
    /// folder switched between its own row and the global one elsewhere, or —
    /// for an agent pick — the project's default or the stored mode and
    /// options it was confirmed on changed.
    func save(freshOwn: [String: JSONValue]?, freshGlobal: [String: JSONValue], freshProjectDefault: String?) throws -> Save {
        if !isGlobal && !custom { return ownOpened != nil ? .followGlobal : .nothing }
        if !isGlobal && (ownOpened == nil) != (freshOwn == nil) { throw TaskChangedElsewhere(fields: [.editedFields]) }
        let freshBase = isGlobal ? freshGlobal : (freshOwn ?? freshGlobal)
        let drifted = edits.keys.contains { (freshBase[$0.wire] ?? $0.builtIn) != (base[$0.wire] ?? $0.builtIn) }
            || stageEdits.keys.contains { Self.stages(freshBase)[$0] != Self.stages(base)[$0] }
        if drifted { throw TaskChangedElsewhere(fields: [.editedFields]) }
        // An agent pick was confirmed on what it would clear, or keep, and for
        // which agents: the project's default and the stored mode and options
        // must still be those (a project default that went from Codex to
        // Gemini under a "project's default" pick still clears, but for Gemini).
        if edits[.defaultAgent] != nil {
            if resets(freshBase, freshProjectDefault) != resetsAgentOptions
                || effectiveAgents(freshBase, freshProjectDefault) != effectiveAgents(base, folderDefaultAgent)
                || Self.agentOptions(freshBase) != Self.agentOptions(base) {
                throw TaskChangedElsewhere(fields: [.editedFields])
            }
        }
        // Nothing edited on a row that already exists: nothing to save. (A
        // folder switched from the global defaults to its own settings still
        // saves — it gets its own copy of what applies.)
        if edits.isEmpty && stageEdits.isEmpty && (isGlobal || ownOpened != nil) { return .nothing }
        var row = freshBase
        for (key, value) in edits { row[key.wire] = value }
        if !stageEdits.isEmpty {
            // Only the stages edited here: another stage the desktop changed stays its.
            var stages = Self.stages(freshBase)
            for (stage, text) in stageEdits { stages[stage] = text.isEmpty ? nil : .string(text) }
            row[SettingKey.stagePrompts.wire] = .object(stages)
        }
        if resets(freshBase, freshProjectDefault) {
            // Another agent runs: the mode and options were the old one's (the sheet said so).
            let wire = edits[.defaultAgent]?.stringValue
            row["mode_id"] = .null
            row["config_values"] = .object([:])
            row["label_snapshot"] = wire.map { .object(["agent_label": .string(AgentType(rawValue: $0)?.displayName ?? $0)]) } ?? .null
        }
        // The free-text preflight is the only surface now; a legacy command id goes with an edit.
        if edits[.preflightCommand] != nil { row["preflight_command_id"] = .null }
        return .set(row)
    }
}

/// The task settings sheet.
struct TaskSettingsState: Equatable {
    let id: Int
    let folderID: Int
    let reading: TaskReading
    var draft: TaskSettingsDraft?
    var loading = true
    var saving = false
    var errorText: String?
    /// The last save stopped because a key it changes was changed elsewhere.
    var conflict = false
    var agents: [AcpAgentInfo]?
    /// Bumped when the draft is rebuilt (a load or a reload), so typed fields re-seed.
    var revision = 0
}

/// Opens, edits and saves one task-settings sheet. The draft lives here (a
/// rebuilt sheet shows it, a failed save keeps it); the save re-reads the rows
/// and goes out on the connection the sheet was opened on.
@MainActor
@Observable
final class TaskSettingsEditor {
    private(set) var state: TaskSettingsState?

    @ObservationIgnored private let capabilities: ServerCapabilities
    @ObservationIgnored private let backendFor: @MainActor (ServerIdentity) -> WorkTaskBackend
    @ObservationIgnored private let onSaved: @MainActor () -> Void
    @ObservationIgnored private var seq = 0

    init(
        capabilities: ServerCapabilities,
        backendFor: @escaping @MainActor (ServerIdentity) -> WorkTaskBackend = { CodegClient(baseURL: $0.baseURL, token: $0.token) },
        onSaved: @escaping @MainActor () -> Void = {}
    ) {
        self.capabilities = capabilities
        self.backendFor = backendFor
        self.onSaved = onSaved
    }

    /// Open on `folderID` (`globalTaskSettings` for the global defaults).
    func open(folderID: Int) async {
        guard let reading = capabilities.ticket() else { return }
        seq += 1
        let id = seq
        state = TaskSettingsState(id: id, folderID: folderID, reading: reading)
        let backend = backendFor(reading.snapshot.identity)
        Task {
            guard let agents = try? await backend.listAgents() else { return }
            update(id) { $0.agents = agents.filter(\.enabled) }
        }
        await load(id, rebuild: false)
    }

    private struct Rows { let own: [String: JSONValue]?; let global: [String: JSONValue]; let projectDefault: String? }

    /// The rows, and the project's own default agent (what a null `default_agent_type` runs).
    private func read(_ backend: WorkTaskBackend, _ folderID: Int) async throws -> Rows {
        let global = try await backend.workTaskSettingsGet(folderID: globalTaskSettings)
        if folderID == globalTaskSettings { return Rows(own: global, global: global, projectDefault: nil) }
        let own = try await backend.workTaskSettingsGetOwn(folderID: folderID)
        let projectDefault = try await backend.listFolders().first { $0.id == folderID }?.defaultAgentType?.rawValue
        return Rows(own: own, global: global, projectDefault: projectDefault)
    }

    private func load(_ id: Int, rebuild: Bool) async {
        guard let open = state, open.id == id else { return }
        do {
            let rows = try await read(backendFor(open.reading.snapshot.identity), open.folderID)
            update(id) { s in
                let fresh = TaskSettingsDraft(folderID: s.folderID, own: s.folderID == globalTaskSettings ? nil : rows.own,
                                              global: rows.global, folderDefaultAgent: rows.projectDefault)
                // A reload carries the user's changes over — each key and each stage on its own.
                s.draft = rebuild ? (s.draft?.carried(onto: fresh) ?? fresh) : fresh
                s.loading = false
                s.saving = false
                s.errorText = nil
                s.conflict = false
                s.revision += 1
            }
        } catch {
            update(id) { s in
                s.loading = false
                s.saving = false
                s.errorText = (error as? LocalizedError)?.errorDescription ?? error.localizedDescription
            }
        }
    }

    private func update(_ id: Int, _ transform: (inout TaskSettingsState) -> Void) {
        guard var open = state, open.id == id else { return }
        transform(&open)
        state = open
    }

    /// Change the draft — refused while it saves or reloads.
    @discardableResult
    func edit(_ transform: (TaskSettingsDraft) -> TaskSettingsDraft) -> Bool {
        guard var open = state, let draft = open.draft, !open.saving, !open.loading else { return false }
        open.draft = transform(draft)
        state = open
        return true
    }

    /// After "changed elsewhere": read the rows again and carry the changes over onto them.
    func reload() async {
        guard var open = state, !open.saving else { return }
        open.loading = true
        state = open
        await load(open.id, rebuild: true)
    }

    func dismiss() {
        guard state?.saving != true else { return }
        state = nil
    }

    /// Another server (or token): the sheet was this one's.
    func readingChanged() {
        guard let open = state, !open.saving else { return }
        if capabilities.ticket()?.snapshot != open.reading.snapshot { state = nil }
    }

    func save() async {
        guard var open = state, let draft = open.draft, !open.saving, !open.loading else { return }
        open.saving = true
        open.errorText = nil
        open.conflict = false
        state = open
        let id = open.id
        do {
            // The version may have been confirmed again since the sheet
            // opened (a reconnect); the connection may not have changed.
            guard let now = capabilities.ticket(), now.snapshot == open.reading.snapshot else {
                throw CapabilityGateError.identityChanged
            }
            try capabilities.verify(now, for: [.workTasks], endpoint: nil)
            let backend = backendFor(now.snapshot.identity)
            let rows = try await read(backend, draft.folderID)
            try capabilities.verify(now, for: [.workTasks], endpoint: nil)
            switch try draft.save(freshOwn: draft.isGlobal ? rows.global : rows.own, freshGlobal: rows.global,
                                  freshProjectDefault: rows.projectDefault) {
            case .nothing: break
            case .followGlobal: try await backend.workTaskSettingsDelete(folderID: draft.folderID)
            case .set(let row): try await backend.workTaskSettingsSet(folderID: draft.folderID, settings: row)
            }
            if state?.id == id { state = nil }
            onSaved()
        } catch {
            update(id) { s in
                s.saving = false
                s.conflict = error is TaskChangedElsewhere
                s.errorText = s.conflict ? nil : ((error as? LocalizedError)?.errorDescription ?? error.localizedDescription)
            }
        }
    }
}
