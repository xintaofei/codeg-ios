import Foundation
import Testing
@testable import Codeg

/// An empty codeg ≤ 0.50.0 (V1) server, behind capabilities that still say
/// 0.50.1: it refuses any V2 body with axum's 422 (`missing field `name``).
private actor EmptyV1Server: ModelProvidersBackend {
    let serverEndpoint: ServerEndpoint?
    init(at endpoint: ServerEndpoint? = nil) { serverEndpoint = endpoint }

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
    let serverEndpoint: ServerEndpoint?
    init(at endpoint: ServerEndpoint? = nil) { serverEndpoint = endpoint }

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

/// A V1 server whose list answers at once and whose create waits for the
/// test.
private actor HeldWriteV1Server: ModelProvidersBackend {
    let serverEndpoint: ServerEndpoint?
    init(at endpoint: ServerEndpoint) { serverEndpoint = endpoint }
    private var waiting: [CheckedContinuation<Void, Never>] = []
    private(set) var lists = 0

    static let provider = ModelProviderInfo(
        id: 1, name: "Old", schema: .v1,
        endpoints: ModelProviderInfo.legacyEndpoints(agent: .claudeCode, apiUrl: "https://a"), legacyAgentType: .claudeCode)

    func listModelProviders() async throws -> [ModelProviderInfo] {
        lists += 1
        return [Self.provider]
    }
    func createModelProvider(_ draft: ModelProviderDraft, schema: ProviderSchema) async throws -> ProviderSchema {
        await withCheckedContinuation { waiting.append($0) }
        return .v1
    }
    func waitForWrite() async { while waiting.isEmpty { await Task.yield() } }
    func release() { waiting.removeFirst().resume() }
    func updateModelProvider(_ change: ModelProviderChange, schema: ProviderSchema) async throws -> (affected: Int, schema: ProviderSchema) {
        (0, schema)
    }
    func deleteModelProvider(id: Int) async throws {}
}

/// An empty V2 server.
private actor EmptyV2Server: ModelProvidersBackend {
    let serverEndpoint: ServerEndpoint?
    init(at endpoint: ServerEndpoint) { serverEndpoint = endpoint }
    func listModelProviders() async throws -> [ModelProviderInfo] { [] }
    func createModelProvider(_ draft: ModelProviderDraft, schema: ProviderSchema) async throws -> ProviderSchema { schema }
    func updateModelProvider(_ change: ModelProviderChange, schema: ProviderSchema) async throws -> (affected: Int, schema: ProviderSchema) {
        (0, schema)
    }
    func deleteModelProvider(id: Int) async throws {}
}

/// A page's answers belong to the server its client talks to, and to the
/// reading they were read under.
@MainActor
@Suite struct ProviderSchemaBackendScopeTests {
    private static let a = ServerIdentity(profileID: UUID(), baseURL: URL(string: "http://10.0.0.2:3080")!, token: "ta")
    private static let b = ServerIdentity(profileID: UUID(), baseURL: URL(string: "http://10.0.0.3:3080")!, token: "tb")

    /// A save to V1 server A finishes after the app switched to empty V2
    /// server B. Neither the save nor the old page's follow-up read (which
    /// would go to A) teaches B anything: B's Add stays V2.
    @Test func aSaveToTheOldServerFinishingAfterASwitchTeachesTheNewOneNothing() async throws {
        let caps = ServerCapabilities(fetcher: { identity in identity.token == "ta" ? "0.50.0" : "0.50.1" })
        caps.setIdentity(Self.a)
        await caps.fetchTask?.value
        let serverA = HeldWriteV1Server(at: ServerEndpoint(Self.a))
        let pageA = ModelProvidersSettingsModel(backend: serverA, capabilities: caps)
        await pageA.load()
        let draft = ModelProviderDraft(
            name: "GW", apiKey: "k", endpoints: ModelProviderInfo.legacyEndpoints(agent: .claudeCode, apiUrl: "https://gw"),
            agentType: .claudeCode)
        let save = Task { try await pageA.create(draft, schema: .v1, capabilities: caps) }
        await serverA.waitForWrite()

        caps.setIdentity(Self.b)
        await caps.fetchTask?.value
        #expect(caps.version == SemVer(0, 50, 1))
        await serverA.release()
        try await save.value
        #expect(await serverA.lists == 1)          // no post-save re-read of A under B
        #expect(caps.providerSchema == nil)

        let pageB = ModelProvidersSettingsModel(backend: EmptyV2Server(at: ServerEndpoint(Self.b)), capabilities: caps)
        await pageB.load()
        #expect(pageB.writeSchema(caps) == .v2)
        // The old page, still pointed at A, doesn't read for B either.
        await pageA.load()
        #expect(await serverA.lists == 1)
    }

    /// A V1 list read before a same-address upgrade answers after /health
    /// confirmed 0.50.1: it isn't this server's list now, so it neither fills
    /// the page nor decides the next Add.
    @Test func aListReadBeforeAnUpgradeDoesNotDecideTheNextAdd() async throws {
        let reported = ReportedVersion("0.50.0")
        let caps = ServerCapabilities(fetcher: { _ in await reported.value })
        caps.setIdentity(Self.a)
        await caps.fetchTask?.value
        let backend = HeldProviders(at: ServerEndpoint(Self.a))
        let page = ModelProvidersSettingsModel(backend: backend, capabilities: caps)
        let load = Task { await page.load() }
        await backend.waitForRequest()

        await reported.set("0.50.1")
        caps.refresh()
        await caps.fetchTask?.value
        await backend.release([HeldWriteV1Server.provider])
        await load.value
        #expect(page.items.isEmpty)
        #expect(caps.providerSchema == nil)
        #expect(page.writeSchema(caps) == .v2)
    }
}

/// A server mid-upgrade: lists answer from what the test set (V1 rows, then
/// the upgraded V2 rows); a delete waits for the test and then fails.
private actor UpgradingServer: ModelProvidersBackend {
    let serverEndpoint: ServerEndpoint?
    init(at endpoint: ServerEndpoint) { serverEndpoint = endpoint }
    var rows: [ModelProviderInfo] = [HeldWriteV1Server.provider]
    private var heldDelete: CheckedContinuation<Void, Never>?

    func set(rows: [ModelProviderInfo]) { self.rows = rows }
    func listModelProviders() async throws -> [ModelProviderInfo] { rows }
    func deleteModelProvider(id: Int) async throws {
        await withCheckedContinuation { heldDelete = $0 }
        throw APIError.from(status: 400, body: Data(#"{"code":"invalid_input","message":"PROVIDER_IN_USE:Claude Code"}"#.utf8))
    }
    func waitForDelete() async { while heldDelete == nil { await Task.yield() } }
    func failDelete() { heldDelete?.resume(); heldDelete = nil }
    func createModelProvider(_ draft: ModelProviderDraft, schema: ProviderSchema) async throws -> ProviderSchema { schema }
    func updateModelProvider(_ change: ModelProviderChange, schema: ProviderSchema) async throws -> (affected: Int, schema: ProviderSchema) {
        (0, schema)
    }
}

@MainActor
@Suite struct ProviderDeleteRollbackTests {
    private static let a = ServerIdentity(profileID: UUID(), baseURL: URL(string: "http://10.0.0.2:3080")!, token: "ta")
    private static let v2Provider = ModelProviderInfo(
        id: 1, name: "Old", schema: .v2,
        endpoints: [ProviderEndpoint(protocol: .anthropicMessages, baseUrl: "https://a")])

    /// A delete is confirmed while V1 rows show; the server is confirmed
    /// upgraded and the re-read lists the V2 rows; then the delete fails. The
    /// rollback doesn't put the V1 rows back over the newer list (nor under
    /// its ticket): the rows and the next Add stay V2.
    @Test func aFailedDeleteAfterANewerListLeavesTheNewerList() async throws {
        let reported = ReportedVersion("0.50.0")
        let caps = ServerCapabilities(fetcher: { _ in await reported.value })
        caps.setIdentity(Self.a)
        await caps.fetchTask?.value
        let server = UpgradingServer(at: ServerEndpoint(Self.a))
        let page = ModelProvidersSettingsModel(backend: server, capabilities: caps)
        await page.load()
        #expect(page.items.map(\.schema) == [.v1])

        let delete = Task { await page.delete(page.items[0]) }
        await server.waitForDelete()

        await reported.set("0.50.1")
        caps.refresh()
        await caps.fetchTask?.value
        await server.set(rows: [Self.v2Provider])
        await page.load()                         // the re-read the reading change starts
        #expect(page.items.map(\.schema) == [.v2])

        await server.failDelete()
        await delete.value
        #expect(page.refreshError != nil)
        #expect(page.items.map(\.schema) == [.v2])
        #expect(page.writeSchema(caps) == .v2)
    }

    /// With no newer list, a failed delete restores the rows — and with them
    /// the reading they were listed under.
    @Test func aFailedDeleteRestoresTheRowsWithTheirTicket() async throws {
        let caps = ServerCapabilities(fetcher: { _ in "0.50.0" })
        caps.setIdentity(Self.a)
        await caps.fetchTask?.value
        let server = UpgradingServer(at: ServerEndpoint(Self.a))
        let page = ModelProvidersSettingsModel(backend: server, capabilities: caps)
        await page.load()
        let before = page.listing
        let delete = Task { await page.delete(page.items[0]) }
        await server.waitForDelete()
        #expect(page.items.isEmpty)
        await server.failDelete()
        await delete.value
        #expect(page.listing == before)
        #expect(page.writeSchema(caps) == .v1)
    }
}

private actor ReportedVersion {
    private(set) var value: String
    init(_ value: String) { self.value = value }
    func set(_ next: String) { value = next }
}
