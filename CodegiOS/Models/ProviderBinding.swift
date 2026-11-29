import Foundation

/// Which agents can use a model provider, in which wire formats — a port of the
/// server's `acp/provider_binding.rs` (`binding_protocols`) and the desktop's
/// `src/lib/provider-binding.ts`. Keep the table in step with both.
enum ProviderBinding {
    /// The formats `agent` can talk to a provider in, most preferred first.
    /// Empty for an agent that takes no codeg model provider.
    static func protocols(_ agent: AgentType) -> [ProviderProtocol] {
        switch agent {
        case .claudeCode: [.anthropicMessages]
        // codeg's `[model_providers.codeg]` is always `wire_api = "responses"`.
        case .codex: [.openaiResponses]
        case .gemini: [.gemini]
        // Chat Completions first: agy's Gemini format carries a Vertex-style
        // `labels` object most Gemini-compatible gateways reject.
        case .antigravity: [.openaiChat, .gemini]
        case .deepSeek: [.anthropicMessages]
        default: []
        }
    }

    static func acceptsProvider(_ agent: AgentType) -> Bool { !protocols(agent).isEmpty }

    /// The built-in agents that can bind a provider serving `proto`.
    static func agentsTalking(_ proto: ProviderProtocol) -> [AgentType] {
        [.claudeCode, .codex, .gemini, .antigravity, .deepSeek].filter { protocols($0).contains(proto) }
    }

    /// The base URL `provider` serves `proto` at.
    static func endpointUrl(_ provider: ModelProviderInfo, _ proto: ProviderProtocol?) -> String? {
        guard let proto else { return nil }
        return provider.endpoints.first { $0.protocol == proto }?.baseUrl
    }

    /// The formats `agent` could bind `provider` in, in the agent's order.
    static func sharedProtocols(_ agent: AgentType, _ provider: ModelProviderInfo) -> [ProviderProtocol] {
        protocols(agent).filter { endpointUrl(provider, $0) != nil }
    }

    /// Whether `agent` can bind `provider`. A V2 provider by the formats it
    /// serves; a V1 provider belongs to exactly one agent type, and a V1
    /// server refuses any other (`is for X, cannot be bound to Y`).
    static func isCompatible(_ agent: AgentType, _ provider: ModelProviderInfo) -> Bool {
        switch provider.schema {
        case .v1: provider.legacyAgentType == agent
        case .v2: !sharedProtocols(agent, provider).isEmpty
        }
    }

    /// The providers `agent` can bind (by message format, not agent type).
    static func compatibleProviders(_ agent: AgentType, _ providers: [ModelProviderInfo]) -> [ModelProviderInfo] {
        providers.filter { isCompatible(agent, $0) }
    }

    /// The format a binding talks: the stored one while the agent talks it and
    /// the provider still serves it, else the agent's first one the provider
    /// serves (`effectiveProtocol` / `ResolvedBinding::of`).
    static func effectiveProtocol(_ agent: AgentType, _ provider: ModelProviderInfo?, stored: String?) -> ProviderProtocol? {
        guard let provider else { return nil }
        let shared = sharedProtocols(agent, provider)
        if let stored, let match = shared.first(where: { $0.wire == stored }) { return match }
        return shared.first
    }

    // MARK: Binding-managed model keys

    /// Claude slot key → env key (server `CLAUDE_MODEL_KEY_MAP`).
    static let claudeModelKeyMap: [(slot: String, env: String)] = [
        ("main", "ANTHROPIC_MODEL"),
        ("reasoning", "ANTHROPIC_REASONING_MODEL"),
        ("haiku", "ANTHROPIC_DEFAULT_HAIKU_MODEL"),
        ("sonnet", "ANTHROPIC_DEFAULT_SONNET_MODEL"),
        ("opus", "ANTHROPIC_DEFAULT_OPUS_MODEL"),
        ("fable", "ANTHROPIC_DEFAULT_FABLE_MODEL"),
        ("customOption", "ANTHROPIC_CUSTOM_MODEL_OPTION"),
        ("customOptionName", "ANTHROPIC_CUSTOM_MODEL_OPTION_NAME"),
        ("customOptionDescription", "ANTHROPIC_CUSTOM_MODEL_OPTION_DESCRIPTION"),
    ]

    /// The model env keys a binding owns in a native config's `env` object,
    /// with the value each takes from the binding's model value `raw` (nil =
    /// the key is removed) — the server's `parse_provider_model`, for the
    /// agents whose native config this app writes (Claude Code's
    /// `settings.json`, Gemini's `settings.json`). Empty for the rest: Codex's
    /// files follow the binding through the server's own commit coordinator,
    /// and the other agents' settings are edited on the desktop.
    static func configModelEnv(_ agent: AgentType, raw: String?) -> [String: String?] {
        let trimmed = raw?.trimmingCharacters(in: .whitespacesAndNewlines)
        let value = (trimmed?.isEmpty ?? true) ? nil : trimmed
        switch agent {
        case .claudeCode:
            let obj = ClaudeProviderModel.object(value) ?? [:]
            var out: [String: String?] = [:]
            for (slot, env) in claudeModelKeyMap {
                let v = (obj[slot] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines)
                out[env] = (v?.isEmpty ?? true) ? String?.none : v
            }
            return out
        case .gemini:
            return [AgentEnvKeys.Gemini.model: value]
        default:
            return [:]
        }
    }
}

// MARK: - Binding triple

/// What `acp_update_agent_env` binds: the provider, the format to talk to it
/// in, and the agent's own model value for it (`modelProviderId` /
/// `modelProviderProtocol` / `modelProviderModel`). A V2 server overwrites all
/// three columns on every call — an omitted model means "no model" and clears
/// the agent's model keys — so every write carries the whole triple. A V1
/// server reads only the id and ignores the other two.
struct ProviderBindingArgs: Equatable, Hashable, Sendable {
    let providerId: Int
    var `protocol`: String?
    var model: String?
}

extension AcpAgentInfo {
    /// The binding this row has saved, exactly as the server reported it (the
    /// strings are passed back verbatim). Nil when unbound.
    var savedBinding: ProviderBindingArgs? {
        modelProviderId.map {
            ProviderBindingArgs(providerId: $0, protocol: modelProviderProtocol, model: modelProviderModel)
        }
    }
}
