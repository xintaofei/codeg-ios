import Foundation
import Testing
@testable import Codeg

/// A server stand-in for the agent settings writes: answers the lists from
/// whatever the test (the "desktop") last set, and records every write.
private actor RecordingBackend: AgentSettingsBackend {
    var agents: [AcpAgentInfo]
    var providers: [ModelProviderInfo]
    private(set) var envWrites: [UpdateAgentEnvBody] = []
    private(set) var configWrites: [UpdateAgentConfigBody] = []

    init(agents: [AcpAgentInfo], providers: [ModelProviderInfo] = []) {
        self.agents = agents
        self.providers = providers
    }

    func set(agents: [AcpAgentInfo]) { self.agents = agents }

    func listAgents() async throws -> [AcpAgentInfo] { agents }
    func listModelProviders() async throws -> [ModelProviderInfo] { providers }
    func updateAgentEnv(_ body: UpdateAgentEnvBody) async throws -> Int {
        envWrites.append(body)
        return 0
    }
    func updateAgentConfig(_ body: UpdateAgentConfigBody) async throws -> Int {
        configWrites.append(body)
        return 0
    }
}

/// Plan §3.6: every `acp_update_agent_env` re-reads the row and sends ITS
/// binding — a codeg ≥ 0.50.1 server overwrites the binding from the request,
/// and a binding sent without its model clears the agent's models.
@MainActor
@Suite struct AgentBindingWriteTests {
    static let modelA = #"{"main":"glm-a","customOption":"x"}"#
    static let modelB = #"{"main":"glm-b","customOption":"x","pickerModels":["glm-b"]}"#

    private static let gateway = ModelProviderInfo(
        id: 7, name: "GW", schema: .v2,
        endpoints: [ProviderEndpoint(protocol: .anthropicMessages, baseUrl: "https://gw/anthropic"),
                    ProviderEndpoint(protocol: .gemini, baseUrl: "https://gw/gemini")])

    private func envKey(_ body: UpdateAgentConfigBody?, _ key: String) -> Any? {
        guard let text = body?.configJson,
              let config = try? JSONSerialization.jsonObject(with: Data(text.utf8)) as? [String: Any] else { return nil }
        return (config["env"] as? [String: Any])?[key]
    }

    /// The phone loaded model A, the desktop then saved B, the phone toggles
    /// without refreshing: the write carries B, exactly as the server has it.
    @Test func toggleSendsTheLatestRowsBindingByteForByte() async throws {
        let stale = try AgentFixtures.agent(.claudeCode, providerId: 7, protocol: "anthropic_messages", model: Self.modelA)
        let backend = RecordingBackend(agents: [stale])
        let model = AgentsSettingsModel(backend: backend)
        await model.load()

        let latest = try AgentFixtures.agent(.claudeCode, providerId: 7, protocol: "anthropic_messages", model: Self.modelB,
                                             env: ["DESKTOP": "1"])
        await backend.set(agents: [latest])
        let outcome = await model.setEnabled(stale, false)
        guard case .applied = outcome else { Issue.record("toggle not applied: \(outcome)"); return }

        let sent = try #require(await backend.envWrites.last)
        #expect(sent.enabled == false)
        #expect(sent.modelProviderId == 7)
        #expect(sent.modelProviderProtocol == "anthropic_messages")
        #expect(sent.modelProviderModel == Self.modelB)          // not the stale A
        #expect(Data(sent.modelProviderModel!.utf8) == Data(Self.modelB.utf8))
        #expect(sent.env == ["DESKTOP": "1"])
    }

    @Test func toggleOfAV1RowSendsOnlyTheId() async throws {
        let row = try AgentFixtures.agent(.claudeCode, providerId: 1, v2Keys: false)
        let backend = RecordingBackend(agents: [row])
        let model = AgentsSettingsModel(backend: backend)
        await model.load()
        _ = await model.setEnabled(row, false)
        let sent = try #require(await backend.envWrites.last)
        #expect(sent.binding == ProviderBindingArgs(providerId: 1, protocol: nil, model: nil))
    }

    /// Antigravity bound to the gateway's Gemini format, with levels: a toggle
    /// keeps both (not re-derived to openai_chat, not dropped).
    @Test func toggleKeepsAntigravityFormatAndLevels() throws {
        let levels = #"{"default":"m","models":[{"id":"m","levels":["low","high"],"defaultLevel":"high"}]}"#
        let row = try AgentFixtures.agent(.antigravity, providerId: 7, protocol: "gemini", model: levels)
        let body = AgentsSettingsModel.toggleBody(latest: row, enabled: true)
        #expect(body.modelProviderProtocol == "gemini")
        #expect(body.modelProviderModel == levels)
    }

    @Test func piRuntimeSaveKeepsTheLatestBinding() async throws {
        let row = try AgentFixtures.agent(.pi)
        let backend = RecordingBackend(agents: [row])
        let model = AgentsSettingsModel(backend: backend)
        await model.load()
        try await model.updateEnv(.pi, env: ["PI_MODE": "x"])
        let sent = try #require(await backend.envWrites.last)
        #expect(sent.env == ["PI_MODE": "x"])
        #expect(sent.binding == nil)
    }

    // MARK: Detail save

    /// The phone opened an unbound Claude; the desktop then bound it to B; the
    /// phone changes only the effort level. The binding stays B, and the
    /// config patch writes B's models — not the stale (empty) draft's.
    @Test func untouchedBindingSavesTheLatestOne() async throws {
        let opened = try AgentFixtures.agent(.claudeCode, configJson: #"{"effortLevel":"low"}"#)
        let backend = RecordingBackend(agents: [opened], providers: [Self.gateway])
        let model = AgentsSettingsModel(backend: backend)
        await model.load()
        var draft = AgentDraft(agent: opened)
        draft.claudeEffortLevel = .high
        draft.reapply(.claudeCode)

        let bound = try AgentFixtures.agent(.claudeCode, providerId: 7, protocol: "anthropic_messages", model: Self.modelB,
                                            configJson: #"{"effortLevel":"low","env":{"ANTHROPIC_MODEL":"glm-b"}}"#)
        await backend.set(agents: [bound])
        #expect(await model.saveAgentConfig(.claudeCode, draft: draft) == .saved)

        let env = try #require(await backend.envWrites.last)
        #expect(env.binding == bound.savedBinding)
        let config = await backend.configWrites.last
        #expect(envKey(config, "ANTHROPIC_MODEL") as? String == "glm-b")
        #expect(envKey(config, "ANTHROPIC_CUSTOM_MODEL_OPTION") as? String == "x")
        #expect(envKey(config, "ANTHROPIC_REASONING_MODEL") is NSNull)
    }

    /// A V1 server keeps the model on the provider (`model` B) and the binding
    /// has none: the config patch must write B, not delete the keys.
    @Test func v1ClaudeSaveKeepsTheProvidersModel() async throws {
        let provider = ModelProviderInfo(
            id: 1, name: "Old", schema: .v1,
            endpoints: ModelProviderInfo.legacyEndpoints(agent: .claudeCode, apiUrl: "https://old"),
            legacyAgentType: .claudeCode, legacyModel: #"{"main":"model-b"}"#)
        let row = try AgentFixtures.agent(.claudeCode, providerId: 1,
                                          configJson: #"{"env":{"ANTHROPIC_MODEL":"model-b"}}"#, v2Keys: false)
        let backend = RecordingBackend(agents: [row], providers: [provider])
        let model = AgentsSettingsModel(backend: backend)
        await model.load()
        var draft = AgentDraft(agent: row)
        draft.claudeEffortLevel = .medium
        draft.reapply(.claudeCode)
        #expect(await model.saveAgentConfig(.claudeCode, draft: draft) == .saved)

        let config = await backend.configWrites.last
        #expect(envKey(config, "ANTHROPIC_MODEL") as? String == "model-b")
        #expect(try #require(await backend.envWrites.last).binding == ProviderBindingArgs(providerId: 1))
    }

    /// Gemini bound with model A in both the binding and settings.json; the
    /// phone sets B. Both writes carry B.
    @Test func geminiSaveWritesTheNewBindingModel() async throws {
        let row = try AgentFixtures.agent(.gemini, providerId: 7, protocol: "gemini", model: "gemini-a",
                                          configJson: #"{"env":{"GEMINI_MODEL":"gemini-a"}}"#)
        let backend = RecordingBackend(agents: [row], providers: [Self.gateway])
        let model = AgentsSettingsModel(backend: backend)
        await model.load()
        var draft = AgentDraft(agent: row)
        #expect(draft.model == "gemini-a")
        draft.model = "gemini-b"
        draft.reapply(.gemini)
        #expect(await model.saveAgentConfig(.gemini, draft: draft) == .saved)

        let env = try #require(await backend.envWrites.last)
        #expect(env.binding == ProviderBindingArgs(providerId: 7, protocol: "gemini", model: "gemini-b"))
        #expect(envKey(await backend.configWrites.last, "GEMINI_MODEL") as? String == "gemini-b")
    }

    /// Claude's slot edit merges onto the binding's value: `pickerModels` and
    /// the custom option survive.
    @Test func claudeSlotEditKeepsTheOtherKeys() async throws {
        let row = try AgentFixtures.agent(.claudeCode, providerId: 7, protocol: "anthropic_messages", model: Self.modelB)
        let backend = RecordingBackend(agents: [row], providers: [Self.gateway])
        let model = AgentsSettingsModel(backend: backend)
        await model.load()
        var draft = AgentDraft(agent: row)
        #expect(draft.claudeMainModel == "glm-b")
        draft.claudeDefaultHaikuModel = "glm-mini"
        draft.reapply(.claudeCode)
        #expect(await model.saveAgentConfig(.claudeCode, draft: draft) == .saved)

        let sent = try #require(await backend.envWrites.last?.modelProviderModel)
        let obj = try #require(ClaudeProviderModel.object(sent))
        #expect(obj["main"] as? String == "glm-b")
        #expect(obj["haiku"] as? String == "glm-mini")
        #expect(obj["customOption"] as? String == "x")
        #expect(obj["pickerModels"] as? [String] == ["glm-b"])
    }

    /// The user edited the binding, and it changed elsewhere since: nothing
    /// is written until they choose to overwrite.
    @Test func editedBindingThatChangedElsewhereAsksFirst() async throws {
        let opened = try AgentFixtures.agent(.claudeCode, providerId: 7, protocol: "anthropic_messages", model: Self.modelA)
        let backend = RecordingBackend(agents: [opened], providers: [Self.gateway])
        let model = AgentsSettingsModel(backend: backend)
        await model.load()
        var draft = AgentDraft(agent: opened)
        draft.claudeMainModel = "mine"
        draft.reapply(.claudeCode)

        let changed = try AgentFixtures.agent(.claudeCode, providerId: 7, protocol: "anthropic_messages", model: Self.modelB)
        await backend.set(agents: [changed])
        #expect(await model.saveAgentConfig(.claudeCode, draft: draft) == .bindingChangedElsewhere)
        #expect(await backend.envWrites.isEmpty)
        #expect(await backend.configWrites.isEmpty)

        #expect(await model.saveAgentConfig(.claudeCode, draft: draft, overwriteBinding: true) == .saved)
        let sent = try #require(await backend.envWrites.last?.modelProviderModel)
        #expect(ClaudeProviderModel.object(sent)?["main"] as? String == "mine")
    }
}
