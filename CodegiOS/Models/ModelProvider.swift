import Foundation

// MARK: - Wire format

/// The wire format a provider endpoint speaks (Rust `ProviderProtocol`). A
/// value this build doesn't know keeps its raw string (`unknown`), so it is
/// shown and written back as the server sent it.
enum ProviderProtocol: Hashable, Sendable, Codable, Identifiable {
    case anthropicMessages
    case openaiChat
    case openaiResponses
    case gemini
    case unknown(String)

    /// The formats this build knows, in the server's order.
    static let known: [ProviderProtocol] = [.anthropicMessages, .openaiChat, .openaiResponses, .gemini]

    init(wire: String) {
        switch wire {
        case "anthropic_messages": self = .anthropicMessages
        case "openai_chat": self = .openaiChat
        case "openai_responses": self = .openaiResponses
        case "gemini": self = .gemini
        default: self = .unknown(wire)
        }
    }

    var wire: String {
        switch self {
        case .anthropicMessages: "anthropic_messages"
        case .openaiChat: "openai_chat"
        case .openaiResponses: "openai_responses"
        case .gemini: "gemini"
        case .unknown(let raw): raw
        }
    }

    var id: String { wire }

    var isKnown: Bool {
        if case .unknown = self { return false }
        return true
    }

    /// Product names — not translated (the desktop doesn't either).
    var displayName: String {
        switch self {
        case .anthropicMessages: "Anthropic Messages"
        case .openaiChat: "OpenAI Chat Completions"
        case .openaiResponses: "OpenAI Responses"
        case .gemini: "Gemini"
        case .unknown(let raw): raw
        }
    }

    /// How this format lists its models (`list_provider_models`' `protocol`).
    var modelsProtocol: String {
        switch self {
        case .anthropicMessages: "anthropic"
        case .gemini: "gemini"
        default: "openai"
        }
    }

    init(from decoder: Decoder) throws {
        self.init(wire: try decoder.singleValueContainer().decode(String.self))
    }

    func encode(to encoder: Encoder) throws {
        var c = encoder.singleValueContainer()
        try c.encode(wire)
    }
}

/// One format a provider serves, at its base URL. camelCase on the wire both
/// ways (`baseUrl`).
struct ProviderEndpoint: Codable, Hashable, Sendable {
    var `protocol`: ProviderProtocol
    var baseUrl: String
}

/// A model the provider serves (a suggestion for the agents bound to it).
/// `name` / `contextWindow` are omitted from the wire when nil, both ways.
struct ProviderModelEntry: Codable, Hashable, Sendable {
    var id: String
    var name: String?
    var contextWindow: Int?
}

/// An agent bound to a provider (the list's "used by"); `protocol` may be null.
struct ProviderBoundAgent: Decodable, Hashable, Sendable {
    let agentType: AgentType
    let `protocol`: ProviderProtocol?
}

/// Which provider API a server speaks. V1 (codeg ≤ 0.50.0): one provider per
/// agent type, a single `api_url`, the agent's model on the provider. V2
/// (≥ 0.50.1): a provider serves formats at `endpoints`, and each agent keeps
/// its own model value on its binding.
enum ProviderSchema: Equatable, Sendable {
    case v1
    case v2
}

// MARK: - Provider

/// A configured model provider (Rust `ModelProviderInfo`), read from either
/// server shape. The shape is told per element by whether the `endpoints` key
/// is there (a V2 row with unparseable endpoints reads `[]`, so it's the KEY
/// that counts, not its contents); a V1 row gets the one endpoint the server's
/// `legacy::endpoints` would give it, so lists, pickers and binding rules are
/// written once.
///
/// The cleartext `api_key` is never decoded — the UI only shows
/// `apiKeyMasked`, and a key is sent only when the user types a new one.
///
/// Decoded with `CodegJSON.rawDecoder`: the top level is snake_case and the
/// nested objects camelCase, so every key is spelled out as the server writes
/// it.
struct ModelProviderInfo: Decodable, Identifiable, Hashable, Sendable {
    let id: Int
    let name: String
    let apiKeyMasked: String
    let schema: ProviderSchema
    let endpoints: [ProviderEndpoint]
    let models: [ProviderModelEntry]
    let presetId: String?
    let boundAgents: [ProviderBoundAgent]
    /// V1 only: the agent type the provider is for (immutable server-side).
    let legacyAgentType: AgentType?
    /// V1 only: the agent's model value, in that agent's format (Claude's slot
    /// JSON, Codex's model config or slug, else a model id).
    let legacyModel: String?
    /// V1 only: the provider's single URL, as stored.
    let legacyApiUrl: String?

    private enum CodingKeys: String, CodingKey {
        case id, name, endpoints, models, model
        case apiKeyMasked = "api_key_masked"
        case presetId = "preset_id"
        case boundAgents = "bound_agents"
        case apiUrl = "api_url"
        case agentType = "agent_type"
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        id = try c.decode(Int.self, forKey: .id)
        name = try c.decodeIfPresent(String.self, forKey: .name) ?? ""
        apiKeyMasked = try c.decodeIfPresent(String.self, forKey: .apiKeyMasked) ?? ""
        if c.contains(.endpoints) {
            schema = .v2
            endpoints = try c.decodeIfPresent([ProviderEndpoint].self, forKey: .endpoints) ?? []
            models = try c.decodeIfPresent([ProviderModelEntry].self, forKey: .models) ?? []
            presetId = try c.decodeIfPresent(String.self, forKey: .presetId)
            boundAgents = try c.decodeIfPresent([ProviderBoundAgent].self, forKey: .boundAgents) ?? []
            legacyAgentType = nil
            legacyModel = nil
            legacyApiUrl = nil
        } else {
            schema = .v1
            let agent = try c.decodeIfPresent(AgentType.self, forKey: .agentType)
            let url = try c.decodeIfPresent(String.self, forKey: .apiUrl) ?? ""
            legacyAgentType = agent
            legacyModel = try c.decodeIfPresent(String.self, forKey: .model)
            legacyApiUrl = url
            endpoints = Self.legacyEndpoints(agent: agent, apiUrl: url)
            models = []
            presetId = nil
            boundAgents = []
        }
    }

    init(
        id: Int, name: String, apiKeyMasked: String = "", schema: ProviderSchema,
        endpoints: [ProviderEndpoint] = [], models: [ProviderModelEntry] = [],
        presetId: String? = nil, boundAgents: [ProviderBoundAgent] = [],
        legacyAgentType: AgentType? = nil, legacyModel: String? = nil, legacyApiUrl: String? = nil
    ) {
        self.id = id
        self.name = name
        self.apiKeyMasked = apiKeyMasked
        self.schema = schema
        self.endpoints = endpoints
        self.models = models
        self.presetId = presetId
        self.boundAgents = boundAgents
        self.legacyAgentType = legacyAgentType
        self.legacyModel = legacyModel
        self.legacyApiUrl = legacyApiUrl
    }

    /// The endpoint a V1 row stands for (server `legacy::endpoints`): only
    /// Claude Code, Codex and Gemini could have a provider, and a blank URL is
    /// none.
    static func legacyEndpoints(agent: AgentType?, apiUrl: String) -> [ProviderEndpoint] {
        let url = apiUrl.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !url.isEmpty, let agent else { return [] }
        let proto: ProviderProtocol
        switch agent {
        case .claudeCode: proto = .anthropicMessages
        case .codex: proto = .openaiResponses
        case .gemini: proto = .gemini
        default: return []
        }
        return [ProviderEndpoint(protocol: proto, baseUrl: url)]
    }

    /// The URL to show for a V1 row.
    var apiUrl: String { legacyApiUrl ?? endpoints.first?.baseUrl ?? "" }
}

/// Result of `update_model_provider`: how many running sessions still hold the
/// old credentials until restarted. The provider itself (either shape) isn't
/// needed — the list is re-read after a save.
struct UpdateModelProviderResult: Decodable, Sendable {
    let affectedRunningSessions: Int

    private enum CodingKeys: String, CodingKey { case affectedRunningSessions }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        affectedRunningSessions = try c.decodeIfPresent(Int.self, forKey: .affectedRunningSessions) ?? 0
    }
}

// MARK: - Claude slots

/// A Claude Code model value: the slot JSON object
/// `{main?, reasoning?, haiku?, sonnet?, opus?, fable?, customOption?,
/// customOptionName?, customOptionDescription?, pickerModels?}` — on a V1
/// provider's `model`, or on a V2 binding's `modelProviderModel`. This type
/// edits the six model slots; everything else in the object (the custom model
/// option trio, `pickerModels`, a key a newer server adds) is carried through
/// untouched by `merged(onto:)`.
struct ClaudeProviderModel: Equatable, Sendable {
    var main: String = ""
    var reasoning: String = ""
    var haiku: String = ""
    var sonnet: String = ""
    var opus: String = ""
    var fable: String = ""

    /// The slot keys this type edits, in the server's order.
    static let slotKeys = ["main", "reasoning", "haiku", "sonnet", "opus", "fable"]

    /// Parse a slot JSON string (lenient: non-string / blank values read as
    /// unset). Empty / invalid input → all-blank.
    static func parse(_ raw: String?) -> ClaudeProviderModel {
        let obj = Self.object(raw) ?? [:]
        func field(_ key: String) -> String {
            guard let v = obj[key] as? String else { return "" }
            return v.trimmingCharacters(in: .whitespacesAndNewlines)
        }
        return ClaudeProviderModel(
            main: field("main"), reasoning: field("reasoning"),
            haiku: field("haiku"), sonnet: field("sonnet"), opus: field("opus"),
            fable: field("fable")
        )
    }

    private var slotValues: [String] { [main, reasoning, haiku, sonnet, opus, fable] }

    var isEmpty: Bool { slotValues.allSatisfy { $0.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty } }

    /// `mergeClaudeSlots`: the stored object `raw` with the six slots replaced
    /// by these (a blank slot removes its key) and every other key kept. Nil
    /// when the result is an empty object. `raw` that isn't a JSON object
    /// counts as `{}`. Keys are sorted so equal values serialize equally.
    func merged(onto raw: String?) -> String? {
        var obj = Self.object(raw) ?? [:]
        for (key, value) in zip(Self.slotKeys, slotValues) {
            let t = value.trimmingCharacters(in: .whitespacesAndNewlines)
            if t.isEmpty { obj.removeValue(forKey: key) } else { obj[key] = t }
        }
        guard !obj.isEmpty,
              let data = try? JSONSerialization.data(withJSONObject: obj, options: [.sortedKeys, .withoutEscapingSlashes]),
              let json = String(data: data, encoding: .utf8) else { return nil }
        return json
    }

    /// The slots alone (no stored object to merge onto).
    func serialized() -> String? { merged(onto: nil) }

    /// The JSON object in `raw`, keys verbatim; nil unless it is one.
    static func object(_ raw: String?) -> [String: Any]? {
        guard let raw, let data = raw.data(using: .utf8),
              let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else { return nil }
        return obj
    }
}

extension AgentType {
    /// Agent types a V1 provider can be created for (the old
    /// `MODEL_PROVIDER_AGENT_TYPES`).
    static let modelProviderSupported: [AgentType] = [.claudeCode, .codex, .gemini]
}

// MARK: - Shape mismatch

/// A provider write the server refused for being in the other shape: axum
/// rejects a body its handler can't deserialize with a plain-text 422
/// (`Failed to deserialize the JSON body into the target type: missing field
/// `input` at line 1 column 57`). Only a TOP-LEVEL missing field means the
/// shape is wrong — a V1 body on a V2 server lacks `input`; a V2 body on a V1
/// server lacks `name` (create) or `id` (update). A field missing inside
/// `input` is reported with its path (`input: missing field `name``) and is a
/// real error in the right shape, never a reason to flip.
enum ProviderShapeMismatch {
    static let axumPrefix = "Failed to deserialize the JSON body into the target type: "

    /// The field whose absence at the top level says `sent` was the wrong shape.
    static func telltaleField(sent: ProviderSchema, isUpdate: Bool) -> String {
        switch sent {
        case .v1: "input"
        case .v2: isUpdate ? "id" : "name"
        }
    }

    static func matches(_ error: Error, sent: ProviderSchema, isUpdate: Bool) -> Bool {
        // axum's own plain-text refusal: no codeg envelope (no `code`).
        guard let api = error as? APIError, api.serverStatus == 422, api.serverCode == nil else { return false }
        var text = (api.serverDetail ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        if text.hasPrefix(axumPrefix) { text = String(text.dropFirst(axumPrefix.count)) }
        return text.hasPrefix("missing field `\(telltaleField(sent: sent, isUpdate: isUpdate))`")
    }
}

// MARK: - Shape flip

/// The edit was refused for being in the other shape, and has no equivalent
/// in that shape that writes the same thing — so nothing was saved.
struct ProviderShapeChangedError: LocalizedError, Equatable {
    /// The shape the server's 422 showed it speaks.
    let serverSchema: ProviderSchema

    var errorDescription: String? {
        String(localized: "The server's model provider format changed while this editor was open, so nothing was saved. Close the editor and open it again.")
    }
}

/// One provider write and its one-time retry in the other shape
/// (`ProviderShapeMismatch`). The retry only goes out when the other shape
/// says exactly the same thing; otherwise it would replace what the server
/// holds with less — a V1 URL edit sent as V2 `endpoints` is a one-element
/// list that replaces every endpoint the provider has. Such an edit stops
/// with `ProviderShapeChangedError` and writes nothing.
enum ProviderShapeFlip {
    /// The alternate-shape body for `change`, or nil when it has none: only a
    /// rename and a new key mean the same in both shapes.
    static func alternate(_ change: ModelProviderChange) -> ModelProviderChange? {
        guard change.endpoints == nil, change.models == nil, change.presetId == nil, change.legacyModel == nil
        else { return nil }
        return change
    }

    /// The draft in the other shape, or nil when that loses something: a V1
    /// draft's model has no place on a V2 provider; a V2 draft fits V1 only
    /// with one endpoint, no models and no preset.
    static func alternate(_ draft: ModelProviderDraft, from schema: ProviderSchema) -> ModelProviderDraft? {
        switch schema {
        case .v1:
            let model = draft.legacyModel?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            return model.isEmpty ? draft : nil
        case .v2:
            guard draft.endpoints.count == 1, draft.models.isEmpty, draft.presetId == nil, draft.v1Body != nil
            else { return nil }
            return draft
        }
    }

    static func create(
        _ draft: ModelProviderDraft, schema: ProviderSchema,
        send: (any Encodable & Sendable) async throws -> Void
    ) async throws -> ProviderSchema {
        do {
            try await send(try body(draft, schema))
            return schema
        } catch {
            guard ProviderShapeMismatch.matches(error, sent: schema, isUpdate: false) else { throw error }
            let otherSchema: ProviderSchema = schema == .v1 ? .v2 : .v1
            guard let other = alternate(draft, from: schema) else { throw ProviderShapeChangedError(serverSchema: otherSchema) }
            try await send(try body(other, otherSchema))
            return otherSchema
        }
    }

    static func update(
        _ change: ModelProviderChange, schema: ProviderSchema,
        send: (any Encodable & Sendable) async throws -> Int
    ) async throws -> (affected: Int, schema: ProviderSchema) {
        do {
            return (try await send(body(change, schema)), schema)
        } catch {
            guard ProviderShapeMismatch.matches(error, sent: schema, isUpdate: true) else { throw error }
            let otherSchema: ProviderSchema = schema == .v1 ? .v2 : .v1
            guard let other = alternate(change) else { throw ProviderShapeChangedError(serverSchema: otherSchema) }
            return (try await send(body(other, otherSchema)), otherSchema)
        }
    }

    static func body(_ draft: ModelProviderDraft, _ schema: ProviderSchema) throws -> any Encodable & Sendable {
        switch schema {
        case .v1:
            guard let body = draft.v1Body else { throw APIError.transport("This provider can't be saved on this server.") }
            return body
        case .v2:
            return draft.v2Body
        }
    }

    static func body(_ change: ModelProviderChange, _ schema: ProviderSchema) -> any Encodable & Sendable {
        switch schema {
        case .v1: change.v1Body
        case .v2: change.v2Body
        }
    }
}
