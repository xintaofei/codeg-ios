import Foundation
import Testing
@testable import Codeg

/// Antigravity's per-model reasoning levels (plan §B11, codeg ≥ 0.50.1) and
/// the binding's format choice (§A2.4: OpenAI Chat first; the picker only
/// when the provider serves both formats Antigravity talks).
@Suite struct AntigravityModelLevelsTests {
    private static func provider(_ id: Int, _ endpoints: [ProviderProtocol], models: [String] = []) -> ModelProviderInfo {
        ModelProviderInfo(id: id, name: "P\(id)", schema: .v2,
                          endpoints: endpoints.map { ProviderEndpoint(protocol: $0, baseUrl: "https://gw/\($0.wire)") },
                          models: models.map { ProviderModelEntry(id: $0) })
    }

    @Test func readsAPlainStringAsTheDefault() {
        #expect(AntigravityLevels.parse("gemini-x") == AntigravityBindingModel(defaultModel: "gemini-x"))
        #expect(AntigravityLevels.parse("  ") == AntigravityBindingModel())
        #expect(AntigravityLevels.parse(nil) == AntigravityBindingModel())
        #expect(AntigravityLevels.parse("{not json") == AntigravityBindingModel())
    }

    @Test func readsTheStoredRowsLeniently() {
        let raw = #"{"default":" m ","models":[{"id":" a ","levels":["high","bogus","low"],"defaultLevel":"max"},{"id":""},{"x":1},{"id":"b","levels":["low"],"defaultLevel":"low"}]}"#
        let parsed = AntigravityLevels.parse(raw)
        #expect(parsed.defaultModel == "m")
        #expect(parsed.models == [
            AntigravityModelLevels(id: "a", levels: [.high, .low], defaultLevel: nil),
            AntigravityModelLevels(id: "b", levels: [.low], defaultLevel: .low),
        ])
        #expect(AntigravityLevels.parse(#"{"models":"x"}"#).models == nil)
    }

    @Test func serializesInTheDesktopsKeyAndLevelOrder() {
        let value = AntigravityBindingModel(defaultModel: " m ", models: [
            AntigravityModelLevels(id: "a", levels: [.high, .low], defaultLevel: .max),
            AntigravityModelLevels(id: " "),
            AntigravityModelLevels(id: "b"),
        ])
        #expect(AntigravityLevels.serialize(value)
            == #"{"default":"m","models":[{"id":"a","levels":["low","high"],"defaultLevel":"high"},{"id":"b"}]}"#)
    }

    @Test func keepsAnEmptiedListRatherThanDroppingIt() {
        #expect(AntigravityLevels.serialize(AntigravityBindingModel(models: [])) == #"{"models":[]}"#)
        #expect(AntigravityLevels.serialize(AntigravityBindingModel()) == nil)
        #expect(AntigravityLevels.serialize(AntigravityBindingModel(defaultModel: "  ")) == nil)
    }

    @Test func roundTripsAndEscapesLikeJSONStringify() {
        let value = AntigravityBindingModel(defaultModel: "org/model \"x\"", models: [AntigravityModelLevels(id: "org/m")])
        let text = AntigravityLevels.serialize(value)
        #expect(text == #"{"default":"org/model \"x\"","models":[{"id":"org/m"}]}"#)
        #expect(AntigravityLevels.parse(text) == value)
    }

    @Test func defaultLevelIsHighWhenListedElseTheFirst() {
        #expect(AntigravityLevels.defaultLevel(of: [.low, .high, .max]) == .high)
        #expect(AntigravityLevels.defaultLevel(of: [.medium, .max]) == .medium)
        #expect(AntigravityLevels.defaultLevel(of: []) == nil)
    }

    @Test func fillsInTheLevelsTheCatalogKnows() {
        #expect(AntigravityLevels.row(for: "gemini-4-hydrogen")
            == AntigravityModelLevels(id: "gemini-4-hydrogen", levels: [.low, .medium, .high, .xhigh], defaultLevel: .high))
        #expect(AntigravityLevels.row(for: "glm-5") == AntigravityModelLevels(id: "glm-5"))
    }

    @Test func togglingKeepsTheFixedOrderAndAListedDefault() {
        var row = AntigravityModelLevels(id: "m", levels: [.high], defaultLevel: .high)
        row = AntigravityLevels.toggled(row, .low)
        #expect(row.levels == [.low, .high])
        #expect(row.defaultLevel == .high)
        row = AntigravityLevels.toggled(row, .high)
        #expect(row.levels == [.low])
        #expect(row.defaultLevel == .low)
        row = AntigravityLevels.toggled(row, .low)
        #expect(row.levels.isEmpty)
        #expect(row.defaultLevel == nil)
    }

    @Test func addsTypedIdsOnceKeepingExistingRows() {
        let rows = [AntigravityModelLevels(id: "a", levels: [.low], defaultLevel: .low)]
        let next = AntigravityLevels.rows(for: rows.map(\.id) + AntigravityLevels.splitTyped(" a, gemini-3.8-flash  b,,"),
                                          keeping: rows)
        #expect(next.map(\.id) == ["a", "gemini-3.8-flash", "b"])
        #expect(next[0] == rows[0])
        #expect(next[1].levels == [.low, .medium, .high])
    }

    @Test func aDefaultIsInTheListAsABareIdOrALevelVariant() {
        let rows = [AntigravityModelLevels(id: "m", levels: [.low, .high])]
        #expect(AntigravityLevels.rowsList(rows, "m"))
        #expect(AntigravityLevels.rowsList(rows, "m-high"))
        #expect(!AntigravityLevels.rowsList(rows, "m-max"))
        #expect(!AntigravityLevels.rowsList(rows, "other"))
        #expect(AntigravityLevels.rowsReplaceList(rows))
        #expect(!AntigravityLevels.rowsReplaceList([AntigravityModelLevels(id: "m")]))
    }

    @Test func takesTheRowsFromTheProviderPickedNotTheOneBefore() {
        let stored = #"{"models":[{"id":"x","levels":["low"],"defaultLevel":"low"}]}"#
        let bound = Self.provider(7, [.openaiChat], models: ["a"])
        let other = Self.provider(8, [.openaiChat], models: ["gemini-3.8-flash"])
        let mine = AntigravityLevels.rowsFor(boundProviderId: 7, bindingModel: stored, provider: bound)
        #expect(mine.owned)
        #expect(mine.rows.map(\.id) == ["x"])
        let theirs = AntigravityLevels.rowsFor(boundProviderId: 7, bindingModel: stored, provider: other)
        #expect(!theirs.owned)
        #expect(theirs.rows == [AntigravityLevels.row(for: "gemini-3.8-flash")])
        // The bound provider with no stored list: its models.
        let unlisted = AntigravityLevels.rowsFor(boundProviderId: 7, bindingModel: "plain-default", provider: bound)
        #expect(!unlisted.owned)
        #expect(unlisted.rows.map(\.id) == ["a"])
    }

    @Test func dropsADefaultTheNewProvidersListDoesNotHold() {
        let rows = [AntigravityModelLevels(id: "m", levels: [.high], defaultLevel: .high)]
        let moving = AntigravityLevels.bindingModel(env: ["AGY_ACP_DEFAULT_MODEL": "old"], rows: rows, owned: true, movingProvider: true)
        #expect(moving.dropDefault)
        #expect(moving.model == #"{"models":[{"id":"m","levels":["high"],"defaultLevel":"high"}]}"#)
        // Same provider: kept even without a row.
        let staying = AntigravityLevels.bindingModel(env: ["AGY_ACP_DEFAULT_MODEL": "old"], rows: rows, owned: true, movingProvider: false)
        #expect(!staying.dropDefault)
        #expect(staying.model?.hasPrefix(#"{"default":"old","#) == true)
        // A level variant the new list holds is kept.
        let variant = AntigravityLevels.bindingModel(env: ["AGY_ACP_DEFAULT_MODEL": "m-high"], rows: rows, owned: true, movingProvider: true)
        #expect(!variant.dropDefault)
        // No levels declared: no list replaces the gateway's, the default stays.
        let bare = AntigravityLevels.bindingModel(env: ["AGY_ACP_DEFAULT_MODEL": "old"], rows: [AntigravityModelLevels(id: "m")],
                                                  owned: false, movingProvider: true)
        #expect(!bare.dropDefault)
        // Nothing at all: no model value.
        #expect(AntigravityLevels.bindingModel(env: [:], rows: [], owned: false, movingProvider: false).model == nil)
    }

    // MARK: Format

    @Test func prefersOpenAIChatThenGemini() {
        #expect(ProviderBinding.protocols(.antigravity) == [.openaiChat, .gemini])
        let both = Self.provider(1, [.gemini, .openaiChat, .anthropicMessages])
        #expect(ProviderBinding.sharedProtocols(.antigravity, both) == [.openaiChat, .gemini])
        #expect(ProviderBinding.effectiveProtocol(.antigravity, both, stored: nil) == .openaiChat)
        #expect(ProviderBinding.effectiveProtocol(.antigravity, both, stored: "gemini") == .gemini)
    }

    /// The picker is offered only when the provider serves both formats.
    @Test func offersTheFormatPickerOnlyForAProviderServingBoth() {
        #expect(ProviderBinding.sharedProtocols(.antigravity, Self.provider(1, [.gemini, .openaiChat])).count > 1)
        #expect(ProviderBinding.sharedProtocols(.antigravity, Self.provider(2, [.openaiChat, .anthropicMessages])).count == 1)
        #expect(ProviderBinding.sharedProtocols(.antigravity, Self.provider(3, [.gemini])).count == 1)
        #expect(!ProviderBinding.isCompatible(.antigravity, Self.provider(4, [.anthropicMessages])))
    }

    @Test func aStoredFormatTheProviderNoLongerServesGivesWay() {
        let chatOnly = Self.provider(1, [.openaiChat])
        #expect(ProviderBinding.effectiveProtocol(.antigravity, chatOnly, stored: "gemini") == .openaiChat)
    }
}
