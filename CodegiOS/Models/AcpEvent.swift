import Foundation

/// Status of a live ACP connection (Rust `ConnectionStatus`).
enum ConnectionStatus: String, Codable, Hashable, Sendable {
    case connecting
    case connected
    case prompting
    case disconnected
    case error

    init(from decoder: Decoder) throws {
        let raw = try decoder.singleValueContainer().decode(String.self)
        self = ConnectionStatus(rawValue: raw) ?? .error
    }
}

/// A block of a user's submitted prompt as echoed on the connection stream
/// (Rust `UserMessageBlock`).
enum UserMessageBlock: Hashable, Sendable, Decodable {
    case text(String)
    case image(ImageData)
    case unknown

    private enum CodingKeys: String, CodingKey { case type, text, data, mimeType }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        switch try c.decode(String.self, forKey: .type) {
        case "text":
            self = .text(try c.decodeIfPresent(String.self, forKey: .text) ?? "")
        case "image":
            self = .image(ImageData(
                data: try c.decodeIfPresent(String.self, forKey: .data) ?? "",
                mimeType: try c.decodeIfPresent(String.self, forKey: .mimeType) ?? "image/png",
                uri: nil
            ))
        default:
            self = .unknown
        }
    }
}

/// A backend→client ACP event (Rust `AcpEvent`, internally tagged `type`).
/// Decode-only. Unknown event types decode to `.unknown` so a new server event
/// never breaks the stream.
enum AcpEvent: Hashable, Sendable, Decodable {
    /// `parentToolUseId` attributes the chunk to a SUB-AGENT rather than the
    /// reply the user is reading (claude-agent-acp ≥0.63 forwards
    /// `_meta.claudeCode.parentToolUseId`; CodeBuddy has its own key). Both
    /// threads stream interleaved on one wire, so anything parented must be
    /// routed to the launching Agent tool call — see ``LiveTurn/appendText(_:parentToolUseId:)``.
    /// nil = main thread.
    case contentDelta(text: String, parentToolUseId: String?)
    case thinking(text: String, parentToolUseId: String?)
    case toolCall(id: String, title: String, kind: String, status: String, content: String?, rawInput: String?, rawOutput: String?, meta: AnyJSON?)
    case toolCallUpdate(id: String, title: String?, status: String?, content: String?, rawInput: String?, rawOutput: String?, append: Bool, meta: AnyJSON?)
    case turnComplete(stopReason: String)
    case sessionStarted(sessionId: String)
    case conversationLinked(conversationId: Int, folderId: Int)
    case conversationStatusChanged(conversationId: Int, status: ConversationStatus)
    case statusChanged(status: ConnectionStatus)
    case usageUpdate(used: UInt64, size: UInt64)
    case userMessage(messageId: String, blocks: [UserMessageBlock])
    case userPromptSent(textPreview: String)
    /// `details` is out-of-band diagnostic evidence for errors codeg *inferred*
    /// rather than received — the `turn_failed_empty*` family, where the agent
    /// reported success and the wire carried nothing. It holds the turn's agent
    /// stderr tail and a count of updates codeg failed to parse, already redacted
    /// and length-bounded server-side. Absent for every ordinary error.
    case error(message: String, code: String?, details: String?)
    /// Agent asks the user to approve a tool call before it runs. Also carries
    /// ExitPlanMode — the proposed plan rides inside `toolCall`. Resolve via
    /// `acp_respond_permission` with the chosen `option_id`.
    /// `queued`: how many further requests wait behind this one. The server
    /// shows one card at a time; zero on a card admitted to a free screen,
    /// non-zero only on one promoted while others trail it.
    case permissionRequest(requestId: String, toolCall: AnyJSON, options: [PermissionOption], queued: Int)
    /// The number of requests waiting behind the card on screen changed, the
    /// card itself didn't (a request arrived while another was showing).
    case permissionQueueDepth(depth: Int)
    /// A pending permission was resolved (by this or another client) — clear the card.
    case permissionResolved(requestId: String)
    /// How an answered permission request went for its tool call. Follows the
    /// `permission_resolved` that retired the card, only for an answer that
    /// took effect. Agent transcripts record no approvals; this, the
    /// snapshot's recent ones and the stamp a detail load puts on the call
    /// are all that say it.
    case toolApproval(ToolApprovalInfo)
    /// Agent asks one or more multiple-choice questions (`ask_user_question`).
    /// Resolve via `acp_answer_question`.
    case questionRequest(questionId: String, questions: [QuestionSpec])
    /// A pending question was resolved — clear the card.
    case questionResolved(questionId: String)
    /// Grok's native `exit_plan_mode`: the agent finished planning and is BLOCKED
    /// on the user's approval before it leaves plan mode and starts implementing.
    /// Resolve via `acp_answer_plan_approval`; also carried on the session
    /// snapshot so a mid-turn attach recovers it.
    case planApprovalRequest(approvalId: String, toolCallId: String, planMarkdown: String)
    /// A pending plan approval was answered (from any client) or canceled — clear
    /// the card. Idempotent on apply.
    case planApprovalResolved(approvalId: String)
    /// The agent's live plan / TODO list (display only; does not block the turn).
    case planUpdate(entries: [PlanEntry])
    /// A retry the agent makes on its own, keeping the turn alive: codex's
    /// `_meta.codex.error` (cause only) or pi's auto-retry (counters only).
    case turnRetrying(TurnRetryState)
    /// A raw Claude SDK message. Only `system/api_retry` means anything here:
    /// it is the retry line's richest source, and any other one clears it (web
    /// `parseClaudeApiRetryEvent`).
    case claudeApiRetry(TurnRetryState?)
    /// A JetBrains AIR typed failure upsert (see ``SessionFailures``).
    case sessionFailure(SessionFailureRecord)
    /// An ACP Session Notice — advisory text, told once.
    case sessionNotice(SessionNoticeInfo)
    /// Plugins Claude Code could not load.
    case pluginLoadFailures([PluginLoadFailure])
    /// `session/load` failed in a way codeg will not paper over; a
    /// `status_changed: error` follows.
    case sessionLoadFailed(sessionId: String, message: String, code: String)
    /// A live-feedback note was recorded on the running turn (see
    /// ``FeedbackItem``). Already `delivered` when it rode native steering.
    case feedbackSubmitted(FeedbackItem)
    /// The agent read these pull-channel notes.
    case feedbackConsumed(ids: [String], deliveredAt: String?)
    case unknown(type: String)
    // Live runs + the predicted next prompt — decoded in `AcpEvent+Runs.swift`.
    /// A JetBrains AIR async-task delta (see ``AsyncTasks``).
    case asyncTask(AsyncTaskDelta)
    /// The producer's whole set of background tasks still out, and what its
    /// transcript watcher saw happen out of turn in this batch.
    case backgroundActivity(outstandingTasks: [BackgroundOutstandingTask], outOfTurn: BackgroundOutOfTurn = .init())
    /// A codeg delegation of this connection started / finished, and the
    /// lifecycle-only running flag sent for every delegation.
    case delegationStarted(DelegationInfo)
    case delegationCompleted(DelegationInfo, succeeded: Bool, errorCode: String?)
    case delegationChildRunning(childConnectionId: String, running: Bool)
    /// The prompt the agent predicts the user sends next; nil withdraws it.
    case promptSuggestion(text: String?)
    /// Whether the agent has `session/fork` — emitted once its `initialize`
    /// has run (until then the snapshot's flag reads false).
    case forkSupported(supported: Bool)
    /// Whether the agent offers `_session/rewind` — "edit and resend" a sent
    /// message (codeg 0.49; claude-agent-acp ≥ 0.112.0, codex-acp ≥ 2.12.0).
    /// Emitted once its `initialize` has run. An older server never sends it.
    case rewindSupported(supported: Bool)
    /// The agent's slash commands, re-advertised. Replaces the whole list.
    case availableCommands([AvailableCommandInfo])
    // The connection's advisories and process facts — decoded in `SessionAdvisories.swift`.
    /// The agent settled a config-option pick elsewhere. Arrives just before
    /// the `session_config_options` carrying what it adopted.
    case configOptionRejected(ConfigOptionRejection)
    /// The agent's settings changed after it was spawned (`stale`), or a drift
    /// was reverted (`!stale`). Restated by every snapshot.
    case sessionConfigStale(stale: Bool, kind: ConfigStaleKind?)
    /// Claude Code's Remote Control turned on (with its link) or off (nil).
    /// Restated by every snapshot while it is on.
    case remoteControl(RemoteControlInfo?)

    private enum CodingKeys: String, CodingKey {
        case type, text, title, kind, status, content, meta
        case toolCallId, parentToolUseId, rawInput, rawOutput, rawOutputAppend
        case stopReason, sessionId, conversationId, folderId
        case used, size, messageId, blocks, message, code, details, textPreview
        case requestId, toolCall, options, queued, depth, approval, questionId, questions, entries
        case approvalId, planMarkdown
        case attempt, maxRetries, retryDelayMs, errorStatus, record, notice, failures
        case item, ids, deliveredAt
        case supported
        case commands
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        let type = try c.decode(String.self, forKey: .type)
        switch type {
        case "content_delta":
            self = .contentDelta(
                text: try c.decodeIfPresent(String.self, forKey: .text) ?? "",
                parentToolUseId: try c.decodeIfPresent(String.self, forKey: .parentToolUseId)
            )
        case "thinking":
            self = .thinking(
                text: try c.decodeIfPresent(String.self, forKey: .text) ?? "",
                parentToolUseId: try c.decodeIfPresent(String.self, forKey: .parentToolUseId)
            )
        case "tool_call":
            self = .toolCall(
                id: try c.decodeIfPresent(String.self, forKey: .toolCallId) ?? "",
                title: try c.decodeIfPresent(String.self, forKey: .title) ?? "",
                kind: try c.decodeIfPresent(String.self, forKey: .kind) ?? "",
                status: try c.decodeIfPresent(String.self, forKey: .status) ?? "",
                content: try c.decodeIfPresent(String.self, forKey: .content),
                rawInput: try c.decodeIfPresent(String.self, forKey: .rawInput),
                rawOutput: try c.decodeIfPresent(String.self, forKey: .rawOutput),
                meta: try c.decodeIfPresent(AnyJSON.self, forKey: .meta)
            )
        case "tool_call_update":
            self = .toolCallUpdate(
                id: try c.decodeIfPresent(String.self, forKey: .toolCallId) ?? "",
                title: try c.decodeIfPresent(String.self, forKey: .title),
                status: try c.decodeIfPresent(String.self, forKey: .status),
                content: try c.decodeIfPresent(String.self, forKey: .content),
                // Some hosts deliver the arguments on a later update rather than the
                // initial tool_call (or only ever send updates). Capture it so live
                // companion classification (which keys off the input shape) works.
                rawInput: try c.decodeIfPresent(String.self, forKey: .rawInput),
                rawOutput: try c.decodeIfPresent(String.self, forKey: .rawOutput),
                append: try c.decodeIfPresent(Bool.self, forKey: .rawOutputAppend) ?? false,
                // The delegate lifecycle patches `meta["codeg.delegation"]` to the
                // terminal status on an update so the live card stops reading "running".
                meta: try c.decodeIfPresent(AnyJSON.self, forKey: .meta)
            )
        case "turn_complete":
            self = .turnComplete(stopReason: try c.decodeIfPresent(String.self, forKey: .stopReason) ?? "end_turn")
        case "session_started":
            self = .sessionStarted(sessionId: try c.decodeIfPresent(String.self, forKey: .sessionId) ?? "")
        case "conversation_linked":
            self = .conversationLinked(
                conversationId: try c.decodeIfPresent(Int.self, forKey: .conversationId) ?? 0,
                folderId: try c.decodeIfPresent(Int.self, forKey: .folderId) ?? 0
            )
        case "conversation_status_changed":
            self = .conversationStatusChanged(
                conversationId: try c.decodeIfPresent(Int.self, forKey: .conversationId) ?? 0,
                status: try c.decodeIfPresent(ConversationStatus.self, forKey: .status) ?? .other
            )
        case "status_changed":
            self = .statusChanged(status: try c.decodeIfPresent(ConnectionStatus.self, forKey: .status) ?? .error)
        case "usage_update":
            self = .usageUpdate(
                used: try c.decodeIfPresent(UInt64.self, forKey: .used) ?? 0,
                size: try c.decodeIfPresent(UInt64.self, forKey: .size) ?? 0
            )
        case "user_message":
            self = .userMessage(
                messageId: try c.decodeIfPresent(String.self, forKey: .messageId) ?? "",
                blocks: try c.decodeIfPresent([UserMessageBlock].self, forKey: .blocks) ?? []
            )
        case "user_prompt_sent":
            self = .userPromptSent(textPreview: try c.decodeIfPresent(String.self, forKey: .textPreview) ?? "")
        case "error":
            self = .error(
                message: try c.decodeIfPresent(String.self, forKey: .message) ?? "Unknown error",
                code: try c.decodeIfPresent(String.self, forKey: .code),
                details: try c.decodeIfPresent(String.self, forKey: .details)
            )
        case "permission_request":
            self = .permissionRequest(
                requestId: try c.decodeIfPresent(String.self, forKey: .requestId) ?? "",
                toolCall: try c.decodeIfPresent(AnyJSON.self, forKey: .toolCall) ?? .null,
                options: try c.decodeIfPresent([PermissionOption].self, forKey: .options) ?? [],
                queued: Self.count(c, .queued)
            )
        case "permission_queue_depth":
            self = .permissionQueueDepth(depth: Self.count(c, .depth))
        case "permission_resolved":
            self = .permissionResolved(requestId: try c.decodeIfPresent(String.self, forKey: .requestId) ?? "")
        case "tool_approval":
            // A record that can't be read (or names no call) is not an
            // approval of anything: drop it rather than the frame.
            if let approval = (try? c.decodeIfPresent(ToolApprovalInfo.self, forKey: .approval)) ?? nil,
               !approval.toolCallId.isEmpty {
                self = .toolApproval(approval)
            } else {
                self = .unknown(type: type)
            }
        case "question_request":
            self = .questionRequest(
                questionId: try c.decodeIfPresent(String.self, forKey: .questionId) ?? "",
                questions: try c.decodeIfPresent([QuestionSpec].self, forKey: .questions) ?? []
            )
        case "question_resolved":
            self = .questionResolved(questionId: try c.decodeIfPresent(String.self, forKey: .questionId) ?? "")
        case "plan_approval_request":
            self = .planApprovalRequest(
                approvalId: try c.decodeIfPresent(String.self, forKey: .approvalId) ?? "",
                toolCallId: try c.decodeIfPresent(String.self, forKey: .toolCallId) ?? "",
                // An empty/missing plan still opens the approval surface (Grok's
                // plan-mode doc allows it) — the card shows an empty-state notice.
                planMarkdown: try c.decodeIfPresent(String.self, forKey: .planMarkdown) ?? ""
            )
        case "plan_approval_resolved":
            self = .planApprovalResolved(approvalId: try c.decodeIfPresent(String.self, forKey: .approvalId) ?? "")
        case "plan_update":
            self = .planUpdate(entries: try c.decodeIfPresent([PlanEntry].self, forKey: .entries) ?? [])
        case "turn_retrying":
            let message = try c.decodeIfPresent(String.self, forKey: .message) ?? ""
            self = .turnRetrying(TurnRetryState(
                attempt: try? c.decodeIfPresent(Int.self, forKey: .attempt),
                maxRetries: try? c.decodeIfPresent(Int.self, forKey: .maxRetries),
                // pi sends no text at all — no blank error slot for it.
                error: message.isEmpty ? nil : message,
                errorStatus: try? c.decodeIfPresent(Int.self, forKey: .errorStatus),
                retryDelayMs: try? c.decodeIfPresent(Double.self, forKey: .retryDelayMs),
                reportsError: !message.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty))
        case "claude_sdk_message":
            self = .claudeApiRetry(TurnRetryState.fromClaudeSdkMessage(
                (try? c.decodeIfPresent(AnyJSON.self, forKey: .message)) ?? nil))
        case "session_failure":
            guard let record = try? c.decodeIfPresent(SessionFailureRecord.self, forKey: .record) else {
                self = .unknown(type: type)
                return
            }
            self = .sessionFailure(record)
        case "session_notice":
            guard let notice = try? c.decodeIfPresent(SessionNoticeInfo.self, forKey: .notice) else {
                self = .unknown(type: type)
                return
            }
            self = .sessionNotice(notice)
        case "plugin_load_failures":
            self = .pluginLoadFailures((try? c.decodeIfPresent([PluginLoadFailure].self, forKey: .failures)) ?? [])
        case "feedback_submitted":
            guard let item = try? c.decodeIfPresent(FeedbackItem.self, forKey: .item) else {
                self = .unknown(type: type)
                return
            }
            self = .feedbackSubmitted(item)
        case "feedback_consumed":
            self = .feedbackConsumed(
                ids: (try? c.decodeIfPresent([String].self, forKey: .ids)) ?? [],
                deliveredAt: try? c.decodeIfPresent(String.self, forKey: .deliveredAt))
        case "session_load_failed":
            self = .sessionLoadFailed(
                sessionId: try c.decodeIfPresent(String.self, forKey: .sessionId) ?? "",
                message: try c.decodeIfPresent(String.self, forKey: .message) ?? "",
                code: try c.decodeIfPresent(String.self, forKey: .code) ?? "")
        case "fork_supported":
            guard let supported = (try? c.decodeIfPresent(Bool.self, forKey: .supported)) ?? nil else {
                self = .unknown(type: type)
                return
            }
            self = .forkSupported(supported: supported)
        case "rewind_supported":
            guard let supported = (try? c.decodeIfPresent(Bool.self, forKey: .supported)) ?? nil else {
                self = .unknown(type: type)
                return
            }
            self = .rewindSupported(supported: supported)
        case "available_commands":
            // A list that does not decode is not an empty one: replacing the
            // menu with nothing would be worse than ignoring the update.
            guard let commands = (try? c.decodeIfPresent([AvailableCommandInfo].self, forKey: .commands)) ?? nil else {
                self = .unknown(type: type)
                return
            }
            self = .availableCommands(commands)
        default:
            self = AcpEvent.decodeRunsEvent(type: type, from: decoder)
                ?? AcpEvent.decodeAdvisoryEvent(type: type, from: decoder)
                ?? .unknown(type: type)
        }
    }

    /// A count the server sends as `u32`: absent, unreadable or negative reads
    /// as none.
    private static func count(_ c: KeyedDecodingContainer<CodingKeys>, _ key: CodingKeys) -> Int {
        max(0, ((try? c.decodeIfPresent(Int.self, forKey: key)) ?? nil) ?? 0)
    }
}

/// The flat ACP event envelope (Rust `EventEnvelope`): `{seq, connection_id,
/// type, ...payload}` — the payload is flattened, so we decode `seq` +
/// `connectionId` and then the event from the same container.
struct EventEnvelope: Sendable, Decodable {
    let seq: UInt64
    let connectionId: String
    let event: AcpEvent

    private enum CodingKeys: String, CodingKey { case seq, connectionId }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        seq = try c.decodeIfPresent(UInt64.self, forKey: .seq) ?? 0
        connectionId = try c.decodeIfPresent(String.self, forKey: .connectionId) ?? ""
        event = try AcpEvent(from: decoder)
    }
}

/// Projection of the live session snapshot delivered on attach (Rust
/// `LiveSessionSnapshot`). The scalar fields drive the send path; the
/// reconstruction fields (`liveMessage` / `activeToolCalls` / `pendingPermission`
/// / `pendingQuestion`) let `reattachIfLive()` rebuild an in-flight turn — and any
/// pending interactive card — when opening a session whose turn is still running.
///
/// All reconstruction fields decode with `try?`: a shape surprise yields `nil`
/// rather than failing the whole snapshot decode (the send path depends on this
/// decode succeeding on every `.snapshot` frame).
struct LiveSessionSnapshot: Sendable, Decodable {
    let connectionId: String?
    let conversationId: Int?
    let folderId: Int?
    let status: ConnectionStatus?
    let externalId: String?
    /// The connection's event cursor at the moment of this snapshot. Rust
    /// carries it on the `snapshot` FRAME (`ServerMsg::Snapshot.event_seq`),
    /// beside the snapshot rather than inside it — `WSServerMessage` fills it
    /// in from there. It is what a reconnect resumes from (`since_seq`).
    var eventSeq: UInt64?
    let liveMessage: LiveMessageSnapshot?
    let activeToolCalls: [ToolCallStateSnapshot]?
    let pendingPermission: PendingPermissionSnapshot?
    let pendingQuestion: PendingQuestionSnapshot?
    let pendingPlanApproval: PendingPlanApprovalSnapshot?
    /// The connection's most recent error (Rust `SessionLastError`). Cleared
    /// server-side on the next prompt, so on a still-live connection it always
    /// belongs to the turn being attached to — never a stale one from before.
    let lastError: SessionLastError?
    /// The AIR failure table, resolved entries included (they are the
    /// revision watermarks). Merged by the same rule as the live upserts.
    let sessionFailures: [SessionFailureRecord]
    /// The running turn's live-feedback notes, and the channels this session
    /// has for them (fixed at launch; native steering can only downgrade).
    let feedback: [FeedbackItem]
    let feedbackToolAvailable: Bool
    let nativeSteeringAvailable: Bool
    /// What runs beside the turn (async tasks, background sub-agents,
    /// delegations) and the predicted next prompt — see ``ConnectionRunsModel``.
    let runs: ConnectionRunsSnapshot
    /// Whether the agent has `session/fork`. False until `initialize` has run,
    /// so only an initialized connection's value is an answer (see
    /// ``ForkSupport``); nil from a server that doesn't send it.
    let forkSupported: Bool?
    /// Whether the agent offers `_session/rewind` (codeg 0.49). The server
    /// leaves the key out when false, and an older server never sends it — so
    /// absent reads false: only a `true` is evidence an edit may go out.
    let rewindSupported: Bool
    /// The agent's slash commands as the connection holds them. Nil when the
    /// field is absent or did not decode — never read as "no commands".
    let availableCommands: [AvailableCommandInfo]?
    /// The id of the prompt the running turn answers (Rust
    /// `pending_user_message.message_id`: the client's own `clientMessageId`,
    /// verbatim). Nil between turns — and during a turn an agent started on
    /// its own, which answers no prompt.
    let pendingUserMessageId: String?
    /// That prompt's text (its text blocks joined) — what a client following a
    /// turn another client sent shows as its prompt, since the one-shot
    /// `user_message` won't replay. Nil when it had none.
    let pendingUserMessageText: String?
    /// The connection's recent approval records, oldest first — for a client
    /// that attached after they were answered. Folded into what the screen
    /// already holds (`ActivityApproval.mergeToolApprovals`), never replacing
    /// it. Read record by record, so one this build can't read drops alone.
    let toolApprovals: [ToolApprovalInfo]

    private enum CodingKeys: String, CodingKey {
        case connectionId, conversationId, folderId, status, externalId, eventSeq
        case liveMessage, activeToolCalls, pendingPermission, pendingQuestion, pendingPlanApproval
        case lastError, sessionFailures, feedback, feedbackToolAvailable, nativeSteeringAvailable
        case forkSupported, rewindSupported
        case availableCommands
        case pendingUserMessage
        case toolApprovals
    }

    /// One element of a list read record by record.
    private struct Lenient<Value: Decodable>: Decodable {
        let value: Value?
        init(from decoder: Decoder) throws { value = try? Value(from: decoder) }
    }

    private struct PendingUserMessage: Decodable {
        let messageId: String
        let blocks: [UserMessageBlock]?

        private enum CodingKeys: String, CodingKey { case messageId, blocks }
        init(from decoder: Decoder) throws {
            let c = try decoder.container(keyedBy: CodingKeys.self)
            messageId = try c.decode(String.self, forKey: .messageId)
            blocks = (try? c.decodeIfPresent([UserMessageBlock].self, forKey: .blocks)) ?? nil
        }

        var text: String? {
            let joined = (blocks ?? []).compactMap { block -> String? in
                if case .text(let t) = block { return t }
                return nil
            }.joined(separator: "\n")
            return joined.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? nil : joined
        }
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        connectionId = try c.decodeIfPresent(String.self, forKey: .connectionId)
        conversationId = try c.decodeIfPresent(Int.self, forKey: .conversationId)
        folderId = try c.decodeIfPresent(Int.self, forKey: .folderId)
        status = try? c.decodeIfPresent(ConnectionStatus.self, forKey: .status)
        externalId = try c.decodeIfPresent(String.self, forKey: .externalId)
        eventSeq = try c.decodeIfPresent(UInt64.self, forKey: .eventSeq)
        liveMessage = (try? c.decodeIfPresent(LiveMessageSnapshot.self, forKey: .liveMessage)) ?? nil
        activeToolCalls = (try? c.decodeIfPresent([ToolCallStateSnapshot].self, forKey: .activeToolCalls)) ?? nil
        pendingPermission = (try? c.decodeIfPresent(PendingPermissionSnapshot.self, forKey: .pendingPermission)) ?? nil
        pendingQuestion = (try? c.decodeIfPresent(PendingQuestionSnapshot.self, forKey: .pendingQuestion)) ?? nil
        pendingPlanApproval = (try? c.decodeIfPresent(PendingPlanApprovalSnapshot.self, forKey: .pendingPlanApproval)) ?? nil
        lastError = (try? c.decodeIfPresent(SessionLastError.self, forKey: .lastError)) ?? nil
        sessionFailures = ((try? c.decodeIfPresent([SessionFailureRecord].self, forKey: .sessionFailures)) ?? nil) ?? []
        feedback = ((try? c.decodeIfPresent([FeedbackItem].self, forKey: .feedback)) ?? nil) ?? []
        feedbackToolAvailable = ((try? c.decodeIfPresent(Bool.self, forKey: .feedbackToolAvailable)) ?? nil) ?? false
        nativeSteeringAvailable = ((try? c.decodeIfPresent(Bool.self, forKey: .nativeSteeringAvailable)) ?? nil) ?? false
        runs = ConnectionRunsSnapshot.lenient(from: decoder)
        forkSupported = (try? c.decodeIfPresent(Bool.self, forKey: .forkSupported)) ?? nil
        rewindSupported = ((try? c.decodeIfPresent(Bool.self, forKey: .rewindSupported)) ?? nil) == true
        availableCommands = (try? c.decodeIfPresent([AvailableCommandInfo].self, forKey: .availableCommands)) ?? nil
        let pendingUser = (try? c.decodeIfPresent(PendingUserMessage.self, forKey: .pendingUserMessage)) ?? nil
        pendingUserMessageId = pendingUser?.messageId
        pendingUserMessageText = pendingUser?.text
        toolApprovals = (((try? c.decodeIfPresent([Lenient<ToolApprovalInfo>].self, forKey: .toolApprovals)) ?? nil) ?? [])
            .compactMap(\.value)
            .filter { !$0.toolCallId.isEmpty }
    }

    /// Whether a RECONNECT snapshot shows that the send still waiting for its
    /// turn to start has started: the connection is prompting on behalf of
    /// that very prompt. A turn the agent started on its own (Grok) prompts
    /// with no user message, and another client's prompt carries another id,
    /// so neither qualifies. (The send's first attach is never asked: it
    /// precedes the prompt, so whatever turn it shows is someone else's.)
    func startsTurn(forPrompt clientMessageId: String?) -> Bool {
        guard status == .prompting, let pending = pendingUserMessageId else { return false }
        return clientMessageId == nil || pending == clientMessageId
    }
}

/// The connection's last error, carried on the snapshot (Rust
/// `SessionLastError`) so a client that attached AFTER the error still learns
/// why the turn came back empty — the live event is its only other channel, and
/// that one already fired.
struct SessionLastError: Sendable, Decodable {
    let message: String
    let code: String?
    /// See ``AcpEvent/error(message:code:details:)``. Already redacted server-side.
    let details: String?

    private enum CodingKeys: String, CodingKey { case message, code, details }
    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        message = try c.decodeIfPresent(String.self, forKey: .message) ?? ""
        code = try c.decodeIfPresent(String.self, forKey: .code)
        details = try c.decodeIfPresent(String.self, forKey: .details)
    }
}

/// In-flight assistant message carried by a snapshot (Rust `LiveMessage`).
struct LiveMessageSnapshot: Sendable, Decodable {
    let content: [LiveContentBlockSnapshot]
    /// The in-flight turn's terminal failure, in the agent's own words
    /// (`turn_error`, codeg ≥ 0.48.1). When the agent also sent it as reply
    /// text, the server has already taken that copy out of `content`.
    let turnError: String?

    private enum CodingKeys: String, CodingKey { case content, turnError }
    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        content = try c.decodeIfPresent([LiveContentBlockSnapshot].self, forKey: .content) ?? []
        turnError = try c.decodeIfPresent(String.self, forKey: .turnError)
    }

    /// `turnError`, trimmed; nil when blank.
    var failure: String? {
        let t = turnError?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        return t.isEmpty ? nil : t
    }
}

/// One ordered block of the in-flight message (Rust `LiveContentBlock`,
/// `kind`-tagged). `toolCallRef` points into `activeToolCalls` by id.
enum LiveContentBlockSnapshot: Sendable, Decodable {
    /// `parentToolUseId` carries the same sub-agent attribution the streaming
    /// events do (see ``AcpEvent/contentDelta(text:parentToolUseId:)``), so a
    /// client attaching mid-turn reconstructs the split rather than folding a
    /// sub-agent's prose into the main reply.
    case text(String, parentToolUseId: String?)
    case thinking(String, parentToolUseId: String?)
    case toolCallRef(toolCallId: String)
    case plan(entries: AnyJSON)
    case unknown

    private enum CodingKeys: String, CodingKey { case kind, text, toolCallId, parentToolUseId, entries }
    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        let parent = try c.decodeIfPresent(String.self, forKey: .parentToolUseId)
        switch try c.decodeIfPresent(String.self, forKey: .kind) ?? "" {
        case "text": self = .text(try c.decodeIfPresent(String.self, forKey: .text) ?? "", parentToolUseId: parent)
        case "thinking": self = .thinking(try c.decodeIfPresent(String.self, forKey: .text) ?? "", parentToolUseId: parent)
        case "tool_call_ref": self = .toolCallRef(toolCallId: try c.decodeIfPresent(String.self, forKey: .toolCallId) ?? "")
        case "plan": self = .plan(entries: try c.decodeIfPresent(AnyJSON.self, forKey: .entries) ?? .null)
        default: self = .unknown
        }
    }
}

/// One active tool call carried by a snapshot (Rust `ToolCallState`). `kind` /
/// `status` are bare strings; `input` / `output` are freeform JSON (`output` is
/// `{kind,...}`-tagged — text/error/json).
struct ToolCallStateSnapshot: Sendable, Decodable {
    let id: String
    let kind: String
    let label: String
    let status: String
    let input: AnyJSON?
    let output: AnyJSON?
    let content: String?
    let meta: AnyJSON?

    private enum CodingKeys: String, CodingKey { case id, kind, label, status, input, output, content, meta }
    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        id = try c.decodeIfPresent(String.self, forKey: .id) ?? ""
        kind = try c.decodeIfPresent(String.self, forKey: .kind) ?? ""
        label = try c.decodeIfPresent(String.self, forKey: .label) ?? ""
        status = try c.decodeIfPresent(String.self, forKey: .status) ?? ""
        input = try c.decodeIfPresent(AnyJSON.self, forKey: .input)
        output = try c.decodeIfPresent(AnyJSON.self, forKey: .output)
        content = try c.decodeIfPresent(String.self, forKey: .content)
        meta = try c.decodeIfPresent(AnyJSON.self, forKey: .meta)
    }

    /// Flatten the `{kind,...}`-tagged output into plain text for the live card.
    var outputText: String {
        guard let o = output?.object else { return output?.string ?? "" }
        switch o["kind"]?.string {
        case "text": return o["content"]?.string ?? ""
        case "error": return o["message"]?.string ?? ""
        case "json": return o["value"].map { $0.prettyPrinted } ?? ""
        default: return ""
        }
    }

    /// The agent's argument JSON as a preview string (matches the event path's
    /// `raw_input`, which already arrives as a string).
    var inputPreview: String? {
        guard let input, !input.isNull else { return nil }
        if case .string(let s) = input { return s }
        return input.prettyPrinted
    }
}

/// Pending permission carried by a snapshot (Rust `PendingPermissionState`).
struct PendingPermissionSnapshot: Sendable, Decodable {
    let requestId: String
    let toolCall: AnyJSON
    let options: [PermissionOption]
    /// Requests queued behind this card, kept current server-side by
    /// `permission_queue_depth` — see `AcpEvent.permissionRequest`.
    let queued: Int

    private enum CodingKeys: String, CodingKey { case requestId, toolCall, options, queued }
    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        requestId = try c.decodeIfPresent(String.self, forKey: .requestId) ?? ""
        toolCall = try c.decodeIfPresent(AnyJSON.self, forKey: .toolCall) ?? .null
        options = try c.decodeIfPresent([PermissionOption].self, forKey: .options) ?? []
        queued = max(0, ((try? c.decodeIfPresent(Int.self, forKey: .queued)) ?? nil) ?? 0)
    }
}

/// Pending question carried by a snapshot (Rust `PendingQuestionState`).
struct PendingQuestionSnapshot: Sendable, Decodable {
    let questionId: String
    let questions: [QuestionSpec]

    private enum CodingKeys: String, CodingKey { case questionId, questions }
    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        questionId = try c.decodeIfPresent(String.self, forKey: .questionId) ?? ""
        questions = try c.decodeIfPresent([QuestionSpec].self, forKey: .questions) ?? []
    }
}

/// Pending Grok plan approval carried by a snapshot (Rust
/// `PendingPlanApprovalState`), so a client attaching mid-turn recovers the
/// blocked `exit_plan_mode` card instead of watching the turn spin.
struct PendingPlanApprovalSnapshot: Sendable, Decodable {
    let approvalId: String
    let toolCallId: String
    let planMarkdown: String

    private enum CodingKeys: String, CodingKey { case approvalId, toolCallId, planMarkdown }
    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        approvalId = try c.decodeIfPresent(String.self, forKey: .approvalId) ?? ""
        toolCallId = try c.decodeIfPresent(String.self, forKey: .toolCallId) ?? ""
        planMarkdown = try c.decodeIfPresent(String.self, forKey: .planMarkdown) ?? ""
    }
}

/// A registered agent on a server (Rust `AcpAgentInfo`). The structured per-type
/// config detail round-trips most of these: `env` + `modelProviderId` via
/// `acp_update_agent_env`, and the native config files (`configJson` and the
/// per-agent `*AuthJson` / `codexConfigToml` / `hermesConfigYaml`) via
/// `acp_update_agent_config` / `acp_update_hermes_config`. Every config field is
/// optional (`decodeIfPresent`) so a partial payload — or an older server that
/// omits some — can't fail the whole list decode.
///
/// SECURITY: unlike `ModelProviderInfo` (which masks `api_key`), the agent
/// endpoints return env/config in CLEARTEXT (real tokens live in `config.env`,
/// `cline` config, the auth JSONs, etc.). These are only ever held in-memory and
/// sent straight back to the dedicated endpoints — never persisted on device.
struct AcpAgentInfo: Decodable, Identifiable, Hashable, Sendable {
    let agentType: AgentType
    let registryId: String
    let name: String
    let description: String
    let available: Bool
    /// `var` (not `let`) so the agents list model can optimistically flip an
    /// agent's enabled state for the instant row/detail toggle, reverting on a
    /// failed write. Decoding is unaffected.
    var enabled: Bool
    let sortOrder: Int
    let installedVersion: String?
    let env: [String: String]?
    let modelProviderId: Int?
    /// The bound format (`model_provider_protocol`, codeg ≥ 0.50.1; absent on
    /// older servers). Raw string, sent back verbatim.
    let modelProviderProtocol: String?
    /// The agent's own model value for the bound provider
    /// (`model_provider_model`, codeg ≥ 0.50.1) — Claude's slot JSON, Codex's
    /// model config, else a model id. Raw string, sent back verbatim: a V2
    /// server treats a binding sent without it as "no model".
    let modelProviderModel: String?

    // MARK: Identity (codeg ≥0.22.0 — custom ACP agents)
    /// Display icon for a user-registered agent, normally an inlined
    /// `data:image/…;base64,…` URL. Always nil for built-ins, whose marks ship
    /// as compiled vector assets. Decoded by ``CustomAgentRegistry``.
    let iconUrl: String?
    /// Where a custom agent's definition came from (`registry` | `manual`); nil
    /// for built-ins. A manual definition's `registryVersion` is user-typed, so
    /// the version display shows only the local version for those.
    let customSource: String?
    /// Whether codeg's entry is a third-party ACP *adapter* wrapping a vendor
    /// CLI of a different name (Claude Code, Codex). Lets the surfaces with no
    /// preflight result say "the adapter isn't installed" rather than "the agent
    /// isn't". Optional (like every other field here) so an older server that
    /// omits it can't fail the list decode — read it through ``isAdapter``.
    let isAcpAdapter: Bool?
    /// Whether the agent has a codeg-known skill store — every built-in, plus
    /// custom agents that declared one. Gates the skills matrices. Read it
    /// through ``supportsSkills``, which defaults it TRUE: an older server has
    /// no such field and every agent it knows of is a skill-capable built-in.
    let skillsCapable: Bool?

    /// See ``isAcpAdapter``. Absent → not an adapter.
    var isAdapter: Bool { isAcpAdapter ?? false }
    /// See ``skillsCapable``. Absent → assume capable (pre-0.22.0 server).
    var supportsSkills: Bool { skillsCapable ?? true }

    // MARK: Version / distribution (drives the install/upgrade/uninstall row)
    /// Latest version the registry knows of (npm / GitHub releases). `nil` when
    /// the server couldn't reach the registry.
    let registryVersion: String?
    /// `"binary" | "npx" | "uvx" | "system"`. Optional + leniently handled:
    /// absent/unknown → no managed-version row (see ``AgentVersion/check(_:uvReady:)``).
    let distributionType: String?
    /// For a `system` agent (one codeg launches but never installs): where to
    /// get it (`install_url`). Nil for every agent codeg installs.
    let installUrl: String?
    /// For a `system` agent: whether its own updater can upgrade it
    /// (`acp_update_system_agent`). Absent on an older server → no Upgrade.
    let supportsSelfUpdate: Bool?

    // MARK: Native config files (per-type; most are nil for a given agent)
    /// The agent's `config.json` as a raw JSON string (claude/gemini/openclaw use
    /// merge-on-save; opencode/cline replace; hermes' is a backend projection).
    let configJson: String?
    /// Display-only path of the on-disk config file.
    let configFilePath: String?
    /// `open_code` `~/.config/opencode/auth.json` (provider apiKeys mirror here).
    let opencodeAuthJson: String?
    /// `codex` `~/.codex/auth.json` (set by the ChatGPT OAuth flow; read-only here).
    let codexAuthJson: String?
    /// `codex` `~/.codex/config.toml` (reasoning effort / websockets / skills / fast).
    let codexConfigToml: String?
    /// `cline` secrets file — decode-only; cline keeps its apiKey inline in
    /// `configJson`, so nothing is written back here (vestigial, kept for decode
    /// compatibility).
    let clineSecretsJson: String?
    /// `hermes` raw `~/.hermes/config.yaml` (the "advanced / raw" editor source).
    let hermesConfigYaml: String?
    /// `grok` raw `~/.grok/config.toml` (the Advanced escape-hatch editor source).
    let grokConfigToml: String?
    /// `grok` parsed scalar settings (permission mode / reasoning effort) backing
    /// the structured controls — derived server-side from `grokConfigToml`.
    let grokSettings: GrokSettings?
    /// `cursor` raw `~/.cursor/cli-config.json` (the Advanced escape-hatch editor
    /// source). Shared with the Cursor CLI's own `/config` UI.
    let cursorCliConfigJson: String?
    /// `cursor` parsed scalar settings (sandbox mode / permission rules) backing
    /// the structured controls — derived server-side from `cursorCliConfigJson`.
    let cursorSettings: CursorSettings?

    var id: String { registryId }
}

/// Parsed scalar keys from `~/.grok/config.toml` backing the Grok panel's
/// structured controls (`nil` = the key is absent). Serialized snake_case by the
/// backend (`default_reasoning_effort` / `permission_mode`), so the shared
/// `.convertFromSnakeCase` decoder maps them to these camelCase props.
struct GrokSettings: Decodable, Hashable, Sendable {
    let defaultReasoningEffort: String?
    let permissionMode: String?
}

/// The subset of `~/.cursor/cli-config.json` codeg manages, projected by the
/// backend (`sandbox_mode` / `permissions_allow` / `permissions_deny` → camelCase
/// here via the shared decoder). Everything else in the file is preserved
/// verbatim on write, so this is a view, not the whole document. The rule lists
/// default to empty rather than failing when the key is absent.
struct CursorSettings: Decodable, Hashable, Sendable {
    let sandboxMode: String?
    let permissionsAllow: [String]
    let permissionsDeny: [String]

    private enum CodingKeys: String, CodingKey { case sandboxMode, permissionsAllow, permissionsDeny }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        sandboxMode = try c.decodeIfPresent(String.self, forKey: .sandboxMode)
        permissionsAllow = try c.decodeIfPresent([String].self, forKey: .permissionsAllow) ?? []
        permissionsDeny = try c.decodeIfPresent([String].self, forKey: .permissionsDeny) ?? []
    }
}
