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
    /// The message is no longer in the conversation: nothing left to edit.
    var gone = false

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
    enum Phase: Equatable, Sendable {
        /// The prompt never went out.
        case notTried
        /// It went out and its answer was cut short: it may have arrived.
        case cutShort
    }

    let conversationID: Int
    var text: String
    var attachments: [Attachment]
    var phase: Phase
    let agentType: AgentType
    /// The selection the ask was set up with (never the agent's defaults).
    let selection: SelectorPrefs
    /// The prompt id of the attempt cut short — its echo means it arrived.
    var lastAttempt: String? = nil

    /// What a screen reopening the conversation does with it.
    enum Resolution: Equatable, Sendable {
        /// The prompt arrived: forget it.
        case drop
        /// Back into the composer, for the user to send (or not).
        case restore
        /// Send it now.
        case send
    }

    /// `promptArrived`: the conversation holds a persisted user message, or
    /// the prompt's echo was seen. NOT its status — an ask's row is created
    /// `in_progress` before anything is sent.
    func resolution(promptArrived: Bool) -> Resolution {
        if promptArrived { return .drop }
        return phase == .notTried ? .send : .restore
    }

    /// Whether a transcript read shows a user message (the ask starts empty,
    /// so any is its first question).
    static func promptArrived(in detail: ConversationDetail) -> Bool {
        detail.inFlightUserTurnId != nil || detail.turns.contains { $0.role == .user }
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

    /// Keep `ask` until a prompt is admitted in its conversation. Releases
    /// any claim on it.
    func park(_ ask: PendingAsk, baseURL: URL, token: String) {
        let key = Key(baseURL: baseURL, token: token, conversationID: ask.conversationID)
        entries[key] = ask
        claims[key] = nil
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
