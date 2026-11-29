import Foundation
import Testing
@testable import Codeg

/// The binding rules (`provider_binding.rs` / `provider-binding.ts`).
@Suite struct ProviderBindingTests {
    private func v2(_ id: Int, _ endpoints: [ProviderProtocol]) -> ModelProviderInfo {
        ModelProviderInfo(id: id, name: "P\(id)", schema: .v2,
                          endpoints: endpoints.map { ProviderEndpoint(protocol: $0, baseUrl: "https://\($0.wire)") })
    }

    @Test func ruleTableMatchesTheServer() {
        #expect(ProviderBinding.protocols(.claudeCode) == [.anthropicMessages])
        #expect(ProviderBinding.protocols(.codex) == [.openaiResponses])
        #expect(ProviderBinding.protocols(.gemini) == [.gemini])
        #expect(ProviderBinding.protocols(.antigravity) == [.openaiChat, .gemini])
        #expect(ProviderBinding.protocols(.deepSeek) == [.anthropicMessages])
        #expect(ProviderBinding.protocols(.openCode).isEmpty)
        #expect(ProviderBinding.protocols(.miniMaxCode).isEmpty)
        #expect(!ProviderBinding.acceptsProvider(.cline))
        #expect(ProviderBinding.agentsTalking(.anthropicMessages) == [.claudeCode, .deepSeek])
        #expect(ProviderBinding.agentsTalking(.unknown("bedrock")).isEmpty)
    }

    @Test func v2ProvidersMatchByFormatNotAgentType() {
        let anthropic = v2(1, [.anthropicMessages])
        let chat = v2(2, [.openaiChat])
        let both = v2(3, [.openaiChat, .gemini])
        let list = [anthropic, chat, both]
        #expect(ProviderBinding.compatibleProviders(.claudeCode, list).map(\.id) == [1])
        #expect(ProviderBinding.compatibleProviders(.deepSeek, list).map(\.id) == [1])
        #expect(ProviderBinding.compatibleProviders(.gemini, list).map(\.id) == [3])
        #expect(ProviderBinding.compatibleProviders(.antigravity, list).map(\.id) == [2, 3])
        #expect(ProviderBinding.compatibleProviders(.codex, list).isEmpty)
    }

    @Test func v1ProvidersMatchByTheirAgentType() {
        let claude = ModelProviderInfo(id: 1, name: "C", schema: .v1,
                                       endpoints: ModelProviderInfo.legacyEndpoints(agent: .claudeCode, apiUrl: "https://a"),
                                       legacyAgentType: .claudeCode)
        #expect(ProviderBinding.compatibleProviders(.claudeCode, [claude]).map(\.id) == [1])
        // Same format, but a V1 server refuses a provider of another agent type.
        #expect(ProviderBinding.compatibleProviders(.deepSeek, [claude]).isEmpty)
    }

    @Test func effectiveProtocolKeepsAStoredFormatTheProviderServes() {
        let both = v2(3, [.openaiChat, .gemini])
        #expect(ProviderBinding.effectiveProtocol(.antigravity, both, stored: "gemini") == .gemini)
        // First of the agent's formats by default: Chat Completions before Gemini.
        #expect(ProviderBinding.effectiveProtocol(.antigravity, both, stored: nil) == .openaiChat)
        // A stored format the provider no longer serves, or an unknown one, falls back.
        let chatOnly = v2(2, [.openaiChat])
        #expect(ProviderBinding.effectiveProtocol(.antigravity, chatOnly, stored: "gemini") == .openaiChat)
        #expect(ProviderBinding.effectiveProtocol(.antigravity, both, stored: "bedrock") == .openaiChat)
        #expect(ProviderBinding.effectiveProtocol(.claudeCode, chatOnly, stored: nil) == nil)
        #expect(ProviderBinding.effectiveProtocol(.claudeCode, nil, stored: "anthropic_messages") == nil)
    }

    /// The model keys a binding owns follow `parse_provider_model`: a value
    /// sets the key, anything else removes it.
    @Test func configModelEnvMirrorsTheServer() {
        let claude = ProviderBinding.configModelEnv(.claudeCode, raw: #"{"main":" gw/opus ","fable":"","customOption":"x"}"#)
        #expect(claude["ANTHROPIC_MODEL"] == .some("gw/opus"))
        #expect(claude["ANTHROPIC_DEFAULT_FABLE_MODEL"] == .some(nil))
        #expect(claude["ANTHROPIC_CUSTOM_MODEL_OPTION"] == .some("x"))
        #expect(claude["ANTHROPIC_CUSTOM_MODEL_OPTION_NAME"] == .some(nil))
        #expect(claude.count == 9)
        #expect(ProviderBinding.configModelEnv(.gemini, raw: " gemini-3 ") == ["GEMINI_MODEL": "gemini-3"])
        #expect(ProviderBinding.configModelEnv(.gemini, raw: nil) == ["GEMINI_MODEL": String?.none])
        #expect(ProviderBinding.configModelEnv(.codex, raw: "gpt-5").isEmpty)
    }

    /// Picking another provider keeps the model fields and re-derives the format.
    @Test func selectingAProviderKeepsModelsAndFollowsTheFormat() {
        var draft = AgentDraft()
        draft.modelProviderProtocol = "gemini"
        draft.claudeMainModel = "keep-me"
        draft.selectProvider(v2(2, [.openaiChat]), for: .antigravity)
        #expect(draft.modelProviderId == 2)
        #expect(draft.modelProviderProtocol == "openai_chat")
        #expect(draft.claudeMainModel == "keep-me")
        draft.selectProvider(nil, for: .antigravity)
        #expect(draft.modelProviderId == nil && draft.modelProviderProtocol == nil)
    }

    /// §4.3: the model value an edited binding sends.
    @Test func bindingModelPerAgent() throws {
        var claude = AgentDraft()
        claude.bindingModelRaw = #"{"main":"a","pickerModels":["p"]}"#
        claude.claudeMainModel = "b"
        let merged = ClaudeProviderModel.object(AgentConfig.bindingModel(.claudeCode, claude, schema: .v2))
        #expect(merged?["main"] as? String == "b")
        #expect(merged?["pickerModels"] as? [String] == ["p"])
        #expect(AgentConfig.bindingModel(.claudeCode, claude, schema: .v1) == nil)

        var gemini = AgentDraft()
        gemini.model = "  "
        #expect(AgentConfig.bindingModel(.gemini, gemini, schema: .v2) == nil)
        gemini.model = "gemini-3"
        #expect(AgentConfig.bindingModel(.gemini, gemini, schema: .v2) == "gemini-3")

        var codex = AgentDraft()
        codex.model = "gpt-5"
        codex.bindingModelRaw = #"{"customs":[{"slug":"x"}],"default":"x"}"#
        #expect(AgentConfig.bindingModel(.codex, codex, schema: .v2) == codex.bindingModelRaw)
        codex.bindingModelRaw = "old-slug"
        #expect(AgentConfig.bindingModel(.codex, codex, schema: .v2) == "gpt-5")

        var agy = AgentDraft()
        agy.bindingModelRaw = #"{"default":"m","models":[{"id":"m","levels":["high"]}]}"#
        #expect(AgentConfig.bindingModel(.antigravity, agy, schema: .v2) == agy.bindingModelRaw)
    }
}
