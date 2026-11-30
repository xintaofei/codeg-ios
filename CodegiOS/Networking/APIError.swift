import Foundation

/// Typed errors surfaced by `CodegClient`.
enum APIError: LocalizedError, Sendable {
    case invalidURL
    case unauthorized
    case turnInProgress
    /// A non-2xx answer carrying (or not) the server's error envelope
    /// `{code, message, detail?, i18n_key?, i18n_params?}` (Rust
    /// `AppCommandError`). `detail` is where a `database_error` keeps its real
    /// cause (every work-task refusal is one); `reason` / `reasonDetail` are
    /// `i18n_params.code` / `.detail` — the stable codes skills and the MCP
    /// engine refuse with (`id_taken`, `acknowledgement_required`, …), finer
    /// than the coarse top-level `code`.
    case server(
        status: Int,
        code: String?,
        message: String,
        detail: String? = nil,
        reason: String? = nil,
        reasonDetail: String? = nil
    )
    case transport(String)
    case decoding(String)
    /// A live agent connection vanished server-side (a WS attach returned
    /// `detached { reason: "connection_gone" }`). Like an HTTP stale connection,
    /// the right recovery is a fresh `acp_connect` + retry.
    case streamGone

    var errorDescription: String? {
        switch self {
        case .invalidURL:
            return "The server address is not a valid URL."
        case .unauthorized:
            return "Authentication failed. Check the server token."
        case .turnInProgress:
            return "A turn is already running on this session."
        case .server(let status, let code, let message, let detail, _, _):
            if let known = ServerErrorText.localized(self) { return known }
            // Like the desktop's `toErrorMessage`: the `detail` (where a
            // `database_error` keeps its real cause) before the generic message.
            let text = ServerErrorText.displayDetail(detail) ?? message
            if let code { return "\(text) (\(code), HTTP \(status))" }
            return "\(text) (HTTP \(status))"
        case .transport(let detail):
            return "Network error: \(detail)"
        case .decoding(let detail):
            return "Could not read the server response: \(detail)"
        case .streamGone:
            return "The agent connection is no longer available."
        }
    }

    // MARK: - Envelope accessors

    /// HTTP status of a `.server` error (nil for every other case).
    var serverStatus: Int? {
        if case .server(let status, _, _, _, _, _) = self { return status }
        return nil
    }

    /// The envelope's top-level `code` — a coarse class (`invalid_input`,
    /// `already_exists`, `database_error`, …).
    var serverCode: String? {
        if case .server(_, let code, _, _, _, _) = self { return code }
        return nil
    }

    /// The envelope's English `message` (or the HTTP reason phrase without one).
    var serverMessage: String? {
        if case .server(_, _, let message, _, _, _) = self { return message }
        return nil
    }

    /// The envelope's `detail`, verbatim (prefixes like `validation error: ` kept).
    var serverDetail: String? {
        if case .server(_, _, _, let detail, _, _) = self { return detail }
        return nil
    }

    /// `i18n_params.code` — the stable refusal code (`id_taken`, …).
    var reason: String? {
        if case .server(_, _, _, _, let reason, _) = self { return reason }
        return nil
    }

    /// `i18n_params.detail` — what the refusal is about (a path, a name, …).
    var reasonDetail: String? {
        if case .server(_, _, _, _, _, let reasonDetail) = self { return reasonDetail }
        return nil
    }

    // MARK: - Classification

    /// The folder isn't a git repository — the server's git endpoints guard with
    /// `ensure_git_repo`, returning HTTP 422 `not_a_git_repository`. Lets the
    /// Changes/Commits views show a calm "not a repo" state instead of an error.
    var isNotAGitRepository: Bool {
        serverCode == "not_a_git_repository"
    }

    /// The route doesn't exist on this server: codeg's own fallback
    /// (`router.rs` `api_not_found`) answers HTTP 501 with code
    /// `not_implemented`. BOTH are required — a reverse proxy's or gateway's
    /// bare 501 is an ordinary failure, and a `not_implemented` code under any
    /// other status isn't the router's verdict — so nothing downgrades a
    /// feature on the strength of someone else's 501.
    var isNotImplemented: Bool {
        serverStatus == 501 && serverCode == "not_implemented"
    }

    /// The agent declined an edited message's rewind (codeg 0.49): nothing
    /// changed and nothing was sent. The server says so only in its message —
    /// `edited message refused: <reason>` under `invalid_input` (desktop
    /// `rewind-refused.ts`) — and the reason (`busy`, `backgroundWork`,
    /// `beforeCompaction`, `clearedContext`, `unavailable`, …) is read back out
    /// of it. Nil for every other failure.
    var rewindRefusedReason: String? {
        guard case .server(_, _, let message, _, _, _) = self else { return nil }
        return Self.rewindRefusedReason(in: message)
    }

    static func rewindRefusedReason(in message: String) -> String? {
        guard let range = message.range(of: "edited message refused: ") else { return nil }
        let reason = message[range.upperBound...].prefix { $0.isASCII && ($0.isLetter || $0 == "_") }
        return reason.isEmpty ? nil : String(reason)
    }

    /// A remote git operation (push/pull/fetch) failed to authenticate — the
    /// server returns `authentication_failed`, or git's own message leaks through.
    /// Mirrors the web `isAuthError` so the credential-retry flow can decide to
    /// prompt for a token/credentials and retry.
    var isAuthFailure: Bool {
        switch self {
        case .unauthorized:
            // Server-token auth, not a git remote — never trigger the git prompt.
            return false
        case .server(_, let code, let message, _, _, _):
            if code == "authentication_failed" { return true }
            let lower = message.lowercased()
            return lower.contains("authentication failed")
                || lower.contains("could not read username")
                || lower.contains("could not read password")
                || lower.contains("logon failed")
        default:
            return false
        }
    }

    /// True for conditions where a fresh `acp_connect` + retry is the right fix.
    var isStaleConnection: Bool {
        switch self {
        case .streamGone:
            return true
        case .server(let status, let code, _, _, _, _):
            return status == 404 || code == "connection_not_found" || code == "unknown_connection"
        default:
            return false
        }
    }

    /// Transient failures worth a brief, silent retry before alarming the user: a
    /// dropped/timed-out transport, or a 5xx (the server hiccuped). Auth (401),
    /// other 4xx (turn-in-progress, not-a-repo, …), and decoding errors are
    /// deterministic — retrying only delays the inevitable, so they fail fast.
    /// So is a 501 (with or without codeg's envelope): the route isn't there,
    /// and asking again won't put it there.
    var isTransient: Bool {
        switch self {
        case .transport:
            return true
        case .server(let status, _, _, _, _, _):
            return status >= 500 && status != 501
        default:
            return false
        }
    }

    // MARK: - From a response

    /// A 422 without codeg's envelope is axum refusing a body it couldn't
    /// deserialize, in plain text (`… missing field `input` …`). Keep that
    /// text as the detail — it is the whole reason, and what tells a provider
    /// write sent in the other shape (`ProviderShapeMismatch`). Any other
    /// envelope-less body (a proxy's HTML page) stays out of the message.
    private static func plainTextDetail(status: Int, body: Data?) -> String? {
        guard status == 422, let body, !body.isEmpty else { return nil }
        let text = String(decoding: body.prefix(2000), as: UTF8.self)
            .trimmingCharacters(in: .whitespacesAndNewlines)
        return text.isEmpty ? nil : text
    }

    /// The error for a non-2xx response: 401 → `.unauthorized`; the server's
    /// `turn_in_progress` (or a 409 that isn't `already_exists` — a tag or skill
    /// name taken in its scope keeps the server's own words) → `.turnInProgress`;
    /// everything else → `.server` with the envelope's fields, when it has one.
    static func from(status: Int, body: Data) -> APIError {
        if status == 401 { return .unauthorized }
        let parsed = ServerError.parse(body)
        if (status == 409 && parsed?.code != "already_exists") || parsed?.code == "turn_in_progress" {
            return .turnInProgress
        }
        return .server(
            status: status,
            code: parsed?.code,
            message: parsed?.message ?? HTTPURLResponse.localizedString(forStatusCode: status),
            detail: parsed?.detail ?? plainTextDetail(status: status, body: parsed == nil ? body : nil),
            reason: parsed?.reason,
            reasonDetail: parsed?.reasonDetail
        )
    }
}

/// Run a network read up to `attempts` times, retrying ONLY transient failures
/// (see ``APIError/isTransient``) with a short exponential backoff. Most of the
/// "network error" banners users hit are a single momentary blip — Wi-Fi waking,
/// one dropped packet, a brief AP roam — that a sub-second retry rides out
/// invisibly. Non-transient errors and task cancellation propagate immediately,
/// so a real auth/decoding failure (or a disappearing view) isn't delayed.
func withNetworkRetry<T>(
    attempts: Int = 2,
    _ operation: () async throws -> T
) async throws -> T {
    var attempt = 0
    while true {
        attempt += 1
        try Task.checkCancellation()
        do {
            return try await operation()
        } catch let error as APIError where error.isTransient && attempt < attempts {
            // 0.4s, 0.8s, … — long enough to clear a transient drop, short enough
            // to stay below notice. Cancellation aborts the wait promptly.
            try await Task.sleep(for: .milliseconds(400 * (1 << (attempt - 1))))
        }
    }
}
