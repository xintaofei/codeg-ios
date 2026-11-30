import Foundation
import Testing
@testable import Codeg

/// A V2 server whose list the test (the "desktop") sets; deletes and model
/// listings are recorded.
private actor ProvidersServer: ModelProvidersBackend {
    nonisolated let serverEndpoint: ServerEndpoint? = nil
    var providers: [ModelProviderInfo]
    private(set) var deleted: [Int] = []
    private(set) var listed: [String] = []

    init(_ providers: [ModelProviderInfo]) { self.providers = providers }
    func set(_ providers: [ModelProviderInfo]) { self.providers = providers }

    func listModelProviders() async throws -> [ModelProviderInfo] { providers }
    func createModelProvider(_ draft: ModelProviderDraft, schema: ProviderSchema) async throws -> ProviderSchema { schema }
    func updateModelProvider(_ change: ModelProviderChange, schema: ProviderSchema) async throws -> (affected: Int, schema: ProviderSchema) { (0, schema) }
    func deleteModelProvider(id: Int) async throws {
        deleted.append(id)
        providers.removeAll { $0.id == id }
    }
    func listProviderModels(_ body: ListProviderModelsBody) async throws -> ProviderModelList {
        listed.append(try JSONValue.decodeRaw(from: CodegJSON.encoder.encode(body)).canonicalString)
        return try CodegJSON.decoder.decode(ProviderModelList.self, from: Data(#"""
        {"url":"https://gw/v1/models","models":[{"id":"glm-5.2","displayName":"GLM 5.2","contextWindow":200000},{"id":"kimi-k3"}]}
        """#.utf8))
    }
}

/// Plan §A8 row 4: the 15 desktop templates, fetching a provider's models
/// (with the saved key on an edit), the "Used by" badge and format filter,
/// and the local checks before a delete or an endpoint edit.
@MainActor
@Suite struct ProviderPresetsTests {
    private static func provider(_ id: Int, _ name: String, endpoints: [ProviderProtocol],
                                 bound: [AgentType] = [], presetId: String? = nil) -> ModelProviderInfo {
        ModelProviderInfo(id: id, name: name, schema: .v2,
                          endpoints: endpoints.map { ProviderEndpoint(protocol: $0, baseUrl: "https://gw/\($0.wire)") },
                          presetId: presetId,
                          boundAgents: bound.map { ProviderBoundAgent(agentType: $0, protocol: nil) })
    }

    private static func encode(_ body: some Encodable) throws -> String {
        try JSONValue.decodeRaw(from: CodegJSON.encoder.encode(body)).canonicalString
    }

    // MARK: Templates

    @Test func theDesktopsFifteenTemplates() {
        #expect(ProviderPreset.all.map(\.id) == [
            "anthropic", "openai", "gemini", "deepseek", "moonshot-cn", "moonshot", "zhipu", "zai",
            "bailian", "qwen", "minimax-cn", "minimax", "openrouter", "siliconflow-cn", "siliconflow",
        ])
        #expect(ProviderPreset.all.allSatisfy { !$0.endpoints.isEmpty && URL(string: $0.keysUrl) != nil })
        let zhipu = ProviderPreset.find("zhipu")
        #expect(zhipu?.endpoints.map(\.protocol) == [.anthropicMessages, .openaiChat])
        #expect(zhipu?.endpoints.first?.baseUrl == "https://open.bigmodel.cn/api/anthropic")
        #expect(ProviderPreset.find("nope") == nil)
        #expect(ProviderPreset.find("") == nil)
    }

    @Test func labelsCarryTheRegion() {
        #expect(ProviderPreset.find("openai")?.label == "OpenAI")
        let cn = ProviderPreset.find("moonshot-cn")?.label ?? ""
        let global = ProviderPreset.find("moonshot")?.label ?? ""
        // "Kimi (China)" / "Kimi（国内）", whichever the test runs in.
        #expect(cn.hasPrefix("Kimi") && global.hasPrefix("Kimi") && cn != global && cn != "Kimi")
    }

    @Test func nameFollowsTheTemplateUntilTyped() throws {
        let kimi = try #require(ProviderPreset.find("moonshot-cn"))
        let zhipu = try #require(ProviderPreset.find("zhipu"))
        #expect(ProviderEditing.nameAfterPreset(current: "", previous: nil, next: kimi) == kimi.label)
        #expect(ProviderEditing.nameAfterPreset(current: kimi.label, previous: kimi, next: zhipu) == zhipu.label)
        #expect(ProviderEditing.nameAfterPreset(current: "My GW", previous: kimi, next: zhipu) == "My GW")
    }

    @Test func createCarriesThePresetId() throws {
        let draft = ModelProviderDraft(name: "Zhipu GLM (China)", apiKey: "k",
                                       endpoints: ProviderPreset.find("zhipu")!.endpoints, presetId: "zhipu")
        let text = try Self.encode(draft.v2Body)
        #expect(text.contains(#""presetId":"zhipu""#))
        // No V1 equivalent: a template can't be kept on a V1 server.
        #expect(ProviderShapeFlip.alternate(draft, from: .v2) == nil)
    }

    @Test func editSendsThePresetOnlyWhenChanged() throws {
        let existing = Self.provider(7, "GW", endpoints: [.openaiChat], presetId: "zhipu")
        let same = ModelProviderEditorV2Sheet.change(for: existing, name: "GW", apiKey: "", endpoints: existing.endpoints,
                                                     modelIds: [], presetId: .some("zhipu"))
        #expect(same.presetId == nil)
        let cleared = ModelProviderEditorV2Sheet.change(for: existing, name: "GW", apiKey: "", endpoints: existing.endpoints,
                                                        modelIds: [], presetId: .some(nil))
        #expect(try Self.encode(cleared.v2Body) == #"{"input":{"id":7,"presetId":""}}"#)
        let untouched = ModelProviderEditorV2Sheet.change(for: existing, name: "GW", apiKey: "",
                                                          endpoints: existing.endpoints, modelIds: [])
        #expect(untouched.presetId == nil)
    }

    @Test func aTemplateThisBuildDoesntKnowIsKept() throws {
        let existing = Self.provider(7, "GW", endpoints: [.openaiChat], presetId: "future-vendor")
        let change = ModelProviderEditorV2Sheet.change(for: existing, name: "GW2", apiKey: "", endpoints: existing.endpoints,
                                                       modelIds: [], presetId: .some("future-vendor"))
        #expect(try Self.encode(change.v2Body) == #"{"input":{"id":7,"name":"GW2"}}"#)
    }

    // MARK: Fetching models

    @Test func fetchUsesTheSavedKeyOnAnEdit() throws {
        let endpoint = ProviderEndpoint(protocol: .anthropicMessages, baseUrl: " https://gw/anthropic ")
        let saved = try #require(ProviderEditing.keySource(editing: 7, savedUrls: ["https://GW/anthropic/"],
                                                           url: endpoint.baseUrl, typedKey: ""))
        #expect(try Self.encode(ProviderEditing.modelsBody(endpoint: endpoint, keySource: saved))
            == #"{"params":{"baseUrl":"https://gw/anthropic","keySource":{"kind":"provider","providerId":7},"protocol":"anthropic"}}"#)
        // A typed key goes inline, wherever it's sent.
        let typed = try #require(ProviderEditing.keySource(editing: 7, savedUrls: [], url: "https://other", typedKey: "sk-new"))
        #expect(try Self.encode(typed) == #"{"apiKey":"sk-new","kind":"inline"}"#)
        let inline = try #require(ProviderEditing.keySource(editing: nil, savedUrls: [], url: "https://x", typedKey: "sk-1"))
        #expect(try Self.encode(inline) == #"{"apiKey":"sk-1","kind":"inline"}"#)
        #expect(ProviderEditing.keySource(editing: nil, savedUrls: [], url: "https://x", typedKey: "  ") == nil)
    }

    /// The server sends a provider's stored key to whatever URL it's asked
    /// about: a template or address changed in the form (another vendor) must
    /// not get it — the key has to be typed then.
    @Test func theSavedKeyNeverGoesToAnotherAddress() throws {
        let saved = ["https://gw.example/anthropic", "https://gw.example/v1"]
        #expect(ProviderEditing.keySource(editing: 7, savedUrls: saved, url: "https://api.openai.com/v1", typedKey: "") == nil)
        #expect(ProviderEditing.keySource(editing: 7, savedUrls: saved, url: "https://gw.example/v1/extra", typedKey: "") == nil)
        #expect(ProviderEditing.keySource(editing: 7, savedUrls: saved, url: "", typedKey: "") == nil)
        #expect(ProviderEditing.keySource(editing: 7, savedUrls: saved, url: " HTTPS://GW.example/v1// ", typedKey: "")
            == .provider(id: 7, apiKey: nil))
        // Only scheme and host ignore case: the path and query are as written.
        #expect(ProviderEditing.keySource(editing: 7, savedUrls: saved, url: "https://gw.example/V1", typedKey: "") == nil)
        #expect(ProviderEditing.keySource(editing: 7, savedUrls: ["https://gw.example/v1?Region=EU"],
                                          url: "https://gw.example/v1?region=eu", typedKey: "") == nil)
        // Picking a template replaces the rows with the vendor's URLs.
        let openai = try #require(ProviderPreset.find("openai"))
        let listing = try #require(ProviderEditing.listingEndpoint(openai.endpoints))
        #expect(ProviderEditing.keySource(editing: 7, savedUrls: saved, url: listing.baseUrl, typedKey: "") == nil)
    }

    @Test func listsThroughTheFirstEndpointWithAURL() {
        let endpoints = [ProviderEndpoint(protocol: .gemini, baseUrl: " "),
                         ProviderEndpoint(protocol: .openaiChat, baseUrl: "https://gw/v1")]
        #expect(ProviderEditing.listingEndpoint(endpoints)?.protocol == .openaiChat)
        #expect(ProviderEditing.listingEndpoint([]) == nil)
    }

    @Test func fetchedModelsKeepWhatTheProviderSaid() async throws {
        let server = ProvidersServer([Self.provider(7, "GW", endpoints: [.openaiChat])])
        let model = ModelProvidersSettingsModel(backend: server, capabilities: nil)
        let list = try await model.fetchModels(ProviderEditing.modelsBody(
            endpoint: ProviderEndpoint(protocol: .openaiChat, baseUrl: "https://gw/openai_chat"), keySource: .provider(id: 7, apiKey: nil)))
        #expect(await server.listed.count == 1)
        let fetched = list.models.map(ProviderEditing.entry)
        let entries = ProviderEditing.entries(["kimi-k3", "glm-5.2", "mine", "glm-5.2", " "], known: fetched)
        #expect(try Self.encode(entries)
            == #"[{"id":"kimi-k3"},{"contextWindow":200000,"id":"glm-5.2","name":"GLM 5.2"},{"id":"mine"}]"#)
    }

    /// The server resolves the CURRENT key by id: if the desktop moved the
    /// provider (new URL and key) after this form was read, the new key must
    /// not go to the old address — re-checked against the row as it is now.
    @Test func aSavedKeyFetchIsCheckedAgainstTheRowAsItIsNow() async throws {
        let server = ProvidersServer([Self.provider(7, "GW", endpoints: [.openaiChat])])
        let model = ModelProvidersSettingsModel(backend: server, capabilities: nil)
        let body = ProviderEditing.modelsBody(endpoint: ProviderEndpoint(protocol: .openaiChat, baseUrl: "https://gw/openai_chat"),
                                              keySource: .provider(id: 7, apiKey: nil))
        let moved = ModelProviderInfo(id: 7, name: "GW", schema: .v2,
                                      endpoints: [ProviderEndpoint(protocol: .openaiChat, baseUrl: "https://new.example/v1")])
        await server.set([moved])
        await #expect(throws: ProviderFetchKeyError.addressChanged) { try await model.fetchModels(body) }
        await server.set([])
        await #expect(throws: ProviderFetchKeyError.providerGone) { try await model.fetchModels(body) }
        #expect(await server.listed.isEmpty)
        // A typed key isn't the saved one: no check needed.
        _ = try await model.fetchModels(ProviderEditing.modelsBody(
            endpoint: ProviderEndpoint(protocol: .openaiChat, baseUrl: "https://gw/openai_chat"), keySource: .inline(apiKey: "k")))
        #expect(await server.listed.count == 1)
    }

    /// Compared on the text, never decoded: `%2F` is not `/`. An unchanged
    /// saved URL always matches, and an internationalised host compares
    /// case-aside like any other.
    @Test func urlMatchingKeepsEncodingAndHandlesIDN() {
        #expect(!ProviderEditing.isSavedUrl("https://gw.example/team/a/v1", ["https://gw.example/team%2Fa/v1"]))
        #expect(!ProviderEditing.isSavedUrl("https://gw.example/team%2fa/v1", ["https://gw.example/team%2Fa/v1"]))
        #expect(ProviderEditing.isSavedUrl(" https://gw.example/team%2Fa/v1 ", ["https://gw.example/team%2Fa/v1"]))
        #expect(ProviderEditing.isSavedUrl("weird value", ["weird value"]))
        #expect(ProviderEditing.isSavedUrl("https://模型.Example/v1", ["https://模型.example/v1/"]))
        #expect(!ProviderEditing.isSavedUrl("https://模型.example/V1", ["https://模型.example/v1"]))
        #expect(!ProviderEditing.isSavedUrl("https://gw.example/v1?a=%2F", ["https://gw.example/v1?a=/"]))
        #expect(!ProviderEditing.isSavedUrl("", [""]))
    }

    /// Round 3 #1: split as Codeg's WHATWG parser splits http(s) — a
    /// backslash ends the host — and compared byte for byte, without Unicode
    /// normalization.
    @Test func urlBoundariesAndBytes() {
        #expect(!ProviderEditing.isSavedUrl(#"https://gw.example\TeamA/v1"#, [#"https://gw.example\teama/v1"#]))
        #expect(ProviderEditing.isSavedUrl(#"https://GW.example\TeamA/v1"#, [#"https://gw.example\TeamA/v1"#]))
        let composed = "https://gw.example/caf\u{E9}/v1"
        let decomposed = "https://gw.example/cafe\u{301}/v1"
        #expect(composed == decomposed)   // Swift's own == says equal…
        #expect(!ProviderEditing.isSavedUrl(composed, [decomposed]))   // …Codeg doesn't.
        #expect(!ProviderEditing.isSavedUrl("https://gw.example/v1?q=caf\u{E9}", ["https://gw.example/v1?q=cafe\u{301}"]))
        // Only ASCII letters fold in the host.
        #expect(!ProviderEditing.isSavedUrl("https://\u{130}.example/v1", ["https://i\u{307}.example/v1"]))
        #expect(ProviderEditing.isSavedUrl("HTTPS://Gw.Example/v1", ["https://gw.example/v1"]))
    }

    /// Round 4 #3: an edit to canonically equivalent text is still an edit.
    @Test func providerEditsCompareBytes() {
        let existing = Self.provider(7, "Caf\u{E9}", endpoints: [.openaiChat])
        let decomposedName = "Cafe\u{301}"
        let endpoints = [ProviderEndpoint(protocol: .openaiChat, baseUrl: "https://gw/openai_chat")]
        let change = ModelProviderEditorV2Sheet.change(for: existing, name: decomposedName, apiKey: "",
                                                       endpoints: endpoints, modelIds: [])
        #expect(change.name.map { $0.utf8.elementsEqual(decomposedName.utf8) } == true)
        let moved = [ProviderEndpoint(protocol: .openaiChat, baseUrl: "https://gw/caf\u{E9}")]
        let base = ModelProviderInfo(id: 8, name: "B", schema: .v2,
                                     endpoints: [ProviderEndpoint(protocol: .openaiChat, baseUrl: "https://gw/cafe\u{301}")])
        #expect(ModelProviderEditorV2Sheet.change(for: base, name: "B", apiKey: "", endpoints: moved, modelIds: []).endpoints != nil)
        let v1 = ModelProviderInfo(id: 9, name: "V", schema: .v1, legacyAgentType: .gemini,
                                   legacyModel: "caf\u{E9}", legacyApiUrl: "https://g")
        #expect(ModelProviderEditorSheet.change(for: v1, name: "V", apiUrl: "https://g", apiKey: "",
                                                agentType: .gemini, modelValue: "cafe\u{301}").legacyModel != nil)
    }

    // MARK: The list

    @Test func filterByFormat() {
        let a = Self.provider(1, "A", endpoints: [.anthropicMessages])
        let b = Self.provider(2, "B", endpoints: [.openaiChat, .gemini])
        #expect(ProviderEditing.filter([a, b], by: .gemini).map(\.id) == [2])
        #expect(ProviderEditing.filter([a, b], by: nil).map(\.id) == [1, 2])
        #expect(ProviderEditing.filter([a, b], by: .openaiResponses).isEmpty)
    }

    @Test func usedByListsEachAgentOnce() {
        let p = Self.provider(1, "A", endpoints: [.anthropicMessages, .openaiChat],
                              bound: [.claudeCode, .antigravity, .claudeCode])
        #expect(ProviderEditing.deleteBlockers(p) == [.claudeCode, .antigravity])
    }

    // MARK: Local checks

    @Test func endpointEditWarnsOnlyWhenNoFormatIsLeft() {
        let bound = [ProviderBoundAgent(agentType: .claudeCode, protocol: .anthropicMessages),
                     ProviderBoundAgent(agentType: .antigravity, protocol: .gemini),
                     ProviderBoundAgent(agentType: .other(wire: "future"), protocol: nil)]
        // Antigravity moves from gemini to openai_chat — allowed (the server migrates).
        let toChat = [ProviderEndpoint(protocol: .anthropicMessages, baseUrl: "https://a"),
                      ProviderEndpoint(protocol: .openaiChat, baseUrl: "https://o")]
        #expect(ProviderEditing.agentsLosingAllFormats(bound, endpoints: toChat).isEmpty)
        let onlyChat = [ProviderEndpoint(protocol: .openaiChat, baseUrl: "https://o")]
        #expect(ProviderEditing.agentsLosingAllFormats(bound, endpoints: onlyChat) == [.claudeCode])
    }

    @Test func deleteOfABoundProviderIsStoppedLocally() async {
        let bound = Self.provider(7, "GW", endpoints: [.anthropicMessages], bound: [.claudeCode])
        let server = ProvidersServer([bound])
        let model = ModelProvidersSettingsModel(backend: server, capabilities: nil)
        await model.load()
        await model.delete(bound)
        #expect(await server.deleted.isEmpty)
        // In the user's language, naming the agent as the server would.
        #expect(model.refreshError?.contains("Claude Code") == true)
        #expect(model.items.map(\.id) == [7])
    }

    /// The phone's list says unbound; the desktop has bound it since: the
    /// check reads the row as it is now.
    @Test func deleteChecksTheRowAsItIsNow() async {
        let unbound = Self.provider(7, "GW", endpoints: [.anthropicMessages])
        let server = ProvidersServer([unbound])
        let model = ModelProvidersSettingsModel(backend: server, capabilities: nil)
        await model.load()
        await server.set([Self.provider(7, "GW", endpoints: [.anthropicMessages], bound: [.gemini])])
        await model.delete(unbound)
        #expect(await server.deleted.isEmpty)
        #expect(model.items.first?.boundAgents.map(\.agentType) == [.gemini])
    }

    /// …and the other way: bound on the phone's list, unbound on the desktop since.
    @Test func deleteGoesThroughOnceUnbound() async {
        let bound = Self.provider(7, "GW", endpoints: [.anthropicMessages], bound: [.claudeCode])
        let server = ProvidersServer([bound])
        let model = ModelProvidersSettingsModel(backend: server, capabilities: nil)
        await model.load()
        await server.set([Self.provider(7, "GW", endpoints: [.anthropicMessages])])
        await model.delete(bound)
        #expect(await server.deleted == [7])
        #expect(model.refreshError == nil)
    }

    @Test func deleteAnswerUnderAnotherReadingIsDropped() async {
        let caps = ServerCapabilities(fetcher: { _ in "0.50.1" })
        let a = ServerIdentity(profileID: UUID(), baseURL: URL(string: "http://a")!, token: "t")
        caps.setIdentity(a)
        await caps.fetchTask?.value
        let bound = Self.provider(7, "GW", endpoints: [.anthropicMessages], bound: [.claudeCode])
        let server = SlowListServer([bound], onList: { await MainActor.run {
            caps.setIdentity(ServerIdentity(profileID: UUID(), baseURL: URL(string: "http://b")!, token: "t"))
        } })
        let model = ModelProvidersSettingsModel(backend: server, capabilities: caps)
        await model.delete(bound)
        #expect(await server.deleted.isEmpty)
        #expect(model.items.isEmpty)
    }

    // MARK: V1 editor (review #8)

    @Test func theV1EditorFetchesWithTheSavedKeyAtItsSavedURL() throws {
        let claude = ModelProviderInfo(id: 3, name: "GW", schema: .v1, legacyAgentType: .claudeCode,
                                       legacyModel: #"{"main":"a","haiku":"h","customOption":"x"}"#,
                                       legacyApiUrl: "https://gw.example/anthropic")
        let request = try #require(ModelProviderEditorSheet.fetchRequest(
            editing: claude, agentType: .claudeCode, apiUrl: "https://gw.example/anthropic/", apiKey: ""))
        // Claude Code sends the key as a bearer (ANTHROPIC_AUTH_TOKEN): asked the same way.
        #expect(try Self.encode(request)
            == #"{"params":{"baseUrl":"https://gw.example/anthropic/","keyHeader":"bearer","keySource":{"kind":"provider","providerId":3},"protocol":"anthropic"}}"#)
        // Another address: the saved key stays home; a typed key goes inline.
        #expect(ModelProviderEditorSheet.fetchRequest(editing: claude, agentType: .claudeCode,
                                                      apiUrl: "https://evil.example", apiKey: "") == nil)
        let typed = try #require(ModelProviderEditorSheet.fetchRequest(
            editing: claude, agentType: .claudeCode, apiUrl: "https://evil.example", apiKey: "sk-1"))
        #expect(try Self.encode(typed).contains(#""keySource":{"apiKey":"sk-1","kind":"inline"}"#))
        // Codex lists over OpenAI's protocol, with its usual header.
        let codex = ModelProviderInfo(id: 4, name: "C", schema: .v1, legacyAgentType: .codex, legacyApiUrl: "https://o/v1")
        let codexText = try Self.encode(try #require(ModelProviderEditorSheet.fetchRequest(
            editing: codex, agentType: .codex, apiUrl: "https://o/v1", apiKey: "")))
        #expect(codexText.contains(#""protocol":"openai""#) && !codexText.contains("keyHeader"))
        // A structured Codex model list stays as it is (U2): no slug over it.
        #expect(ModelProviderEditorSheet.isStructuredCodexModel(.codex, #"{"customs":[{"slug":"m"}],"default":"m"}"#))
        #expect(!ModelProviderEditorSheet.isStructuredCodexModel(.codex, "gpt-5"))
        #expect(!ModelProviderEditorSheet.isStructuredCodexModel(.claudeCode, #"{"main":"a"}"#))
        let structured = ModelProviderInfo(id: 5, name: "S", schema: .v1, legacyAgentType: .codex,
                                           legacyModel: #"{"customs":[{"slug":"m"}]}"#, legacyApiUrl: "https://o/v1")
        let untouched = ModelProviderEditorSheet.change(for: structured, name: "S", apiUrl: "https://o/v1", apiKey: "",
                                                        agentType: .codex, modelValue: structured.legacyModel)
        #expect(untouched.legacyModel == nil)
        // Picking a model for Claude fills the main slot and keeps the rest.
        var slots = ClaudeProviderModel.parse(claude.legacyModel)
        slots.main = "picked"
        let merged = try #require(slots.merged(onto: claude.legacyModel))
        #expect(merged == #"{"customOption":"x","haiku":"h","main":"picked"}"#)
    }
}


/// Switches the selected server while answering the list.
private actor SlowListServer: ModelProvidersBackend {
    nonisolated let serverEndpoint: ServerEndpoint? = nil
    let providers: [ModelProviderInfo]
    let onList: @Sendable () async -> Void
    private(set) var deleted: [Int] = []
    init(_ providers: [ModelProviderInfo], onList: @escaping @Sendable () async -> Void) {
        self.providers = providers
        self.onList = onList
    }
    func listModelProviders() async throws -> [ModelProviderInfo] {
        await onList()
        return providers
    }
    func createModelProvider(_ draft: ModelProviderDraft, schema: ProviderSchema) async throws -> ProviderSchema { schema }
    func updateModelProvider(_ change: ModelProviderChange, schema: ProviderSchema) async throws -> (affected: Int, schema: ProviderSchema) { (0, schema) }
    func deleteModelProvider(id: Int) async throws { deleted.append(id) }
}
