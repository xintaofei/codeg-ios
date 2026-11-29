import Foundation
import Testing
@testable import Codeg

/// Pins down what the shared `.convertFromSnakeCase` decoder does to keys, so
/// blobs that must round-trip (MCP env/headers, a work task's `config`, a
/// provider's model value) are modelled the safe way (`CodegJSON` doc).
@Suite struct CodecConventionTests {
    private struct Spec: Decodable {
        let env: [String: String]
        let headers: [String: String]?
        let configValues: [String: JSONValue]
        let nested: Nested
        let nestedByName: [String: Nested]
    }

    private struct Nested: Decodable {
        let someKey: String?
    }

    private static let fixture = #"""
    {"env":{"API_KEY":"a","snake_case_key":"b","camelKey":"c","x-y_z":"d"},
     "headers":{"X-Api_Key":"h"},
     "config_values":{"reasoning_effort":"high","inner_obj":{"deep_key":1}},
     "nested":{"some_key":"converted"},
     "nested_by_name":{"dict_key":{"some_key":"w"}}}
    """#

    @Test func dictionaryKeysSurviveTheSnakeCaseDecoder() throws {
        let spec = try CodegJSON.decoder.decode(Spec.self, from: Data(Self.fixture.utf8))
        // `[String: T]` keys are exempt from the key strategy…
        #expect(Set(spec.env.keys) == ["API_KEY", "snake_case_key", "camelKey", "x-y_z"])
        #expect(spec.headers == ["X-Api_Key": "h"])
        #expect(spec.configValues["reasoning_effort"]?.stringValue == "high")
        #expect(spec.configValues["reasoningEffort"] == nil)
        // …at any depth inside a JSONValue too.
        #expect(spec.configValues["inner_obj"]?["deep_key"] == .number(1))
        // A dictionary's key stays, while the struct inside it is still converted.
        #expect(spec.nestedByName["dict_key"]?.someKey == "w")
    }

    @Test func structKeysAreConvertedAtEveryDepth() throws {
        // The reason a round-trip blob must not be a struct under `decoder`.
        let spec = try CodegJSON.decoder.decode(Spec.self, from: Data(Self.fixture.utf8))
        #expect(spec.nested.someKey == "converted")
        // `rawDecoder` leaves `some_key` alone, so the camelCase property misses it.
        let raw = try CodegJSON.rawDecoder.decode(Nested.self, from: Data(#"{"some_key":"x"}"#.utf8))
        #expect(raw.someKey == nil)
        let camel = try CodegJSON.rawDecoder.decode(Nested.self, from: Data(#"{"someKey":"x"}"#.utf8))
        #expect(camel.someKey == "x")
    }

    @Test func topLevelDictionaryKeysAreVerbatim() throws {
        let map = try CodegJSON.decoder.decode([String: String].self, from: Data(#"{"a_b":"1","C_D":"2"}"#.utf8))
        #expect(map == ["a_b": "1", "C_D": "2"])
    }

    @Test func aJSONValueRoundTripsByteForByte() throws {
        // Canonical (sorted, compact) input: what comes out must be identical —
        // keys untouched, integers still integers (not `50.0`), 0/1 still
        // numbers (not booleans), slashes unescaped.
        let canonical = #"{"config_values":{"Mixed_Key":1,"reasoning_effort":"high"},"flag":true,"list":[1,"a",false],"max_turns":50,"none":null,"one":1,"ratio":0.25,"url":"https://x/y","zero":0}"#
        let viaSnake = try CodegJSON.decoder.decode(JSONValue.self, from: Data(canonical.utf8))
        let viaRaw = try JSONValue.decodeRaw(from: Data(canonical.utf8))
        #expect(viaSnake.canonicalString == canonical)
        #expect(viaRaw.canonicalString == canonical)
        #expect(viaSnake == viaRaw)
    }

    @Test func aJSONSerializationTreeReadsTheSame() throws {
        let text = #"{"a_b":[1,true,null,"s"],"c":{"d_e":0.5}}"#
        let tree = try JSONSerialization.jsonObject(with: Data(text.utf8))
        let decoded = try JSONValue.decodeRaw(from: Data(text.utf8))
        #expect(JSONValue(jsonObject: tree) == decoded)
        #expect(JSONValue(jsonObject: tree)["a_b"]?.arrayValue?[1] == .bool(true))
        #expect(JSONValue(jsonObject: tree)["a_b"]?.arrayValue?[0] == .number(1))
    }
}
