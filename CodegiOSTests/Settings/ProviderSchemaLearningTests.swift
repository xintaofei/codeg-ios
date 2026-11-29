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
            try await model.create(twoEndpoints, capabilities: caps)
        }
        #expect(model.items.isEmpty)
        #expect(model.writeSchema(caps) == .v1)   // the editor reopens as V1

        // …and survives the page being opened afresh on the same server.
        let reopened = ModelProvidersSettingsModel(backend: server, capabilities: caps)
        await reopened.load()
        #expect(reopened.writeSchema(caps) == .v1)

        let v1Draft = ModelProviderDraft(
            name: "GW", apiKey: "k", endpoints: ModelProviderInfo.legacyEndpoints(agent: .claudeCode, apiUrl: "https://gw"),
            agentType: .claudeCode)
        try await reopened.create(v1Draft, capabilities: caps)
        #expect(await server.refused == 1)
        #expect(await server.accepted == [#"{"agentType":"claude_code","apiKey":"k","apiUrl":"https://gw","name":"GW"}"#])
    }

    @Test func anotherServerStartsFromItsOwnVersionAgain() async throws {
        let caps = ServerCapabilities(fetcher: { _ in "0.50.1" })
        caps.setIdentity(ServerIdentity(profileID: UUID(), baseURL: URL(string: "http://10.0.0.2:3080")!, token: "t"))
        await caps.fetchTask?.value
        caps.learnProviderSchema(.v1)
        caps.setIdentity(ServerIdentity(profileID: UUID(), baseURL: URL(string: "http://10.0.0.3:3080")!, token: "t"))
        await caps.fetchTask?.value
        #expect(caps.providerSchema == nil)
        #expect(ModelProvidersSettingsModel(backend: EmptyV1Server(), capabilities: caps).writeSchema(caps) == .v2)
    }
}
