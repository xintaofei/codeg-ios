import Foundation

/// Per-agent link state of a built-in expert, from the bulk
/// `experts_list_all_install_statuses` snapshot and `experts_apply_links`
/// (the per-expert `experts_get_install_status` / `_link_to_agent` /
/// `_unlink_from_agent` routes are gone since codeg 0.46). `ExpertListItem` /
/// `ExpertMetadata` live in `ComposeInserts.swift`.
///
/// NOTE: the server emits these fields in camelCase (`expertId`, `agentType`,
/// `linkPath`, …), and the `.convertFromSnakeCase` decoder leaves
/// already-camelCase keys untouched, so plain camelCase Swift fields match.

enum ExpertLinkState: Hashable, Sendable, Decodable {
    case notLinked
    case linkedToCodeg
    case linkedElsewhere
    case blockedByRealDirectory
    case broken
    /// A state a newer server added: read as "not linked", and the switch is
    /// disabled — never folded into a known state, never failing the list.
    case unknown(String)

    init(wire: String) {
        switch wire {
        case "not_linked": self = .notLinked
        case "linked_to_codeg": self = .linkedToCodeg
        case "linked_elsewhere": self = .linkedElsewhere
        case "blocked_by_real_directory": self = .blockedByRealDirectory
        case "broken": self = .broken
        default: self = .unknown(wire)
        }
    }

    init(from decoder: Decoder) throws {
        self.init(wire: try decoder.singleValueContainer().decode(String.self))
    }

    /// Whether the expert is currently linked to this agent (toggle "on" state).
    var isLinked: Bool { self == .linkedToCodeg }

    /// A state that can't be cleanly switched on from here (a foreign link, a
    /// real directory in the way, a broken link, or one this build doesn't know).
    var blocksEnabling: Bool {
        switch self {
        case .linkedElsewhere, .blockedByRealDirectory, .broken, .unknown: true
        case .notLinked, .linkedToCodeg: false
        }
    }
}

struct ExpertInstallStatus: Decodable, Hashable, Sendable {
    let expertId: String
    let agentType: AgentType
    let state: ExpertLinkState
    let linkPath: String
    let targetPath: String?
    let expectedTargetPath: String
    let copyMode: Bool

    private enum CodingKeys: String, CodingKey {
        case expertId, agentType, state, linkPath, targetPath, expectedTargetPath, copyMode
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        expertId = try c.decode(String.self, forKey: .expertId)
        agentType = try c.decode(AgentType.self, forKey: .agentType)
        state = try c.decode(ExpertLinkState.self, forKey: .state)
        linkPath = try c.decodeIfPresent(String.self, forKey: .linkPath) ?? ""
        targetPath = try c.decodeIfPresent(String.self, forKey: .targetPath)
        expectedTargetPath = try c.decodeIfPresent(String.self, forKey: .expectedTargetPath) ?? ""
        copyMode = try c.decodeIfPresent(Bool.self, forKey: .copyMode) ?? false
    }

    init(expertId: String, agentType: AgentType, state: ExpertLinkState, linkPath: String = "",
         targetPath: String? = nil, expectedTargetPath: String = "", copyMode: Bool = false) {
        self.expertId = expertId
        self.agentType = agentType
        self.state = state
        self.linkPath = linkPath
        self.targetPath = targetPath
        self.expectedTargetPath = expectedTargetPath
        self.copyMode = copyMode
    }
}

/// One op of `experts_apply_links` (camelCase both ways).
struct ExpertLinkOp: Encodable, Hashable, Sendable {
    let expertId: String
    let agentType: AgentType
    let enable: Bool
}

/// One op's outcome (`LinkOpResult`), in request order. `status` comes with a
/// successful enable; `code` is the stable refusal code (`acknowledgement_required`,
/// `name_taken`, `lock_busy`, …) and `error` the server's English sentence.
struct ExpertLinkOpResult: Decodable, Hashable, Sendable {
    let expertId: String
    let agentType: AgentType
    let ok: Bool
    let status: ExpertInstallStatus?
    let error: String?
    let code: String?

    private enum CodingKeys: String, CodingKey { case expertId, agentType, ok, status, error, code }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        expertId = try c.decodeIfPresent(String.self, forKey: .expertId) ?? ""
        agentType = try c.decode(AgentType.self, forKey: .agentType)
        ok = try c.decodeIfPresent(Bool.self, forKey: .ok) ?? false
        status = try c.decodeIfPresent(ExpertInstallStatus.self, forKey: .status)
        error = try c.decodeIfPresent(String.self, forKey: .error)
        code = try c.decodeIfPresent(String.self, forKey: .code)
    }
}

/// Why an expert switch didn't take, in the user's words (appendix C §C.1.1).
enum ExpertOpError: Equatable, Sendable {
    case acknowledgementRequired
    case nameTaken
    case busy
    case notInStore
    case targetOccupied
    case targetLinkedElsewhere
    case targetBroken
    case unsupported
    case pluginOwned
    /// Anything else: the server's own sentence.
    case raw(String)

    /// The error a failed op stands for; nil when it succeeded.
    static func from(_ result: ExpertLinkOpResult) -> ExpertOpError? {
        guard !result.ok else { return nil }
        switch result.code {
        case "acknowledgement_required": return .acknowledgementRequired
        case "name_taken": return .nameTaken
        case "lock_busy", "lock_held": return .busy
        case "skill_not_found": return .notInStore
        case "target_occupied": return .targetOccupied
        case "target_linked_elsewhere": return .targetLinkedElsewhere
        case "target_broken": return .targetBroken
        case "agent_unsupported": return .unsupported
        case "plugin_owned": return .pluginOwned
        default:
            let text = result.error?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            return .raw(text.isEmpty ? String(localized: "The change didn’t go through.") : text)
        }
    }

    var message: String {
        switch self {
        case .acknowledgementRequired:
            String(localized: "This agent shares its skills folder with other agents, so changing it here would change them too. Do it from Harness Engineering → Skill Packs in Codeg (desktop or web), which asks first.")
        case .nameTaken:
            String(localized: "A skill of your own in Codeg's skill store uses this name, so this expert can't be turned on. Rename that skill in Codeg to use the built-in one.")
        case .busy: String(localized: "Codeg is busy changing skills. Try again in a moment.")
        case .notInStore: String(localized: "This expert isn't in Codeg's skill store.")
        case .targetOccupied: String(localized: "A folder with this name is already in the agent's skills folder. Remove or rename it first.")
        case .targetLinkedElsewhere: String(localized: "A different link with this name is already in the agent's skills folder.")
        case .targetBroken: String(localized: "A broken link with this name is in the agent's skills folder. Repair or remove it first.")
        case .unsupported: String(localized: "This agent has no skills folder.")
        case .pluginOwned: String(localized: "A Harness plugin provides this skill; it changes with the plugin.")
        case .raw(let text): text
        }
    }
}
