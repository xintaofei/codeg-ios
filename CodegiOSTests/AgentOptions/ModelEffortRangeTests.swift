import Foundation
import Testing
@testable import Codeg

/// Plan §D8: each model's reasoning-effort range in the model list, when the
/// agent names it (`reasoning_efforts`, codeg ≥ 0.48).
@Suite struct ModelEffortRangeTests {
    private static func decodeOptions(_ json: String) throws -> [SessionConfigOption] {
        try CodegJSON.decoder.decode([SessionConfigOption].self, from: Data(json.utf8))
    }

    private static let effort = #"""
    {"id":"effort","name":"Effort","category":"thought_level",
     "kind":{"type":"select","current_value":"high","options":[
       {"value":"low","name":"Low"},{"value":"high","name":"High"},{"value":"max","name":"Max"}]}}
    """#

    @Test func decodesTheWireField() throws {
        let options = try Self.decodeOptions(#"""
        [{"id":"model","name":"Model","kind":{"type":"select","current_value":"a","options":[
          {"value":"a","name":"A","reasoning_efforts":{"values":["low","max"],"recommended":"low"}},
          {"value":"b","name":"B"}]}}]
        """#)
        let entries = options[0].kind.selectOptions ?? []
        #expect(entries[0].reasoningEfforts == ModelReasoningEfforts(values: ["low", "max"], recommended: "low"))
        #expect(entries[1].reasoningEfforts == nil)
    }

    @Test func rangesNamedByTheEffortOption() throws {
        let options = try Self.decodeOptions(#"""
        [{"id":"model","name":"Model","kind":{"type":"select","current_value":"a","options":[
          {"value":"a","name":"A","reasoning_efforts":{"values":["low","high","max"]}},
          {"value":"b","name":"B","reasoning_efforts":{"values":["low","xhigh"]}},
          {"value":"c","name":"C","reasoning_efforts":{"values":["high"]}},
          {"value":"d","name":"D"}]}},
         \#(Self.effort)]
        """#)
        let ranges = ModelEffortRanges.ranges(model: options[0], effort: options[1])
        #expect(ranges == ["a": "Low–Max", "b": "Low–Xhigh", "c": "High"])
        let settings = SessionSettings.build(configOptions: options, modes: [], currentModeId: nil, modeTitle: "Mode")
        #expect(settings.first?.choice?.effortRanges == ranges)
        // Only the model list carries ranges.
        #expect(settings.last?.choice?.effortRanges == nil)
    }

    @Test func noRangesWhenNoneNamed() throws {
        let options = try Self.decodeOptions(#"""
        [{"id":"model","name":"Model","kind":{"type":"select","current_value":"a","options":[
          {"value":"a","name":"A"},{"value":"b","name":"B"}]}}]
        """#)
        #expect(ModelEffortRanges.ranges(model: options[0], effort: nil) == nil)
    }

    @Test func noRangesWhenAllTheSame() throws {
        let options = try Self.decodeOptions(#"""
        [{"id":"model","name":"Model","kind":{"type":"select","current_value":"a","options":[
          {"value":"a","name":"A","reasoning_efforts":{"values":["low","max"]}},
          {"value":"b","name":"B","reasoning_efforts":{"values":["low","max"]}}]}}]
        """#)
        #expect(ModelEffortRanges.ranges(model: options[0], effort: nil) == nil)
    }

    @Test func sameRangeStillShownBesideAModelWithout() throws {
        let options = try Self.decodeOptions(#"""
        [{"id":"model","name":"Model","kind":{"type":"select","current_value":"a","options":[
          {"value":"a","name":"A","reasoning_efforts":{"values":["low","max"]}},
          {"value":"b","name":"B"}]}}]
        """#)
        #expect(ModelEffortRanges.ranges(model: options[0], effort: nil) == ["a": "Low–Max"])
    }

    @Test func groupedModelKeepsItsEfforts() throws {
        let options = try Self.decodeOptions(#"""
        [{"id":"model","name":"Model","kind":{"type":"select","current_value":"x/a","options":[
          {"value":"x/a","name":"x/A","reasoning_efforts":{"values":["low","max"]}},
          {"value":"y/b","name":"y/B","reasoning_efforts":{"values":["low"]}}]}}]
        """#)
        let groups = ModelOptionGroups.listGroups(options[0])
        #expect(groups.flatMap(\.options).compactMap(\.reasoningEfforts).count == 2)
    }
}
