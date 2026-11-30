import Foundation

// DeepSeek Harness (through the `deepseek-acp` bridge): the panel's pure
// logic, ported from the desktop's `deepseek-config-panel.tsx` and
// `deepseek-provider-routes-editor.tsx` (codeg 0.50.1).

/// The env keys the DeepSeek panel reads and writes.
enum DeepSeekEnvKeys {
    static let apiKey = "DEEPSEEK_API_KEY"
    /// Endpoint override; empty = the adapter's own default.
    static let baseUrl = "DEEPSEEK_BASE_URL"
    /// The provider ROUTE id. Not edited here; an older panel wrote a URL into
    /// it, which a save drops.
    static let provider = "DEEPSEEK_ACP_PROVIDER"
    /// The launch model — the raw env's, never this panel's; a binding
    /// carries it as its model so a bind doesn't clear it.
    static let model = "DEEPSEEK_ACP_MODEL"
}

enum DeepSeekConfig {
    /// deepseek-acp ≥ 0.10.0's default endpoint (Anthropic Messages).
    static let defaultBaseUrl = "https://api.deepseek.com/anthropic"
    /// The default of deepseek-acp 0.9.0 and earlier (OpenAI Chat Completions).
    static let legacyBaseUrl = "https://api.deepseek.com"
    /// The format deepseek-acp talks a bound provider in.
    static let providerProtocol = ProviderProtocol.anthropicMessages
    /// The first deepseek-acp that reads `llm-pi-ai` provider routes.
    static let routesSince = SemVer(0, 10, 0)

    /// The release the panel is judged on: installed, else pinned.
    static func agentVersion(_ agent: AcpAgentInfo) -> String? {
        agent.installedVersion ?? agent.registryVersion
    }

    /// Whether the deepseek-acp `version` reads provider routes: only on
    /// positive evidence — a version that reads as 0.10.0 or later (plan
    /// §2.1). An unreadable one hides the editor.
    static func readsProviderRoutes(_ version: String?) -> Bool {
        guard let version, let parsed = SemVer(lenient: version) else { return false }
        return parsed >= routesSince
    }

    /// The key and endpoint a row's panel shows. A bound row's env holds the
    /// PROVIDER's endpoint and key (the server copies them in), so it shows
    /// them blank: unbinding must never carry the provider's key to an
    /// endpoint typed here.
    static func shownPair(_ row: AcpAgentInfo) -> (key: String, url: String) {
        guard row.modelProviderId == nil else { return ("", "") }
        let env = row.env ?? [:]
        return (env[DeepSeekEnvKeys.apiKey] ?? "", env[DeepSeekEnvKeys.baseUrl] ?? "")
    }

    /// Whether the deepseek-acp `version` talks Anthropic Messages (0.10.0
    /// on, or unreadable — the pinned release): through 0.9.x it sends OpenAI
    /// Chat Completions, so a provider's Anthropic Messages endpoint would
    /// get requests it can't serve.
    static func speaksAnthropicMessages(_ version: String?) -> Bool {
        guard let version, let parsed = SemVer(lenient: version) else { return true }
        return parsed >= routesSince
    }

    /// The endpoint field's placeholder: the adapter's own default for its version.
    static func basePlaceholder(_ version: String?) -> String {
        speaksAnthropicMessages(version) ? defaultBaseUrl : legacyBaseUrl
    }

    /// The env to persist (desktop `buildDeepSeekEnv`): an emptied field
    /// deletes its key (an empty endpoint is not "the default"), the endpoint
    /// loses trailing slashes, and a `DEEPSEEK_ACP_PROVIDER` holding a URL is
    /// dropped. Everything else — the launch model included — stays.
    static func buildEnv(_ prev: [String: String], apiKey: String, baseUrl: String) -> [String: String] {
        var env = dropLegacyProvider(prev)
        set(&env, DeepSeekEnvKeys.apiKey, apiKey)
        set(&env, DeepSeekEnvKeys.baseUrl, stripTrailingSlashes(baseUrl.trimmingCharacters(in: .whitespacesAndNewlines)))
        return env
    }

    /// `env` without a `DEEPSEEK_ACP_PROVIDER` that holds a URL (never a valid
    /// route id; it would make every session fail to start).
    static func dropLegacyProvider(_ env: [String: String]) -> [String: String] {
        var env = env
        let legacy = (env[DeepSeekEnvKeys.provider] ?? "").trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        if legacy.hasPrefix("http://") || legacy.hasPrefix("https://") {
            env.removeValue(forKey: DeepSeekEnvKeys.provider)
        }
        return env
    }

    static func stripTrailingSlashes(_ s: String) -> String {
        var out = Substring(s)
        while out.hasSuffix("/") { out = out.dropLast() }
        return String(out)
    }

    private static func set(_ env: inout [String: String], _ key: String, _ value: String) {
        let trimmed = value.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.isEmpty { env.removeValue(forKey: key) } else { env[key] = trimmed }
    }

    /// Whether the endpoint field can be saved (desktop
    /// `isValidDeepSeekBaseUrl`): empty (the default), or an http(s) URL with
    /// a host, no credentials, and no `?` / `#` anywhere in the text (the
    /// adapter appends its path to the string).
    static func isValidBaseUrl(_ value: String) -> Bool {
        let trimmed = value.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.isEmpty { return true }
        return isUsableUrl(trimmed)
    }

    /// An http(s) URL with a host and no credentials, query or fragment.
    static func isUsableUrl(_ value: String) -> Bool {
        if value.contains("?") || value.contains("#") { return false }
        guard let components = URLComponents(string: value),
              let scheme = components.scheme?.lowercased(), scheme == "http" || scheme == "https",
              let host = components.host, !host.isEmpty,
              components.user == nil, components.password == nil else { return false }
        return true
    }
}

// MARK: - Provider routes (codeg ≥ 0.47.0, deepseek-acp ≥ 0.10.0)

/// One `llm-pi-ai.providers` route (server `DeepSeekProviderRoute`). camelCase
/// on the wire both ways — `baseURL` spelled so — and an absent optional means
/// "the catalog default", so nil fields are left out.
struct DeepSeekProviderRoute: Codable, Equatable, Hashable, Sendable {
    var id: String
    var displayName: String?
    var apiKeyEnv: String?
    var api: String?
    var baseURL: String?

    private enum CodingKeys: String, CodingKey { case id, displayName, apiKeyEnv, api, baseURL }

    init(id: String, displayName: String? = nil, apiKeyEnv: String? = nil, api: String? = nil, baseURL: String? = nil) {
        self.id = id
        self.displayName = displayName
        self.apiKeyEnv = apiKeyEnv
        self.api = api
        self.baseURL = baseURL
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        id = try c.decodeIfPresent(String.self, forKey: .id) ?? ""
        displayName = try c.decodeIfPresent(String.self, forKey: .displayName)
        apiKeyEnv = try c.decodeIfPresent(String.self, forKey: .apiKeyEnv)
        api = try c.decodeIfPresent(String.self, forKey: .api)
        baseURL = try c.decodeIfPresent(String.self, forKey: .baseURL)
    }

    func encode(to encoder: Encoder) throws {
        var c = encoder.container(keyedBy: CodingKeys.self)
        try c.encode(id, forKey: .id)
        try c.encodeIfPresent(displayName, forKey: .displayName)
        try c.encodeIfPresent(apiKeyEnv, forKey: .apiKeyEnv)
        try c.encodeIfPresent(api, forKey: .api)
        try c.encodeIfPresent(baseURL, forKey: .baseURL)
    }
}

/// `acp_load_deepseek_provider_routes` (camelCase — decode with
/// `CodegJSON.rawDecoder`).
struct DeepSeekProviderRoutes: Decodable, Equatable, Sendable {
    /// Where a save lands (`$DSH_HOME/deepseek-acp/settings.yaml`).
    let path: String
    let exists: Bool
    /// Whether any `llm-pi-ai.providers` is declared.
    let configured: Bool
    /// The document the routes came from (the bridge's own, or a legacy one it imports).
    let source: String?
    let routes: [DeepSeekProviderRoute]
    /// The document can't be read: the editor is read-only.
    let error: String?
    /// The agent refuses the stored routes: editable, with a warning.
    let invalid: String?

    private enum CodingKeys: String, CodingKey { case path, exists, configured, source, routes, error, invalid }

    init(path: String, exists: Bool = true, configured: Bool = false, source: String? = nil,
         routes: [DeepSeekProviderRoute] = [], error: String? = nil, invalid: String? = nil) {
        self.path = path
        self.exists = exists
        self.configured = configured
        self.source = source
        self.routes = routes
        self.error = error
        self.invalid = invalid
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        path = try c.decodeIfPresent(String.self, forKey: .path) ?? ""
        exists = try c.decodeIfPresent(Bool.self, forKey: .exists) ?? false
        configured = try c.decodeIfPresent(Bool.self, forKey: .configured) ?? false
        source = try c.decodeIfPresent(String.self, forKey: .source)
        routes = try c.decodeIfPresent([DeepSeekProviderRoute].self, forKey: .routes) ?? []
        error = try c.decodeIfPresent(String.self, forKey: .error)
        invalid = try c.decodeIfPresent(String.self, forKey: .invalid)
    }
}

/// `acp_update_deepseek_provider_routes`: the whole list, or `null` to clear
/// it (only the official route remains). `routes` always goes out, as `null`
/// when clearing.
struct UpdateDeepSeekProviderRoutesBody: Encodable, Sendable, Equatable {
    let routes: [DeepSeekProviderRoute]?

    private enum CodingKeys: String, CodingKey { case routes }

    func encode(to encoder: Encoder) throws {
        var c = encoder.container(keyedBy: CodingKeys.self)
        if let routes { try c.encode(routes, forKey: .routes) } else { try c.encodeNil(forKey: .routes) }
    }
}

/// Why a routes draft can't be saved — the first problem, by row.
enum DeepSeekRouteIssue: Equatable, Sendable {
    case missingId(index: Int)
    case duplicateId(index: Int, id: String)
    case badApiKeyEnv(index: Int, id: String)
    case badApi(index: Int, id: String)
    case badBaseUrl(index: Int, id: String)

    var index: Int {
        switch self {
        case .missingId(let i), .duplicateId(let i, _), .badApiKeyEnv(let i, _), .badApi(let i, _), .badBaseUrl(let i, _): i
        }
    }

    var message: String {
        switch self {
        case .missingId: String(localized: "Every provider route needs a provider.")
        case .duplicateId(_, let id): String(localized: "Two routes share the id “\(id)”.")
        case .badApiKeyEnv(_, let id): String(localized: "The API key reference of “\(id)” must be an environment-variable name.")
        case .badApi(_, let id): String(localized: "The protocol of “\(id)” is not one the agent serves.")
        case .badBaseUrl(_, let id): String(localized: "The endpoint of “\(id)” must be an http(s) URL with no credentials, query or fragment.")
        }
    }
}

enum DeepSeekRoutes {
    /// The wire protocols pi-ai accepts, in its order.
    static let apis = ["openai-completions", "openai-responses", "anthropic-messages", "google-generative-ai"]

    /// The env var pi-ai reads for a curated provider when no `apiKeyEnv` is
    /// set (desktop `PI_PROVIDER_ENV`) — the key-reference placeholder.
    static let providerEnv: [String: String] = [
        "anthropic": "ANTHROPIC_API_KEY", "openai": "OPENAI_API_KEY", "google": "GEMINI_API_KEY",
        "openrouter": "OPENROUTER_API_KEY", "vercel-ai-gateway": "AI_GATEWAY_API_KEY", "xai": "XAI_API_KEY",
        "deepseek": "DEEPSEEK_API_KEY", "groq": "GROQ_API_KEY", "cerebras": "CEREBRAS_API_KEY",
        "mistral": "MISTRAL_API_KEY", "nvidia": "NVIDIA_API_KEY", "together": "TOGETHER_API_KEY",
        "fireworks": "FIREWORKS_API_KEY", "huggingface": "HF_TOKEN", "kimi-coding": "KIMI_API_KEY",
        "moonshotai": "MOONSHOT_API_KEY", "moonshotai-cn": "MOONSHOT_API_KEY", "zai": "ZAI_API_KEY",
        "zai-coding-cn": "ZAI_CODING_CN_API_KEY", "minimax": "MINIMAX_API_KEY", "minimax-cn": "MINIMAX_CN_API_KEY",
        "ant-ling": "ANT_LING_API_KEY", "xiaomi": "XIAOMI_API_KEY",
        "xiaomi-token-plan-cn": "XIAOMI_TOKEN_PLAN_CN_API_KEY", "xiaomi-token-plan-ams": "XIAOMI_TOKEN_PLAN_AMS_API_KEY",
        "xiaomi-token-plan-sgp": "XIAOMI_TOKEN_PLAN_SGP_API_KEY", "opencode": "OPENCODE_API_KEY",
        "opencode-go": "OPENCODE_API_KEY",
    ]

    /// An environment-variable name.
    static func isCredentialRef(_ name: String) -> Bool {
        guard let first = name.unicodeScalars.first,
              first == "_" || (first.isASCII && CharacterSet.letters.contains(first)) else { return false }
        return name.unicodeScalars.allSatisfy {
            $0 == "_" || ($0.isASCII && CharacterSet.alphanumerics.contains($0))
        }
    }

    /// The first reason the draft can't be saved, by pi-ai's own rules (the
    /// server checks again): an id on every row, no id twice, a key reference
    /// that is a variable name, a known protocol, a usable endpoint.
    static func validate(_ routes: [DeepSeekProviderRoute]) -> DeepSeekRouteIssue? {
        var seen = Set<String>()
        for (index, route) in routes.enumerated() {
            let id = route.id.trimmingCharacters(in: .whitespacesAndNewlines)
            if id.isEmpty { return .missingId(index: index) }
            if !seen.insert(id).inserted { return .duplicateId(index: index, id: id) }
            if let env = route.apiKeyEnv?.trimmingCharacters(in: .whitespacesAndNewlines), !env.isEmpty,
               !isCredentialRef(env) { return .badApiKeyEnv(index: index, id: id) }
            if let api = route.api, !apis.contains(api) { return .badApi(index: index, id: id) }
            if let url = route.baseURL?.trimmingCharacters(in: .whitespacesAndNewlines), !url.isEmpty,
               !DeepSeekConfig.isUsableUrl(url) { return .badBaseUrl(index: index, id: id) }
        }
        return nil
    }

    /// The route as saved: trimmed, blank optional fields left out.
    static func prune(_ route: DeepSeekProviderRoute) -> DeepSeekProviderRoute {
        func text(_ value: String?) -> String? {
            let trimmed = value?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            return trimmed.isEmpty ? nil : trimmed
        }
        return DeepSeekProviderRoute(id: route.id.trimmingCharacters(in: .whitespacesAndNewlines),
                                     displayName: text(route.displayName), apiKeyEnv: text(route.apiKeyEnv),
                                     api: route.api.flatMap { $0.isEmpty ? nil : $0 }, baseURL: text(route.baseURL))
    }

    /// Whether the draft saves to what `stored` already is (byte for byte, in order).
    static func same(_ draft: [DeepSeekProviderRoute], _ stored: [DeepSeekProviderRoute]) -> Bool {
        guard draft.count == stored.count else { return false }
        return zip(draft.map(prune), stored).allSatisfy { a, b in
            a.id.sameBytes(b.id) && sameOptional(a.displayName, b.displayName) && sameOptional(a.apiKeyEnv, b.apiKeyEnv)
                && sameOptional(a.api, b.api) && sameOptional(a.baseURL, b.baseURL)
        }
    }

    /// Two stored lists are the same document state (byte for byte).
    static func sameStored(_ a: [DeepSeekProviderRoute], _ b: [DeepSeekProviderRoute]) -> Bool {
        guard a.count == b.count else { return false }
        return zip(a, b).allSatisfy { x, y in
            x.id.sameBytes(y.id) && sameOptional(x.displayName, y.displayName) && sameOptional(x.apiKeyEnv, y.apiKeyEnv)
                && sameOptional(x.api, y.api) && sameOptional(x.baseURL, y.baseURL)
        }
    }

    private static func sameOptional(_ a: String?, _ b: String?) -> Bool {
        switch (a, b) {
        case (nil, nil): true
        case (let x?, let y?): x.sameBytes(y)
        default: false
        }
    }

    /// The provider choices for a row: the curated ones, then any id the
    /// draft holds that isn't one of them (a hand-declared gateway stays
    /// selectable rather than being rewritten).
    static func choices(_ draft: [DeepSeekProviderRoute]) -> [(id: String, label: String)] {
        var extra: [String] = []
        for route in draft {
            let id = route.id.trimmingCharacters(in: .whitespacesAndNewlines)
            if !id.isEmpty, !piBuiltinProviders.contains(where: { $0.id == id }), !extra.contains(id) { extra.append(id) }
        }
        return piBuiltinProviders + extra.map { ($0, $0) }
    }

    /// The first curated provider the draft has no route for yet.
    static func addable(_ draft: [DeepSeekProviderRoute]) -> (id: String, label: String)? {
        let used = Set(draft.map { $0.id.trimmingCharacters(in: .whitespacesAndNewlines) })
        return piBuiltinProviders.first { !used.contains($0.id) }
    }
}
