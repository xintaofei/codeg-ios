import Foundation
import Testing
@testable import Codeg

/// A backend whose env write fails with the server's words.
private actor RefusingBackend: AgentSettingsBackend {
    let agents: [AcpAgentInfo]
    let message: String
    init(agents: [AcpAgentInfo], message: String) { self.agents = agents; self.message = message }
    func listAgents() async throws -> [AcpAgentInfo] { agents }
    func listModelProviders() async throws -> [ModelProviderInfo] { [] }
    func updateAgentEnv(_ body: UpdateAgentEnvBody) async throws -> Int {
        throw APIError.server(status: 500, code: "task_execution_failed", message: message)
    }
    func updateAgentConfig(_ body: UpdateAgentConfigBody) async throws -> Int { 0 }
}

/// An enable switch the server refuses says why over the list — and, for a
/// stored format the provider no longer serves, where to fix it (plan U4:
/// no retry with another format).
@MainActor
@Suite struct AgentToggleFailureTests {
    @Test func recognizesTheServersStaleFormatRefusals() {
        #expect(ToggleFailure.isStaleBinding("model provider 7 has no gemini endpoint"))
        #expect(ToggleFailure.isStaleBinding("claude_code cannot talk openai_chat to model provider 7 (task_execution_failed, HTTP 500)"))
        #expect(!ToggleFailure.isStaleBinding("Network error: offline"))
        #expect(!ToggleFailure.isStaleBinding("model provider not found: 7"))
    }

    @Test func aRefusedToggleIsShownAndRevertedWithoutARetry() async throws {
        let row = try AgentFixtures.agent(.antigravity, providerId: 7, protocol: "gemini", enabled: true)
        let backend = RefusingBackend(agents: [row], message: "model provider 7 has no gemini endpoint")
        let model = AgentsSettingsModel(backend: backend)
        await model.load()
        guard case .failed = await model.setEnabled(row, false) else { Issue.record("toggle applied"); return }
        let failure = try #require(model.toggleFailure)
        #expect(failure.agentType == .antigravity)
        #expect(failure.staleBinding)
        #expect(model.agent(.antigravity)?.enabled == true)
    }
}
