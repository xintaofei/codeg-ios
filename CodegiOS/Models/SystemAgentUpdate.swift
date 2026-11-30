import Foundation

/// The version row of an agent codeg launches but never installs
/// (`distribution_type: "system"` — Antigravity's `agy`, Kiro CLI, …): whether
/// the user's install was found ON THE SERVER, and whether its own updater can
/// upgrade it (desktop `buildVersionCheck`, system branch).
enum SystemAgentStatus: Equatable, Sendable {
    /// Found; `version` is what `--version` printed (nil when it printed
    /// nothing readable). `upgradable` = `supports_self_update`.
    case installed(version: String?, upgradable: Bool)
    /// Not on the server's PATH; `installUrl` is where to get it.
    case missing(installUrl: String?)
}

extension AgentVersion {
    /// The preflight's call on whether a system agent is installed: its
    /// `system_cli` check resolves the very binary a launch would run. Nil
    /// before a preflight has answered (or when it has no such check).
    static func systemCliFound(_ preflight: PreflightResult?) -> Bool? {
        preflight?.checks.first { $0.checkId == "system_cli" }.map(\.isOK)
    }

    /// The status of a `system` agent, or nil for any other distribution.
    /// Found = the preflight says so; without a preflight answer yet, a known
    /// version is the evidence there is (the version alone can lag either
    /// way: empty right after an update, kept after an uninstall).
    static func systemStatus(_ agent: AcpAgentInfo, systemCliFound: Bool?) -> SystemAgentStatus? {
        guard agent.distributionType == "system" else { return nil }
        let installed = agent.installedVersion.flatMap { $0.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? nil : $0 }
        if systemCliFound ?? (installed != nil) {
            return .installed(version: installed, upgradable: agent.supportsSelfUpdate ?? false)
        }
        let url = agent.installUrl.flatMap { $0.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? nil : $0 }
        return .missing(installUrl: url)
    }
}

/// One `app://agent-install` frame (server `AgentInstallEvent`, snake_case
/// fields): the progress of the install / update that carries `taskId`.
struct AgentInstallEvent: Equatable, Sendable {
    static let channel = "app://agent-install"

    enum Kind: Equatable, Sendable {
        case started, log, completed, failed
        case other(String)

        init(wire: String) {
            switch wire {
            case "started": self = .started
            case "log": self = .log
            case "completed": self = .completed
            case "failed": self = .failed
            default: self = .other(wire)
            }
        }
    }

    let taskId: String
    let kind: Kind
    let payload: String

    /// Read a frame's payload; nil when it isn't one.
    init?(_ payload: JSONValue) {
        guard case .object(let object) = payload,
              case .string(let taskId)? = object["task_id"],
              case .string(let kind)? = object["kind"] else { return nil }
        self.taskId = taskId
        self.kind = Kind(wire: kind)
        if case .string(let text)? = object["payload"] { self.payload = text } else { self.payload = "" }
    }

    init(taskId: String, kind: Kind, payload: String) {
        self.taskId = taskId
        self.kind = kind
        self.payload = payload
    }
}

/// An upgrade through a system agent's own updater, as the agents page shows
/// it: the log streamed so far and, once the server answers, how it ended.
/// Kept by the page's model (not the detail view), so it survives the detail
/// being rebuilt or left and reopened.
struct SystemUpdateProgress: Equatable, Sendable {
    enum State: Equatable, Sendable {
        case running
        /// `version` the server read after the update; `previous` the one before.
        case succeeded(version: String?, previous: String?)
        case failed(String)
    }

    /// The most log lines kept (the tail).
    static let maxLines = 200

    let taskId: String
    /// The server it runs on — shown only while that is still the selected one.
    let snapshot: CapabilitySnapshot?
    var lines: [String] = []
    var state: State = .running

    var isRunning: Bool { state == .running }

    /// Fold in a frame for this task (others are ignored).
    mutating func apply(_ event: AgentInstallEvent) {
        guard event.taskId == taskId else { return }
        switch event.kind {
        case .log:
            for line in event.payload.split(omittingEmptySubsequences: false, whereSeparator: \.isNewline) {
                lines.append(String(line))
            }
            if lines.count > Self.maxLines { lines.removeFirst(lines.count - Self.maxLines) }
        case .started, .completed, .failed, .other:
            // The HTTP answer decides how it ended; these only frame the log.
            break
        }
    }
}
