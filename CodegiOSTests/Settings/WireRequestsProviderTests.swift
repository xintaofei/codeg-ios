import Foundation
import Testing
@testable import Codeg

/// The provider and binding write bodies, compared as JSON text (keys sorted)
/// after the app's own request encoder.
@Suite struct WireRequestsProviderTests {
    private func json(_ body: some Encodable) throws -> String {
        try JSONValue.decodeRaw(from: CodegJSON.encoder.encode(body)).canonicalString
    }

    private let endpoints = [ProviderEndpoint(protocol: .openaiChat, baseUrl: "https://gw/v1")]

    @Test func v2CreateIsWrappedInInputWithCamelCaseKeys() throws {
        let draft = ModelProviderDraft(name: "GW", apiKey: "sk", endpoints: endpoints,
                                       models: [ProviderModelEntry(id: "glm-5.2")], presetId: "zhipu")
        #expect(try json(draft.v2Body)
                == #"{"input":{"apiKey":"sk","endpoints":[{"baseUrl":"https://gw/v1","protocol":"openai_chat"}],"models":[{"id":"glm-5.2"}],"name":"GW","presetId":"zhipu"}}"#)
    }

    @Test func v2UpdateSendsOnlyWhatChanged() throws {
        var change = ModelProviderChange(id: 7)
        change.name = "Renamed"
        #expect(try json(change.v2Body) == #"{"input":{"id":7,"name":"Renamed"}}"#)
        change.presetId = ""
        #expect(try json(change.v2Body) == #"{"input":{"id":7,"name":"Renamed","presetId":""}}"#)
    }

    /// A kept model keeps the metadata the server holds for it; an unchanged
    /// list isn't sent at all.
    @Test func v2EditorDiffKeepsModelMetadata() throws {
        let existing = ModelProviderInfo(
            id: 7, name: "GW", schema: .v2, endpoints: endpoints,
            models: [ProviderModelEntry(id: "a", name: "A", contextWindow: 1000)])
        let untouched = ModelProviderEditorV2Sheet.change(for: existing, name: "GW", apiKey: "",
                                                         endpoints: endpoints, modelIds: ["a"])
        #expect(try json(untouched.v2Body) == #"{"input":{"id":7}}"#)
        let added = ModelProviderEditorV2Sheet.change(for: existing, name: "GW", apiKey: "",
                                                     endpoints: endpoints, modelIds: ["a", "b"])
        #expect(try json(added.v2Body)
                == #"{"input":{"id":7,"models":[{"contextWindow":1000,"id":"a","name":"A"},{"id":"b"}]}}"#)
    }

    @Test func v1BodiesKeepTheirFlatShape() throws {
        let draft = ModelProviderDraft(
            name: "GW", apiKey: "sk",
            endpoints: ModelProviderInfo.legacyEndpoints(agent: .claudeCode, apiUrl: "https://gw"),
            agentType: .claudeCode, legacyModel: #"{"main":"m"}"#)
        #expect(try json(#require(draft.v1Body))
                == #"{"agentType":"claude_code","apiKey":"sk","apiUrl":"https://gw","model":"{\"main\":\"m\"}","name":"GW"}"#)
        var change = ModelProviderChange(id: 1)
        change.legacyModel = ""
        #expect(try json(change.v1Body) == #"{"id":1,"model":""}"#)
    }

    @Test func agentEnvCarriesTheWholeTripleOrNone() throws {
        let bound = UpdateAgentEnvBody(agentType: .claudeCode, enabled: false, env: ["K": "V"],
                                       binding: ProviderBindingArgs(providerId: 7, protocol: "anthropic_messages",
                                                                    model: #"{"main":"glm"}"#))
        #expect(try json(bound)
                == #"{"agentType":"claude_code","enabled":false,"env":{"K":"V"},"modelProviderId":7,"modelProviderModel":"{\"main\":\"glm\"}","modelProviderProtocol":"anthropic_messages"}"#)
        let unbound = UpdateAgentEnvBody(agentType: .claudeCode, enabled: true, env: [:], binding: nil)
        #expect(try json(unbound) == #"{"agentType":"claude_code","enabled":true,"env":{}}"#)
    }

    // MARK: 422 flip

    private func axum422(_ tail: String) -> APIError {
        APIError.from(status: 422, body: Data("Failed to deserialize the JSON body into the target type: \(tail)".utf8))
    }

    @Test func topLevelMissingFieldMeansTheOtherShape() {
        #expect(ProviderShapeMismatch.matches(axum422("missing field `input` at line 1 column 57"), sent: .v1, isUpdate: false))
        #expect(ProviderShapeMismatch.matches(axum422("missing field `input` at line 1 column 20"), sent: .v1, isUpdate: true))
        #expect(ProviderShapeMismatch.matches(axum422("missing field `name` at line 1 column 80"), sent: .v2, isUpdate: false))
        #expect(ProviderShapeMismatch.matches(axum422("missing field `id` at line 1 column 30"), sent: .v2, isUpdate: true))
    }

    /// A field missing INSIDE `input` is a real error in the right shape.
    @Test func nestedMissingFieldNeverFlips() {
        #expect(!ProviderShapeMismatch.matches(axum422("input: missing field `name` at line 1 column 40"), sent: .v2, isUpdate: false))
        #expect(!ProviderShapeMismatch.matches(axum422("input: missing field `id` at line 1 column 40"), sent: .v2, isUpdate: true))
        // The other shape's telltale doesn't count either.
        #expect(!ProviderShapeMismatch.matches(axum422("missing field `name` at line 1 column 9"), sent: .v1, isUpdate: false))
        // Nor a 422 with codeg's own envelope, nor another status.
        let envelope = APIError.from(status: 422, body: Data(#"{"code":"not_a_git_repository","message":"missing field `input`"}"#.utf8))
        #expect(!ProviderShapeMismatch.matches(envelope, sent: .v1, isUpdate: false))
        let badRequest = APIError.from(status: 400, body: Data("missing field `input`".utf8))
        #expect(!ProviderShapeMismatch.matches(badRequest, sent: .v1, isUpdate: false))
    }
}
