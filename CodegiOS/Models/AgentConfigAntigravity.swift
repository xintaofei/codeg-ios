import Foundation

// Google Antigravity (`agy acp`, codeg ≥ 0.50.0): the panel's pure logic,
// ported from the desktop's `antigravity-config-panel.tsx` and
// `antigravity-model-levels.tsx` (codeg 0.50.1). Everything the panel stores
// is per-agent env, written through `acp_update_agent_env`; `agy acp` reads no
// codeg-managed settings file.

/// The env keys the Antigravity panel reads and writes.
enum AntigravityEnvKeys {
    /// codeg's own record of the auth method (the launch filters credentials by it).
    static let authMethod = "AGY_AUTH_METHOD"
    /// Read when the method is `gemini-api-key`.
    static let geminiApiKey = "GEMINI_API_KEY"
    /// Agent Platform's own key; suppresses the project / location pair.
    static let googleApiKey = "GOOGLE_API_KEY"
    static let gcpProject = "GOOGLE_CLOUD_PROJECT"
    static let gcpLocation = "GOOGLE_CLOUD_LOCATION"
    /// `"1"` launches `agy acp --dangerously-skip-permissions` (Turbo).
    static let skipPermissions = "AGY_DANGEROUSLY_SKIP_PERMISSIONS"
    /// `"1"` launches `agy acp --sandbox`.
    static let sandbox = "AGY_SANDBOX"
    /// `"1"` launches `agy acp --disable-telemetry`.
    static let disableTelemetry = "AGY_DISABLE_TELEMETRY"
    /// A bound model provider's endpoint and key. The launch resolves both
    /// from the binding itself (`apply_model_provider_env`), whatever the
    /// stored env says.
    static let gatewayUrl = "AGY_LLM_GATEWAY_URL"
    static let gatewayApiKey = "AGY_LLM_GATEWAY_API_KEY"
    /// The CLI's default model — the raw env's, carried on a binding as its
    /// `default` so a bind does not clear it.
    static let defaultModel = "AGY_ACP_DEFAULT_MODEL"

    /// The four Google credential keys, of which a save keeps only the chosen
    /// method's.
    static let googleCredentials = [geminiApiKey, googleApiKey, gcpProject, gcpLocation]
}

/// The auth methods `agy acp` advertises, in its order. The pre-rebrand
/// `vertex-ai` spelling is read as unknown and never written.
enum AntigravityAuthMethod: String, CaseIterable, Sendable {
    case oauthPersonal = "oauth-personal"
    case oauthBusiness = "oauth-business"
    case geminiApiKey = "gemini-api-key"
    case agentPlatform = "agent-platform"

    /// Signs in through Antigravity's own browser flow (and so has a cached
    /// credential to sign out of).
    var usesBrowserSignIn: Bool { self == .oauthPersonal || self == .oauthBusiness }

    /// The one method the CLI's browser-free sign-in (`agy acp --login`)
    /// completes: it signs a personal account in and nothing else.
    var supportsHeadlessSignIn: Bool { self == .oauthPersonal }
}

/// Turbo or not (`AGY_DANGEROUSLY_SKIP_PERMISSIONS`).
enum AntigravityPermissionMode: String, Sendable {
    case `default`
    case turbo
}

/// The panel's form: everything a save writes besides the binding.
struct AntigravityFormValues: Equatable, Sendable {
    var method: AntigravityAuthMethod = .oauthPersonal
    var permissionMode: AntigravityPermissionMode = .default
    var sandbox = false
    var disableTelemetry = false
    var geminiApiKey = ""
    var googleApiKey = ""
    var gcpProject = ""
    var gcpLocation = ""

    init(method: AntigravityAuthMethod = .oauthPersonal, permissionMode: AntigravityPermissionMode = .default,
         sandbox: Bool = false, disableTelemetry: Bool = false, geminiApiKey: String = "",
         googleApiKey: String = "", gcpProject: String = "", gcpLocation: String = "") {
        self.method = method
        self.permissionMode = permissionMode
        self.sandbox = sandbox
        self.disableTelemetry = disableTelemetry
        self.geminiApiKey = geminiApiKey
        self.googleApiKey = googleApiKey
        self.gcpProject = gcpProject
        self.gcpLocation = gcpLocation
    }

    /// The form as `env` stores it.
    init(env: [String: String]) {
        method = AntigravityConfig.inferMethod(env)
        permissionMode = AntigravityConfig.permissionMode(env)
        sandbox = AntigravityConfig.knobOn(env, AntigravityEnvKeys.sandbox)
        disableTelemetry = AntigravityConfig.knobOn(env, AntigravityEnvKeys.disableTelemetry)
        geminiApiKey = env[AntigravityEnvKeys.geminiApiKey] ?? ""
        googleApiKey = env[AntigravityEnvKeys.googleApiKey] ?? ""
        gcpProject = env[AntigravityEnvKeys.gcpProject] ?? ""
        gcpLocation = env[AntigravityEnvKeys.gcpLocation] ?? ""
    }

    /// The values a save writes over `latest` (the row as re-read for the
    /// save): each field the user changed since `opened` (the row the page
    /// opened with), and every other one as `latest` has it — so a field
    /// left alone never writes back a value the desktop has since replaced.
    /// Text compares by UTF-8 bytes.
    static func merged(opened: Self, draft: Self, latest: Self) -> Self {
        func pick<T: Equatable>(_ kp: KeyPath<Self, T>) -> T {
            draft[keyPath: kp] != opened[keyPath: kp] ? draft[keyPath: kp] : latest[keyPath: kp]
        }
        func text(_ kp: KeyPath<Self, String>) -> String {
            draft[keyPath: kp].sameBytes(opened[keyPath: kp]) ? latest[keyPath: kp] : draft[keyPath: kp]
        }
        return Self(method: pick(\.method), permissionMode: pick(\.permissionMode), sandbox: pick(\.sandbox),
                    disableTelemetry: pick(\.disableTelemetry), geminiApiKey: text(\.geminiApiKey),
                    googleApiKey: text(\.googleApiKey), gcpProject: text(\.gcpProject),
                    gcpLocation: text(\.gcpLocation))
    }

    /// `other`'s whole Google sign-in block (the method and every credential).
    mutating func takeGoogle(from other: Self) {
        method = other.method
        geminiApiKey = other.geminiApiKey
        googleApiKey = other.googleApiKey
        gcpProject = other.gcpProject
        gcpLocation = other.gcpLocation
    }

    /// Whether any Google sign-in field (the method or a credential) differs
    /// from `other` — the part of the form a bound save leaves alone.
    func googleDiffers(from other: Self) -> Bool {
        method != other.method || !geminiApiKey.sameBytes(other.geminiApiKey)
            || !googleApiKey.sameBytes(other.googleApiKey) || !gcpProject.sameBytes(other.gcpProject)
            || !gcpLocation.sameBytes(other.gcpLocation)
    }
}

/// Why the form can't produce a working session (the server's own
/// `auth_required` rules).
enum AntigravityIncomplete: Equatable, Sendable {
    case missingGeminiApiKey
    case missingAgentPlatformConfig
    case missingEnterpriseConfig

    var message: String {
        switch self {
        case .missingGeminiApiKey:
            String(localized: "Enter a Gemini API key, or pick a different authentication method — sessions will fail to start without it.")
        case .missingAgentPlatformConfig:
            String(localized: "Enter an API key, or both a project and a location — sessions will fail to start without one of the two.")
        case .missingEnterpriseConfig:
            String(localized: "Gemini Enterprise needs both a project and a location.")
        }
    }
}

/// What a save does to the two `AGY_LLM_GATEWAY_*` keys (and so to the
/// Google part of the form).
enum AntigravityGatewayEdit: Equatable, Sendable {
    /// Nothing bound, nor before: a gateway set by hand in the raw env stays.
    case keep
    /// Unbinding: both keys go (the URL alone puts a launch on the gateway).
    case clear
    /// A provider is bound: the Google method and credentials stay exactly
    /// as stored. `rewriteUrl` non-nil (a new provider or format) writes that
    /// endpoint and DROPS the stored key — the launch resolves the provider's
    /// own key from the binding, and this app never holds it in the clear
    /// (the desktop copies it in); a stale key must not sit beside a new
    /// address. Nil leaves both keys as the server keeps them.
    case bound(rewriteUrl: String?)
}

enum AntigravityConfig {
    /// The stored method; the browser login when none (or an unknown one) is.
    static func inferMethod(_ env: [String: String]) -> AntigravityAuthMethod {
        let raw = (env[AntigravityEnvKeys.authMethod] ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        return AntigravityAuthMethod(rawValue: raw) ?? .oauthPersonal
    }

    /// Turbo only for an explicit `"1"` / `"true"` (the backend's reading).
    static func permissionMode(_ env: [String: String]) -> AntigravityPermissionMode {
        knobOn(env, AntigravityEnvKeys.skipPermissions) ? .turbo : .default
    }

    /// A launch switch is on only for `"1"` / `"true"`, trimmed, any case
    /// (the backend's `antigravity_knob_args`).
    static func knobOn(_ env: [String: String], _ key: String) -> Bool {
        let value = (env[key] ?? "").trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        return value == "1" || value == "true"
    }

    /// The env to persist (desktop `buildAntigravityEnv`): `prev` with the
    /// three switches written as `"1"` / `"0"` either way; unless a provider
    /// is bound, the method and ONLY the credentials it consumes (a key left
    /// from another method would sign in as something not picked; a value
    /// that trims empty is deleted); and the gateway keys per `gateway`.
    /// Every other key is kept as it is.
    static func buildEnv(_ prev: [String: String], _ values: AntigravityFormValues,
                         gateway: AntigravityGatewayEdit = .keep) -> [String: String] {
        var env = prev
        func set(_ key: String, _ value: String) {
            let trimmed = value.trimmingCharacters(in: .whitespacesAndNewlines)
            if trimmed.isEmpty { env.removeValue(forKey: key) } else { env[key] = trimmed }
        }
        env[AntigravityEnvKeys.skipPermissions] = values.permissionMode == .turbo ? "1" : "0"
        env[AntigravityEnvKeys.sandbox] = values.sandbox ? "1" : "0"
        env[AntigravityEnvKeys.disableTelemetry] = values.disableTelemetry ? "1" : "0"

        let bound: Bool
        if case .bound = gateway { bound = true } else { bound = false }
        if !bound {
            env[AntigravityEnvKeys.authMethod] = values.method.rawValue
            for key in AntigravityEnvKeys.googleCredentials { env.removeValue(forKey: key) }
            switch values.method {
            case .geminiApiKey:
                set(AntigravityEnvKeys.geminiApiKey, values.geminiApiKey)
            case .agentPlatform:
                set(AntigravityEnvKeys.googleApiKey, values.googleApiKey)
                // The key suppresses project / location server-side: store
                // only what the server will use.
                if values.googleApiKey.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                    set(AntigravityEnvKeys.gcpProject, values.gcpProject)
                    set(AntigravityEnvKeys.gcpLocation, values.gcpLocation)
                }
            case .oauthBusiness:
                set(AntigravityEnvKeys.gcpProject, values.gcpProject)
                set(AntigravityEnvKeys.gcpLocation, values.gcpLocation)
            case .oauthPersonal:
                break
            }
        }

        switch gateway {
        case .keep, .bound(rewriteUrl: nil):
            break
        case .clear:
            env.removeValue(forKey: AntigravityEnvKeys.gatewayUrl)
            env.removeValue(forKey: AntigravityEnvKeys.gatewayApiKey)
        case .bound(rewriteUrl: let url?):
            env.removeValue(forKey: AntigravityEnvKeys.gatewayUrl)
            env.removeValue(forKey: AntigravityEnvKeys.gatewayApiKey)
            set(AntigravityEnvKeys.gatewayUrl, url)
        }
        return env
    }

    /// Whether the form can start a session, and if not why (desktop
    /// `antigravityIncompleteReason`): `gemini-api-key` needs its key;
    /// `agent-platform` a key or both project and location; Gemini
    /// Enterprise both project and location; the personal sign-in nothing.
    static func incompleteReason(_ values: AntigravityFormValues) -> AntigravityIncomplete? {
        func has(_ s: String) -> Bool { !s.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }
        switch values.method {
        case .geminiApiKey:
            return has(values.geminiApiKey) ? nil : .missingGeminiApiKey
        case .agentPlatform:
            if has(values.googleApiKey) { return nil }
            return has(values.gcpProject) && has(values.gcpLocation) ? nil : .missingAgentPlatformConfig
        case .oauthBusiness:
            return has(values.gcpProject) && has(values.gcpLocation) ? nil : .missingEnterpriseConfig
        case .oauthPersonal:
            return nil
        }
    }
}

// MARK: - Reasoning levels (codeg ≥ 0.50.1, a bound provider only)

/// The level suffixes `agy acp` groups into its reasoning-level option, in its
/// order (server `antigravity_gateway::LEVELS`).
enum AntigravityLevel: String, CaseIterable, Sendable, Hashable {
    case low, medium, high, xhigh, max

    var label: String {
        switch self {
        case .low: String(localized: "Low")
        case .medium: String(localized: "Medium")
        case .high: String(localized: "High")
        case .xhigh: String(localized: "Extra")
        case .max: String(localized: "Max")
        }
    }
}

/// One model the binding lists, with the levels it takes.
struct AntigravityModelLevels: Equatable, Hashable, Sendable, Identifiable {
    var id: String
    var levels: [AntigravityLevel] = []
    var defaultLevel: AntigravityLevel?
}

/// An Antigravity binding's model value (`modelProviderModel`):
/// `{"default"?, "models"?: [{"id", "levels"?, "defaultLevel"?}]}`. `models`
/// nil = none listed (the panel fills them from the provider); `[]` = the user
/// emptied the list, which is kept.
struct AntigravityBindingModel: Equatable, Sendable {
    var defaultModel: String?
    var models: [AntigravityModelLevels]?
}

enum AntigravityLevels {
    /// Read a stored value leniently: a plain string is the default model;
    /// unreadable JSON is nothing; rows without an id, unknown levels and a
    /// default level the row doesn't list are dropped.
    static func parse(_ raw: String?) -> AntigravityBindingModel {
        guard let text = raw?.trimmingCharacters(in: .whitespacesAndNewlines), !text.isEmpty else {
            return AntigravityBindingModel()
        }
        guard text.hasPrefix("{") else { return AntigravityBindingModel(defaultModel: text) }
        guard let object = (try? JSONSerialization.jsonObject(with: Data(text.utf8))) as? [String: Any] else {
            return AntigravityBindingModel()
        }
        var out = AntigravityBindingModel()
        if let value = object["default"] as? String {
            let trimmed = value.trimmingCharacters(in: .whitespacesAndNewlines)
            if !trimmed.isEmpty { out.defaultModel = trimmed }
        }
        if let entries = object["models"] as? [Any] {
            out.models = entries.compactMap { entry -> AntigravityModelLevels? in
                guard let row = entry as? [String: Any], let id = row["id"] as? String else { return nil }
                let trimmed = id.trimmingCharacters(in: .whitespacesAndNewlines)
                guard !trimmed.isEmpty else { return nil }
                let picked = ((row["levels"] as? [Any]) ?? []).compactMap { ($0 as? String).flatMap(AntigravityLevel.init(rawValue:)) }
                var levels = AntigravityModelLevels(id: trimmed, levels: picked)
                if let raw = row["defaultLevel"] as? String, let level = AntigravityLevel(rawValue: raw), picked.contains(level) {
                    levels.defaultLevel = level
                }
                return levels
            }
        }
        return out
    }

    /// The value to store — or nil when it holds nothing. Levels go out in
    /// the fixed order; a row's default falls back to `defaultLevel(of:)`
    /// when it isn't one of its levels; an emptied `models` stays `[]`. The
    /// keys come out in the desktop's order (`default`, `models`; `id`,
    /// `levels`, `defaultLevel`).
    static func serialize(_ value: AntigravityBindingModel) -> String? {
        var parts: [String] = []
        let defaultModel = value.defaultModel?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        if !defaultModel.isEmpty { parts.append("\"default\":\(quoted(defaultModel))") }
        if let models = value.models {
            let entries: [String] = models.compactMap { row in
                let id = row.id.trimmingCharacters(in: .whitespacesAndNewlines)
                guard !id.isEmpty else { return nil }
                let levels = AntigravityLevel.allCases.filter(row.levels.contains)
                var fields = ["\"id\":\(quoted(id))"]
                if !levels.isEmpty {
                    fields.append("\"levels\":[" + levels.map { quoted($0.rawValue) }.joined(separator: ",") + "]")
                    let level = row.defaultLevel.flatMap { levels.contains($0) ? $0 : nil } ?? defaultLevel(of: levels)
                    if let level { fields.append("\"defaultLevel\":\(quoted(level.rawValue))") }
                }
                return "{" + fields.joined(separator: ",") + "}"
            }
            parts.append("\"models\":[" + entries.joined(separator: ",") + "]")
        }
        return parts.isEmpty ? nil : "{" + parts.joined(separator: ",") + "}"
    }

    /// A JSON string literal, escaped as `JSON.stringify` escapes it.
    private static func quoted(_ s: String) -> String {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.withoutEscapingSlashes]
        guard let data = try? encoder.encode(s) else { return "\"\"" }
        return String(decoding: data, as: UTF8.self)
    }

    /// The level a model starts on when none is picked: high when it has one
    /// (the CLI's own default for its Gemini models), else its first.
    static func defaultLevel(of levels: [AntigravityLevel]) -> AntigravityLevel? {
        levels.contains(.high) ? .high : levels.first
    }

    /// The levels Antigravity's own catalog gives these models (1.5.19/1.5.20),
    /// filled in when such a model is added.
    static let knownLevels: [String: [AntigravityLevel]] = [
        "gemini-4-hydrogen": [.low, .medium, .high, .xhigh],
        "gemini-3.8-flash": [.low, .medium, .high],
    ]

    /// The models `agy acp` 1.5.20 is known to send as base id + level.
    static let splitVerified: Set<String> = [
        "gemini-3.6-flash", "gemini-3.7-flash", "gemini-3.8-flash",
        "gemini-4-argon", "gemini-4-carbon", "gemini-4-hydrogen",
    ]

    /// A row for a model just added: the catalog's levels for it, or none.
    static func row(for id: String) -> AntigravityModelLevels {
        guard let levels = knownLevels[id] else { return AntigravityModelLevels(id: id) }
        return AntigravityModelLevels(id: id, levels: levels, defaultLevel: defaultLevel(of: levels))
    }

    /// The rows replace the gateway's list at launch only once a model has a level.
    static func rowsReplaceList(_ rows: [AntigravityModelLevels]) -> Bool {
        rows.contains { !$0.levels.isEmpty }
    }

    /// Whether `model` — a bare id or one of its `<id>-<level>` variants — is
    /// in the list these rows make.
    static func rowsList(_ rows: [AntigravityModelLevels], _ model: String) -> Bool {
        rows.contains { row in
            row.id == model || row.levels.contains { "\(row.id)-\($0.rawValue)" == model }
        }
    }

    /// Trimmed, non-empty, first occurrence only (desktop `normalizeModelIds`).
    static func normalizeIds(_ ids: [String]) -> [String] {
        var seen = Set<String>()
        return ids.compactMap { raw in
            let id = raw.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !id.isEmpty, seen.insert(id).inserted else { return nil }
            return id
        }
    }

    /// The ids typed into the add field (split on whitespace and commas — a
    /// model id holds neither, the server refuses one that does).
    static func splitTyped(_ text: String) -> [String] {
        text.split(whereSeparator: { $0.isWhitespace || $0 == "," }).map(String.init)
    }

    /// The rows for `ids`, keeping those already there.
    static func rows(for ids: [String], keeping rows: [AntigravityModelLevels]) -> [AntigravityModelLevels] {
        let byId = Dictionary(rows.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
        return normalizeIds(ids).map { byId[$0] ?? row(for: $0) }
    }

    /// `row` with `level` switched, its default kept while still listed.
    static func toggled(_ row: AntigravityModelLevels, _ level: AntigravityLevel) -> AntigravityModelLevels {
        let levels = row.levels.contains(level)
            ? row.levels.filter { $0 != level }
            : AntigravityLevel.allCases.filter { $0 == level || row.levels.contains($0) }
        var next = row
        next.levels = levels
        next.defaultLevel = row.defaultLevel.flatMap { levels.contains($0) ? $0 : nil } ?? defaultLevel(of: levels)
        return next
    }

    /// The rows a panel shows for `provider`: the stored ones when it is the
    /// bound provider, else its models with the levels the catalog knows —
    /// another provider's rows would list models this one may not serve.
    /// `owned` = the user's list (stored, even emptied).
    static func rowsFor(boundProviderId: Int?, bindingModel: String?,
                        provider: ModelProviderInfo?) -> (rows: [AntigravityModelLevels], owned: Bool) {
        if let provider, provider.id == boundProviderId, let stored = parse(bindingModel).models {
            return (stored, true)
        }
        return ((provider?.models ?? []).map { row(for: $0.id) }, false)
    }

    /// A bound save's model value, from the env it writes (`AGY_ACP_DEFAULT_MODEL`
    /// is the default) and the rows. Moving to another provider drops a
    /// default the rows' list doesn't hold — the launch would lead that list
    /// with it, on a model the new provider may not serve. Returns the value
    /// and whether the env's default must go.
    static func bindingModel(env: [String: String], rows: [AntigravityModelLevels], owned: Bool,
                             movingProvider: Bool) -> (model: String?, dropDefault: Bool) {
        var defaultModel = env[AntigravityEnvKeys.defaultModel]?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        var drop = false
        if !defaultModel.isEmpty, movingProvider, rowsReplaceList(rows), !rowsList(rows, defaultModel) {
            drop = true
            defaultModel = ""
        }
        let model = serialize(AntigravityBindingModel(
            defaultModel: defaultModel.isEmpty ? nil : defaultModel,
            models: owned || !rows.isEmpty ? rows : nil))
        return (model, drop)
    }
}
