import Foundation

/// An agent as the MCP engine names it: the server's `McpAppType`, kept as its
/// wire string. A SEPARATE type from `AgentType` (the MCP set has its own
/// spellings, e.g. `kimi_code`, `deepseek`, `zcode`, `minimax_code`).
///
/// Open rather than an enum on purpose: a newer server may list an agent this
/// build doesn't know. Only ids read from the inventory are ever sent back
/// (the server rejects a whole request naming an id it doesn't know), and an
/// unknown one is shown by its id and treated as read-only (`isKnown`).
struct McpAppType: RawRepresentable, Codable, Hashable, Sendable, Identifiable {
    let rawValue: String

    init(rawValue: String) { self.rawValue = rawValue }

    init(from decoder: Decoder) throws {
        rawValue = try decoder.singleValueContainer().decode(String.self)
    }

    func encode(to encoder: Encoder) throws {
        var c = encoder.singleValueContainer()
        try c.encode(rawValue)
    }

    var id: String { rawValue }

    static let claudeCode = McpAppType(rawValue: "claude_code")
    static let codex = McpAppType(rawValue: "codex")
    static let gemini = McpAppType(rawValue: "gemini")
    static let openClaw = McpAppType(rawValue: "open_claw")
    static let openCode = McpAppType(rawValue: "open_code")
    static let cline = McpAppType(rawValue: "cline")
    static let hermes = McpAppType(rawValue: "hermes")
    static let codeBuddy = McpAppType(rawValue: "code_buddy")
    static let kimiCode = McpAppType(rawValue: "kimi_code")
    static let miniMaxCode = McpAppType(rawValue: "minimax_code")
    static let grok = McpAppType(rawValue: "grok")
    static let cursor = McpAppType(rawValue: "cursor")
    static let deepSeek = McpAppType(rawValue: "deepseek")
    static let qoder = McpAppType(rawValue: "qoder")
    static let antigravity = McpAppType(rawValue: "antigravity")
    static let kiro = McpAppType(rawValue: "kiro")
    static let zCode = McpAppType(rawValue: "zcode")
    static let trae = McpAppType(rawValue: "trae")
    static let commandCode = McpAppType(rawValue: "command_code")
    static let pi = McpAppType(rawValue: "pi")

    /// Every agent id this build knows (the server's `McpAppType`, codeg 0.50.1).
    static let known: Set<String> = [
        "claude_code", "codex", "gemini", "open_claw", "open_code", "cline", "hermes", "code_buddy",
        "kimi_code", "grok", "cursor", "deepseek", "qoder", "antigravity", "kiro", "zcode", "trae",
        "command_code", "minimax_code", "pi",
    ]

    var isKnown: Bool { Self.known.contains(rawValue) }

    /// The app's own agent, for its avatar (nil when there is none to show).
    var agentType: AgentType? {
        switch rawValue {
        case "claude_code": .claudeCode
        case "codex": .codex
        case "gemini": .gemini
        case "open_claw": .openClaw
        case "open_code": .openCode
        case "cline": .cline
        case "hermes": .hermes
        case "code_buddy": .codeBuddy
        case "kimi_code": .kimiCode
        case "minimax_code": .miniMaxCode
        case "grok": .grok
        case "cursor": .cursor
        case "deepseek": .deepSeek
        case "qoder": .qoder
        case "antigravity": .antigravity
        case "kiro": .kiro
        case "zcode": .zCode
        case "trae": .trae
        case "command_code": .commandCode
        case "pi": .pi
        default: nil
        }
    }

    /// Product name; an app this build doesn't know shows its wire value.
    var displayName: String {
        switch rawValue {
        case "claude_code": "Claude Code"
        case "codex": "Codex CLI"
        case "gemini": "Gemini CLI"
        case "open_claw": "OpenClaw"
        case "open_code": "OpenCode"
        case "cline": "Cline"
        case "hermes": "Hermes Agent"
        case "code_buddy": "CodeBuddy"
        case "kimi_code": "Kimi Code"
        case "minimax_code": "MiniMax Code"
        case "grok": "Grok"
        case "cursor": "Cursor"
        case "deepseek": "DeepSeek Harness"
        case "qoder": "Qoder"
        case "antigravity": "Google Antigravity"
        case "kiro": "Kiro CLI"
        case "zcode": "ZCode"
        case "trae": "TRAE CLI"
        case "command_code": "Command Code"
        case "pi": "pi"
        default: rawValue
        }
    }
}

/// A minimal JSON value for free-form fields (an MCP entry's `extra`, raw
/// response blobs). Round-trips arbitrary JSON without a fixed schema.
indirect enum JSONValue: Codable, Hashable, Sendable {
    case null
    case bool(Bool)
    case number(Double)
    case string(String)
    case array([JSONValue])
    case object([String: JSONValue])

    init(from decoder: Decoder) throws {
        let c = try decoder.singleValueContainer()
        if c.decodeNil() {
            self = .null
        } else if let b = try? c.decode(Bool.self) {
            self = .bool(b)
        } else if let n = try? c.decode(Double.self) {
            self = .number(n)
        } else if let s = try? c.decode(String.self) {
            self = .string(s)
        } else if let a = try? c.decode([JSONValue].self) {
            self = .array(a)
        } else if let o = try? c.decode([String: JSONValue].self) {
            self = .object(o)
        } else {
            self = .null
        }
    }

    func encode(to encoder: Encoder) throws {
        var c = encoder.singleValueContainer()
        switch self {
        case .null: try c.encodeNil()
        case .bool(let b): try c.encode(b)
        case .number(let n): try c.encode(n)
        case .string(let s): try c.encode(s)
        case .array(let a): try c.encode(a)
        case .object(let o): try c.encode(o)
        }
    }

    /// Pretty-printed JSON text for display/editing in a `TextEditor`.
    var prettyString: String {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]
        guard let data = try? encoder.encode(self),
              let text = String(data: data, encoding: .utf8) else { return "{}" }
        return text
    }

    /// Parse JSON text into a value, or nil if it isn't valid JSON.
    static func parse(_ text: String) -> JSONValue? {
        guard let data = text.data(using: .utf8) else { return nil }
        return try? JSONDecoder().decode(JSONValue.self, from: data)
    }

    var isObject: Bool { if case .object = self { return true } else { return false } }

    /// Member access for object values (nil for non-objects / missing keys).
    subscript(key: String) -> JSONValue? {
        if case .object(let o) = self { return o[key] }
        return nil
    }

    /// The string payload, or nil if this isn't a `.string`.
    var stringValue: String? {
        if case .string(let s) = self { return s }
        return nil
    }

    /// The array payload, or nil if this isn't an `.array`.
    var arrayValue: [JSONValue]? {
        if case .array(let a) = self { return a }
        return nil
    }
}
