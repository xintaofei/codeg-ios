import Foundation
import Testing
@testable import Codeg

/// Plan §D4 / U9: `acp_connect` names the conversation, an existing
/// conversation's picks stay its own on codeg ≥ 0.48 (never written into the
/// agent's defaults), and its options sheet neither pre-connects nor shows the
/// defaults as its values.
@MainActor
@Suite(.serialized) struct PerConversationSelectionTests {
    private static let identity = ServerIdentity(profileID: UUID(), baseURL: URL(string: "http://127.0.0.1:9")!, token: "t")

    private func capabilities(_ version: String) async -> ServerCapabilities {
        let caps = ServerCapabilities(fetcher: { _ in version })
        caps.setIdentity(Self.identity)
        await caps.fetchTask?.value
        return caps
    }

    private static let catalog = AgentOptionsSnapshot(modes: nil, configOptions: [
        SessionConfigOption(id: "model", name: "Model", description: nil, category: "model",
                            kind: .select(currentValue: "a", options: [
                                SessionConfigSelectOption(value: "a", name: "A", description: nil),
                                SessionConfigSelectOption(value: "b", name: "B", description: nil),
                                SessionConfigSelectOption(value: "c", name: "C", description: nil),
                            ], groups: [])),
    ])

    /// A model over a probe catalog, for a conversation (`conversationID`) or
    /// a draft (nil), counting connection resolutions.
    private func model(
        agent: AgentType, conversationID: Int?, caps: ServerCapabilities?, resolves: ResolveCounter
    ) async -> AgentOptionsModel {
        let model = AgentOptionsModel(client: CodegClient(baseURL: Self.identity.baseURL, token: "t"))
        model.capabilities = caps
        model.conversationID = { conversationID }
        model.loadSnapshot = { nil }
        model.probeCatalog = { _, _ in Self.catalog }
        model.resolveConnection = {
            await resolves.bump()
            throw APIError.transport("offline")
        }
        model.prepare(agentType: agent, workingDir: "/p")
        for _ in 0..<200 where model.phase != .loaded { try? await Task.sleep(for: .milliseconds(5)) }
        return model
    }

    private func agent(_ name: String) -> AgentType {
        let agent = AgentType.other(wire: "test-\(name)-\(UUID().uuidString)")
        SelectorPrefsStore.saveConfig(agent: agent, configId: "model", valueId: "c")
        return agent
    }

    private func cleanUp(_ agent: AgentType) {
        SelectorPrefsStore.saveConfig(agent: agent, configId: "model", valueId: nil)
    }

    // MARK: Wire

    @Test func connectBodyCarriesTheConversation() throws {
        let body = CodegClient.connectBody(agentType: .codex, workingDir: "/p", sessionId: "019a",
                                           preferredModeId: nil, preferredConfigValues: nil, conversationId: 42)
        let text = try JSONValue.decodeRaw(from: CodegJSON.encoder.encode(body)).canonicalString
        #expect(text == #"{"agentType":"codex","conversationId":42,"sessionId":"019a","workingDir":"/p"}"#)
    }

    @Test func connectBodyOmitsADraftsConversation() throws {
        for id in [nil, 0, -3] as [Int?] {
            let body = CodegClient.connectBody(agentType: .codex, workingDir: nil, sessionId: nil,
                                               preferredModeId: "plan", preferredConfigValues: ["model": "x"],
                                               conversationId: id)
            let text = try JSONValue.decodeRaw(from: CodegJSON.encoder.encode(body)).canonicalString
            #expect(text == #"{"agentType":"codex","preferredConfigValues":{"model":"x"},"preferredModeId":"plan"}"#)
        }
    }

    // MARK: Opening the sheet

    @Test func existingConversationIsNotPreconnectedNorPrefilled() async {
        let agent = agent("open")
        defer { cleanUp(agent) }
        let resolves = ResolveCounter()
        let model = await model(agent: agent, conversationID: 7, caps: await capabilities("0.50.1"), resolves: resolves)
        #expect(model.phase == .loaded)
        #expect(await resolves.value == 0)
        #expect(model.storedSelectionPending)
        // The saved default ("c") is not shown as this conversation's value.
        #expect(model.showsSelection(.config(id: "model")) == false)
        let setting = model.sessionSettings(modeTitle: "Mode").first
        #expect(setting?.choice?.currentValue == "a")
    }

    @Test func draftStillOpensOnTheDefaults() async {
        let agent = agent("draft")
        defer { cleanUp(agent) }
        let model = await model(agent: agent, conversationID: nil, caps: await capabilities("0.50.1"), resolves: ResolveCounter())
        #expect(!model.storedSelectionPending)
        #expect(model.sessionSettings(modeTitle: "Mode").first?.choice?.currentValue == "c")
        #expect(model.showsSelection(.config(id: "model")))
    }

    @Test func olderServerKeepsTheGlobalMemory() async {
        // codeg 0.47 has no per-conversation memory: the default is the only one.
        let agent = agent("old")
        defer { cleanUp(agent) }
        let model = await model(agent: agent, conversationID: 7, caps: await capabilities("0.47.0"), resolves: ResolveCounter())
        #expect(!model.keepsOwnSelection)
        #expect(!model.storedSelectionPending)
        #expect(model.sessionSettings(modeTitle: "Mode").first?.choice?.currentValue == "c")
    }

    // MARK: Picking

    @Test func pickInExistingConversationIsNotADefault() async {
        let agent = agent("pick")
        defer { cleanUp(agent) }
        let model = await model(agent: agent, conversationID: 7, caps: await capabilities("0.48.0"), resolves: ResolveCounter())
        model.selectConfig(optionId: "model", valueId: "b")
        #expect(SelectorPrefsStore.prefs(for: agent).configValues?["model"] == "c")
        #expect(model.showsSelection(.config(id: "model")))
        // The failed apply reverts the screen but leaves the default alone.
        for _ in 0..<200 where model.selectedConfig["model"] == "b" { try? await Task.sleep(for: .milliseconds(5)) }
        #expect(SelectorPrefsStore.prefs(for: agent).configValues?["model"] == "c")
    }

    @Test func pickInDraftIsRemembered() async {
        let agent = agent("draftpick")
        defer { cleanUp(agent) }
        let model = await model(agent: agent, conversationID: nil, caps: await capabilities("0.50.1"), resolves: ResolveCounter())
        model.selectConfig(optionId: "model", valueId: "b")
        #expect(SelectorPrefsStore.prefs(for: agent).configValues?["model"] == "b")
    }

    @Test func pickOnOlderServerIsRemembered() async {
        let agent = agent("oldpick")
        defer { cleanUp(agent) }
        let model = await model(agent: agent, conversationID: 7, caps: await capabilities("0.46.0"), resolves: ResolveCounter())
        model.selectConfig(optionId: "model", valueId: "a")
        #expect(SelectorPrefsStore.prefs(for: agent).configValues?["model"] == "a")
    }
}

private actor ResolveCounter {
    private(set) var value = 0
    func bump() { value += 1 }
}
