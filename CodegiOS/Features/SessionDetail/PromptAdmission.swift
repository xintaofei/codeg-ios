import Foundation
import Observation

// MARK: - Did the server take the prompt?

/// Whether a prompt whose request failed may still have been admitted.
///
/// `acp_prompt` answers once the server has admitted the prompt. A failure
/// the server itself reported (its error envelope, a 4xx, a 409) means it
/// wasn't. A request that never got its answer — the connection dropped, it
/// timed out, a gateway gave up, the screen went — says nothing: the server
/// may have taken it. Then the prompt's echo (`user_message` carrying its
/// `clientMessageId`, or the connection's `pending_user_message`) or a
/// persisted user message is the only evidence, and nothing that would undo
/// or repeat it (a rollback delete, a retry) may run until it's settled.
enum PromptAdmission {
    static func isUncertain(_ error: Error) -> Bool {
        if error is CancellationError { return true }
        guard let api = error as? APIError else { return false }
        switch api {
        case .transport: return true
        // A gateway's own failure, without codeg's envelope.
        case .server(let status, let code, _, _, _, _): return code == nil && (502...504).contains(status)
        default: return false
        }
    }

    /// What a check after an uncertain failure found.
    enum Verdict: Equatable, Sendable {
        /// The echo arrived, or the connection is running this very prompt.
        case admitted
        /// The connection is up and running something else, or nothing.
        case notAdmitted
        /// Couldn't tell (no answer from the connection).
        case unknown
    }

    /// Judge from the connection's snapshot (nil: no answer, or the
    /// connection is gone).
    static func verdict(echoed: Bool, snapshotPrompt: String??, clientMessageID: String) -> Verdict {
        if echoed { return .admitted }
        guard let snapshotPrompt else { return .unknown }
        guard let running = snapshotPrompt else { return .notAdmitted }
        return running == clientMessageID ? .admitted : .notAdmitted
    }
}

extension PromptAdmission {
    /// A prompt whose answer was lost, kept until it is settled: what it said,
    /// where its text went back to, and from where in the transcript it
    /// would have landed.
    struct LostPrompt: Equatable {
        let clientMessageID: String
        let connection: String?
        /// Global transcript index it would have landed at (or after).
        let since: Int
        let text: String
        let attachments: [Attachment]
        /// It was the queue's head (now back at the front, held).
        let queued: UUID?
        /// What was put back in the composer for it, as one unit — nil when
        /// the composer held something else.
        var restored: RestoredDraft?
    }

    /// Text and images put back into the composer together, cleared together
    /// — and only while the user hasn't touched either.
    struct RestoredDraft: Equatable {
        let text: String
        let attachments: [Attachment]

        func isUntouched(draft: String, attachments current: [Attachment]) -> Bool {
            draft == text && current == attachments
        }

        /// What a restore left in the composer, as clearable — only when the
        /// composer was empty before it (text AND images): a restore beside
        /// what the user typed marks nothing, so nothing of theirs is cleared.
        static func marking(before text: String, _ attachments: [Attachment],
                            after restoredText: String, _ restoredAttachments: [Attachment]) -> RestoredDraft? {
            guard text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty, attachments.isEmpty else { return nil }
            return RestoredDraft(text: restoredText, attachments: restoredAttachments)
        }
    }

    /// What settles a lost prompt: the connection running it, or the
    /// transcript holding it, admits it; an idle connection whose transcript
    /// lacks it did not take it; anything else leaves it open.
    ///
    /// Never `.notAdmitted`: a connection gone idle with nothing found in the
    /// transcript is not the server saying the attempt failed (the turn may
    /// have finished; an image alone has no words to find). Only a refusal
    /// the server sends confirms that — so a lost prompt stays held for the
    /// user to resend.
    static func settle(running: String??, transcriptHasIt: Bool?, clientMessageID: String) -> Verdict {
        if case .some(.some(let id)) = running, id == clientMessageID { return .admitted }
        if transcriptHasIt == true { return .admitted }
        return .unknown
    }

    /// A message put back into a composer holding `draft` and `attachments`:
    /// as it was into an empty one, else above what was typed (its images
    /// first) — nothing on either side is dropped. `whole`: the composer is
    /// now that message alone, the only case it may count as restored.
    ///
    /// Idempotent: a composer already holding the message (its text, and
    /// each of its images by content) is left as it is. Every image put in is
    /// a fresh copy (its own id), so removing one never removes another.
    static func putBack(_ message: String, _ images: [Attachment], into draft: String,
                        _ attachments: [Attachment]) -> (draft: String, attachments: [Attachment], whole: Bool) {
        let typed = draft.trimmingCharacters(in: .whitespacesAndNewlines)
        let text = message.trimmingCharacters(in: .whitespacesAndNewlines)
        if holds(text: text, images: images, draft: typed, attachments: attachments) {
            return (draft, attachments, typed == text && attachments.count == images.count)
        }
        let copies = images.map { Attachment(name: $0.name, mimeType: $0.mimeType, data: $0.data) }
        if typed.isEmpty, attachments.isEmpty { return (message, copies, true) }
        let merged = text.isEmpty ? draft : (typed.isEmpty ? text : text + "\n\n" + draft)
        return (merged, copies + attachments, false)
    }

    /// The composer already holds the message: its text exactly — the whole
    /// draft, or the block a put-back puts at its start — never merely
    /// somewhere inside it ("go" is not in "The goal is …"); and every
    /// image, by content.
    private static func holds(text: String, images: [Attachment], draft: String, attachments: [Attachment]) -> Bool {
        guard !text.isEmpty || !images.isEmpty else { return true }
        if !text.isEmpty, draft != text, !draft.hasPrefix(text + "\n\n") { return false }
        var remaining = attachments.map(\.data)
        for image in images {
            guard let index = remaining.firstIndex(of: image.data) else { return false }
            remaining.remove(at: index)
        }
        return true
    }

    static func collapsed(_ text: String) -> String {
        text.split(whereSeparator: { $0.isWhitespace }).joined(separator: " ")
    }
}

/// A prompt the server may have taken — nothing was undone for it.
struct UncertainAdmission: LocalizedError {
    let underlying: Error

    var errorDescription: String? {
        String(localized: "Couldn't tell whether the message reached the agent. Check the conversation before sending it again.")
    }
}

// MARK: - Edit draft

/// The edit open on a message, kept by the session screen rather than its
/// sheet, so closing and reopening the sheet finds it as it was — and so an
/// edit whose answer was lost keeps its place until it is settled. Bound to
/// the message by the AGENT's id for it, never by position: after a reload
/// the edited message's replacement can take the same `turn-N` slot.
struct EditDraft: Identifiable, Equatable {
    enum Phase: Equatable {
        case editing
        /// On its way, as `clientMessageID`.
        case sending(clientMessageID: String)
        /// Its answer was lost: whether the server took it is being checked
        /// (or couldn't be) — no retry until it is.
        case uncertain(clientMessageID: String, checking: Bool)
    }

    let id = UUID()
    let conversationID: Int
    let agentMessageID: String
    /// The message's text when the editor opened (what `rewind.text` carries).
    let originalText: String
    let images: [ImageData]
    var text: String
    var phase: Phase = .editing
    /// Why the last send didn't go (shown in the sheet).
    var failure: String?
    /// The message is no longer in the conversation: nothing left to edit
    /// (the text can still go as a new message).
    var gone = false
    /// The last attempt's prompt id, kept after it was judged not to have
    /// gone in — a late echo of it still closes the editor.
    var lastAttempt: String?
    /// Where the original sat (global index) when the edit went out — where
    /// its replacement lands.
    var cutIndex: Int?
    /// The agent ids the transcript held when the edit went out: a
    /// replacement's is none of them.
    var knownAgentIDs: Set<String> = []

    init(turn: MessageTurn, conversationID: Int, agentMessageID: String) {
        self.conversationID = conversationID
        self.agentMessageID = agentMessageID
        self.originalText = EditResend.originalText(of: turn)
        self.images = EditResend.images(of: turn)
        self.text = originalText
    }

    var canSend: Bool {
        phase == .editing && !gone && !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }

    /// The prompt id of the attempt whose outcome is still open.
    var openAttempt: String? {
        switch phase {
        case .editing: nil
        case .sending(let id), .uncertain(let id, _): id
        }
    }

    /// The draft's images as composer attachments (for "Send as a new
    /// message"); an image whose data can't be read is left out.
    var imagesAsAttachments: [Attachment] {
        images.compactMap { image in
            Data(base64Encoded: image.data).map { Attachment(name: "image", mimeType: image.mimeType, data: $0) }
        }
    }

    /// Positive evidence the edit went in, read off a transcript (`turns`,
    /// the first at global index `offset`): a NEW user turn at the rewind
    /// position — where the original was (`cutIndex`) — with an agent id the
    /// transcript didn't have when the edit went out, saying the edited text.
    /// The original missing alone is not (the server can cut the session back
    /// before it admits the replacement), nor an older message that happens
    /// to say the same.
    func replacementShown(in turns: [MessageTurn], offset: Int) -> Bool {
        guard let cutIndex, cutIndex >= offset, cutIndex - offset < turns.count else { return false }
        let turn = turns[cutIndex - offset]
        guard turn.role == .user, let id = turn.agentMessageId, !id.isEmpty,
              id != agentMessageID, !knownAgentIDs.contains(id) else { return false }
        let wanted = PromptAdmission.collapsed(text)
        return !wanted.isEmpty && PromptAdmission.collapsed(EditResend.originalText(of: turn)) == wanted
    }

    /// The loaded user turn this draft edits, found by the agent's id.
    static func target(in turns: [MessageTurn], agentMessageID: String) -> MessageTurn? {
        turns.first { $0.role == .user && $0.agentMessageId == agentMessageID }
    }

    /// `turn` as this conversation's own transcript holds it — same position
    /// AND the same agent id — or nil: a sub-agent's (or another
    /// conversation's) message can share the position and would rewind an
    /// unrelated one here.
    static func ownTurn(_ turn: MessageTurn, in turns: [MessageTurn]) -> MessageTurn? {
        guard let agentID = turn.agentMessageId?.trimmingCharacters(in: .whitespacesAndNewlines),
              !agentID.isEmpty,
              let own = turns.first(where: { $0.id == turn.id }),
              own.role == .user, own.agentMessageId == turn.agentMessageId
        else { return nil }
        return own
    }
}

extension SelectorPrefs {
    /// These prefs with `local`'s picks on top (a draft's own choices over
    /// the defaults it started from).
    func overlaid(with local: SelectorPrefs?) -> SelectorPrefs {
        guard let local else { return self }
        var merged = self
        if let mode = local.modeId { merged.modeId = mode }
        if let values = local.configValues {
            merged.configValues = (configValues ?? [:]).merging(values) { _, picked in picked }
        }
        return merged
    }
}

// MARK: - A pending ask question

/// An ask's first question, waiting for the server to admit it — kept outside
/// any screen (``PendingAskStore``), so leaving the screen while the ask
/// connects doesn't lose it.
struct PendingAsk: Sendable {
    /// A question's text and images.
    struct Payload: Equatable, Sendable {
        var text: String
        var attachments: [Attachment]

        var isEmpty: Bool {
            text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty && attachments.isEmpty
        }
    }

    /// A send that went out and whose answer was cut short: it may have
    /// arrived. Its echo (`clientMessageID`) or a user message settles it.
    struct Attempt: Equatable, Sendable {
        let clientMessageID: String?
        let payload: Payload
        /// Global transcript index the attempt would land at (the transcript's
        /// end when it went out): only a user turn from here on can be it.
        var baseline: Int = 0

        /// Whether `turns` (the first at global `offset`) show THIS attempt: a
        /// user turn at or after its baseline with the same full content —
        /// the same text AND the same images (their data, not their count: a
        /// retry with the screenshot swapped is another message). Anything
        /// before the baseline (the ask's first question, say) proves nothing
        /// about it.
        func landed(in turns: [MessageTurn], offset: Int) -> Bool {
            let wantedText = PromptAdmission.collapsed(payload.text)
            let wantedImages = payload.attachments.map(\.base64).sorted()
            guard !wantedText.isEmpty || !wantedImages.isEmpty else { return false }
            for (index, turn) in turns.enumerated() where offset + index >= baseline && turn.role == .user {
                guard PromptAdmission.collapsed(EditResend.originalText(of: turn)) == wantedText else { continue }
                let images = EditResend.images(of: turn).map(\.data).sorted()
                if images == wantedImages { return true }
            }
            return false
        }
    }

    let conversationID: Int
    let agentType: AgentType
    /// The selection the ask was set up with (never the agent's defaults).
    let selection: SelectorPrefs
    /// The attempt in doubt, if any.
    var attempt: Attempt?
    /// What hasn't gone out: the question never sent, a revision of it, or
    /// one the user stopped. Kept apart from the attempt — confirming the
    /// attempt never takes the revision with it.
    var unsent: Payload?
    /// Reopening sends `unsent` by itself: only a question never tried and
    /// never stopped. Anything in doubt, revised or stopped goes back to the
    /// composer instead, for the user to decide.
    var autoSend: Bool
    /// Bumped by the store on every save: a screen coming back tells by it
    /// whether another screen saved a newer draft meanwhile.
    var revision = 0

    /// What would go back into the composer: the unsent part, else the
    /// attempt in doubt.
    var payload: Payload? { unsent ?? attempt?.payload }

    init(conversationID: Int, agentType: AgentType, selection: SelectorPrefs,
         attempt: Attempt? = nil, unsent: Payload? = nil, autoSend: Bool = false) {
        self.conversationID = conversationID
        self.agentType = agentType
        self.selection = selection
        self.attempt = attempt
        self.unsent = unsent
        self.autoSend = autoSend
    }

    /// What a screen reopening the conversation does with it.
    enum Resolution: Equatable, Sendable {
        /// Nothing is left: forget it.
        case drop
        /// Back into the composer, for the user to send (or not); `fromAttempt`
        /// names the attempt it repeats, whose late echo may take it back out.
        case restore(Payload, fromAttempt: String?)
        /// Send it now.
        case send(Payload)
    }

    /// `promptArrived`: the conversation holds a user message at all — which
    /// only stops a question never tried from being sent over it. Whether an
    /// attempt went in is decided before this, by ``Attempt/landed(in:offset:)``
    /// or its echo — never by the row's status (an ask is created
    /// `in_progress`).
    func resolution(promptArrived: Bool) -> Resolution {
        if let unsent, !unsent.isEmpty {
            if !promptArrived, autoSend, attempt == nil { return .send(unsent) }
            return .restore(unsent, fromAttempt: nil)
        }
        if let attempt { return .restore(attempt.payload, fromAttempt: attempt.clientMessageID) }
        return .drop
    }

    /// The attempt went in: what is left is only the unsent part.
    func confirmingAttempt() -> PendingAsk? {
        var next = self
        next.attempt = nil
        guard let unsent = next.unsent, !unsent.isEmpty else { return nil }
        next.autoSend = false
        return next
    }

    /// A screen re-taking the question it recovered earlier: what to do with
    /// its composer, given the revision it last saw. Nothing when the store
    /// holds no newer save; a newer one goes ABOVE the composer (an idempotent
    /// put-back, skipped when already there) — the composer is never
    /// replaced, so nothing typed in it can be lost.
    enum Reclaim: Equatable, Sendable {
        case keep
        case merge(Payload)
    }

    func reclaim(seenRevision: Int?) -> Reclaim {
        guard let seenRevision, revision != seenRevision, let payload else { return .keep }
        return .merge(payload)
    }

    /// Whether two saves say the same (revision aside).
    func sameContent(as other: PendingAsk) -> Bool {
        unsent == other.unsent && attempt == other.attempt && autoSend == other.autoSend
    }

    /// Whether a transcript read shows a user message (the ask starts empty,
    /// so any is its first question).
    static func promptArrived(in detail: ConversationDetail) -> Bool {
        detail.inFlightUserTurnId != nil || detail.turns.contains { $0.role == .user }
    }

    /// How far back a reopen pages looking for an attempt above the loaded
    /// window before it gives up and asks the user to check.
    static let searchPages = 3
}

extension MessageQueue {
    /// Whether anything is waiting besides `paused` (sends in doubt).
    func hasItems(except paused: Set<UUID>) -> Bool {
        items.contains { !paused.contains($0.id) }
    }

}

/// The pending ask questions of this app, per server and conversation; one
/// screen holds (claims) each at a time.
@MainActor
@Observable
final class PendingAskStore {
    static let shared = PendingAskStore()

    struct Key: Hashable, Sendable {
        let baseURL: URL
        let token: String
        let conversationID: Int
    }

    private(set) var entries: [Key: PendingAsk] = [:]
    private var claims: [Key: UUID] = [:]

    /// Keep `ask` until a prompt is admitted in its conversation, as a new
    /// revision (returned). Releases any claim on it.
    @discardableResult
    func park(_ ask: PendingAsk, baseURL: URL, token: String) -> Int {
        let key = Key(baseURL: baseURL, token: token, conversationID: ask.conversationID)
        var stored = ask
        // A new revision only when what is saved changed: a screen saving
        // the same draft again is no news to the others.
        if let previous = entries[key], previous.sameContent(as: ask) {
            stored.revision = previous.revision
        } else {
            stored.revision = (entries[key]?.revision ?? 0) + 1
        }
        entries[key] = stored
        claims[key] = nil
        return stored.revision
    }

    /// Take the conversation's pending question for `owner` — nil when there
    /// is none, or another screen holds it.
    func claim(conversationID: Int, baseURL: URL, token: String, owner: UUID) -> PendingAsk? {
        let key = Key(baseURL: baseURL, token: token, conversationID: conversationID)
        guard let entry = entries[key] else { return nil }
        if let holder = claims[key], holder != owner { return nil }
        claims[key] = owner
        return entry
    }

    /// `owner` lets go of whatever it holds (the entries stay).
    func release(owner: UUID) {
        for (key, holder) in claims where holder == owner { claims[key] = nil }
    }

    /// A prompt was admitted in the conversation: its question is settled.
    func drop(conversationID: Int, baseURL: URL, token: String) {
        let key = Key(baseURL: baseURL, token: token, conversationID: conversationID)
        entries[key] = nil
        claims[key] = nil
    }

    func entry(conversationID: Int, baseURL: URL, token: String) -> PendingAsk? {
        entries[Key(baseURL: baseURL, token: token, conversationID: conversationID)]
    }
}
