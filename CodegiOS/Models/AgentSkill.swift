import Foundation

/// Per-agent skill files (CLAUDE.md / SKILL.md), at global or project scope.
/// Mirrors the server's agent-skill types. Scope/layout are string enum *values*
/// (unaffected by the snake_case key decoder), so raw values match directly.

enum AgentSkillScope: String, Codable, Hashable, Sendable {
    case global
    case project
}

enum AgentSkillLayout: String, Codable, Hashable, Sendable {
    case markdownFile = "markdown_file"
    case skillDirectory = "skill_directory"
}

struct AgentSkillItem: Decodable, Identifiable, Hashable, Sendable {
    let id: String
    let name: String
    let scope: AgentSkillScope
    let layout: AgentSkillLayout
    let path: String
    let description: String?
    let readOnly: Bool
    /// Where the entry's link points, when it is one (codeg ≥ 0.46).
    let linkTarget: String?
    /// Whose skill it is (codeg ≥ 0.46): `pack` | `harness` | `custom` |
    /// `agent` | `linked_elsewhere` | `broken`. Raw, so a newer value reads as
    /// itself (and conservatively read-only) instead of failing the list.
    let owner: String?
    /// The skill pack, when `owner` is `pack`.
    let pack: String?
    /// A copy Codeg made where it couldn't link (Windows).
    let codegCopy: Bool
    /// The Harness plugin it belongs to (codeg ≥ 0.48).
    let plugin: String?

    private enum CodingKeys: String, CodingKey {
        case id, name, scope, layout, path, description, readOnly, linkTarget, owner, pack, codegCopy, plugin
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        id = try c.decode(String.self, forKey: .id)
        name = try c.decodeIfPresent(String.self, forKey: .name) ?? ""
        scope = try c.decode(AgentSkillScope.self, forKey: .scope)
        layout = try c.decode(AgentSkillLayout.self, forKey: .layout)
        path = try c.decodeIfPresent(String.self, forKey: .path) ?? ""
        description = try c.decodeIfPresent(String.self, forKey: .description)
        readOnly = try c.decodeIfPresent(Bool.self, forKey: .readOnly) ?? false
        linkTarget = try c.decodeIfPresent(String.self, forKey: .linkTarget)
        owner = try c.decodeIfPresent(String.self, forKey: .owner)
        pack = try c.decodeIfPresent(String.self, forKey: .pack)
        codegCopy = try c.decodeIfPresent(Bool.self, forKey: .codegCopy) ?? false
        plugin = try c.decodeIfPresent(String.self, forKey: .plugin)
    }

    /// Whether this app may edit it. By `owner` when the server says (the
    /// server never sets `read_only` on a pack / Harness / Custom skill — its
    /// copy lives in Codeg's store and is edited there), else by `read_only`
    /// (desktop `agent-view.tsx`).
    var isEditable: Bool {
        if plugin != nil { return false }
        guard let owner else { return !readOnly }
        switch owner {
        case "agent", "linked_elsewhere": return !readOnly
        default: return false
        }
    }

    /// Whether this app may delete it. An agent's own skill unless read-only;
    /// a link to elsewhere (only the link goes); a skill Codeg linked in from
    /// its store only at project scope (that removes the link); a plugin's,
    /// a broken or an unknown owner's — never.
    var isDeletable: Bool {
        if plugin != nil { return false }
        guard let owner else { return !readOnly }
        switch owner {
        case "agent": return !readOnly
        case "linked_elsewhere": return true
        case "custom", "pack", "harness": return scope == .project
        default: return false
        }
    }

    /// A short note on where a skill this app doesn't edit comes from.
    var ownerNote: String? {
        if let plugin { return String(localized: "Harness plugin · \(plugin)") }
        switch owner {
        case "pack": return pack.map { String(localized: "Skill pack · \($0)") } ?? String(localized: "Skill pack")
        case "harness": return String(localized: "From SRN Harness")
        case "custom": return String(localized: "Custom")
        case "linked_elsewhere": return String(localized: "Linked elsewhere")
        case "broken": return String(localized: "Broken link")
        default: return nil
        }
    }
}

/// What deleting a skill does — or, for a preflight, would do (codeg ≥ 0.46,
/// snake_case). `ack` is present iff `sharedWith` isn't empty: the
/// acknowledgement of exactly these effects, sent back with the real delete.
struct SkillDeletePlan: Decodable, Hashable, Sendable {
    let deleted: Bool
    let path: String
    /// `folder` | `file` | `link` | `broken_link`.
    let kind: String
    /// The OTHER agents that read the same folder, and lose the skill too.
    let sharedWith: [AgentType]
    let ack: String?

    private enum CodingKeys: String, CodingKey { case deleted, path, kind, sharedWith, ack }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        deleted = try c.decodeIfPresent(Bool.self, forKey: .deleted) ?? false
        path = try c.decodeIfPresent(String.self, forKey: .path) ?? ""
        kind = try c.decodeIfPresent(String.self, forKey: .kind) ?? ""
        sharedWith = try c.decodeIfPresent([AgentType].self, forKey: .sharedWith) ?? []
        ack = try c.decodeIfPresent(String.self, forKey: .ack)
    }

    init(deleted: Bool = false, path: String, kind: String, sharedWith: [AgentType] = [], ack: String? = nil) {
        self.deleted = deleted
        self.path = path
        self.kind = kind
        self.sharedWith = sharedWith
        self.ack = ack
    }

    var isLink: Bool { kind == "link" || kind == "broken_link" }

    /// Whether `other` (a second preflight) describes the same delete: the
    /// same entry, the same kind, the same agents losing it, the same ack.
    func describesSameDelete(as other: SkillDeletePlan) -> Bool {
        path == other.path && kind == other.kind && sharedWith == other.sharedWith && ack == other.ack
    }
}

struct AgentSkillLocation: Decodable, Hashable, Sendable {
    let scope: AgentSkillScope
    let path: String
    let exists: Bool
}

struct AgentSkillsListResult: Decodable, Sendable {
    let supported: Bool
    let message: String?
    let locations: [AgentSkillLocation]
    let skills: [AgentSkillItem]
}

struct AgentSkillContent: Decodable, Sendable {
    let skill: AgentSkillItem
    let content: String
}
