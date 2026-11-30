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
    case title, description, attachments, folder, baseBranch, agent
}

/// Why a draft can't be saved.
enum DraftProblem: Hashable, Sendable {
    case title
    case description
    case folder
    /// The picked project is no longer a live project folder on the server.
    case folderGone
    /// Images were changed here and elsewhere: look at the merged set first.
    case imagesToReview
    /// Images picked here wait: the description became the desktop's to edit.
    case imagesPending
    /// Picked images are still being prepared.
    case imagesPreparing
}

/// A description's blocks as the editor can take them: at most one leading
/// `text` block followed by `image` blocks (`images` kept raw — a stored image
/// has an `uri`, a picked one its `data`). Anything else — an inline
/// reference, an embedded resource, text after an image — is the desktop's to
/// edit: `parse` is nil.
struct DescriptionBlocks: Equatable, Sendable {
    var text: String?
    var images: [JSONValue]

    static func parse(_ blocks: [JSONValue]?) -> DescriptionBlocks? {
        guard let blocks, !blocks.isEmpty else { return DescriptionBlocks(text: nil, images: []) }
        var text: String?
        var images: [JSONValue] = []
        for (index, block) in blocks.enumerated() {
            guard block.isObject else { return nil }
            switch block["type"]?.stringValue {
            case "text" where index == 0: text = block["text"]?.stringValue ?? ""
            case "image": images.append(block)
            default: return nil
            }
        }
        return DescriptionBlocks(text: text, images: images)
    }

    /// A picked image as a prompt block (`PromptInputBlock::Image`).
    static func image(base64: String, mimeType: String) -> JSONValue {
        .object(["type": .string("image"), "data": .string(base64), "mime_type": .string(mimeType)])
    }
}

/// The server's JSON body limit: axum's default 2 MiB on the `work_task_*`
/// routes. A request over it is refused (413) before anything is read.
let taskRequestHardLimit = 2 * 1024 * 1024

/// The most a pick may bring a board request to when it is admitted: the hard
/// limit less a margin for what can still grow before it is sent (text typed
/// after the pick, headers). Only for admitting picks; a write itself is
/// checked against `taskRequestHardLimit` (`checkPicksFit`).
let taskRequestByteLimit = taskRequestHardLimit - 64 * 1024

/// `existing` with as many of `new` (picked just now) as fit after it. Every
/// existing image stays — a saved one, or one a template brought, is never
/// dropped to make room. A new one is added only while the images stay within
/// `AttachmentPrep.maxCount` and the whole request they would travel in —
/// `fits`, measured on the encoded body with every image (saved ones are sent
/// back inline too) and the text — stays under `taskRequestByteLimit`. One
/// that doesn't fit is left out (the caller says so).
func addingImages(_ new: [JSONValue], to existing: [JSONValue], fits: ([JSONValue]) -> Bool) -> [JSONValue] {
    var out = existing
    for image in new {
        if out.count >= AttachmentPrep.maxCount { break }
        if fits(out + [image]) { out.append(image) }
    }
    return out
}

/// `images` with this device's picks — its last `pickCount` entries, oldest
/// first — left out newest first while the request they travel in doesn't
/// `fit`. Every other image — a saved one, a template's, the desktop's —
/// always stays.
func droppingPicks(_ images: [JSONValue], pickCount: Int, fits: ([JSONValue]) -> Bool) -> [JSONValue] {
    var out = images
    var left = min(pickCount, images.count)
    while left > 0, !fits(out) {
        out.removeLast()
        left -= 1
    }
    return out
}

/// A write held back before it went out: its encoded request was over the
/// server's limit, and `kept` are its images with the picks that didn't fit
/// left out — for the user to look at (the omission notice) and confirm again.
struct PicksOverLimit: Error, Equatable {
    let kept: [JSONValue]
}

/// A write held back before it went out: its request is over the server's
/// limit even without any of this device's picks — nothing is left out; the
/// user shortens the text or removes images.
struct RequestTooLarge: LocalizedError, Equatable {
    var errorDescription: String? {
        String(localized: "This is too large to send: the server takes at most 2 MB. Shorten the text or remove images.")
    }
}

/// The last check of every write that carries inline images (create, edit
/// save, retry, requeue, follow-up): `body` — the request exactly as it would
/// go out — must fit `taskRequestHardLimit`. When it doesn't, this device's
/// picks (the last `pickCount` of `images`) come out newest first,
/// re-encoding the request with the rest (`encode`) until it fits, and
/// ``PicksOverLimit`` stops the write with what is left (the text is
/// untouched). When even that isn't enough — or there is nothing picked to
/// leave out — ``RequestTooLarge`` stops it with everything kept.
func checkPicksFit(_ body: Data, images: [JSONValue], pickCount: Int,
                   encode: ([JSONValue]) throws -> Data) throws {
    guard body.count > taskRequestHardLimit else { return }
    func fits(_ rest: [JSONValue]) -> Bool { ((try? encode(rest))?.count ?? .max) <= taskRequestHardLimit }
    let kept = droppingPicks(images, pickCount: pickCount, fits: fits)
    guard kept != images, fits(kept) else { throw RequestTooLarge() }
    throw PicksOverLimit(kept: kept)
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
    /// The description's blocks when a template brought ones this editor
    /// can't take apart (kept verbatim).
    var templateBlocks: [JSONValue]?
    /// The description's images, raw `image` blocks: the stored ones, then any picked here.
    var images: [JSONValue] = []
    /// A reload merged this draft's image changes with ones made elsewhere:
    /// the user looks at the result (`imagesReviewed()`) before it can be saved.
    var imagesToReview = false
    /// Images picked here that a reload couldn't keep in the description — it
    /// became one with references, which is the desktop's to edit. Kept, and
    /// shown, until the user discards them; the draft can't be saved before.
    var pendingImages: [JSONValue] = []
    /// How many of `images`, from the end, were picked on this device — the
    /// only ones a write too large for the server may leave out (never a
    /// saved one, a template's or the desktop's). Tracked by place, not by
    /// content: the picks always follow every other image (picking appends,
    /// a template replaces the lot, a reload puts the phone's additions
    /// after the row's), so a pick that looks exactly like a saved image is
    /// still told apart.
    var pickCount = 0
    /// The same for `pendingImages`.
    var pendingPickCount = 0

    /// This device's picks among `images`, oldest first.
    var pickedImages: [JSONValue] { Array(images.suffix(pickCount)) }

    var isEdit: Bool { original != nil }

    /// The project moved elsewhere under this draft (a reload): its
    /// project-dependent fields were rebuilt on the new project's values, for
    /// the user to look at again.
    var projectChangedElsewhere = false

    /// The stored description holds references or embedded files: only the
    /// desktop edits it — not this editor's typing, its images, nor a template.
    var descriptionLocked: Bool {
        original.map { DescriptionBlocks.parse($0.promptBlocks) == nil } ?? false
    }

    /// The description can be edited here: text with images (added or removed
    /// here) — not one holding references or embedded files.
    var descriptionEditable: Bool { templateBlocks == nil && !descriptionLocked }

    /// The description's text or its images were changed here: its blocks are written.
    private var descriptionTouched: Bool { touched.contains(.description) || touched.contains(.attachments) }

    func imagesReviewed() -> TaskDraft { var next = self; next.imagesToReview = false; return next }

    func discardingPendingImages() -> TaskDraft { var next = self; next.pendingImages = []; next.pendingPickCount = 0; return next }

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

    func with(images value: [JSONValue]) -> TaskDraft {
        guard !descriptionLocked else { return self }
        var next = self; next.images = value; next.touched.insert(.attachments)
        next.pickCount = min(pickCount, value.count)
        return next
    }

    /// `new`, just picked on this device, put after the images.
    func adding(picks new: [JSONValue]) -> TaskDraft {
        guard !descriptionLocked, !new.isEmpty else { return self }
        var next = with(images: images + new)
        next.pickCount = pickCount + new.count
        return next
    }

    /// The image at `index` removed — a pick, or one of the others.
    func removingImage(at index: Int) -> TaskDraft {
        guard images.indices.contains(index) else { return self }
        var rest = images
        rest.remove(at: index)
        var next = with(images: rest)
        next.pickCount = index >= images.count - pickCount ? pickCount - 1 : pickCount
        return next
    }

    /// The images with the newest picks left out down to `kept` (from
    /// ``droppingPicks``, ``PicksOverLimit``).
    func leavingOutPicks(to kept: [JSONValue]) -> TaskDraft {
        let dropped = images.count - kept.count
        guard dropped > 0, dropped <= pickCount, Array(images.prefix(kept.count)) == kept else { return self }
        var next = with(images: kept)
        next.pickCount = pickCount - dropped
        return next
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

    /// A template brings its title and description (its text and images) only
    /// (never an agent or a folder) — and over a locked description, its title
    /// only: the stored references are never replaced.
    func with(template: WorkTaskTemplate) -> TaskDraft {
        var next = self
        next.title = template.title.trimmingCharacters(in: .whitespaces).isEmpty ? title : template.title
        next.touched.insert(.title)
        guard !descriptionLocked else { return next }
        let blocks = template.promptBlocks
        let parsed = DescriptionBlocks.parse(blocks)
        next.description = template.displayText
        next.templateBlocks = parsed == nil ? blocks : nil
        next.images = parsed?.images ?? []
        // The template's images replace any picked here: none of them is a
        // pick — a template saved from this very editor included.
        next.pickCount = 0
        next.touched.formUnion([.description, .attachments])
        return next
    }

    /// Whether what the task would run with says anything: typed text, or the
    /// blocks it keeps — a template's, or the task's own (a brief that is only
    /// a screenshot is still a brief, as the desktop says) while its
    /// description isn't being replaced.
    private var hasPrompt: Bool {
        if !description.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty { return true }
        if let templateBlocks, !templateBlocks.isEmpty { return true }
        if !images.isEmpty { return true }
        guard !descriptionTouched, let stored = original?.promptBlocks, !stored.isEmpty else { return false }
        return !Self.isPlainTextBlocks(stored)
    }

    /// Why it can't be saved, or nil.
    var problem: DraftProblem? {
        if !pendingImages.isEmpty { return .imagesPending }
        if imagesToReview { return .imagesToReview }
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
        // The text and the image set carry over separately: changing the text
        // here must not take back an image the desktop added meanwhile.
        if touched.contains(.description) && next.descriptionEditable {
            next = next.with(description: description)
            next.templateBlocks = templateBlocks
        }
        // The phone's image changes are re-applied to the fresh list — its
        // removals taken out, its additions put after — so an image the desktop
        // added meanwhile stays. When both sides changed the images, the editor
        // asks for a look before the next save.
        //
        // Each addition keeps its source: one of this device's picks stays a
        // pick, the rest (a template's) don't. Where two are the same image,
        // the one that isn't a pick wins — and the row's own copy beats both:
        // a screenshot picked here and saved to the card elsewhere too is the
        // saved one, never a pick to leave out.
        let before = DescriptionBlocks.parse(original?.promptBlocks)?.images ?? []
        let ownImages = images.prefix(images.count - pickCount).map { ($0, false) }
        let pickedHere = images.suffix(pickCount).map { ($0, true) }
        let pendingOwn = pendingImages.prefix(pendingImages.count - pendingPickCount).map { ($0, false) }
        let pendingPicked = pendingImages.suffix(pendingPickCount).map { ($0, true) }
        var added: [(image: JSONValue, pick: Bool)] = []
        for (image, pick) in ownImages.filter({ !before.contains($0.0) }) + pendingOwn
            + pickedHere.filter({ !before.contains($0.0) }) + pendingPicked where !added.contains(where: { $0.image == image }) {
            added.append((image, pick))
        }
        if touched.contains(.attachments) && next.descriptionEditable {
            let removed = before.filter { !images.contains($0) }
            let freshImages = next.images
            let kept = added.filter { !freshImages.contains($0.image) }
            next = next.with(images: freshImages.filter { !removed.contains($0) } + kept.map(\.image))
            next.pickCount = kept.filter(\.pick).count
            next.imagesToReview = freshImages != before
        } else if !added.isEmpty && !next.descriptionEditable {
            // The description is no longer this editor's: the picked images wait, shown, for the user.
            next.pendingImages = added.map(\.image)
            next.pendingPickCount = added.filter(\.pick).count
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

    /// A template's config from this draft (desktop `saveTemplate`): the
    /// description as it would be saved, and the agent only when one was
    /// picked (otherwise it stays inherited). Never a base branch — a template
    /// is global, and a branch of one repository means nothing in another.
    func templateBody() -> WorkTaskTemplateDraftBody {
        var config: [String: JSONValue] = [:]
        if let opened = original, !descriptionTouched {
            if let blocks = opened.promptBlocks { config["prompt_blocks"] = .array(blocks) }
            config["display_text"] = .string(opened.displayText)
        } else {
            putDescription(&config)
        }
        config["agent_type"] = agent.wire.map(JSONValue.string) ?? .null
        config["mode_id"] = .null
        config["config_values"] = .object([:])
        if case .agent(_, let label) = agent { config["label_snapshot"] = Self.labelSnapshot(label) }
        let name = title.trimmingCharacters(in: .whitespacesAndNewlines)
        return WorkTaskTemplateDraftBody(name: name, title: name, config: config)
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
        // A locked description is the desktop's: never replaced from here —
        // the lock holds in the builder whatever the draft claims.
        if descriptionTouched && !descriptionLocked && DescriptionBlocks.parse(fresh.promptBlocks) != nil {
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
        // Still editable as the board has it now: not archived, in an editable status.
        if !Self.editable.contains(fresh.status) || !isStillOffered(.edit, fresh) { out.insert(.status) }
        let drifted = touched.contains { field in
            switch field {
            case .title: fresh.title != opened.title
            case .description, .attachments: fresh.promptBlocks != opened.promptBlocks || fresh.displayText != opened.displayText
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

    /// The bytes a save of this draft would send with `images` as its
    /// description's images: the stored config (an edit) or a new one, with
    /// the description written as a save writes it.
    func saveRequestBytes(images: [JSONValue]) -> Int {
        var draft = self
        draft.images = images
        var config = original?.config ?? [:]
        draft.putDescription(&config)
        let body = WorkTaskUpdateBody(id: original?.id ?? 0,
                                      draft: WorkTaskDraftBody(folderID: folderID ?? 0, title: title, config: config),
                                      selectionUntouched: false, selectionReset: false)
        return WorkTaskRequests.update(body).count
    }

    private func putDescription(_ config: inout [String: JSONValue]) {
        if let templateBlocks {
            config["prompt_blocks"] = .array(templateBlocks)
            config["display_text"] = .string(description)
            return
        }
        let text = description.trimmingCharacters(in: .whitespacesAndNewlines)
        // Prose first, then the images — the order a chat send composes them
        // in. An image-only brief has no empty text block in front.
        let prose: [JSONValue] = [.object(["type": .string("text"), "text": .string(text)])]
        config["prompt_blocks"] = .array(!images.isEmpty && text.isEmpty ? images : prose + images)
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
            agent: .untouched,
            images: DescriptionBlocks.parse(task.promptBlocks)?.images ?? []
        )
    }

    /// A to-do made from a chat message (`TaskFromMessageHost`): its text,
    /// the first line (80 characters at most) as the title.
    static func fromMessage(_ text: String, folderID: Int?) -> TaskDraft {
        let body = text.trimmingCharacters(in: .whitespacesAndNewlines)
        let firstLine = body.split(separator: "\n", omittingEmptySubsequences: false).first
            .map { String($0).trimmingCharacters(in: .whitespacesAndNewlines) } ?? ""
        return forNew(folderID: folderID).with(title: String(firstLine.prefix(80))).with(description: body)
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
