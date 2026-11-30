import Foundation

// "Edit and resend" a sent message (codeg 0.49, desktop `handleEditUserTurn`
// / `isEditableUserTurn`): the server cuts the agent's session back to just
// before the message and admits the edited prompt in its place, in one
// `acp_prompt` carrying `rewind`. The pure rules live here, so what decides
// whether `rewind` may go out at all is testable on its own.

/// What a connection said about `_session/rewind`, and which connection said
/// it. Evidence for that connection only: a prompt carrying `rewind` goes to
/// no other — an older server ignores the key and sends the edit as a NEW
/// message, leaving everything after the original in place.
struct RewindReading: Equatable, Sendable {
    let connectionID: String
    let supported: Bool
}

enum EditResend {
    /// Why a user message can't be edited (nil: it can).
    enum Blocker: Equatable, Sendable {
        /// Not a user message.
        case notUserMessage
        /// The agent's id for it isn't known: an older server's parse, an
        /// agent without rewind points, or a message this client sent whose
        /// post-turn read hasn't landed. Shown as nothing — the edit appears
        /// once the transcript catches up (desktop parity).
        case unnamed
        /// The conversation's first message: nothing before it to go back to
        /// (both adapters refuse it). Shown as nothing.
        case firstMessage
        /// It carries an image whose data the transcript didn't keep: resent
        /// without it, the edit would drop the picture silently (plan U10), so
        /// it isn't offered — and the menu says why.
        case imagesNotStored
    }

    /// Whether `turn` may be edited (desktop `isEditableUserTurn`, plus U10).
    /// `firstUserTurnID` is nil when it isn't knowable (``firstUserTurnID(in:windowOffset:)``).
    static func blocker(for turn: MessageTurn, firstUserTurnID: String?) -> Blocker? {
        guard turn.role == .user else { return .notUserMessage }
        guard let id = turn.agentMessageId?.trimmingCharacters(in: .whitespacesAndNewlines), !id.isEmpty
        else { return .unnamed }
        if turn.id == firstUserTurnID { return .firstMessage }
        if turn.blocks.contains(where: Self.isImageWithoutData) { return .imagesNotStored }
        return nil
    }

    /// The blockers the menu still shows the entry for (greyed, with the
    /// reason); the rest hide it.
    static func showsEntry(despite blocker: Blocker?) -> Bool {
        blocker == nil || blocker == .imagesNotStored
    }

    /// The conversation's first user message — knowable only while the loaded
    /// window starts at the top (`windowOffset` nil or 0): a paged window's
    /// first user turn is not the conversation's, and then none is excluded
    /// (the server refuses the real first one as `unavailable`).
    static func firstUserTurnID(in turns: [MessageTurn], windowOffset: Int?) -> String? {
        if let windowOffset, windowOffset > 0 { return nil }
        return turns.first { $0.role == .user }?.id
    }

    private static func isImageWithoutData(_ block: ContentBlock) -> Bool {
        if case .image(let image) = block {
            return image.data.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        }
        return false
    }

    /// The message's text as the server checks it: its text blocks joined
    /// with "\n" (the server collapses whitespace runs before comparing).
    static func originalText(of turn: MessageTurn) -> String {
        turn.blocks.compactMap { block -> String? in
            if case .text(let text) = block { return text }
            return nil
        }
        .joined(separator: "\n")
    }

    /// The message's images, resent with the edit (desktop parity).
    static func images(of turn: MessageTurn) -> [ImageData] {
        turn.blocks.compactMap { block -> ImageData? in
            if case .image(let image) = block { return image }
            return nil
        }
    }

    /// The rewind target for `turn`, or nil when it can't be edited.
    static func target(for turn: MessageTurn, firstUserTurnID: String?) -> RewindTargetBody? {
        guard blocker(for: turn, firstUserTurnID: firstUserTurnID) == nil,
              let id = turn.agentMessageId?.trimmingCharacters(in: .whitespacesAndNewlines)
        else { return nil }
        return RewindTargetBody(agentMessageId: id, text: originalText(of: turn))
    }

    // MARK: Which connection

    /// The connection an edit may go to: the one whose own reading says it
    /// rewinds, when it is still this screen's — the connection it sends on,
    /// or the one it watches between turns. Nil otherwise: no reading yet
    /// (not connected — an older server never sends one), a reading of
    /// `false`, or a reading from a connection this screen has left.
    static func connection(for reading: RewindReading?, sending: String?, watched: String?) -> String? {
        guard let reading, reading.supported else { return nil }
        guard reading.connectionID == sending || reading.connectionID == watched else { return nil }
        return reading.connectionID
    }

    /// Whether a prompt carrying `rewind` may go to `connection` right now:
    /// the latest reading is that connection's own `true`. Asked again right
    /// before the request — an attach snapshot or a reconnect may have
    /// changed the answer since the edit was offered.
    static func mayRewind(on connection: String, reading: RewindReading?) -> Bool {
        reading == RewindReading(connectionID: connection, supported: true)
    }

    /// The `acp_prompt` body of an edit — nil unless `mayRewind` holds for
    /// the connection it goes to. The one place a body with `rewind` is built.
    static func promptBody(
        connection: String,
        reading: RewindReading?,
        text: String,
        images: [ImageData],
        folderId: Int?,
        conversationId: Int,
        clientMessageId: String,
        rewind: RewindTargetBody
    ) -> PromptBody? {
        guard mayRewind(on: connection, reading: reading) else { return nil }
        var blocks: [PromptInputBlock] = [.text(text)]
        blocks.append(contentsOf: images.map { .image(data: $0.data, mimeType: $0.mimeType, uri: $0.uri) })
        return PromptBody(
            connectionId: connection,
            blocks: blocks,
            folderId: folderId,
            conversationId: conversationId,
            clientMessageId: clientMessageId,
            rewind: rewind
        )
    }

    /// The reading an attach snapshot gives for the connection it describes.
    static func reading(from snapshot: LiveSessionSnapshot, connection: String) -> RewindReading {
        RewindReading(connectionID: connection, supported: snapshot.rewindSupported)
    }

    // MARK: Outcome

    /// How an edit ended, for the sheet: only `.sent` closes it — the text
    /// stays for every other answer.
    enum Outcome: Equatable, Sendable {
        /// The session was cut back and the edited message is its turn.
        case sent
        /// The agent declined; nothing changed (`edited message refused: <reason>`).
        case refused(reason: String)
        /// A turn is running (409, or this screen's own).
        case busy
        /// Messages are queued: they would go out on the cut history ahead of it.
        case queued
        /// Anything else, in words.
        case failed(String)
        /// Its answer was lost: it may have gone in. Nothing is undone or
        /// retried until its echo or a check settles it.
        case uncertain

        var message: String? {
            switch self {
            case .sent: nil
            case .refused(let reason): EditResend.refusalText(reason)
            case .busy: String(localized: "Couldn't edit the message: a turn is running")
            case .queued: String(localized: "Couldn't edit the message: send or remove the queued messages first")
            case .failed(let error): String(localized: "Couldn't edit the message: \(error)")
            case .uncertain: String(localized: "Checking whether the edit went through…")
            }
        }
    }

    /// The desktop's `editMessageRefused` select.
    static func refusalText(_ reason: String) -> String {
        switch reason {
        case "busy": String(localized: "Couldn't edit the message: the agent is still working")
        case "backgroundWork": String(localized: "Couldn't edit the message: background work is still running")
        case "beforeCompaction": String(localized: "Couldn't edit the message: the message is from before the conversation was compacted")
        case "clearedContext": String(localized: "Couldn't edit the message: the conversation was cleared after it")
        case "unavailable": String(localized: "Couldn't edit the message: the agent can't go back to this message")
        default: String(localized: "Couldn't edit the message: the agent declined")
        }
    }

    /// The outcome a failed edit request maps to.
    static func outcome(for error: Error) -> Outcome {
        if let api = error as? APIError {
            if case .turnInProgress = api { return .busy }
            if let reason = api.rewindRefusedReason { return .refused(reason: reason) }
            return .failed(api.errorDescription ?? "\(api)")
        }
        if let gate = error as? LocalizedError, let text = gate.errorDescription { return .failed(text) }
        return .failed(error.localizedDescription)
    }
}
