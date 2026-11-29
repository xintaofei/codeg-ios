import Foundation
import Testing
@testable import Codeg

/// `mergeClaudeSlots`: the six model slots are edited on top of the stored
/// object, and nothing else in it is lost. The old `serialized()` wrote only
/// five slots and dropped `fable`, the custom model option trio and
/// `pickerModels` on every save.
@Suite struct ClaudeProviderModelTests {
    private func object(_ json: String?) -> [String: Any] {
        ClaudeProviderModel.object(json) ?? [:]
    }

    static let stored = #"{"main":"gw/opus","fable":"gw/fable","customOption":"gw/preview","customOptionName":"Preview","customOptionDescription":"via gw","pickerModels":["a","b"],"futureKey":{"x":1}}"#

    @Test func mergeKeepsEveryKeyItDoesNotEdit() {
        var slots = ClaudeProviderModel.parse(Self.stored)
        #expect(slots.fable == "gw/fable")
        slots.main = "gw/sonnet"
        let merged = object(slots.merged(onto: Self.stored))
        #expect(merged["main"] as? String == "gw/sonnet")
        #expect(merged["fable"] as? String == "gw/fable")
        #expect(merged["customOption"] as? String == "gw/preview")
        #expect(merged["customOptionName"] as? String == "Preview")
        #expect(merged["customOptionDescription"] as? String == "via gw")
        #expect(merged["pickerModels"] as? [String] == ["a", "b"])
        #expect((merged["futureKey"] as? [String: Any])?["x"] as? Int == 1)
    }

    @Test func blankSlotRemovesItsKey() {
        var slots = ClaudeProviderModel.parse(Self.stored)
        slots.fable = "  "
        let merged = object(slots.merged(onto: Self.stored))
        #expect(merged["fable"] == nil)
        #expect(merged["customOption"] as? String == "gw/preview")
    }

    @Test func nothingLeftIsNil() {
        #expect(ClaudeProviderModel().merged(onto: #"{"main":"x"}"#) == nil)
        #expect(ClaudeProviderModel().serialized() == nil)
        #expect(ClaudeProviderModel(main: "m").merged(onto: "not json") == #"{"main":"m"}"#)
    }

    /// An unchanged slot set serializes the same whatever the stored key order.
    @Test func unchangedMergeIsStable() {
        let raw = #"{"opus":"o","main":"m"}"#
        let reordered = #"{"main":"m","opus":"o"}"#
        #expect(ClaudeProviderModel.parse(raw).merged(onto: raw) == ClaudeProviderModel.parse(reordered).merged(onto: reordered))
    }
}
