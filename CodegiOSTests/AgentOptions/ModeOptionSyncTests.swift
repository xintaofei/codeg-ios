import Foundation
import Testing
@testable import Codeg

/// Plan §B8: Antigravity switches mode through a `mode` config option without
/// a `current_mode_update`, and `set_mode` without a new option list — the
/// two selectors are kept in step on screen (the desktop's two live rules).
@MainActor
@Suite struct ModeOptionSyncTests {
    private static let modes = [
        SessionModeInfo(id: "default", name: "Default", description: nil),
        SessionModeInfo(id: "yolo", name: "YOLO", description: nil),
    ]

    private static func select(_ id: String, category: String?, current: String, values: [String]) -> SessionConfigOption {
        SessionConfigOption(id: id, name: id, description: nil, category: category,
                            kind: .select(currentValue: current,
                                          options: values.map { SessionConfigSelectOption(value: $0, name: $0, description: nil) },
                                          groups: []))
    }

    private static let agyMode = select("mode", category: "mode", current: "yolo", values: ["default", "yolo"])
    /// Grok: effort under the mode category, values that aren't mode ids.
    private static let grokEffort = select("reasoning_effort", category: "mode", current: "high", values: ["low", "high"])

    @Test func modeFollowsAModeOption() {
        #expect(ModeOptionSync.modeFollowingOptions([Self.agyMode], modes: Self.modes) == "yolo")
    }

    @Test func effortInTheModeCategoryIsNotAMode() {
        #expect(ModeOptionSync.modeFollowingOptions([Self.grokEffort], modes: Self.modes) == nil)
        #expect(ModeOptionSync.optionsListing("yolo", in: [Self.grokEffort]).isEmpty)
    }

    @Test func firstModeOptionNamingAModeWins() {
        let options = [Self.grokEffort, Self.agyMode]
        #expect(ModeOptionSync.modeFollowingOptions(options, modes: Self.modes) == "yolo")
    }

    @Test func noModesNoFollowing() {
        #expect(ModeOptionSync.modeFollowingOptions([Self.agyMode], modes: []) == nil)
    }

    @Test func setModePointsListingOptions() {
        let grouped = SessionConfigOption(
            id: "approval", name: "Approval", description: nil, category: "mode",
            kind: .select(currentValue: "default", options: [], groups: [
                SessionConfigSelectGroup(group: "g", name: "G", options: [
                    SessionConfigSelectOption(value: "yolo", name: "YOLO", description: nil),
                ]),
            ]))
        let other = Self.select("model", category: "model", current: "m", values: ["yolo"])
        #expect(ModeOptionSync.optionsListing("yolo", in: [Self.agyMode, grouped, other, Self.grokEffort])
            == ["mode", "approval"])
    }

    // MARK: On screen

    private func model() async -> AgentOptionsModel {
        let model = AgentOptionsModel(client: CodegClient(baseURL: URL(string: "http://127.0.0.1:9")!, token: "t"))
        model.loadSnapshot = { nil }
        model.probeCatalog = { _, _ in
            AgentOptionsSnapshot(modes: SessionModeState(currentModeId: "default", availableModes: Self.modes),
                                 configOptions: [Self.select("mode", category: "mode", current: "default", values: ["default", "yolo"])])
        }
        model.resolveConnection = { try await Task.sleep(for: .seconds(30)); return "c" }
        model.prepare(agentType: .other(wire: "test-b8-\(UUID().uuidString)"), workingDir: nil)
        for _ in 0..<200 where model.phase != .loaded { try? await Task.sleep(for: .milliseconds(5)) }
        return model
    }

    @Test func pickingTheModeOptionMovesTheMode() async {
        let model = await model()
        model.selectConfig(optionId: "mode", valueId: "yolo")
        #expect(model.selectedModeId == "yolo")
    }

    @Test func pickingTheModeMovesTheModeOption() async {
        let model = await model()
        model.selectMode("yolo")
        #expect(model.selectedConfig["mode"] == "yolo")
        #expect(model.sessionSettings(modeTitle: "Mode").first?.choice?.currentValue == "yolo")
    }
}
