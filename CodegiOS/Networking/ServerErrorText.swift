import Foundation

/// The one place a server refusal with a known meaning becomes words for the
/// user. `APIError.errorDescription` asks here first, so every screen that shows
/// `error.localizedDescription` gets these without its own mapping; a screen
/// that wants to *act* on one (re-run a preflight, drop a deleted task) tests
/// the predicates below instead of matching text itself.
///
/// The markers are the server's own, matched the way the desktop does:
/// - `PROVIDER_IN_USE:<names>` / `PROVIDER_ENDPOINT_IN_USE:<names>` — the whole
///   `message` of a 400 from deleting / re-pointing a model provider that agents
///   are bound to (`commands/model_provider.rs`).
/// - `i18n_params.code` — the skills and MCP engines' stable codes
///   (`skills/model.rs` `codes`): `acknowledgement_required`, `effects_changed`,
///   `id_taken`.
/// - `not found: work task <id>` — `DbError::NotFound`'s text, carried in the
///   `detail` of a 500 `database_error` (`db/service/work_task_service.rs`);
///   `task engine not running` — the board's engine isn't up.
/// - HTTP 501 + `not_implemented` — the router has no such route.
enum ServerErrorText {
    /// Known refusals in the user's language; nil for anything else (the caller
    /// falls back to the server's own text).
    static func localized(_ error: Error) -> String? {
        guard let api = error as? APIError, api.serverStatus != nil else { return nil }
        if api.isNotImplemented {
            return String(localized: "The server doesn't provide this endpoint. Upgrade the server to use it.")
        }
        let message = api.serverMessage ?? ""
        if let names = sentinelNames("PROVIDER_ENDPOINT_IN_USE:", in: message) {
            if names.isEmpty {
                return String(localized: "After this change an agent would have no message format it can use on this provider. Bind it to another provider in its settings first.")
            }
            return String(localized: "After this change \(names) would have no message format it can use on this provider. Bind it to another provider in its settings first.")
        }
        if let names = sentinelNames("PROVIDER_IN_USE:", in: message) {
            if names.isEmpty {
                return String(localized: "An agent is currently using this provider. Unlink it in agent settings before deleting.")
            }
            return String(localized: "\(names) is currently using this provider. Unlink it in those agents’ settings before deleting.")
        }
        switch api.reason {
        case Reason.acknowledgementRequired:
            return String(localized: "This change would also reach other agents that share a skills folder. Make it on the desktop’s Harness Engineering page (Harness Engineering › Skills or Skill Packs), which shows who is affected and asks first.")
        case Reason.effectsChanged:
            return String(localized: "What this would do changed since it was shown.")
        case Reason.idTaken:
            // `detail` is the path that holds the name (`…/skills/<id>`).
            if let taken = takenName(api.reasonDetail) {
                return String(localized: "“\(taken)” is already taken.")
            }
            return String(localized: "This name is already taken.")
        default:
            break
        }
        if isWorkTaskNotFound(api) {
            return String(localized: "This task was deleted elsewhere.")
        }
        if isWorkTaskEngineDown(api) {
            return String(localized: "The task engine isn't running on this server")
        }
        return nil
    }

    /// The stable `i18n_params.code` values this layer names.
    enum Reason {
        static let acknowledgementRequired = "acknowledgement_required"
        static let effectsChanged = "effects_changed"
        static let idTaken = "id_taken"
    }

    /// A work-task route named a task that no longer exists.
    static func isWorkTaskNotFound(_ error: Error) -> Bool {
        guard let api = error as? APIError else { return false }
        let marker = "not found: work task"
        return (api.serverDetail?.contains(marker) ?? false)
            || (api.serverMessage?.contains(marker) ?? false)
    }

    /// The server's work-task engine isn't up (`task engine not running`).
    static func isWorkTaskEngineDown(_ error: Error) -> Bool {
        guard let api = error as? APIError else { return false }
        let marker = "task engine not running"
        return (api.serverDetail?.contains(marker) ?? false)
            || (api.serverMessage?.contains(marker) ?? false)
    }

    /// `DbError`'s Display prefixes (`db/error.rs`) — the English category the
    /// user doesn't need in front of the reason itself.
    static let dbErrorPrefixes = ["validation error: ", "not found: ", "conflict: ", "database error: "]

    /// A `detail` fit to show: trimmed, without a `DbError` prefix, nil when
    /// empty.
    static func displayDetail(_ detail: String?) -> String? {
        guard var text = detail?.trimmingCharacters(in: .whitespacesAndNewlines), !text.isEmpty else {
            return nil
        }
        if let prefix = dbErrorPrefixes.first(where: { text.hasPrefix($0) }) {
            text = String(text.dropFirst(prefix.count)).trimmingCharacters(in: .whitespacesAndNewlines)
        }
        return text.isEmpty ? nil : text
    }

    /// The names after a `PREFIX:` sentinel (trimmed; empty when none), or nil
    /// when the message doesn't carry it.
    private static func sentinelNames(_ sentinel: String, in message: String) -> String? {
        guard let range = message.range(of: sentinel) else { return nil }
        return message[range.upperBound...].trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private static func takenName(_ detail: String?) -> String? {
        guard let detail = detail?.trimmingCharacters(in: .whitespacesAndNewlines), !detail.isEmpty else {
            return nil
        }
        let last = (detail as NSString).lastPathComponent
        return last.isEmpty || last == "/" ? detail : last
    }
}
