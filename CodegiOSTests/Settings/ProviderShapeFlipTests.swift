import Foundation
import Testing
@testable import Codeg

/// Records the bodies a provider write sends; the first answer can be axum's
/// 422 for the wrong shape.
private actor Sends {
    private(set) var bodies: [String] = []
    private var refuseFirst: APIError?

    init(refuseFirstWith error: APIError?) { refuseFirst = error }

    func send(_ body: any Encodable & Sendable) throws -> Int {
        bodies.append(try JSONValue.decodeRaw(from: CodegJSON.encoder.encode(body)).canonicalString)
        if let error = refuseFirst {
            refuseFirst = nil
            throw error
        }
        return 0
    }
}

/// The one-time retry in the other shape goes out only when that shape says
/// the same thing. A V1 URL edit retried as V2 would send a one-element
/// `endpoints` list and replace every endpoint the provider has
/// (`model_provider_service.rs` sets the list wholesale).
@Suite struct ProviderShapeFlipTests {
    private static let wrongShapeForV1 = APIError.from(status: 422, body: Data(
        "Failed to deserialize the JSON body into the target type: missing field `input` at line 1 column 40".utf8))
    private static let wrongShapeForV2Create = APIError.from(status: 422, body: Data(
        "Failed to deserialize the JSON body into the target type: missing field `name` at line 1 column 90".utf8))

    @Test func aV1UrlEditIsNotRetriedAsV2() async throws {
        let sends = Sends(refuseFirstWith: Self.wrongShapeForV1)
        var change = ModelProviderChange(id: 1)
        change.endpoints = [ProviderEndpoint(protocol: .anthropicMessages, baseUrl: "https://new")]
        await #expect(throws: ProviderShapeChangedError.self) {
            _ = try await ProviderShapeFlip.update(change, schema: .v1) { try await sends.send($0) }
        }
        #expect(await sends.bodies == [#"{"apiUrl":"https://new","id":1}"#])
    }

    @Test func aV1ModelEditIsNotRetriedAsV2() async throws {
        let sends = Sends(refuseFirstWith: Self.wrongShapeForV1)
        var change = ModelProviderChange(id: 1)
        change.legacyModel = #"{"main":"m"}"#
        await #expect(throws: ProviderShapeChangedError.self) {
            _ = try await ProviderShapeFlip.update(change, schema: .v1) { try await sends.send($0) }
        }
        #expect(await sends.bodies.count == 1)
    }

    @Test func aRenameIsRetriedWithTheNameOnly() async throws {
        let sends = Sends(refuseFirstWith: Self.wrongShapeForV1)
        var change = ModelProviderChange(id: 1)
        change.name = "Renamed"
        let result = try await ProviderShapeFlip.update(change, schema: .v1) { try await sends.send($0) }
        #expect(result.schema == .v2)
        #expect(await sends.bodies == [#"{"id":1,"name":"Renamed"}"#, #"{"input":{"id":1,"name":"Renamed"}}"#])
    }

    /// A V1 provider stored with stray whitespace around its URL: a rename
    /// alone changes the name alone.
    @Test func aRenameOfAProviderWithAPaddedUrlSendsOnlyTheName() {
        let existing = ModelProviderInfo(
            id: 1, name: "Old", schema: .v1,
            endpoints: ModelProviderInfo.legacyEndpoints(agent: .claudeCode, apiUrl: " https://gw/v1 "),
            legacyAgentType: .claudeCode, legacyModel: nil, legacyApiUrl: " https://gw/v1 ")
        let change = ModelProviderEditorSheet.change(for: existing, name: "New", apiUrl: "https://gw/v1", apiKey: "",
                                                    agentType: .claudeCode, modelValue: nil)
        #expect(change == ModelProviderChange(id: 1, name: "New"))
        #expect(ProviderShapeFlip.alternate(change) != nil)
    }

    @Test func aV1CreateWithAModelIsNotRetriedAsV2() async throws {
        let sends = Sends(refuseFirstWith: Self.wrongShapeForV1)
        let draft = ModelProviderDraft(
            name: "GW", apiKey: "k", endpoints: ModelProviderInfo.legacyEndpoints(agent: .gemini, apiUrl: "https://g"),
            agentType: .gemini, legacyModel: "gemini-3")
        await #expect(throws: ProviderShapeChangedError.self) {
            _ = try await ProviderShapeFlip.create(draft, schema: .v1) { _ = try await sends.send($0) }
        }
        #expect(await sends.bodies.count == 1)
    }

    @Test func aPlainV1CreateIsRetriedAsV2() async throws {
        let sends = Sends(refuseFirstWith: Self.wrongShapeForV1)
        let draft = ModelProviderDraft(
            name: "GW", apiKey: "k", endpoints: ModelProviderInfo.legacyEndpoints(agent: .gemini, apiUrl: "https://g"),
            agentType: .gemini)
        let accepted = try await ProviderShapeFlip.create(draft, schema: .v1) { _ = try await sends.send($0) }
        #expect(accepted == .v2)
        #expect(await sends.bodies.last == #"{"input":{"apiKey":"k","endpoints":[{"baseUrl":"https://g","protocol":"gemini"}],"models":[],"name":"GW"}}"#)
    }

    @Test func aV2CreateWithTwoEndpointsIsNotRetriedAsV1() async throws {
        let sends = Sends(refuseFirstWith: Self.wrongShapeForV2Create)
        let draft = ModelProviderDraft(name: "GW", apiKey: "k", endpoints: [
            ProviderEndpoint(protocol: .anthropicMessages, baseUrl: "https://a"),
            ProviderEndpoint(protocol: .openaiChat, baseUrl: "https://o"),
        ])
        await #expect(throws: ProviderShapeChangedError.self) {
            _ = try await ProviderShapeFlip.create(draft, schema: .v2) { _ = try await sends.send($0) }
        }
        #expect(await sends.bodies.count == 1)
    }
}
