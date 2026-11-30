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

    /// What the test's "server" answers: the conversation (nil = draft), the
    /// live snapshot (nil = not connected), and how often the probe ran.
    @MainActor final class Stage {
        var conversationID: Int?
        var snapshot: SessionSnapshot?
        var probes = 0
        init(conversationID: Int?) { self.conversationID = conversationID }
    }

    /// A model over a probe catalog. With `warm`, it first opened as a draft
    /// (the probe ran then, so the app holds that agent's catalog), and only
    /// then became the conversation.
    private func model(
        agent: AgentType, conversationID: Int?, caps: ServerCapabilities?, resolves: ResolveCounter,
        warm: Bool = false, stage: Stage? = nil
    ) async -> AgentOptionsModel {
        let stage = stage ?? Stage(conversationID: conversationID)
        let model = AgentOptionsModel(client: CodegClient(baseURL: Self.identity.baseURL, token: "t"))
        model.capabilities = caps
        model.conversationID = { stage.conversationID }
        model.loadSnapshot = { stage.snapshot }
        model.probeCatalog = { _, _ in
            stage.probes += 1
            return Self.catalog
        }
        model.liveSelectorPoll = (.milliseconds(10), 300)
        model.resolveConnection = {
            await resolves.bump()
            throw APIError.transport("offline")
        }
        if warm {
            stage.conversationID = nil
            model.prepare(agentType: agent, workingDir: "/p")
            for _ in 0..<200 where model.phase != .loaded { try? await Task.sleep(for: .milliseconds(5)) }
            stage.conversationID = conversationID
        }
        model.prepare(agentType: agent, workingDir: "/p")
        for _ in 0..<200 where model.phase == .idle { try? await Task.sleep(for: .milliseconds(5)) }
        // Re-opened on the same agent, the phase doesn't pass through idle:
        // give the sheet's load its turn.
        if warm { try? await Task.sleep(for: .milliseconds(60)) }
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

    /// Review #7 / U9: an existing conversation that isn't connected starts
    /// no agent — no probe, no connection — and says it keeps its settings.
    @Test func existingConversationStartsNoAgent() async {
        let agent = agent("open")
        defer { cleanUp(agent) }
        let resolves = ResolveCounter()
        let stage = Stage(conversationID: 7)
        let model = await model(agent: agent, conversationID: 7, caps: await capabilities("0.50.1"),
                                resolves: resolves, stage: stage)
        #expect(model.phase == .awaitingConnection)
        #expect(stage.probes == 0)
        #expect(await resolves.value == 0)
        #expect(model.sessionSettings(modeTitle: "Mode").isEmpty)
    }

    /// …and fills in once the conversation's own connection publishes its
    /// selectors.
    @Test func liveSelectorsFillTheSheetIn() async throws {
        let agent = agent("live")
        defer { cleanUp(agent) }
        let stage = Stage(conversationID: 7)
        let model = await model(agent: agent, conversationID: 7, caps: await capabilities("0.50.1"),
                                resolves: ResolveCounter(), stage: stage)
        #expect(model.phase == .awaitingConnection)
        stage.snapshot = try CodegJSON.decoder.decode(SessionSnapshot.self, from: Data(#"""
        {"config_options":[{"id":"model","name":"Model","category":"model",
          "kind":{"type":"select","current_value":"b","options":[{"value":"a","name":"A"},{"value":"b","name":"B"}]}}],
         "selectors_ready":true,"available_commands":[]}
        """#.utf8))
        for _ in 0..<300 where model.phase != .loaded { try? await Task.sleep(for: .milliseconds(5)) }
        #expect(model.phase == .loaded && !model.storedSelectionPending)
        #expect(model.sessionSettings(modeTitle: "Mode").first?.choice?.currentValue == "b")
        #expect(stage.probes == 0)
    }

    /// A catalog already held in the app is shown, without the defaults as
    /// its values and without a probe.
    @Test func aHeldCatalogIsShownWithoutTheDefaults() async {
        let agent = agent("held")
        defer { cleanUp(agent) }
        let stage = Stage(conversationID: 7)
        let model = await model(agent: agent, conversationID: 7, caps: await capabilities("0.50.1"),
                                resolves: ResolveCounter(), warm: true, stage: stage)
        #expect(stage.probes == 1)   // the draft's, before it became the conversation
        #expect(model.phase == .loaded && model.storedSelectionPending)
        #expect(model.showsSelection(.config(id: "model")) == false)
        #expect(model.sessionSettings(modeTitle: "Mode").first?.choice?.currentValue == "a")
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
        let model = await model(agent: agent, conversationID: 7, caps: await capabilities("0.47.0"),
                                resolves: ResolveCounter(), warm: true)
        #expect(!model.keepsOwnSelection)
        #expect(!model.storedSelectionPending)
        #expect(model.sessionSettings(modeTitle: "Mode").first?.choice?.currentValue == "c")
    }

    // MARK: Picking

    @Test func pickInExistingConversationIsNotADefault() async {
        let agent = agent("pick")
        defer { cleanUp(agent) }
        let model = await model(agent: agent, conversationID: 7, caps: await capabilities("0.48.0"),
                                resolves: ResolveCounter(), warm: true)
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
        let model = await model(agent: agent, conversationID: 7, caps: await capabilities("0.46.0"),
                                resolves: ResolveCounter(), warm: true)
        model.selectConfig(optionId: "model", valueId: "a")
        #expect(SelectorPrefsStore.prefs(for: agent).configValues?["model"] == "a")
    }
}

private actor ResolveCounter {
    private(set) var value = 0
    func bump() { value += 1 }
}
