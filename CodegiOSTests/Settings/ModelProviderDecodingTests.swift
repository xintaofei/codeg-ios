import Foundation
import Testing
@testable import Codeg

/// `list_model_providers` answers in two shapes: V1 (codeg ≤ 0.50.0, one agent
/// per provider) and V2 (≥ 0.50.1, endpoints per message format). Each element
/// is told apart by whether its `endpoints` KEY is there.
@Suite struct ModelProviderDecodingTests {
    static let v1Fixture = #"""
    [{"id": 1, "name": "GW", "api_url": "https://gw/v1", "api_key": "sk-secret", "api_key_masked": "sk-t••••7890",
      "agent_type": "claude_code", "model": "{\"main\":\"glm-5.2\"}", "created_at": "2026-11-01T00:00:00+00:00", "updated_at": "2026-11-01T00:00:00+00:00"},
     {"id": 2, "name": "Codex GW", "api_url": "https://gw/codex", "api_key": "k", "api_key_masked": "••",
      "agent_type": "codex", "model": "gpt-5", "created_at": "x", "updated_at": "x"},
     {"id": 3, "name": "Cline", "api_url": "https://gw/cline", "api_key": "k", "api_key_masked": "••",
      "agent_type": "cline", "model": null, "created_at": "x", "updated_at": "x"}]
    """#

    static let v2Fixture = #"""
    [{"id": 7, "name": "GW", "api_key": "sk-secret", "api_key_masked": "sk-t••••7890",
      "endpoints": [{"protocol": "anthropic_messages", "baseUrl": "https://gw/anthropic"},
                    {"protocol": "openai_chat", "baseUrl": "https://gw/v1"}],
      "models": [{"id": "glm-5.2", "name": "GLM 5.2", "contextWindow": 200000}, {"id": "kimi-k3"}],
      "preset_id": "zhipu",
      "bound_agents": [{"agentType": "claude_code", "protocol": "anthropic_messages"}, {"agentType": "antigravity", "protocol": null}],
      "created_at": "2026-11-29T05:26:21+00:00", "updated_at": "2026-11-29T05:26:21+00:00"},
     {"id": 8, "name": "Broken", "api_key": "", "api_key_masked": "", "endpoints": [], "models": [],
      "preset_id": null, "bound_agents": [], "created_at": "x", "updated_at": "x"}]
    """#

    private func decode(_ json: String) throws -> [ModelProviderInfo] {
        try CodegJSON.rawDecoder.decode([ModelProviderInfo].self, from: Data(json.utf8))
    }

    @Test func v1RowsSynthesizeTheirOneEndpoint() throws {
        let list = try decode(Self.v1Fixture)
        #expect(list.map(\.schema) == [.v1, .v1, .v1])
        #expect(list[0].endpoints == [ProviderEndpoint(protocol: .anthropicMessages, baseUrl: "https://gw/v1")])
        #expect(list[0].legacyAgentType == .claudeCode)
        #expect(list[0].legacyModel == #"{"main":"glm-5.2"}"#)
        #expect(list[0].apiKeyMasked == "sk-t••••7890")
        #expect(list[1].endpoints == [ProviderEndpoint(protocol: .openaiResponses, baseUrl: "https://gw/codex")])
        #expect(list[1].legacyModel == "gpt-5")
        // Only Claude Code, Codex and Gemini could have a provider.
        #expect(list[2].endpoints.isEmpty)
        #expect(list[2].legacyAgentType == AgentType(rawValue: "cline"))
    }

    @Test func v2RowsDecodeEndpointsModelsAndBoundAgents() throws {
        let list = try decode(Self.v2Fixture)
        let gw = list[0]
        #expect(gw.schema == .v2)
        #expect(gw.endpoints.map(\.protocol) == [.anthropicMessages, .openaiChat])
        #expect(gw.endpoints.map(\.baseUrl) == ["https://gw/anthropic", "https://gw/v1"])
        #expect(gw.models == [ProviderModelEntry(id: "glm-5.2", name: "GLM 5.2", contextWindow: 200000),
                              ProviderModelEntry(id: "kimi-k3")])
        #expect(gw.presetId == "zhipu")
        #expect(gw.boundAgents.count == 2)
        #expect(gw.boundAgents[0].agentType == .claudeCode)
        #expect(gw.boundAgents[0].protocol == .anthropicMessages)
        #expect(gw.boundAgents[1].protocol == nil)
        #expect(gw.legacyAgentType == nil && gw.legacyModel == nil)
    }

    /// The server reads an unparseable `endpoints` column as `[]`: the KEY says V2.
    @Test func emptyEndpointsStillReadAsV2() throws {
        let broken = try decode(Self.v2Fixture)[1]
        #expect(broken.schema == .v2)
        #expect(broken.endpoints.isEmpty)
    }

    @Test func unknownProtocolKeepsItsRawString() throws {
        let list = try decode(#"""
        [{"id": 9, "name": "Future", "api_key_masked": "",
          "endpoints": [{"protocol": "bedrock_converse", "baseUrl": "https://b"}], "models": [], "bound_agents": []}]
        """#)
        #expect(list[0].endpoints[0].protocol == .unknown("bedrock_converse"))
        #expect(list[0].endpoints[0].protocol.wire == "bedrock_converse")
        // …and goes back out as it came.
        let encoded = try CodegJSON.encoder.encode(list[0].endpoints)
        #expect(String(decoding: encoded, as: UTF8.self).contains(#""protocol":"bedrock_converse""#))
    }

    @Test func mixedArrayIsSniffedPerElement() throws {
        let list = try decode(#"""
        [{"id": 1, "name": "Old", "api_url": "https://a", "api_key_masked": "", "agent_type": "gemini", "model": "gemini-2.5-pro"},
         {"id": 2, "name": "New", "api_key_masked": "", "endpoints": [{"protocol": "gemini", "baseUrl": "https://g"}]}]
        """#)
        #expect(list.map(\.schema) == [.v1, .v2])
        #expect(list[0].endpoints == [ProviderEndpoint(protocol: .gemini, baseUrl: "https://a")])
    }

    @Test func updateResultReadsTheAffectedCountInEitherShape() throws {
        let v2 = #"{"provider": {"id": 7, "name": "GW", "api_key_masked": "", "endpoints": []}, "affectedRunningSessions": 2}"#
        let v1 = #"{"provider": {"id": 1, "name": "GW", "api_url": "u", "api_key_masked": "", "agent_type": "codex"}, "affectedRunningSessions": 0}"#
        #expect(try CodegJSON.rawDecoder.decode(UpdateModelProviderResult.self, from: Data(v2.utf8)).affectedRunningSessions == 2)
        #expect(try CodegJSON.rawDecoder.decode(UpdateModelProviderResult.self, from: Data(v1.utf8)).affectedRunningSessions == 0)
    }

    /// The agent row carries the binding triple on ≥ 0.50.1 (nulls included)
    /// and only the id before.
    @Test func agentRowReadsTheBindingTriple() throws {
        let v2 = try AgentFixtures.agent(.claudeCode, providerId: 7, protocol: "anthropic_messages", model: #"{"main":"glm"}"#)
        #expect(v2.savedBinding == ProviderBindingArgs(providerId: 7, protocol: "anthropic_messages", model: #"{"main":"glm"}"#))
        let v1 = try AgentFixtures.agent(.claudeCode, providerId: 1)
        #expect(v1.savedBinding == ProviderBindingArgs(providerId: 1, protocol: nil, model: nil))
        let unbound = try AgentFixtures.agent(.claudeCode)
        #expect(unbound.savedBinding == nil)
    }
}

/// Agent rows for the settings tests, decoded the way the app decodes them.
enum AgentFixtures {
    static func agent(
        _ type: AgentType, providerId: Int? = nil, protocol proto: String? = nil, model: String? = nil,
        env: [String: String] = [:], configJson: String? = nil, enabled: Bool = true, v2Keys: Bool = true,
        codexConfigToml: String? = nil, installedVersion: String? = nil
    ) throws -> AcpAgentInfo {
        var row: [String: Any] = [
            "agent_type": type.rawValue, "registry_id": type.rawValue, "name": type.rawValue,
            "description": "", "available": true, "enabled": enabled, "sort_order": 0, "env": env,
        ]
        row["model_provider_id"] = providerId.map { $0 as Any } ?? NSNull()
        if v2Keys || proto != nil || model != nil {
            row["model_provider_protocol"] = proto.map { $0 as Any } ?? NSNull()
            row["model_provider_model"] = model.map { $0 as Any } ?? NSNull()
        }
        if let configJson { row["config_json"] = configJson }
        if let codexConfigToml { row["codex_config_toml"] = codexConfigToml }
        if let installedVersion { row["installed_version"] = installedVersion }
        let data = try JSONSerialization.data(withJSONObject: row)
        return try CodegJSON.decoder.decode(AcpAgentInfo.self, from: data)
    }
}
