import Foundation

/// What the editor's agent selector holds.
enum AgentChoice: Hashable, Sendable {
    /// Never touched: an edit keeps the task's selection as the server has it now.
    case untouched
    /// "Inherit project settings": the folder's task settings decide.
    case inherit
    /// This agent, with its own defaults (mode and options are set on the
    /// desktop). `label` is what `label_snapshot.agent_label` records.
    case agent(wire: String, label: String)

    var wire: String? {
        if case .agent(let wire, _) = self { return wire }
        return nil
    }
}

/// An editor field the user changed. Only these are written; everything else
/// comes from the server's row.
enum DraftField: Hashable, Sendable {
    case title, description, folder, baseBranch, agent
}

/// Why a draft can't be saved.
enum DraftProblem: Hashable, Sendable {
    case title
    case description
    case folder
    /// The picked project is no longer a live project folder on the server.
    case folderGone
}

/// The new / edit to-do form. Plain data so it lives in the model (a sheet
/// rebuilt from scratch shows the same draft; a failed save keeps it) and the
/// merge rules below are testable.
///
/// An edit is merged onto the row read **right before saving**, field by
/// field: only `touched` fields are replaced, and each only if the row still
/// holds what the editor opened on — a field changed elsewhere since stops the
/// save (`TaskChangedElsewhere`) instead of being overwritten. Every other key
/// of `config` (attachments, `deliverable`, the frozen marker…) goes back
/// exactly as the server has it.
struct TaskDraft: Equatable, Sendable {
    /// The task being edited, as the editor opened on it; nil for a new one.
    var original: WorkTask?
    var title: String
    var description: String
    var folderID: Int?
    var baseBranch: String
    var agent: AgentChoice
    var touched: Set<DraftField> = []
    /// The description's blocks when a template brought ones that aren't
    /// plain text (kept verbatim).
    var templateBlocks: [JSONValue]?

    var isEdit: Bool { original != nil }

    /// The project moved elsewhere under this draft (a reload): its
    /// project-dependent fields were rebuilt on the new project's values, for
    /// the user to look at again.
    var projectChangedElsewhere = false

    /// The stored description holds attachments or references: only the
    /// desktop edits it — not this editor's typing, nor a template.
    var descriptionLocked: Bool {
        original.map { !Self.isPlainTextBlocks($0.promptBlocks) } ?? false
    }

    /// The description can be typed here: plain text only — attachments or
    /// references are the desktop's.
    var descriptionEditable: Bool { templateBlocks == nil && !descriptionLocked }

    /// Moving to another folder: a new task, or a pristine to-do without forge provenance.
    var folderEditable: Bool {
        guard let original else { return true }
        return original.status == .todo && original.worktreeFolderId == nil && original.sourceKind == nil
    }

    /// A pull-request task starts on its pull request; a task that already
    /// branched has its base recorded.
    var baseBranchEditable: Bool {
        guard let original else { return true }
        return original.sourceKind != "forge_pr" && original.worktreeFolderId == nil
    }

    /// A task with a conversation keeps its agent (the server refuses a change).
    func agentLocked(replacesConversation: Bool = false) -> Bool {
        original?.conversationId != nil && !replacesConversation
    }

    func with(title value: String) -> TaskDraft {
        var next = self; next.title = value; next.touched.insert(.title); return next
    }

    func with(description value: String) -> TaskDraft {
        guard !descriptionLocked else { return self }
        var next = self; next.description = value; next.touched.insert(.description); return next
    }

    func with(folderID value: Int) -> TaskDraft {
        var next = self; next.folderID = value; next.touched.insert(.folder); return next
    }

    func with(baseBranch value: String) -> TaskDraft {
        var next = self; next.baseBranch = value; next.touched.insert(.baseBranch); return next
    }

    func with(agent value: AgentChoice) -> TaskDraft {
        var next = self; next.agent = value; next.touched.insert(.agent); return next
    }

    /// A template brings its title and description only (never an agent or
    /// a folder) — and over a locked description, its title only: the stored
    /// attachments are never replaced.
    func with(template: WorkTaskTemplate) -> TaskDraft {
        var next = self
        next.title = template.title.trimmingCharacters(in: .whitespaces).isEmpty ? title : template.title
        next.touched.insert(.title)
        guard !descriptionLocked else { return next }
        next.description = template.displayText
        let blocks = template.promptBlocks
        next.templateBlocks = (blocks.map { Self.isPlainTextBlocks($0) } ?? true) ? nil : blocks
        next.touched.formUnion([.title, .description])
        return next
    }

    /// Whether what the task would run with says anything: typed text, or the
    /// blocks it keeps — a template's, or the task's own (a brief that is only
    /// a screenshot is still a brief, as the desktop says) while its
    /// description isn't being replaced.
    private var hasPrompt: Bool {
        if !description.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty { return true }
        if let templateBlocks, !templateBlocks.isEmpty { return true }
        guard !touched.contains(.description), let stored = original?.promptBlocks, !stored.isEmpty else { return false }
        return !Self.isPlainTextBlocks(stored)
    }

    /// Why it can't be saved, or nil.
    var problem: DraftProblem? {
        if title.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty { return .title }
        if !hasPrompt { return .description }
        if folderID == nil { return .folder }
        return nil
    }

    /// This draft rebuilt on `fresh` (the row re-read after a conflict): the
    /// editor starts over from it, and only the changes to fields still
    /// editable there carry over. A description that now holds attachments or
    /// references is left as the server has it, so a save can't replace the
    /// desktop's new blocks with this draft's plain text.
    func rebased(on fresh: WorkTask, replacesConversation: Bool = false) -> TaskDraft {
        var next = TaskDraft.forEdit(fresh)
        if touched.contains(.title) { next = next.with(title: title) }
        if touched.contains(.description) && !next.descriptionLocked {
            next = next.with(description: description)
            next.templateBlocks = templateBlocks
        }
        if touched.contains(.folder), next.folderEditable, let folderID { next = next.with(folderID: folderID) }
        // Moved to another project elsewhere: what was picked for the old one
        // (a branch of its repo, its inherited settings) isn't carried over —
        // the fields show the new project's, and the editor says so.
        let moved = !touched.contains(.folder) && original.map { $0.folderId != fresh.folderId } == true
        next.projectChangedElsewhere = moved || projectChangedElsewhere
        if touched.contains(.baseBranch) && next.baseBranchEditable && !moved { next = next.with(baseBranch: baseBranch) }
        if touched.contains(.agent) && !next.agentLocked(replacesConversation: replacesConversation)
            && !(moved && agent == .inherit) {
            next = next.with(agent: agent)
        }
        return next
    }

    /// `work_task_create`'s draft. An inherited agent travels as
    /// `agent_type: null` (the server freezes the folder's).
    func createBody() throws -> WorkTaskDraftBody {
        guard let folderID else { throw DraftError.noFolder }
        var config: [String: JSONValue] = [:]
        putDescription(&config)
        let wire = agent.wire
        config["agent_type"] = wire.map(JSONValue.string) ?? .null
        config["mode_id"] = .null
        config["config_values"] = .object([:])
        if case .agent(_, let label) = agent { config["label_snapshot"] = Self.labelSnapshot(label) }
        config["base_branch"] = trimmedBaseBranch.map(JSONValue.string) ?? .null
        return WorkTaskDraftBody(folderID: folderID, title: title.trimmingCharacters(in: .whitespacesAndNewlines), config: config)
    }

    /// `work_task_update`'s body over `fresh` — the row just read.
    /// `selectionFlags` says whether the server takes `selectionUntouched` /
    /// `selectionReset` (0.48+); without them the selection this sends is the
    /// fresh row's own unless the user picked another, so an untouched editor
    /// never writes back what it displayed.
    func updateBody(fresh: WorkTask, selectionFlags: Bool, replacesConversation: Bool = false) throws -> WorkTaskUpdateBody {
        guard let opened = original else { throw DraftError.notAnEdit }
        let changed = conflicts(with: fresh, replacesConversation: replacesConversation)
        if !changed.isEmpty { throw TaskChangedElsewhere(fields: changed) }

        var config = fresh.config
        // A locked description is the desktop's: never replaced from here.
        if touched.contains(.description) && !descriptionLocked && Self.isPlainTextBlocks(fresh.promptBlocks) {
            putDescription(&config)
        }
        if touched.contains(.baseBranch) {
            config["base_branch"] = trimmedBaseBranch.map(JSONValue.string) ?? .null
        }
        let choice = effectiveAgent(fresh)
        switch choice {
        case .agent(let wire, let label):
            config["agent_type"] = .string(wire)
            config["mode_id"] = .null
            config["config_values"] = .object([:])
            config["label_snapshot"] = Self.labelSnapshot(label)
        case .inherit:
            if !selectionFlags {
                // An older server stores the tuple as sent: inherit is an empty one.
                config["agent_type"] = .null
                config["mode_id"] = .null
                config["config_values"] = .object([:])
                config.removeValue(forKey: "label_snapshot")
            }
        case .untouched:
            break
        }
        let folder: Int
        if touched.contains(.folder) {
            guard let folderID else { throw DraftError.noFolder }
            folder = folderID
        } else {
            folder = fresh.folderId
        }
        let draft = WorkTaskDraftBody(
            folderID: folder,
            title: touched.contains(.title) ? title.trimmingCharacters(in: .whitespacesAndNewlines) : fresh.title,
            config: config
        )
        guard selectionFlags else { return WorkTaskUpdateBody(id: opened.id, draft: draft) }
        return WorkTaskUpdateBody(
            id: opened.id,
            draft: draft,
            selectionUntouched: choice == .untouched,
            selectionReset: choice == .inherit
        )
    }

    /// The agent choice as it applies to `fresh`: picking the agent the task
    /// already has changes nothing.
    private func effectiveAgent(_ fresh: WorkTask) -> AgentChoice {
        guard touched.contains(.agent) else { return .untouched }
        if let wire = agent.wire, wire == fresh.configAgentType { return .untouched }
        return agent
    }

    /// The touched fields `fresh` no longer holds as opened — plus status and
    /// round, which gate any edit.
    func conflicts(with fresh: WorkTask, replacesConversation: Bool = false) -> Set<TaskSnapshotField> {
        guard let opened = original else { return [] }
        var out = TaskSnapshot(opened, action: .edit).changed(in: fresh)
        if !Self.editable.contains(fresh.status) { out.insert(.status) }
        let drifted = touched.contains { field in
            switch field {
            case .title: fresh.title != opened.title
            case .description: fresh.promptBlocks != opened.promptBlocks || fresh.displayText != opened.displayText
            case .folder: fresh.folderId != opened.folderId || fresh.worktreeFolderId != nil
            // A branch names one project's repo: a task moved to another
            // project elsewhere needs it picked again there.
            case .baseBranch:
                fresh.requestedBaseBranch != opened.requestedBaseBranch
                    || (!touched.contains(.folder) && fresh.folderId != opened.folderId)
            case .agent:
                fresh.configAgentType != opened.configAgentType
                    // "Inherit project settings" means the project shown.
                    || (agent == .inherit && !touched.contains(.folder) && fresh.folderId != opened.folderId)
                    || (fresh.conversationId != nil && !replacesConversation && effectiveAgent(fresh) != .untouched)
            }
        }
        if drifted { out.insert(.editedFields) }
        return out
    }

    private var trimmedBaseBranch: String? {
        let text = baseBranch.trimmingCharacters(in: .whitespacesAndNewlines)
        return text.isEmpty ? nil : text
    }

    private func putDescription(_ config: inout [String: JSONValue]) {
        if let templateBlocks {
            config["prompt_blocks"] = .array(templateBlocks)
            config["display_text"] = .string(description)
            return
        }
        let text = description.trimmingCharacters(in: .whitespacesAndNewlines)
        config["prompt_blocks"] = .array([.object(["type": .string("text"), "text": .string(text)])])
        config["display_text"] = .string(text)
    }

    enum DraftError: Error { case noFolder, notAnEdit }

    /// The statuses an edit is allowed in (`only todo, failed, or canceled tasks can be edited`).
    static let editable: Set<WorkTaskStatus> = [.todo, .failed, .canceled]

    static func forNew(folderID: Int?) -> TaskDraft {
        TaskDraft(original: nil, title: "", description: "", folderID: folderID, baseBranch: "", agent: .inherit)
    }

    static func forEdit(_ task: WorkTask) -> TaskDraft {
        TaskDraft(
            original: task,
            title: task.title,
            description: task.displayText,
            folderID: task.folderId,
            baseBranch: task.requestedBaseBranch ?? "",
            agent: .untouched
        )
    }

    /// No blocks, or exactly one `text` block.
    static func isPlainTextBlocks(_ blocks: [JSONValue]?) -> Bool {
        guard let blocks, !blocks.isEmpty else { return true }
        guard blocks.count == 1, blocks[0].isObject else { return false }
        return blocks[0]["type"]?.stringValue == "text"
    }

    private static func labelSnapshot(_ label: String) -> JSONValue {
        .object(["agent_label": .string(label)])
    }
}
