import Foundation
import Testing
@testable import Codeg

/// The Antigravity panel's save (plan §3.6, §B5, §A2.4): one env write over
/// the row re-read for it, carrying only what the user changed and the
/// binding as decided now — and only under the reading the panel opened on.
@MainActor
@Suite struct AntigravitySaveTests {
    static let identity = ServerIdentity(profileID: UUID(), baseURL: URL(string: "http://h:3080")!, token: "t")

    static let gateway = ModelProviderInfo(
        id: 7, name: "GW", apiKeyMasked: "sk-…9", schema: .v2,
        endpoints: [ProviderEndpoint(protocol: .gemini, baseUrl: "https://gw/gemini"),
                    ProviderEndpoint(protocol: .openaiChat, baseUrl: "https://gw/v1")],
        models: [ProviderModelEntry(id: "gemini-3.8-flash")])
    static let chatOnly = ModelProviderInfo(
        id: 8, name: "Chat", schema: .v2,
        endpoints: [ProviderEndpoint(protocol: .openaiChat, baseUrl: "https://chat/v1")])

    private final class Version: @unchecked Sendable { var value: String?; init(_ v: String?) { value = v } }

    private func capabilities(_ version: Version) async -> ServerCapabilities {
        let caps = ServerCapabilities(fetcher: { _ in
            guard let v = version.value else { throw URLError(.cannotConnectToHost) }
            return v
        })
        caps.setIdentity(Self.identity)
        await caps.fetchTask?.value
        return caps
    }

    private func setUp(_ rows: [AcpAgentInfo], providers: [ModelProviderInfo] = [gateway])
        async -> (RecordingBackend, AgentsSettingsModel) {
        let backend = RecordingBackend(agents: rows, providers: providers)
        let model = AgentsSettingsModel(backend: backend)
        await model.load()
        return (backend, model)
    }

    private func request(_ opened: AcpAgentInfo, _ edit: (inout AntigravityFormValues) -> Void = { _ in },
                         binding: AntigravitySave.Binding = .untouched) -> AntigravitySave {
        let values = AntigravityFormValues(env: opened.env ?? [:])
        var draft = values
        edit(&draft)
        return AntigravitySave(opened: values, draft: draft, bindingOrigin: opened.savedBinding, binding: binding)
    }

    // MARK: Fields

    /// The desktop changed the sandbox and the key after the phone opened the
    /// panel; the phone only turns telemetry off. The desktop's values stay.
    @Test func untouchedFieldsTakeTheLatestRow() async throws {
        let opened = try AgentFixtures.agent(.antigravity, env: ["AGY_SANDBOX": "0", "AGY_AUTH_METHOD": "gemini-api-key",
                                                                 "GEMINI_API_KEY": "a", "OTHER": "1"])
        let (backend, model) = await setUp([opened])
        let latest = try AgentFixtures.agent(.antigravity, env: ["AGY_SANDBOX": "1", "AGY_AUTH_METHOD": "gemini-api-key",
                                                                 "GEMINI_API_KEY": "b", "OTHER": "2"])
        await backend.set(agents: [latest])
        #expect(await model.saveAntigravity(request(opened) { $0.disableTelemetry = true }, ticket: nil) == .saved)
        let sent = try #require(await backend.envWrites.last)
        #expect(sent.agentType == .antigravity)
        #expect(sent.env == ["AGY_SANDBOX": "1", "AGY_AUTH_METHOD": "gemini-api-key", "GEMINI_API_KEY": "b", "OTHER": "2",
                             "AGY_DISABLE_TELEMETRY": "1", "AGY_DANGEROUSLY_SKIP_PERMISSIONS": "0"])
        #expect(sent.binding == nil)
    }

    /// The Google block is one unit: the phone types a Gemini key while the
    /// desktop switched to the personal sign-in. Stopped for review — never
    /// a silently dropped key, or a key beside a method it doesn't belong to.
    @Test func stopsWhenTheGoogleSettingsChangedElsewhere() async throws {
        let opened = try AgentFixtures.agent(.antigravity, env: ["AGY_AUTH_METHOD": "gemini-api-key", "GEMINI_API_KEY": "a"])
        let (backend, model) = await setUp([opened])
        await backend.set(agents: [try AgentFixtures.agent(.antigravity, env: ["AGY_AUTH_METHOD": "oauth-personal"])])
        let save = request(opened, { $0.geminiApiKey = "b" }, binding: .google)
        #expect(await model.saveAntigravity(save, ticket: nil) == .changedElsewhere([.googleSignIn]))
        #expect(await backend.envWrites.isEmpty)
        #expect(await model.saveAntigravity(save, ticket: nil, approved: [.googleSignIn]) == .saved)
        let sent = try #require(await backend.envWrites.last)
        #expect(sent.env["AGY_AUTH_METHOD"] == "gemini-api-key")
        #expect(sent.env["GEMINI_API_KEY"] == "b")
        // A switch flipped elsewhere with no Google edit here is no conflict.
        await backend.set(agents: [try AgentFixtures.agent(.antigravity, env: ["AGY_AUTH_METHOD": "oauth-personal", "AGY_SANDBOX": "1"])])
        let opened2 = try AgentFixtures.agent(.antigravity, env: ["AGY_AUTH_METHOD": "oauth-personal"])
        #expect(await model.saveAntigravity(request(opened2) { $0.disableTelemetry = true }, ticket: nil) == .saved)
        #expect(await backend.envWrites.last?.env["AGY_SANDBOX"] == "1")
    }

    /// The desktop bound a provider AND changed the Google method while the
    /// phone edited its Google key: both overwrites are asked about at once.
    @Test func listsTheBindingAndTheGoogleSettingsInOnePrompt() async throws {
        let opened = try AgentFixtures.agent(.antigravity, env: ["AGY_AUTH_METHOD": "gemini-api-key", "GEMINI_API_KEY": "a"])
        let (backend, model) = await setUp([opened])
        await backend.set(agents: [try AgentFixtures.agent(.antigravity, providerId: 7, protocol: "openai_chat",
                                                           env: ["AGY_AUTH_METHOD": "oauth-personal"])])
        let save = request(opened, { $0.geminiApiKey = "b" }, binding: .google)
        #expect(await model.saveAntigravity(save, ticket: nil) == .changedElsewhere([.binding, .googleSignIn]))
        #expect(await model.saveAntigravity(save, ticket: nil, approved: [.googleSignIn]) == .changedElsewhere([.binding]))
        #expect(await backend.envWrites.isEmpty)
        #expect(await model.saveAntigravity(save, ticket: nil, approved: [.binding, .googleSignIn]) == .saved)
        let sent = try #require(await backend.envWrites.last)
        #expect(sent.binding == nil)
        #expect(sent.env["GEMINI_API_KEY"] == "b")
        #expect(PanelConflict.summary([.googleSignIn, .binding]).components(separatedBy: "\n").count == 2)
    }

    /// Unbinding makes the Google block active again: it must be complete.
    @Test func unbindingChecksTheGoogleSettingsItActivates() async throws {
        let opened = try AgentFixtures.agent(.antigravity, providerId: 7, protocol: "openai_chat",
                                             env: ["AGY_AUTH_METHOD": "gemini-api-key"])
        let (backend, model) = await setUp([opened])
        guard case .failed = await model.saveAntigravity(request(opened, binding: .google), ticket: nil) else {
            Issue.record("saved an unbind with no Gemini key"); return
        }
        #expect(await backend.envWrites.isEmpty)
    }

    @Test func refusesAnUnboundSaveWhoseMethodLacksItsCredential() async throws {
        let opened = try AgentFixtures.agent(.antigravity)
        let (backend, model) = await setUp([opened])
        let outcome = await model.saveAntigravity(request(opened) { $0.method = .geminiApiKey }, ticket: nil)
        guard case .failed = outcome else { Issue.record("saved: \(outcome)"); return }
        #expect(await backend.envWrites.isEmpty)
    }

    // MARK: Binding

    /// Bound to the gateway's Gemini format with levels; the desktop then
    /// edits the levels; the phone only flips Turbo. The write carries the
    /// latest binding byte for byte, and leaves the Google keys alone.
    @Test func anUntouchedBindingIsTheLatestOneByteForByte() async throws {
        let levelsA = #"{"models":[{"id":"m","levels":["low"],"defaultLevel":"low"}]}"#
        let levelsB = #"{"default":"m","models":[{"id":"m","levels":["low","high"],"defaultLevel":"high"}]}"#
        let env = ["GEMINI_API_KEY": "AIza-kept", "AGY_LLM_GATEWAY_URL": "https://gw/gemini", "AGY_LLM_GATEWAY_API_KEY": "sk-gw"]
        let opened = try AgentFixtures.agent(.antigravity, providerId: 7, protocol: "gemini", model: levelsA, env: env)
        let (backend, model) = await setUp([opened])
        let latest = try AgentFixtures.agent(.antigravity, providerId: 7, protocol: "gemini", model: levelsB, env: env)
        await backend.set(agents: [latest])
        #expect(await model.saveAntigravity(request(opened) { $0.permissionMode = .turbo }, ticket: nil) == .saved)
        let sent = try #require(await backend.envWrites.last)
        #expect(sent.binding == latest.savedBinding)
        #expect(Data(sent.modelProviderModel!.utf8) == Data(levelsB.utf8))
        #expect(sent.env["GEMINI_API_KEY"] == "AIza-kept")
        #expect(sent.env["AGY_AUTH_METHOD"] == nil)
        #expect(sent.env["AGY_LLM_GATEWAY_API_KEY"] == "sk-gw")
        #expect(sent.env["AGY_DANGEROUSLY_SKIP_PERMISSIONS"] == "1")
    }

    @Test func bindsTheProvidersOpenAIChatEndpointAndKeepsTheGoogleSettings() async throws {
        let opened = try AgentFixtures.agent(.antigravity, env: [
            "AGY_AUTH_METHOD": "gemini-api-key", "GEMINI_API_KEY": "AIza", "AGY_ACP_DEFAULT_MODEL": "old-default",
            "AGY_LLM_GATEWAY_API_KEY": "sk-stale",
        ])
        let (backend, model) = await setUp([opened])
        let save = request(opened, binding: .provider(id: 7, protocolChoice: nil, levels: nil))
        #expect(await model.saveAntigravity(save, ticket: nil) == .saved)
        let sent = try #require(await backend.envWrites.last)
        #expect(sent.modelProviderId == 7)
        #expect(sent.modelProviderProtocol == "openai_chat")
        // The provider's models with the levels the catalog knows; the old
        // default isn't in that list, so it goes.
        #expect(sent.modelProviderModel == #"{"models":[{"id":"gemini-3.8-flash","levels":["low","medium","high"],"defaultLevel":"high"}]}"#)
        #expect(sent.env["AGY_ACP_DEFAULT_MODEL"] == nil)
        #expect(sent.env["AGY_LLM_GATEWAY_URL"] == "https://gw/v1")
        #expect(sent.env["AGY_LLM_GATEWAY_API_KEY"] == nil)
        #expect(sent.env["AGY_AUTH_METHOD"] == "gemini-api-key")
        #expect(sent.env["GEMINI_API_KEY"] == "AIza")
    }

    @Test func bindsTheGeminiEndpointWhenItIsPicked() async throws {
        let opened = try AgentFixtures.agent(.antigravity)
        let (backend, model) = await setUp([opened])
        #expect(await model.saveAntigravity(request(opened, binding: .provider(id: 7, protocolChoice: "gemini", levels: nil)),
                                            ticket: nil) == .saved)
        let sent = try #require(await backend.envWrites.last)
        #expect(sent.modelProviderProtocol == "gemini")
        #expect(sent.env["AGY_LLM_GATEWAY_URL"] == "https://gw/gemini")
    }

    @Test func declaresTheLevelsTheUserTicked() async throws {
        let opened = try AgentFixtures.agent(.antigravity, env: ["AGY_ACP_DEFAULT_MODEL": "m-high"])
        let (backend, model) = await setUp([opened])
        let rows = [AntigravityModelLevels(id: "m", levels: [.high, .low], defaultLevel: .low)]
        #expect(await model.saveAntigravity(request(opened, binding: .provider(id: 7, protocolChoice: nil, levels: rows)),
                                            ticket: nil) == .saved)
        let sent = try #require(await backend.envWrites.last)
        #expect(sent.modelProviderModel == #"{"default":"m-high","models":[{"id":"m","levels":["low","high"],"defaultLevel":"low"}]}"#)
        #expect(sent.env["AGY_ACP_DEFAULT_MODEL"] == "m-high")
    }

    @Test func keepsAnEmptiedListRatherThanFillingItAgain() async throws {
        let opened = try AgentFixtures.agent(.antigravity, providerId: 7, protocol: "openai_chat",
                                             model: #"{"models":[{"id":"x"}]}"#)
        let (backend, model) = await setUp([opened])
        #expect(await model.saveAntigravity(request(opened, binding: .provider(id: 7, protocolChoice: "openai_chat", levels: [])),
                                            ticket: nil) == .saved)
        #expect(await backend.envWrites.last?.modelProviderModel == #"{"models":[]}"#)
    }

    /// Switching format on the same provider writes the new endpoint; saving
    /// the same binding again leaves the gateway keys the server maintains.
    @Test func rewritesTheGatewayOnlyForANewProviderOrFormat() async throws {
        let env = ["AGY_LLM_GATEWAY_URL": "https://gw/v1", "AGY_LLM_GATEWAY_API_KEY": "sk-gw"]
        let opened = try AgentFixtures.agent(.antigravity, providerId: 7, protocol: "openai_chat", env: env)
        let (backend, model) = await setUp([opened])
        #expect(await model.saveAntigravity(request(opened, binding: .provider(id: 7, protocolChoice: "openai_chat", levels: [])),
                                            ticket: nil) == .saved)
        #expect(await backend.envWrites.last?.env["AGY_LLM_GATEWAY_API_KEY"] == "sk-gw")
        #expect(await model.saveAntigravity(request(opened, binding: .provider(id: 7, protocolChoice: "gemini", levels: nil)),
                                            ticket: nil) == .saved)
        let moved = try #require(await backend.envWrites.last)
        #expect(moved.env["AGY_LLM_GATEWAY_URL"] == "https://gw/gemini")
        #expect(moved.env["AGY_LLM_GATEWAY_API_KEY"] == nil)
    }

    /// The desktop edited the levels; the phone switches the format. That
    /// is a binding edit over a binding changed elsewhere: asked first — and
    /// once overwritten, the levels left alone are the rows the server
    /// stores NOW (the desktop's), not the ones the panel opened with.
    @Test func untouchedLevelsAreTheLatestStoredRows() async throws {
        let opened = try AgentFixtures.agent(.antigravity, providerId: 7, protocol: "openai_chat",
                                             model: #"{"models":[{"id":"a"}]}"#)
        let (backend, model) = await setUp([opened])
        let latest = try AgentFixtures.agent(.antigravity, providerId: 7, protocol: "openai_chat",
                                             model: #"{"models":[{"id":"b","levels":["max"],"defaultLevel":"max"}]}"#)
        await backend.set(agents: [latest])
        let save = request(opened, binding: .provider(id: 7, protocolChoice: "gemini", levels: nil))
        #expect(await model.saveAntigravity(save, ticket: nil) == .changedElsewhere([.binding]))
        #expect(await backend.envWrites.isEmpty)
        #expect(await model.saveAntigravity(save, ticket: nil, approved: [.binding]) == .saved)
        #expect(await backend.envWrites.last?.modelProviderModel == #"{"models":[{"id":"b","levels":["max"],"defaultLevel":"max"}]}"#)
    }

    @Test func unbindsAndDropsTheGatewayWhenGoogleIsPickedAgain() async throws {
        let opened = try AgentFixtures.agent(.antigravity, providerId: 7, protocol: "openai_chat",
                                             env: ["AGY_LLM_GATEWAY_URL": "https://gw/v1", "AGY_LLM_GATEWAY_API_KEY": "sk"])
        let (backend, model) = await setUp([opened])
        #expect(await model.saveAntigravity(request(opened, binding: .google), ticket: nil) == .saved)
        let sent = try #require(await backend.envWrites.last)
        #expect(sent.binding == nil)
        #expect(sent.env["AGY_LLM_GATEWAY_URL"] == nil)
        #expect(sent.env["AGY_LLM_GATEWAY_API_KEY"] == nil)
        #expect(sent.env["AGY_AUTH_METHOD"] == "oauth-personal")
    }

    @Test func keepsAHandSetGatewayWhenNothingIsBound() async throws {
        let opened = try AgentFixtures.agent(.antigravity, env: ["AGY_LLM_GATEWAY_URL": "https://mine"])
        let (backend, model) = await setUp([opened])
        #expect(await model.saveAntigravity(request(opened) { $0.sandbox = true }, ticket: nil) == .saved)
        #expect(await backend.envWrites.last?.env["AGY_LLM_GATEWAY_URL"] == "https://mine")
    }

    /// The phone opened an unbound panel and picks a provider; the desktop
    /// bound another one meanwhile. Nothing is written until the user says
    /// to overwrite.
    @Test func asksBeforeOverwritingABindingChangedElsewhere() async throws {
        let opened = try AgentFixtures.agent(.antigravity)
        let (backend, model) = await setUp([opened], providers: [Self.gateway, Self.chatOnly])
        await backend.set(agents: [try AgentFixtures.agent(.antigravity, providerId: 8, protocol: "openai_chat")])
        let save = request(opened, binding: .provider(id: 7, protocolChoice: nil, levels: nil))
        #expect(await model.saveAntigravity(save, ticket: nil) == .changedElsewhere([.binding]))
        #expect(await backend.envWrites.isEmpty)
        // Google edits are binding intent too: no silent loss under a new binding.
        #expect(await model.saveAntigravity(request(opened, { $0.method = .oauthBusiness; $0.gcpProject = "p"; $0.gcpLocation = "l" },
                                                    binding: .google), ticket: nil) == .changedElsewhere([.binding]))
        #expect(await backend.envWrites.isEmpty)
        #expect(await model.saveAntigravity(save, ticket: nil, approved: [.binding]) == .saved)
        #expect(await backend.envWrites.last?.modelProviderId == 7)
    }

    @Test func refusesAProviderThatNoLongerExists() async throws {
        let opened = try AgentFixtures.agent(.antigravity)
        let (backend, model) = await setUp([opened], providers: [])
        let outcome = await model.saveAntigravity(request(opened, binding: .provider(id: 7, protocolChoice: nil, levels: nil)), ticket: nil)
        guard case .failed = outcome else { Issue.record("saved: \(outcome)"); return }
        #expect(await backend.envWrites.isEmpty)
    }

    // MARK: Gating

    @Test func showsThePanelFrom050AndTheBindingFrom0501() async {
        for (version, panel, binding) in [("0.49.9", false, false), ("0.50.0", true, false), ("0.50.1", true, true),
                                          ("0.45.0", false, false)] {
            let caps = await capabilities(Version(version))
            #expect(caps.shows(.antigravityPanel) == panel, "\(version)")
            #expect(caps.shows(.antigravityProviderBinding) == binding, "\(version)")
        }
        let unknown = await capabilities(Version(nil))
        #expect(!unknown.shows(.antigravityPanel))
    }

    /// A socket reconnect re-reads /health: the panel stays on screen (shows),
    /// but its writes wait for the answer.
    @Test func aRecheckKeepsThePanelButHoldsItsWrites() async throws {
        let version = Version("0.50.1")
        let caps = await capabilities(version)
        let opened = try AgentFixtures.agent(.antigravity)
        let (backend, model) = await setUp([opened])
        model.capabilities = caps
        let ticket = try #require(caps.ticket())
        version.value = nil
        caps.refresh()
        #expect(caps.shows(.antigravityPanel))
        #expect(caps.state(.antigravityPanel) == .unknown)
        let outcome = await model.saveAntigravity(request(opened) { $0.sandbox = true }, ticket: ticket)
        guard case .failed = outcome else { Issue.record("saved: \(outcome)"); return }
        #expect(await backend.envWrites.isEmpty)
        caps.fetchTask?.cancel()
    }

    @Test func writesNothingAfterTheServerChanged() async throws {
        let caps = await capabilities(Version("0.50.1"))
        let opened = try AgentFixtures.agent(.antigravity)
        let (backend, model) = await setUp([opened])
        model.capabilities = caps
        let ticket = try #require(caps.ticket())
        caps.setIdentity(ServerIdentity(profileID: Self.identity.profileID, baseURL: Self.identity.baseURL, token: "rotated"))
        await caps.fetchTask?.value
        let outcome = await model.saveAntigravity(request(opened) { $0.sandbox = true }, ticket: ticket)
        guard case .failed = outcome else { Issue.record("saved: \(outcome)"); return }
        #expect(await backend.envWrites.isEmpty)
    }

    /// The same address came back as 0.50.0: a binding decided on the
    /// 0.50.1 panel isn't sent (the version is part of the reading).
    @Test func writesNoBindingAfterTheVersionDropped() async throws {
        let version = Version("0.50.1")
        let caps = await capabilities(version)
        let opened = try AgentFixtures.agent(.antigravity)
        let (backend, model) = await setUp([opened])
        model.capabilities = caps
        let ticket = try #require(caps.ticket())
        version.value = "0.50.0"
        caps.refresh()
        await caps.fetchTask?.value
        let outcome = await model.saveAntigravity(request(opened, binding: .provider(id: 7, protocolChoice: nil, levels: nil)),
                                                  ticket: ticket)
        guard case .failed = outcome else { Issue.record("saved: \(outcome)"); return }
        #expect(await backend.envWrites.isEmpty)
        // A fresh 0.50.0 panel can't bind either: the binding needs 0.50.1.
        let fresh = try #require(caps.ticket())
        let again = await model.saveAntigravity(request(opened, binding: .provider(id: 7, protocolChoice: nil, levels: nil)),
                                                ticket: fresh)
        guard case .failed = again else { Issue.record("saved: \(again)"); return }
        #expect(await backend.envWrites.isEmpty)
        // …while its plain fields still save.
        #expect(await model.saveAntigravity(request(opened) { $0.sandbox = true }, ticket: fresh) == .saved)
        #expect(await backend.envWrites.count == 1)
    }

    @Test func savesUnderTheReadingItOpenedOn() async throws {
        let caps = await capabilities(Version("0.50.1"))
        let opened = try AgentFixtures.agent(.antigravity)
        let (backend, model) = await setUp([opened])
        model.capabilities = caps
        let ticket = try #require(caps.ticket())
        #expect(await model.saveAntigravity(request(opened, binding: .provider(id: 7, protocolChoice: nil, levels: nil)),
                                            ticket: ticket) == .saved)
        #expect(await backend.envWrites.count == 1)
    }
}

/// The binding edit a panel's state makes (`AntigravitySave.bindingEdit`).
@Suite struct AntigravityBindingEditTests {
    static let both = ModelProviderInfo(
        id: 7, name: "GW", schema: .v2,
        endpoints: [ProviderEndpoint(protocol: .gemini, baseUrl: "https://gw/gemini"),
                    ProviderEndpoint(protocol: .openaiChat, baseUrl: "https://gw/v1")])
    static let chatOnly = ModelProviderInfo(id: 7, name: "GW", schema: .v2,
                                            endpoints: [ProviderEndpoint(protocol: .openaiChat, baseUrl: "https://gw/v1")])
    static let bound = ProviderBindingArgs(providerId: 7, protocol: "gemini", model: nil)

    @Test func googleIsUntouchedOnlyWhileNothingWasBoundAndNothingGoogleChanged() {
        #expect(AntigravitySave.bindingEdit(toProvider: false, openedBinding: nil, provider: nil, protocolChoice: nil,
                                            levels: nil, googleChanged: false) == .untouched)
        #expect(AntigravitySave.bindingEdit(toProvider: false, openedBinding: nil, provider: nil, protocolChoice: nil,
                                            levels: nil, googleChanged: true) == .google)
        #expect(AntigravitySave.bindingEdit(toProvider: false, openedBinding: Self.bound, provider: nil, protocolChoice: nil,
                                            levels: nil, googleChanged: false) == .google)
    }

    @Test func theOpenedBindingLeftAloneIsUntouched() {
        #expect(AntigravitySave.bindingEdit(toProvider: true, openedBinding: Self.bound, provider: Self.both,
                                            protocolChoice: "gemini", levels: nil, googleChanged: true) == .untouched)
        #expect(AntigravitySave.bindingEdit(toProvider: true, openedBinding: Self.bound, provider: Self.both,
                                            protocolChoice: "openai_chat", levels: nil, googleChanged: false)
            == .provider(id: 7, protocolChoice: "openai_chat", levels: nil))
        #expect(AntigravitySave.bindingEdit(toProvider: true, openedBinding: Self.bound, provider: Self.both,
                                            protocolChoice: "gemini", levels: [], googleChanged: false)
            == .provider(id: 7, protocolChoice: "gemini", levels: []))
        #expect(AntigravitySave.bindingEdit(toProvider: true, openedBinding: nil, provider: Self.both,
                                            protocolChoice: nil, levels: nil, googleChanged: false)
            == .provider(id: 7, protocolChoice: "openai_chat", levels: nil))
    }

    /// U4: stored Gemini, the provider now serves OpenAI Chat only — the
    /// panel's save writes the format it would talk now.
    @Test func aStoredFormatNoLongerServedIsSavedAsTheOneItWouldTalk() {
        #expect(AntigravitySave.staleFormat(openedBinding: Self.bound, provider: Self.chatOnly))
        #expect(!AntigravitySave.staleFormat(openedBinding: Self.bound, provider: Self.both))
        #expect(AntigravitySave.bindingEdit(toProvider: true, openedBinding: Self.bound, provider: Self.chatOnly,
                                            protocolChoice: "gemini", levels: nil, googleChanged: false)
            == .provider(id: 7, protocolChoice: "openai_chat", levels: nil))
    }
}
