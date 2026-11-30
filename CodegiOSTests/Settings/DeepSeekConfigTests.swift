import Foundation
import Testing
@testable import Codeg

/// The DeepSeek panel (plan §B10): env rules (case for case with the
/// desktop's `deepseek-config.test.ts`), the provider routes' wire and rules
/// (`deepseek-provider-routes-editor.test.tsx`), the routes editor's
/// re-read-before-write, and the `anthropic_messages` binding.
@Suite struct DeepSeekConfigTests {
    // MARK: Env

    @Test func writesTheTwoKnobsThePanelOwns() {
        #expect(DeepSeekConfig.buildEnv([:], apiKey: " sk-1 ", baseUrl: " https://gw/anthropic ")
            == ["DEEPSEEK_API_KEY": "sk-1", "DEEPSEEK_BASE_URL": "https://gw/anthropic"])
    }

    @Test func leavesTheBirthModelToTheRawEnvEditor() {
        #expect(DeepSeekConfig.buildEnv(["DEEPSEEK_ACP_MODEL": "deepseek-v4"], apiKey: "k", baseUrl: "")["DEEPSEEK_ACP_MODEL"]
            == "deepseek-v4")
    }

    @Test func deletesRatherThanBlanksAnEmptiedField() {
        let env = DeepSeekConfig.buildEnv(["DEEPSEEK_API_KEY": "old", "DEEPSEEK_BASE_URL": "https://old"], apiKey: "  ", baseUrl: "")
        #expect(env.isEmpty)
    }

    @Test func stripsTrailingSlashesFromTheEndpoint() {
        #expect(DeepSeekConfig.buildEnv([:], apiKey: "", baseUrl: "https://gw/anthropic///")["DEEPSEEK_BASE_URL"] == "https://gw/anthropic")
    }

    @Test func preservesUnrelatedKeysIncludingARealProviderRoute() {
        let env = DeepSeekConfig.buildEnv(["KEEP": "1", "DEEPSEEK_ACP_PROVIDER": "deepseek-official"], apiKey: "", baseUrl: "")
        #expect(env == ["KEEP": "1", "DEEPSEEK_ACP_PROVIDER": "deepseek-official"])
    }

    @Test func dropsAProviderRouteHoldingAURL() {
        #expect(DeepSeekConfig.buildEnv(["DEEPSEEK_ACP_PROVIDER": " HTTPS://api.deepseek.com "], apiKey: "", baseUrl: "").isEmpty)
    }

    @Test func acceptsEmptyMeaningUseTheAdapterDefault() {
        #expect(DeepSeekConfig.isValidBaseUrl(""))
        #expect(DeepSeekConfig.isValidBaseUrl("   "))
    }

    @Test func acceptsHttpURLsAndRejectsAnythingElse() {
        #expect(DeepSeekConfig.isValidBaseUrl("https://api.deepseek.com/anthropic"))
        #expect(DeepSeekConfig.isValidBaseUrl("http://10.0.0.2:8080/v1"))
        #expect(!DeepSeekConfig.isValidBaseUrl("api.deepseek.com"))
        #expect(!DeepSeekConfig.isValidBaseUrl("ftp://gw"))
        #expect(!DeepSeekConfig.isValidBaseUrl("https://"))
    }

    @Test func rejectsAQueryStringOrFragment() {
        #expect(!DeepSeekConfig.isValidBaseUrl("https://gw/v1?api-version=1"))
        #expect(!DeepSeekConfig.isValidBaseUrl("https://gw/v1?"))
        #expect(!DeepSeekConfig.isValidBaseUrl("https://gw/v1#x"))
    }

    @Test func rejectsAnEndpointCarryingCredentials() {
        #expect(!DeepSeekConfig.isValidBaseUrl("https://user:pass@gw/v1"))
        #expect(!DeepSeekConfig.isValidBaseUrl("https://user@gw/v1"))
    }

    @Test func judgesTheRoutesAndPlaceholderOnTheAgentsRelease() {
        #expect(DeepSeekConfig.readsProviderRoutes("0.10.0"))
        #expect(DeepSeekConfig.readsProviderRoutes("v0.12.3"))
        #expect(!DeepSeekConfig.readsProviderRoutes("0.9.2"))
        // Routes need positive evidence: an unreadable version hides them.
        #expect(!DeepSeekConfig.readsProviderRoutes(nil))
        #expect(!DeepSeekConfig.readsProviderRoutes("nightly"))
        #expect(DeepSeekConfig.speaksAnthropicMessages(nil))
        #expect(DeepSeekConfig.basePlaceholder("0.9.0") == "https://api.deepseek.com")
        #expect(DeepSeekConfig.basePlaceholder("0.10.1") == "https://api.deepseek.com/anthropic")
    }

    // MARK: Routes wire

    @Test func decodesTheCamelCaseRoutesDocument() throws {
        let data = Data(#"""
        {"path":"/h/.dsh/deepseek-acp/settings.yaml","exists":true,"configured":true,"source":"/h/.dsh/settings.yaml",
         "routes":[{"id":"opencode-go","apiKeyEnv":"OPENCODE_API_KEY"},
                   {"id":"gw","displayName":"Gateway","api":"openai-completions","baseURL":"https://gw/v1"}],
         "error":null,"invalid":"duplicate"}
        """#.utf8)
        let doc = try CodegJSON.rawDecoder.decode(DeepSeekProviderRoutes.self, from: data)
        #expect(doc.path == "/h/.dsh/deepseek-acp/settings.yaml")
        #expect(doc.configured && doc.exists)
        #expect(doc.source == "/h/.dsh/settings.yaml")
        #expect(doc.routes == [
            DeepSeekProviderRoute(id: "opencode-go", apiKeyEnv: "OPENCODE_API_KEY"),
            DeepSeekProviderRoute(id: "gw", displayName: "Gateway", api: "openai-completions", baseURL: "https://gw/v1"),
        ])
        #expect(doc.error == nil)
        #expect(doc.invalid == "duplicate")
        // The snake_case decoder would leave these keys alone too — but
        // `baseURL` must be read exactly as spelled.
        #expect(try CodegJSON.decoder.decode(DeepSeekProviderRoutes.self, from: data).routes[1].baseURL == "https://gw/v1")
    }

    @Test func encodesRoutesWithBaseURLAndClearingAsNull() throws {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        let body = UpdateDeepSeekProviderRoutesBody(routes: [
            DeepSeekProviderRoute(id: "gw", displayName: nil, apiKeyEnv: "GW_KEY", api: nil, baseURL: "https://gw/v1"),
        ])
        #expect(String(decoding: try encoder.encode(body), as: UTF8.self)
            == #"{"routes":[{"apiKeyEnv":"GW_KEY","baseURL":"https://gw/v1","id":"gw"}]}"#)
        #expect(String(decoding: try encoder.encode(UpdateDeepSeekProviderRoutesBody(routes: nil)), as: UTF8.self)
            == #"{"routes":null}"#)
    }

    // MARK: Routes rules

    @Test func acceptsACatalogRouteWithOnlyACredentialReference() {
        #expect(DeepSeekRoutes.validate([DeepSeekProviderRoute(id: "opencode-go", apiKeyEnv: "OPENCODE_API_KEY")]) == nil)
    }

    @Test func takesAnyNonEmptyRouteIdAsPiAiDoes() {
        #expect(DeepSeekRoutes.validate([DeepSeekProviderRoute(id: "my_gateway"), DeepSeekProviderRoute(id: "Gate Way.2")]) == nil)
    }

    @Test func acceptsEveryProtocolPiAiServes() {
        for api in DeepSeekRoutes.apis { #expect(DeepSeekRoutes.validate([DeepSeekProviderRoute(id: "a", api: api)]) == nil) }
    }

    @Test func rejectsDuplicatedIdsBadReferencesProtocolsAndEndpoints() {
        #expect(DeepSeekRoutes.validate([DeepSeekProviderRoute(id: " ")]) == .missingId(index: 0))
        #expect(DeepSeekRoutes.validate([DeepSeekProviderRoute(id: "a"), DeepSeekProviderRoute(id: " a ")])
            == .duplicateId(index: 1, id: "a"))
        #expect(DeepSeekRoutes.validate([DeepSeekProviderRoute(id: "a", apiKeyEnv: "1KEY")]) == .badApiKeyEnv(index: 0, id: "a"))
        #expect(DeepSeekRoutes.validate([DeepSeekProviderRoute(id: "a", apiKeyEnv: "MY-KEY")]) == .badApiKeyEnv(index: 0, id: "a"))
        #expect(DeepSeekRoutes.validate([DeepSeekProviderRoute(id: "a", apiKeyEnv: "_ok_1")]) == nil)
        #expect(DeepSeekRoutes.validate([DeepSeekProviderRoute(id: "a", api: "grpc")]) == .badApi(index: 0, id: "a"))
        #expect(DeepSeekRoutes.validate([DeepSeekProviderRoute(id: "a", baseURL: "https://gw?x")]) == .badBaseUrl(index: 0, id: "a"))
        #expect(DeepSeekRoutes.validate([DeepSeekProviderRoute(id: "a", baseURL: "https://u:p@gw")]) == .badBaseUrl(index: 0, id: "a"))
    }

    @Test func takesHttpEndpointsWithoutCredentialsOrSuffixes() {
        #expect(DeepSeekConfig.isUsableUrl("https://gw/v1"))
        #expect(!DeepSeekConfig.isUsableUrl("https://gw/v1#frag"))
        #expect(!DeepSeekConfig.isUsableUrl("mailto:x@y"))
    }

    @Test func trimsAndDropsBlankOptionalFields() {
        #expect(DeepSeekRoutes.prune(DeepSeekProviderRoute(id: " gw ", displayName: "  ", apiKeyEnv: " K ", api: "", baseURL: " https://gw "))
            == DeepSeekProviderRoute(id: "gw", apiKeyEnv: "K", baseURL: "https://gw"))
    }

    @Test func comparesADraftToTheStoredRoutesAsSaved() {
        let stored = [DeepSeekProviderRoute(id: "gw", apiKeyEnv: "K")]
        #expect(DeepSeekRoutes.same([DeepSeekProviderRoute(id: " gw ", displayName: "", apiKeyEnv: "K ")], stored))
        #expect(!DeepSeekRoutes.same([DeepSeekProviderRoute(id: "gw", apiKeyEnv: "K2")], stored))
        #expect(!DeepSeekRoutes.same([], stored))
    }

    @Test func keepsAHandDeclaredIdSelectableAndOffersTheNextCuratedOne() {
        let draft = [DeepSeekProviderRoute(id: "anthropic"), DeepSeekProviderRoute(id: "my_gateway")]
        let choices = DeepSeekRoutes.choices(draft)
        #expect(choices.first?.id == "anthropic")
        #expect(choices.last?.id == "my_gateway")
        #expect(DeepSeekRoutes.addable(draft)?.id == "openai")
        #expect(DeepSeekRoutes.providerEnv["opencode-go"] == "OPENCODE_API_KEY")
    }
}

// MARK: - Routes editor

actor FakeDeepSeekRoutes: DeepSeekRoutesBackend {
    nonisolated let serverEndpoint: ServerEndpoint? = nil
    var document: DeepSeekProviderRoutes
    var adapterVersion: String? = "0.10.1"
    var failLoads = false

    func set(failLoads: Bool) { self.failLoads = failLoads }

    func set(adapter: String?) { adapterVersion = adapter }
    func deepSeekAgentVersion() async throws -> String? { adapterVersion }
    private(set) var updates: [[DeepSeekProviderRoute]?] = []

    init(_ document: DeepSeekProviderRoutes) { self.document = document }

    func set(_ document: DeepSeekProviderRoutes) { self.document = document }

    func loadDeepSeekProviderRoutes() async throws -> DeepSeekProviderRoutes {
        if failLoads { throw APIError.transport("offline") }
        return document
    }

    func updateDeepSeekProviderRoutes(_ routes: [DeepSeekProviderRoute]?) async throws {
        updates.append(routes)
        document = DeepSeekProviderRoutes(path: document.path, configured: !(routes ?? []).isEmpty, routes: routes ?? [])
    }
}

@MainActor
@Suite struct DeepSeekRoutesFlowTests {
    static let path = "/h/.dsh/deepseek-acp/settings.yaml"
    static let identity = ServerIdentity(profileID: UUID(), baseURL: URL(string: "http://h")!, token: "t")

    private func capabilities(_ version: String) async -> ServerCapabilities {
        let caps = ServerCapabilities(fetcher: { _ in version })
        caps.setIdentity(Self.identity)
        await caps.fetchTask?.value
        return caps
    }

    @Test func savesAReferenceTheUserTypes() async {
        let fake = FakeDeepSeekRoutes(DeepSeekProviderRoutes(path: Self.path, configured: true,
                                                             routes: [DeepSeekProviderRoute(id: "opencode-go")]))
        let model = DeepSeekRoutesModel(backend: fake, capabilities: await capabilities("0.47.0"))
        await model.load()
        #expect(!model.canSave)
        model.draft[0].apiKeyEnv = " OPENCODE_API_KEY "
        #expect(model.canSave)
        #expect(await model.save() == .saved)
        #expect(await fake.updates == [[DeepSeekProviderRoute(id: "opencode-go", apiKeyEnv: "OPENCODE_API_KEY")]])
        #expect(!model.changed)
    }

    /// The desktop added a route after the phone loaded them: nothing is
    /// written, and the conflict stays — a second Save writes nothing either
    /// — until the user loads the new routes or says to overwrite them.
    @Test func writesNothingOverRoutesChangedElsewhere() async {
        let fake = FakeDeepSeekRoutes(DeepSeekProviderRoutes(path: Self.path, configured: true,
                                                             routes: [DeepSeekProviderRoute(id: "a")]))
        let model = DeepSeekRoutesModel(backend: fake, capabilities: await capabilities("0.50.1"))
        await model.load()
        model.addRoute()
        let desktop = DeepSeekProviderRoutes(path: Self.path, configured: true,
                                             routes: [DeepSeekProviderRoute(id: "a"), DeepSeekProviderRoute(id: "desktop")])
        await fake.set(desktop)
        #expect(await model.save() == .changedElsewhere)
        #expect(model.conflict == desktop)
        #expect(!model.canSave)
        #expect(await model.save() == .changedElsewhere)
        #expect(await fake.updates.isEmpty)
        #expect(model.draft.map(\.id) == ["a", "anthropic"])
        // Loading theirs shows the desktop's route and drops the draft.
        model.loadTheirs()
        #expect(model.conflict == nil)
        #expect(model.draft.map(\.id) == ["a", "desktop"])
        #expect(await fake.updates.isEmpty)
    }

    @Test func overwritesRoutesChangedElsewhereOnlyWhenTold() async {
        let fake = FakeDeepSeekRoutes(DeepSeekProviderRoutes(path: Self.path, configured: true,
                                                             routes: [DeepSeekProviderRoute(id: "a")]))
        let model = DeepSeekRoutesModel(backend: fake, capabilities: await capabilities("0.50.1"))
        await model.load()
        model.addRoute()
        await fake.set(DeepSeekProviderRoutes(path: Self.path, configured: true,
                                              routes: [DeepSeekProviderRoute(id: "desktop")]))
        #expect(await model.save() == .changedElsewhere)
        #expect(await model.overwriteTheirs() == .saved)
        #expect(await fake.updates == [[DeepSeekProviderRoute(id: "a"), DeepSeekProviderRoute(id: "anthropic")]])
    }

    /// "Remove all routes" found the routes changed elsewhere: resolving it
    /// removes them all (re-read, then `null`) — never writes the draft, and
    /// neither a draft save nor another clear goes out while it is open.
    @Test func aConflictedClearResolvesByClearing() async {
        let fake = FakeDeepSeekRoutes(DeepSeekProviderRoutes(path: Self.path, configured: true,
                                                             routes: [DeepSeekProviderRoute(id: "a")]))
        let model = DeepSeekRoutesModel(backend: fake, capabilities: await capabilities("0.50.1"))
        await model.load()
        await fake.set(DeepSeekProviderRoutes(path: Self.path, configured: true,
                                              routes: [DeepSeekProviderRoute(id: "a"), DeepSeekProviderRoute(id: "desktop")]))
        #expect(await model.save(clearing: true) == .changedElsewhere)
        #expect(model.conflictClears)
        #expect(await model.save(clearing: true) == .changedElsewhere)
        #expect(await model.save() == .changedElsewhere)
        #expect(await fake.updates.isEmpty)
        #expect(await model.overwriteTheirs() == .saved)
        #expect(await fake.updates.count == 1)
        #expect(await fake.updates.first! == nil)
    }

    /// "Remove all anyway" approves clearing exactly the routes the conflict
    /// showed. Its re-read failing keeps the conflict open — a later plain
    /// Save stays refused — and the routes changing again re-asks.
    @Test func aFailedRemoveAllAnywayKeepsTheConflictOpen() async {
        let fake = FakeDeepSeekRoutes(DeepSeekProviderRoutes(path: Self.path, configured: true,
                                                             routes: [DeepSeekProviderRoute(id: "a")]))
        let model = DeepSeekRoutesModel(backend: fake, capabilities: await capabilities("0.50.1"))
        await model.load()
        model.draft[0].apiKeyEnv = "K"
        let desktop = DeepSeekProviderRoutes(path: Self.path, configured: true,
                                             routes: [DeepSeekProviderRoute(id: "a"), DeepSeekProviderRoute(id: "desktop")])
        await fake.set(desktop)
        #expect(await model.save(clearing: true) == .changedElsewhere)
        await fake.set(failLoads: true)
        guard case .failed = await model.overwriteTheirs() else { Issue.record("not failed"); return }
        #expect(model.conflict == desktop)
        #expect(model.conflictClears)
        #expect(model.stored?.routes == [DeepSeekProviderRoute(id: "a")])
        await fake.set(failLoads: false)
        #expect(await model.save() == .changedElsewhere)
        #expect(await fake.updates.isEmpty)
        // Changed again since the conflict was shown: asked again, nothing written.
        let again = DeepSeekProviderRoutes(path: Self.path, configured: true, routes: [DeepSeekProviderRoute(id: "third")])
        await fake.set(again)
        #expect(await model.overwriteTheirs() == .changedElsewhere)
        #expect(model.conflict == again)
        #expect(model.conflictClears)
        #expect(await fake.updates.isEmpty)
        #expect(await model.overwriteTheirs() == .saved)
        #expect(await fake.updates.count == 1)
        #expect(await fake.updates.first! == nil)
        #expect(model.conflict == nil)
    }

    /// The bridge on the server was downgraded to a release that reads no
    /// routes while the editor was open: the write is refused.
    @Test func writesNoRoutesForABridgeThatNoLongerReadsThem() async {
        let fake = FakeDeepSeekRoutes(DeepSeekProviderRoutes(path: Self.path, routes: [DeepSeekProviderRoute(id: "a")]))
        let model = DeepSeekRoutesModel(backend: fake, capabilities: await capabilities("0.50.1"))
        await model.load()
        model.draft[0].apiKeyEnv = "K"
        for adapter in ["0.9.4", nil] as [String?] {
            await fake.set(adapter: adapter)
            guard case .failed = await model.save() else { Issue.record("saved for \(adapter ?? "nil")"); return }
        }
        #expect(await fake.updates.isEmpty)
    }

    @Test func clearsEveryRouteWithNull() async {
        let fake = FakeDeepSeekRoutes(DeepSeekProviderRoutes(path: Self.path, configured: true,
                                                             routes: [DeepSeekProviderRoute(id: "a")]))
        let model = DeepSeekRoutesModel(backend: fake, capabilities: await capabilities("0.47.0"))
        await model.load()
        #expect(await model.save(clearing: true) == .saved)
        #expect(await fake.updates.count == 1)
        #expect(await fake.updates.first! == nil)
    }

    @Test func refusesToEditADocumentItCouldNotRead() async {
        let fake = FakeDeepSeekRoutes(DeepSeekProviderRoutes(path: Self.path, configured: true, routes: [], error: "bad yaml"))
        let model = DeepSeekRoutesModel(backend: fake, capabilities: await capabilities("0.47.0"))
        await model.load()
        model.addRoute()
        #expect(!model.canSave)
        guard case .failed = await model.save() else { Issue.record("saved"); return }
        #expect(await fake.updates.isEmpty)
    }

    @Test func offersARepairOfRoutesTheAgentRefuses() async {
        let fake = FakeDeepSeekRoutes(DeepSeekProviderRoutes(path: Self.path, configured: true,
                                                             routes: [DeepSeekProviderRoute(id: "a")], invalid: "nope"))
        let model = DeepSeekRoutesModel(backend: fake, capabilities: await capabilities("0.47.0"))
        await model.load()
        #expect(model.canSave)
    }

    /// Below 0.47 the routes API isn't there: the editor isn't offered and a
    /// write decided on an older reading isn't sent.
    @Test func needsCodeg047() async {
        #expect(!(await capabilities("0.46.2")).shows(.deepseekProviderRoutes))
        #expect((await capabilities("0.47.0")).shows(.deepseekProviderRoutes))
        let fake = FakeDeepSeekRoutes(DeepSeekProviderRoutes(path: Self.path, routes: [DeepSeekProviderRoute(id: "a")]))
        let model = DeepSeekRoutesModel(backend: fake, capabilities: await capabilities("0.46.0"))
        await model.load()
        model.draft[0].apiKeyEnv = "K"
        guard case .failed = await model.save() else { Issue.record("saved"); return }
        #expect(await fake.updates.isEmpty)
    }

    @Test func writesNothingAfterTheServerChanged() async {
        let caps = await capabilities("0.50.1")
        let fake = FakeDeepSeekRoutes(DeepSeekProviderRoutes(path: Self.path, routes: [DeepSeekProviderRoute(id: "a")]))
        let model = DeepSeekRoutesModel(backend: fake, capabilities: caps)
        await model.load()
        model.draft[0].apiKeyEnv = "K"
        caps.setIdentity(ServerIdentity(profileID: UUID(), baseURL: URL(string: "http://other")!, token: "x"))
        await caps.fetchTask?.value
        guard case .failed = await model.save() else { Issue.record("saved"); return }
        #expect(await fake.updates.isEmpty)
    }
}

// MARK: - Panel save

@MainActor
@Suite struct DeepSeekSaveTests {
    static let provider = ModelProviderInfo(
        id: 3, name: "GW", schema: .v2,
        endpoints: [ProviderEndpoint(protocol: .anthropicMessages, baseUrl: "https://gw/anthropic/")])
    static let badUrl = ModelProviderInfo(
        id: 4, name: "Bad", schema: .v2,
        endpoints: [ProviderEndpoint(protocol: .anthropicMessages, baseUrl: "https://gw/v1?x=1")])

    private func save(_ opened: AcpAgentInfo, key: String? = nil, url: String? = nil,
                      binding: DeepSeekSave.Binding) -> DeepSeekSave {
        let shown = DeepSeekConfig.shownPair(opened)
        return DeepSeekSave(openedApiKey: shown.key, openedBaseUrl: shown.url,
                            draftApiKey: key ?? shown.key, draftBaseUrl: url ?? shown.url,
                            bindingOrigin: opened.savedBinding, binding: binding)
    }

    private func setUp(_ row: AcpAgentInfo) async -> (RecordingBackend, AgentsSettingsModel) {
        let backend = RecordingBackend(agents: [row], providers: [Self.provider, Self.badUrl])
        let model = AgentsSettingsModel(backend: backend)
        await model.load()
        return (backend, model)
    }

    /// The key and endpoint are one unit: the phone edits the key while
    /// the desktop moved the endpoint — the phone's key is never paired with
    /// the desktop's endpoint. Stopped for review; overwriting writes the
    /// phone's pair.
    @Test func stopsWhenTheKeyOrEndpointChangedElsewhere() async throws {
        let opened = try AgentFixtures.agent(.deepSeek, env: ["DEEPSEEK_API_KEY": "old", "DEEPSEEK_BASE_URL": "https://a"])
        let (backend, model) = await setUp(opened)
        await backend.set(agents: [try AgentFixtures.agent(.deepSeek, env: ["DEEPSEEK_API_KEY": "old", "DEEPSEEK_BASE_URL": "https://b/",
                                                                            "DEEPSEEK_ACP_MODEL": "m"])])
        #expect(await model.saveDeepSeek(save(opened, key: "new", binding: .custom), ticket: nil)
            == .changedElsewhere([.deepSeekCredentials]))
        #expect(await backend.envWrites.isEmpty)
        #expect(await model.saveDeepSeek(save(opened, key: "new", binding: .custom), ticket: nil,
                                         approved: [.deepSeekCredentials]) == .saved)
        let sent = try #require(await backend.envWrites.last)
        #expect(sent.env == ["DEEPSEEK_API_KEY": "new", "DEEPSEEK_BASE_URL": "https://a", "DEEPSEEK_ACP_MODEL": "m"])
        #expect(sent.binding == nil)
    }

    /// Nothing typed here: the pair is the server's as it is now.
    @Test func anUntouchedPairIsTheLatestOne() async throws {
        let opened = try AgentFixtures.agent(.deepSeek, env: ["DEEPSEEK_API_KEY": "old", "DEEPSEEK_BASE_URL": "https://a"])
        let (backend, model) = await setUp(opened)
        await backend.set(agents: [try AgentFixtures.agent(.deepSeek, env: ["DEEPSEEK_API_KEY": "rotated", "DEEPSEEK_BASE_URL": "https://b"])])
        #expect(await model.saveDeepSeek(save(opened, binding: .untouched), ticket: nil) == .saved)
        #expect(await backend.envWrites.last?.env == ["DEEPSEEK_API_KEY": "rotated", "DEEPSEEK_BASE_URL": "https://b"])
    }

    /// deepseek-acp 0.9.x sends OpenAI Chat: no Anthropic Messages binding
    /// — judged on the row re-read for the save, so a bridge downgraded
    /// while the panel was open is caught.
    @Test func bindsNoProviderForAnAdapterDowngradedSinceThePanelOpened() async throws {
        let opened = try AgentFixtures.agent(.deepSeek, installedVersion: "0.10.2")
        let (backend, model) = await setUp(opened)
        await backend.set(agents: [try AgentFixtures.agent(.deepSeek, installedVersion: "0.9.4")])
        let request = save(opened, binding: .provider(id: 3))
        guard case .failed = await model.saveDeepSeek(request, ticket: nil) else { Issue.record("saved"); return }
        #expect(await backend.envWrites.isEmpty)
        #expect(!DeepSeekConfig.speaksAnthropicMessages("0.9.4"))
        #expect(DeepSeekConfig.speaksAnthropicMessages("0.10.0"))
        await backend.set(agents: [try AgentFixtures.agent(.deepSeek, installedVersion: "0.10.0")])
        #expect(await model.saveDeepSeek(request, ticket: nil) == .saved)
    }

    /// Opened while bound; the desktop then switched to its own endpoint and
    /// key. A save with nothing touched keeps the desktop's pair — the blank
    /// fields a bound row showed are not an unbind.
    @Test func anUntouchedSaveKeepsCredentialsTheDesktopSetSince() async throws {
        let opened = try AgentFixtures.agent(.deepSeek, providerId: 3, protocol: "anthropic_messages",
                                             env: ["DEEPSEEK_BASE_URL": "https://gw/anthropic", "DEEPSEEK_API_KEY": "sk-gw"])
        let (backend, model) = await setUp(opened)
        let desktop = try AgentFixtures.agent(.deepSeek, env: ["DEEPSEEK_BASE_URL": "https://desk", "DEEPSEEK_API_KEY": "sk-desk"])
        await backend.set(agents: [desktop])
        #expect(await model.saveDeepSeek(save(opened, binding: .untouched), ticket: nil) == .saved)
        let sent = try #require(await backend.envWrites.last)
        #expect(sent.binding == nil)
        #expect(sent.env == ["DEEPSEEK_BASE_URL": "https://desk", "DEEPSEEK_API_KEY": "sk-desk"])
    }

    /// Switched from the provider to Custom with both fields left blank; the
    /// desktop then saved its own pair. The prompt lists the pair too — a
    /// blank draft would erase it.
    @Test func aBlankCustomDraftAsksBeforeErasingADesktopPair() async throws {
        let opened = try AgentFixtures.agent(.deepSeek, providerId: 3, protocol: "anthropic_messages",
                                             env: ["DEEPSEEK_BASE_URL": "https://gw/anthropic", "DEEPSEEK_API_KEY": "sk-gw"])
        let (backend, model) = await setUp(opened)
        await backend.set(agents: [try AgentFixtures.agent(.deepSeek, env: ["DEEPSEEK_BASE_URL": "https://desk",
                                                                            "DEEPSEEK_API_KEY": "sk-desk"])])
        let request = save(opened, binding: .custom)
        #expect(request.draftApiKey.isEmpty && request.draftBaseUrl.isEmpty)
        #expect(await model.saveDeepSeek(request, ticket: nil) == .changedElsewhere([.binding, .deepSeekCredentials]))
        #expect(await model.saveDeepSeek(request, ticket: nil, approved: [.binding]) == .changedElsewhere([.deepSeekCredentials]))
        #expect(await backend.envWrites.isEmpty)
    }

    /// A key or endpoint typed under Custom and then left behind by picking a
    /// provider again is not the user's edit.
    @Test func fieldsLeftBehindInAnotherModeDontCount() {
        let abandoned = DeepSeekSave.make(toProvider: true, opened: ("k", "https://a"), typed: ("k", "https://typed"),
                                          bindingOrigin: nil, binding: .provider(id: 3))
        #expect(abandoned.draftBaseUrl == "https://a")
        let custom = DeepSeekSave.make(toProvider: false, opened: ("k", "https://a"), typed: ("k", "https://typed"),
                                       bindingOrigin: nil, binding: .custom)
        #expect(custom.draftBaseUrl == "https://typed")
        var typed = AntigravityFormValues(method: .geminiApiKey, sandbox: true, geminiApiKey: "left-behind")
        let opened = AntigravityFormValues(method: .oauthPersonal)
        let bound = AntigravitySave.make(toProvider: true, opened: opened, typed: typed, bindingOrigin: nil,
                                         binding: .provider(id: 7, protocolChoice: nil, levels: nil))
        #expect(!bound.draft.googleDiffers(from: opened))
        #expect(bound.draft.sandbox)
        typed.sandbox = false
        #expect(AntigravitySave.make(toProvider: false, opened: opened, typed: typed, bindingOrigin: nil,
                                     binding: .google).draft.geminiApiKey == "left-behind")
    }

    /// Everything a save would overwrite is asked about in one prompt, and
    /// nothing is written until every listed item is approved.
    @Test func listsEveryOverwriteInOnePrompt() async throws {
        let opened = try AgentFixtures.agent(.deepSeek, env: ["DEEPSEEK_BASE_URL": "https://a"])
        let (backend, model) = await setUp(opened)
        await backend.set(agents: [try AgentFixtures.agent(.deepSeek, providerId: 3, protocol: "anthropic_messages",
                                                           env: ["DEEPSEEK_BASE_URL": "https://gw/anthropic"])])
        // Bound since: the binding changed, and the pair it shows (blank) too.
        let request = save(opened, key: "typed", binding: .custom)
        #expect(await model.saveDeepSeek(request, ticket: nil) == .changedElsewhere([.binding, .deepSeekCredentials]))
        #expect(await model.saveDeepSeek(request, ticket: nil, approved: [.binding]) == .changedElsewhere([.deepSeekCredentials]))
        #expect(await backend.envWrites.isEmpty)
        #expect(await model.saveDeepSeek(request, ticket: nil, approved: [.binding, .deepSeekCredentials]) == .saved)
        let sent = try #require(await backend.envWrites.last)
        #expect(sent.binding == nil)
        #expect(sent.env == ["DEEPSEEK_BASE_URL": "https://a", "DEEPSEEK_API_KEY": "typed"])
    }

    @Test func refusesAnInvalidEndpoint() async throws {
        let opened = try AgentFixtures.agent(.deepSeek)
        let (backend, model) = await setUp(opened)
        let outcome = await model.saveDeepSeek(save(opened, url: "https://gw?x", binding: .custom), ticket: nil)
        guard case .failed = outcome else { Issue.record("saved"); return }
        #expect(await backend.envWrites.isEmpty)
    }

    /// Binding sends the Anthropic Messages endpoint, the raw env's model,
    /// and leaves no typed key beside the provider's address.
    @Test func bindsTheProvidersAnthropicMessagesEndpoint() async throws {
        let opened = try AgentFixtures.agent(.deepSeek, env: ["DEEPSEEK_API_KEY": "sk-typed", "DEEPSEEK_BASE_URL": "https://mine",
                                                              "DEEPSEEK_ACP_MODEL": " deepseek-v4 ", "DEEPSEEK_ACP_PROVIDER": "https://x"])
        let (backend, model) = await setUp(opened)
        #expect(await model.saveDeepSeek(save(opened, binding: .provider(id: 3)), ticket: nil) == .saved)
        let sent = try #require(await backend.envWrites.last)
        #expect(sent.binding == ProviderBindingArgs(providerId: 3, protocol: "anthropic_messages", model: "deepseek-v4"))
        #expect(sent.env["DEEPSEEK_BASE_URL"] == "https://gw/anthropic")
        #expect(sent.env["DEEPSEEK_API_KEY"] == nil)
        #expect(sent.env["DEEPSEEK_ACP_PROVIDER"] == nil)
        #expect(sent.env["DEEPSEEK_ACP_MODEL"] == " deepseek-v4 ")
    }

    @Test func checksAProvidersEndpointAsATypedOneIs() async throws {
        let opened = try AgentFixtures.agent(.deepSeek)
        let (backend, model) = await setUp(opened)
        let outcome = await model.saveDeepSeek(save(opened, binding: .provider(id: 4)), ticket: nil)
        guard case .failed = outcome else { Issue.record("saved"); return }
        #expect(await backend.envWrites.isEmpty)
    }

    @Test func anUntouchedBindingStaysAsTheServerHasIt() async throws {
        let opened = try AgentFixtures.agent(.deepSeek, providerId: 3, protocol: "anthropic_messages", model: "a",
                                             env: ["DEEPSEEK_BASE_URL": "https://gw/anthropic", "DEEPSEEK_API_KEY": "sk-gw"])
        let (backend, model) = await setUp(opened)
        let latest = try AgentFixtures.agent(.deepSeek, providerId: 3, protocol: "anthropic_messages", model: "b",
                                             env: ["DEEPSEEK_BASE_URL": "https://gw/anthropic", "DEEPSEEK_API_KEY": "sk-gw"])
        await backend.set(agents: [latest])
        #expect(await model.saveDeepSeek(save(opened, binding: .untouched), ticket: nil) == .saved)
        let sent = try #require(await backend.envWrites.last)
        #expect(sent.binding == latest.savedBinding)
        #expect(sent.env == latest.env)
    }

    @Test func asksBeforeUnbindingABindingChangedElsewhere() async throws {
        let opened = try AgentFixtures.agent(.deepSeek)
        let (backend, model) = await setUp(opened)
        await backend.set(agents: [try AgentFixtures.agent(.deepSeek, providerId: 3, protocol: "anthropic_messages")])
        #expect(await model.saveDeepSeek(save(opened, key: "typed", binding: .custom), ticket: nil) == .changedElsewhere([.binding]))
        #expect(await backend.envWrites.isEmpty)
        #expect(await model.saveDeepSeek(save(opened, key: "typed", binding: .custom), ticket: nil, approved: [.binding]) == .saved)
        #expect(await backend.envWrites.last?.binding == nil)
    }
}

@MainActor
@Suite struct DeepSeekUnbindTests {
    /// A bound row's env holds the provider's copies: its fields open empty,
    /// and unbinding writes only what was typed — never the provider's key
    /// beside a new address.
    @Test func unbindingNeverCarriesTheProvidersKey() async throws {
        let bound = try AgentFixtures.agent(.deepSeek, providerId: 3, protocol: "anthropic_messages",
                                            env: ["DEEPSEEK_API_KEY": "sk-provider", "DEEPSEEK_BASE_URL": "https://gw/anthropic"])
        #expect(DeepSeekConfig.shownPair(bound) == ("", ""))
        let backend = RecordingBackend(agents: [bound], providers: [DeepSeekSaveTests.provider])
        let model = AgentsSettingsModel(backend: backend)
        await model.load()
        let save = DeepSeekSave(openedApiKey: "", openedBaseUrl: "", draftApiKey: "", draftBaseUrl: "https://mine",
                                bindingOrigin: bound.savedBinding, binding: .custom)
        #expect(await model.saveDeepSeek(save, ticket: nil) == .saved)
        let sent = try #require(await backend.envWrites.last)
        #expect(sent.binding == nil)
        #expect(sent.env == ["DEEPSEEK_BASE_URL": "https://mine"])
        let unbound = try AgentFixtures.agent(.deepSeek, env: ["DEEPSEEK_API_KEY": "k", "DEEPSEEK_BASE_URL": "https://u"])
        #expect(DeepSeekConfig.shownPair(unbound) == ("k", "https://u"))
    }
}
