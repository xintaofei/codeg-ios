import Foundation

// The MCP engine's wire (codeg ≥ 0.46, `commands/mcp_engine/model.rs`,
// `web/handlers/mcp.rs`): `mcp_inventory`, `mcp_apply`, `mcp_parse_snippet`.
// Every field is snake_case both ways (no `rename_all`), so responses go
// through `CodegJSON.decoder`; the maps that must come back verbatim — env,
// headers, an entry's `extra` — are `[String: …]` dictionaries, whose keys a
// key strategy never touches (pinned by `CodecConventionTests` and
// `McpEngineWireTests`). Every enum-like value (status, outcome, effect, code,
// transport, format, delivery) is kept as its raw string: a newer server's
// value is shown as it is and never mistaken for a known one.

// MARK: - Issues

/// A coded remark about a file or an entry (Rust `McpIssue`).
struct McpIssue: Decodable, Hashable, Sendable {
    let code: String
    var field: String? = nil
    var detail: String? = nil
}

/// A coded remark about an operation (Rust `McpOpIssue`).
struct McpOpIssue: Decodable, Hashable, Sendable {
    let code: String
    var opIndex: Int? = nil
    var key: String? = nil
    var field: String? = nil
    var detail: String? = nil

    var asIssue: McpIssue { McpIssue(code: code, field: field, detail: detail) }
}

// MARK: - Definitions

/// A server as every agent understands it (Rust `McpDefinition`, tagged by
/// `type`): how to start it, or where it is. Empty `args` / `env` /
/// `headers` are left off the wire, as the server writes them.
enum McpDefinition: Codable, Hashable, Sendable {
    case stdio(command: String, args: [String], env: [String: String])
    case http(url: String, headers: [String: String])
    case sse(url: String, headers: [String: String])

    var transport: String {
        switch self {
        case .stdio: "stdio"
        case .http: "http"
        case .sse: "sse"
        }
    }

    private enum CodingKeys: String, CodingKey { case type, command, args, env, url, headers }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        switch try c.decode(String.self, forKey: .type) {
        case "stdio":
            self = .stdio(command: try c.decode(String.self, forKey: .command),
                          args: try c.decodeIfPresent([String].self, forKey: .args) ?? [],
                          env: try c.decodeIfPresent([String: String].self, forKey: .env) ?? [:])
        case "http":
            self = .http(url: try c.decode(String.self, forKey: .url),
                         headers: try c.decodeIfPresent([String: String].self, forKey: .headers) ?? [:])
        case "sse":
            self = .sse(url: try c.decode(String.self, forKey: .url),
                        headers: try c.decodeIfPresent([String: String].self, forKey: .headers) ?? [:])
        case let other:
            throw DecodingError.dataCorruptedError(forKey: .type, in: c, debugDescription: "Unknown MCP transport \(other)")
        }
    }

    func encode(to encoder: Encoder) throws {
        var c = encoder.container(keyedBy: CodingKeys.self)
        try c.encode(transport, forKey: .type)
        switch self {
        case .stdio(let command, let args, let env):
            try c.encode(command, forKey: .command)
            if !args.isEmpty { try c.encode(args, forKey: .args) }
            if !env.isEmpty { try c.encode(env, forKey: .env) }
        case .http(let url, let headers), .sse(let url, let headers):
            try c.encode(url, forKey: .url)
            if !headers.isEmpty { try c.encode(headers, forKey: .headers) }
        }
    }

    /// Pretty JSON for the editor, keys sorted (plain text — the editor is
    /// where secrets are shown, plan U6).
    var prettyJSON: String {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]
        guard let data = try? encoder.encode(self) else { return "{}" }
        return String(decoding: data, as: UTF8.self)
    }
}

/// Decodes to nil instead of failing — a definition in a shape this build
/// doesn't know reads as "not a server Codeg can describe", never as a
/// broken inventory.
private struct LenientDefinition: Decodable {
    let value: McpDefinition?
    init(from decoder: Decoder) throws { value = try? McpDefinition(from: decoder) }
}

// MARK: - Inventory

/// A second file kept in step with an agent's servers (Claude Code's and
/// CodeBuddy's `settings.json`, role `plugin_gate`). With a `reason`, the
/// agent's servers can be switched but not added, removed or renamed.
struct McpRelatedFile: Decodable, Hashable, Sendable {
    let role: String
    let path: String
    var reason: McpIssue? = nil
}

struct McpConfigFile: Decodable, Hashable, Sendable {
    let path: String
    /// `json` / `jsonc` / `toml` / `yaml`.
    let format: String
    /// `ok` / `missing` / `unreadable` / `read_only`.
    let status: String
    let reason: McpIssue?
    /// SHA-256 of the file's bytes, `"missing"`, or nil when unreadable —
    /// handed back to `mcp_apply` as it is.
    let basis: String?
    let symlink: Bool
    let commentsLostOnWrite: Bool
    let related: [McpRelatedFile]

    private enum CodingKeys: String, CodingKey {
        case path, format, status, reason, basis, symlink, commentsLostOnWrite, related
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        path = try c.decodeIfPresent(String.self, forKey: .path) ?? ""
        format = try c.decodeIfPresent(String.self, forKey: .format) ?? ""
        status = try c.decodeIfPresent(String.self, forKey: .status) ?? ""
        reason = try c.decodeIfPresent(McpIssue.self, forKey: .reason)
        basis = try c.decodeIfPresent(String.self, forKey: .basis)
        symlink = try c.decodeIfPresent(Bool.self, forKey: .symlink) ?? false
        commentsLostOnWrite = try c.decodeIfPresent(Bool.self, forKey: .commentsLostOnWrite) ?? false
        related = try c.decodeIfPresent([McpRelatedFile].self, forKey: .related) ?? []
    }

    init(path: String, format: String = "json", status: String = "ok", reason: McpIssue? = nil,
         basis: String? = "b", symlink: Bool = false, commentsLostOnWrite: Bool = false,
         related: [McpRelatedFile] = []) {
        self.path = path
        self.format = format
        self.status = status
        self.reason = reason
        self.basis = basis
        self.symlink = symlink
        self.commentsLostOnWrite = commentsLostOnWrite
        self.related = related
    }
}

/// What a `codeg_session` agent's last session said it connects to.
struct McpSessionCapabilities: Decodable, Hashable, Sendable {
    let http: Bool
    let sse: Bool
    /// RFC 3339, kept as text (display only).
    let recordedAt: String
}

/// One agent's entry under a key (Rust `McpEntry`).
struct McpEntry: Decodable, Hashable, Sendable {
    let key: String
    /// Nil when the entry is not a server Codeg can describe (`problems`).
    let definition: McpDefinition?
    /// The agent's own fields on the entry, as written: shown, kept by the
    /// server on every write, never sent back or copied to another agent.
    let extra: [String: JSONValue]
    let enabled: Bool
    let fingerprint: String?
    let readOnly: Bool
    let reserved: Bool
    let legacy: Bool
    let problems: [McpIssue]

    private enum CodingKeys: String, CodingKey {
        case key, definition, extra, enabled, fingerprint, readOnly, reserved, legacy, problems
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        key = try c.decode(String.self, forKey: .key)
        definition = (try c.decodeIfPresent(LenientDefinition.self, forKey: .definition))?.value
        extra = try c.decodeIfPresent([String: JSONValue].self, forKey: .extra) ?? [:]
        enabled = try c.decodeIfPresent(Bool.self, forKey: .enabled) ?? true
        fingerprint = definition == nil ? nil : try c.decodeIfPresent(String.self, forKey: .fingerprint)
        readOnly = try c.decodeIfPresent(Bool.self, forKey: .readOnly) ?? false
        reserved = try c.decodeIfPresent(Bool.self, forKey: .reserved) ?? false
        legacy = try c.decodeIfPresent(Bool.self, forKey: .legacy) ?? false
        problems = try c.decodeIfPresent([McpIssue].self, forKey: .problems) ?? []
    }

    init(key: String, definition: McpDefinition?, extra: [String: JSONValue] = [:], enabled: Bool = true,
         fingerprint: String? = nil, readOnly: Bool = false, reserved: Bool = false, legacy: Bool = false,
         problems: [McpIssue] = []) {
        self.key = key
        self.definition = definition
        self.extra = extra
        self.enabled = enabled
        self.fingerprint = fingerprint ?? definition.map { "fp:\($0.prettyJSON)" }
        self.readOnly = readOnly
        self.reserved = reserved
        self.legacy = legacy
        self.problems = problems
    }
}

/// One agent's MCP configuration (Rust `McpAgentInventory`). Agents are
/// never merged: one row per agent, in the server's order.
struct McpAgentInventory: Decodable, Hashable, Sendable {
    let agent: McpAppType
    /// Nil when codeg couldn't tell.
    let installed: Bool?
    let config: McpConfigFile
    /// `mcp_apply` accepts operations for it right now.
    let writable: Bool
    /// The transports its config can hold (`stdio` / `http` / `sse`).
    let transports: [String]
    /// `agent_file` / `codeg_session`.
    let delivery: String
    /// It has its own on/off flag (`set_enabled`); without one, off = remove.
    let canDisable: Bool
    let codegMcp: Bool
    let sessionCapabilities: McpSessionCapabilities?
    let entries: [McpEntry]

    private enum CodingKeys: String, CodingKey {
        case agent, installed, config, writable, transports, delivery, canDisable, codegMcp, sessionCapabilities, entries
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        agent = try c.decode(McpAppType.self, forKey: .agent)
        installed = try c.decodeIfPresent(Bool.self, forKey: .installed)
        config = try c.decode(McpConfigFile.self, forKey: .config)
        writable = try c.decodeIfPresent(Bool.self, forKey: .writable) ?? false
        transports = try c.decodeIfPresent([String].self, forKey: .transports) ?? []
        delivery = try c.decodeIfPresent(String.self, forKey: .delivery) ?? ""
        canDisable = try c.decodeIfPresent(Bool.self, forKey: .canDisable) ?? false
        codegMcp = try c.decodeIfPresent(Bool.self, forKey: .codegMcp) ?? false
        sessionCapabilities = try? c.decodeIfPresent(McpSessionCapabilities.self, forKey: .sessionCapabilities)
        entries = try c.decodeIfPresent([McpEntry].self, forKey: .entries) ?? []
    }

    init(agent: McpAppType, installed: Bool? = true, config: McpConfigFile, writable: Bool = true,
         transports: [String] = ["stdio", "http", "sse"], delivery: String = "agent_file", canDisable: Bool = false,
         codegMcp: Bool = true, sessionCapabilities: McpSessionCapabilities? = nil, entries: [McpEntry] = []) {
        self.agent = agent
        self.installed = installed
        self.config = config
        self.writable = writable
        self.transports = transports
        self.delivery = delivery
        self.canDisable = canDisable
        self.codegMcp = codegMcp
        self.sessionCapabilities = sessionCapabilities
        self.entries = entries
    }
}

/// `mcp_inventory`.
struct McpInventory: Decodable, Hashable, Sendable {
    let agents: [McpAgentInventory]
    let reservedKeys: [String]
    /// The rule for NEW names only; names already on disk are listed and
    /// edited as they are.
    let keyPattern: String

    private enum CodingKeys: String, CodingKey { case agents, reservedKeys, keyPattern }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        agents = try c.decodeIfPresent([McpAgentInventory].self, forKey: .agents) ?? []
        reservedKeys = try c.decodeIfPresent([String].self, forKey: .reservedKeys) ?? []
        keyPattern = try c.decodeIfPresent(String.self, forKey: .keyPattern) ?? ""
    }

    init(agents: [McpAgentInventory], reservedKeys: [String] = ["codeg-mcp"], keyPattern: String = McpKeyRules.defaultPattern) {
        self.agents = agents
        self.reservedKeys = reservedKeys
        self.keyPattern = keyPattern
    }
}

// MARK: - mcp_apply

/// One thing to do to one agent's entry (Rust `McpOp`): `agent`, `key` and
/// the `action` tag side by side, plus the action's own field — written out
/// by hand, snake_case (`new_key`), since the request encoder converts nothing.
struct McpOp: Encodable, Hashable, Sendable {
    enum Action: Hashable, Sendable {
        /// A new entry, or a new definition for the one there (its other
        /// fields stay).
        case set(McpDefinition)
        case remove
        case setEnabled(Bool)
        case rename(newKey: String)
    }

    let agent: McpAppType
    let key: String
    let action: Action

    private enum CodingKeys: String, CodingKey {
        case agent, key, action, definition, enabled
        case newKey = "new_key"
    }

    func encode(to encoder: Encoder) throws {
        var c = encoder.container(keyedBy: CodingKeys.self)
        try c.encode(agent, forKey: .agent)
        try c.encode(key, forKey: .key)
        switch action {
        case .set(let definition):
            try c.encode("set", forKey: .action)
            try c.encode(definition, forKey: .definition)
        case .remove:
            try c.encode("remove", forKey: .action)
        case .setEnabled(let enabled):
            try c.encode("set_enabled", forKey: .action)
            try c.encode(enabled, forKey: .enabled)
        case .rename(let newKey):
            try c.encode("rename", forKey: .action)
            try c.encode(newKey, forKey: .newKey)
        }
    }
}

/// `mcp_apply`'s body: per agent the `config.basis` last seen (required for
/// every agent an op names, except in a preflight), the ops, and whether
/// this is a preflight (checks everything, writes nothing).
struct McpApplyBody: Encodable, Hashable, Sendable {
    /// Agent wire id → basis.
    let basis: [String: String]
    let ops: [McpOp]
    let preflight: Bool
}

struct McpOpResult: Decodable, Hashable, Sendable {
    let index: Int
    let key: String
    /// `created` / `updated` / `removed` / `renamed` / `enabled` / `disabled` / `unchanged`.
    let effect: String
}

/// A file an agent's ops write (or would).
struct McpFileWrite: Decodable, Hashable, Sendable {
    let path: String
    /// `servers` / `plugin_gate`.
    let role: String
    /// It doesn't exist yet.
    let creates: Bool
}

struct McpAgentResult: Decodable, Hashable, Sendable {
    let agent: McpAppType
    let path: String
    /// `ready` / `unchanged` / `written` / `invalid` / `changed_elsewhere` /
    /// `unreadable` / `read_only` / `not_written` / `write_failed` /
    /// `restored` / `restore_skipped` / `restore_failed`.
    let status: String
    let basis: String?
    let issues: [McpOpIssue]
    let warnings: [McpOpIssue]
    let ops: [McpOpResult]
    let writes: [McpFileWrite]
    /// Copies taken before writing — where to find the file as it was.
    let backupPaths: [String]

    private enum CodingKeys: String, CodingKey {
        case agent, path, status, basis, issues, warnings, ops, writes, backupPaths
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        agent = try c.decode(McpAppType.self, forKey: .agent)
        path = try c.decodeIfPresent(String.self, forKey: .path) ?? ""
        status = try c.decodeIfPresent(String.self, forKey: .status) ?? ""
        basis = try c.decodeIfPresent(String.self, forKey: .basis)
        issues = try c.decodeIfPresent([McpOpIssue].self, forKey: .issues) ?? []
        warnings = try c.decodeIfPresent([McpOpIssue].self, forKey: .warnings) ?? []
        ops = try c.decodeIfPresent([McpOpResult].self, forKey: .ops) ?? []
        writes = try c.decodeIfPresent([McpFileWrite].self, forKey: .writes) ?? []
        backupPaths = try c.decodeIfPresent([String].self, forKey: .backupPaths) ?? []
    }
}

/// `mcp_apply`'s answer. Business failures come back as 200s with an
/// `outcome`; only `ok && outcome == "applied"` is a save (`isSaved`), and
/// an outcome this build doesn't know is never read as success.
struct McpApplyResult: Decodable, Hashable, Sendable {
    /// `preflight` / `applied` / `changed_elsewhere` / `invalid` /
    /// `write_failed` / `busy`.
    let outcome: String
    let ok: Bool
    let agents: [McpAgentResult]

    var isSaved: Bool { ok && outcome == "applied" }
}

// MARK: - mcp_parse_snippet

struct McpSnippetServer: Decodable, Hashable, Sendable {
    /// Nil when the text names none.
    let key: String?
    let definition: McpDefinition?
    /// The pasted entry's other fields — never written anywhere.
    let extra: [String: JSONValue]
    let problems: [McpIssue]

    private enum CodingKeys: String, CodingKey { case key, definition, extra, problems }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        key = try c.decodeIfPresent(String.self, forKey: .key)
        definition = (try c.decodeIfPresent(LenientDefinition.self, forKey: .definition))?.value
        extra = try c.decodeIfPresent([String: JSONValue].self, forKey: .extra) ?? [:]
        problems = try c.decodeIfPresent([McpIssue].self, forKey: .problems) ?? []
    }
}

/// What a pasted text names (`mcp_parse_snippet`). It writes nothing.
struct McpSnippet: Decodable, Hashable, Sendable {
    /// `json_servers` / `json_server` / `toml_servers` / `toml_server` / `unknown`.
    let format: String
    let servers: [McpSnippetServer]
    /// Why nothing was recognised, when nothing was.
    let problems: [McpIssue]

    private enum CodingKeys: String, CodingKey { case format, servers, problems }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        format = try c.decodeIfPresent(String.self, forKey: .format) ?? "unknown"
        servers = try c.decodeIfPresent([McpSnippetServer].self, forKey: .servers) ?? []
        problems = try c.decodeIfPresent([McpIssue].self, forKey: .problems) ?? []
    }
}

/// `mcp_parse_snippet`'s body.
struct McpParseSnippetBody: Encodable, Sendable {
    let text: String
}
