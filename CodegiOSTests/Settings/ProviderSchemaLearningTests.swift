import Foundation
import Testing
@testable import Codeg

/// An empty codeg ≤ 0.50.0 (V1) server, behind capabilities that still say
/// 0.50.1: it refuses any V2 body with axum's 422 (`missing field `name``).
private actor EmptyV1Server: ModelProvidersBackend {
    private(set) var accepted: [String] = []
    private(set) var refused = 0

    func listModelProviders() async throws -> [ModelProviderInfo] { [] }

    func createModelProvider(_ draft: ModelProviderDraft, schema: ProviderSchema) async throws -> ProviderSchema {
        try await ProviderShapeFlip.create(draft, schema: schema) { body in
            try await self.receive(body)
        }
    }

    func updateModelProvider(_ change: ModelProviderChange, schema: ProviderSchema) async throws -> (affected: Int, schema: ProviderSchema) {
        throw APIError.transport("unused")
    }

    func deleteModelProvider(id: Int) async throws {}

    private func receive(_ body: any Encodable & Sendable) throws {
        if body is CreateModelProviderV2Body {
            refused += 1
            throw APIError.from(status: 422, body: Data(
                "Failed to deserialize the JSON body into the target type: missing field `name` at line 1 column 90".utf8))
        }
        accepted.append(try JSONValue.decodeRaw(from: CodegJSON.encoder.encode(body)).canonicalString)
    }
}

/// The shape a server speaks is learned from its list, from accepted writes
/// and from the 422 refusing the other shape, and kept for that server even
/// while its list is empty — or a lossy V2 create on an empty V1 server
/// would reopen the V2 editor and fail the same way forever.
@MainActor
@Suite struct ProviderSchemaLearningTests {
    @Test func anEmptyV1ServerReopensTheV1EditorAfterRefusingALossyV2Create() async throws {
        let caps = ServerCapabilities(fetcher: { _ in "0.50.1" })
        caps.setIdentity(ServerIdentity(profileID: UUID(), baseURL: URL(string: "http://10.0.0.2:3080")!, token: "t"))
        await caps.fetchTask?.value
        let server = EmptyV1Server()
        let model = ModelProvidersSettingsModel(backend: server, capabilities: caps)
        await model.load()
        #expect(model.writeSchema(caps) == .v2)   // the version's guess

        let twoEndpoints = ModelProviderDraft(name: "GW", apiKey: "k", endpoints: [
            ProviderEndpoint(protocol: .anthropicMessages, baseUrl: "https://a"),
            ProviderEndpoint(protocol: .openaiChat, baseUrl: "https://o"),
        ])
        await #expect(throws: ProviderShapeChangedError(serverSchema: .v1)) {
            try await model.create(twoEndpoints, schema: model.writeSchema(caps), capabilities: caps)
        }
        #expect(model.items.isEmpty)
        #expect(model.writeSchema(caps) == .v1)   // the editor reopens as V1

        // The editor that was open keeps the shape it was presented in (its
        // draft stays, with the "reopen" error) — what was learned applies at
        // the next open, not under it.
        await #expect(throws: ProviderShapeChangedError(serverSchema: .v1)) {
            try await model.create(twoEndpoints, schema: .v2, capabilities: caps)
        }
        #expect(await server.refused == 2)

        // …and survives the page being opened afresh on the same server.
        let reopened = ModelProvidersSettingsModel(backend: server, capabilities: caps)
        await reopened.load()
        #expect(reopened.writeSchema(caps) == .v1)

        let v1Draft = ModelProviderDraft(
            name: "GW", apiKey: "k", endpoints: ModelProviderInfo.legacyEndpoints(agent: .claudeCode, apiUrl: "https://gw"),
            agentType: .claudeCode)
        try await reopened.create(v1Draft, schema: reopened.writeSchema(caps), capabilities: caps)
        #expect(await server.refused == 2)
        #expect(await server.accepted == [#"{"agentType":"claude_code","apiKey":"k","apiUrl":"https://gw","name":"GW"}"#])
    }

    @Test func anotherServerStartsFromItsOwnVersionAgain() async throws {
        let caps = ServerCapabilities(fetcher: { _ in "0.50.1" })
        caps.setIdentity(ServerIdentity(profileID: UUID(), baseURL: URL(string: "http://10.0.0.2:3080")!, token: "t"))
        await caps.fetchTask?.value
        caps.learnProviderSchema(.v1, under: caps.ticket())
        caps.setIdentity(ServerIdentity(profileID: UUID(), baseURL: URL(string: "http://10.0.0.3:3080")!, token: "t"))
        await caps.fetchTask?.value
        #expect(caps.providerSchema == nil)
        #expect(ModelProvidersSettingsModel(backend: EmptyV1Server(), capabilities: caps).writeSchema(caps) == .v2)
    }
}

/// A provider list answered on demand.
private actor HeldProviders: ModelProvidersBackend {
    private var waiting: [CheckedContinuation<[ModelProviderInfo], Never>] = []

    func listModelProviders() async throws -> [ModelProviderInfo] {
        await withCheckedContinuation { waiting.append($0) }
    }

    func waitForRequest() async {
        while waiting.isEmpty { await Task.yield() }
    }

    func release(_ list: [ModelProviderInfo]) async {
        while waiting.isEmpty { await Task.yield() }
        waiting.removeFirst().resume(returning: list)
    }

    func createModelProvider(_ draft: ModelProviderDraft, schema: ProviderSchema) async throws -> ProviderSchema { schema }
    func updateModelProvider(_ change: ModelProviderChange, schema: ProviderSchema) async throws -> (affected: Int, schema: ProviderSchema) {
        (0, schema)
    }
    func deleteModelProvider(id: Int) async throws {}
}

/// Shape evidence counts only for the server — and version — the request
/// went out to.
@MainActor
@Suite struct ProviderSchemaScopeTests {
    private static let a = ServerIdentity(profileID: UUID(), baseURL: URL(string: "http://10.0.0.2:3080")!, token: "t")
    private static let b = ServerIdentity(profileID: UUID(), baseURL: URL(string: "http://10.0.0.3:3080")!, token: "t")
    private static let v1Provider = ModelProviderInfo(
        id: 1, name: "Old", schema: .v1,
        endpoints: ModelProviderInfo.legacyEndpoints(agent: .claudeCode, apiUrl: "https://a"), legacyAgentType: .claudeCode)

    /// Server A's list answers only after the app moved to server B (and B's
    /// /health came back): it says nothing about B.
    @Test func aLateListFromTheOldServerTeachesNothing() async {
        let caps = ServerCapabilities(fetcher: { _ in "0.50.1" })
        caps.setIdentity(Self.a)
        await caps.fetchTask?.value
        let backend = HeldProviders()
        let model = ModelProvidersSettingsModel(backend: backend, capabilities: caps)
        let load = Task { await model.load() }
        await backend.waitForRequest()     // sent to A
        caps.setIdentity(Self.b)
        await caps.fetchTask?.value
        await backend.release([Self.v1Provider])
        await load.value
        #expect(caps.providerSchema == nil)
    }

    /// An empty page stays open while the server is upgraded: the shape the
    /// old version showed is gone with it, and the next Add follows the
    /// current server.
    @Test func aVersionChangeUnderAnOpenEmptyPageForgetsTheOldShape() async throws {
        let reported = ReportedVersion("0.50.0")
        let caps = ServerCapabilities(fetcher: { _ in await reported.value })
        caps.setIdentity(Self.a)
        await caps.fetchTask?.value
        let model = ModelProvidersSettingsModel(backend: EmptyV1Server(), capabilities: caps)
        await model.load()
        // A V1 write was accepted on 0.50.0: the open page now writes V1.
        let draft = ModelProviderDraft(
            name: "GW", apiKey: "k", endpoints: ModelProviderInfo.legacyEndpoints(agent: .claudeCode, apiUrl: "https://gw"),
            agentType: .claudeCode)
        try await model.create(draft, schema: .v1, capabilities: caps)
        #expect(caps.providerSchema == .v1)
        #expect(model.writeSchema(caps) == .v1)

        // The same address is upgraded and re-read (a reconnect): the same
        // open page's next Add follows 0.50.1, not the shape 0.50.0 showed.
        await reported.set("0.50.1")
        caps.refresh()
        await caps.fetchTask?.value
        #expect(caps.version == SemVer(0, 50, 1))
        #expect(model.writeSchema(caps) == .v2)
    }
}

private actor ReportedVersion {
    private(set) var value: String
    init(_ value: String) { self.value = value }
    func set(_ next: String) { value = next }
}
