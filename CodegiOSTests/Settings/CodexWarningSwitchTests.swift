import Foundation
import Testing
@testable import Codeg

/// Plan §B4: Codex's "suppress under-development warning" switch is the
/// root `suppress_unstable_features_warning` — on writes `= true`, off
/// deletes the line, nothing else in the file moves — offered from codeg 0.49.
@Suite struct CodexWarningSwitchTests {
    private let key = AgentTOML.codexSuppressUnstableFeaturesWarningKey

    @Test func readsTheRootKeyOnly() {
        #expect(AgentTOML.extractCodexToml("suppress_unstable_features_warning = true\n").suppressUnstableFeaturesWarning)
        #expect(AgentTOML.extractCodexToml("\"suppress_unstable_features_warning\" = true # quiet\n").suppressUnstableFeaturesWarning)
        #expect(!AgentTOML.extractCodexToml("suppress_unstable_features_warning = false\n").suppressUnstableFeaturesWarning)
        #expect(!AgentTOML.extractCodexToml("[profiles.x]\nsuppress_unstable_features_warning = true\n").suppressUnstableFeaturesWarning)
        #expect(!AgentTOML.extractCodexToml("").suppressUnstableFeaturesWarning)
    }

    @Test func onInsertsAtTheEndOfTheRootTable() {
        let text = "model = \"gpt-5\"\n\n[features]\nskills = true\n"
        #expect(AgentTOML.setRootBoolOrRemove(text, key, true)
            == "model = \"gpt-5\"\nsuppress_unstable_features_warning = true\n\n[features]\nskills = true\n")
        #expect(AgentTOML.setRootBoolOrRemove("", key, true) == "suppress_unstable_features_warning = true\n")
    }

    @Test func offDeletesTheLineAndNothingElse() {
        let text = "model = \"gpt-5\"  # mine\nsuppress_unstable_features_warning = true\n\n[features]\nskills = true\n"
        #expect(AgentTOML.setRootBoolOrRemove(text, key, nil)
            == "model = \"gpt-5\"  # mine\n\n[features]\nskills = true\n")
    }

    @Test func offLeavesASectionKeyAlone() {
        let text = "model = \"m\"\n[profiles.x]\nsuppress_unstable_features_warning = true\n"
        #expect(AgentTOML.setRootBoolOrRemove(text, key, nil) == text)
    }

    @Test func keepsCRLF() {
        let text = "model = \"m\"\r\n[features]\r\nskills = true\r\n"
        let on = AgentTOML.setRootBoolOrRemove(text, key, true)
        #expect(on == "model = \"m\"\r\nsuppress_unstable_features_warning = true\r\n[features]\r\nskills = true\r\n")
        #expect(AgentTOML.setRootBoolOrRemove(on, key, nil) == text)
    }

    @Test func rewritesAnExistingFalse() {
        #expect(AgentTOML.setRootBoolOrRemove("suppress_unstable_features_warning = false\n", key, true)
            == "suppress_unstable_features_warning = true\n")
    }

    @Test func structuredPatchKeepsTheKey() {
        var draft = AgentDraft()
        draft.codexConfigTomlText = AgentTOML.setRootBoolOrRemove("model = \"gpt-5\"\n", key, true)
        draft.model = "gpt-5.5"
        draft.reapply(.codex)
        #expect(AgentTOML.extractCodexToml(draft.codexConfigTomlText).suppressUnstableFeaturesWarning)
    }

    @MainActor @Test func offeredFromCodeg049() async {
        for (version, expected) in [("0.48.1", CapabilityState.unsupported), ("0.49.0", .supported)] {
            let caps = ServerCapabilities(fetcher: { _ in version })
            caps.setIdentity(ServerIdentity(profileID: UUID(), baseURL: URL(string: "http://h")!, token: "t"))
            await caps.fetchTask?.value
            #expect(caps.state(.codexSuppressWarningSwitch) == expected)
        }
    }
}
