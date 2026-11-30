import Foundation
import Testing
@testable import Codeg

/// The Antigravity panel's env rules (plan §B5), case for case with the
/// desktop's `antigravity-config-panel.test.tsx`.
@Suite struct AntigravityEnvTests {
    private func values(_ method: AntigravityAuthMethod, _ edit: (inout AntigravityFormValues) -> Void = { _ in })
        -> AntigravityFormValues {
        var v = AntigravityFormValues(method: method)
        edit(&v)
        return v
    }

    private let knobsOff = ["AGY_DANGEROUSLY_SKIP_PERMISSIONS": "0", "AGY_SANDBOX": "0", "AGY_DISABLE_TELEMETRY": "0"]

    @Test func defaultsToTheBrowserLoginAndRejectsAnythingUnrecognized() {
        #expect(AntigravityConfig.inferMethod([:]) == .oauthPersonal)
        #expect(AntigravityConfig.inferMethod(["AGY_AUTH_METHOD": "vertex-ai"]) == .oauthPersonal)
        #expect(AntigravityConfig.inferMethod(["AGY_AUTH_METHOD": ""]) == .oauthPersonal)
        #expect(AntigravityConfig.inferMethod(["AGY_AUTH_METHOD": " agent-platform "]) == .agentPlatform)
    }

    @Test func readsTheLaunchKnobTheWayTheBackendDoes() {
        #expect(AntigravityConfig.permissionMode([:]) == .default)
        #expect(AntigravityConfig.permissionMode(["AGY_DANGEROUSLY_SKIP_PERMISSIONS": "0"]) == .default)
        #expect(AntigravityConfig.permissionMode(["AGY_DANGEROUSLY_SKIP_PERMISSIONS": "turbo"]) == .default)
        #expect(AntigravityConfig.permissionMode(["AGY_DANGEROUSLY_SKIP_PERMISSIONS": "1"]) == .turbo)
        #expect(AntigravityConfig.permissionMode(["AGY_DANGEROUSLY_SKIP_PERMISSIONS": " TRUE "]) == .turbo)
        #expect(AntigravityConfig.knobOn(["AGY_SANDBOX": "yes"], "AGY_SANDBOX") == false)
        #expect(AntigravityConfig.knobOn(["AGY_SANDBOX": "True"], "AGY_SANDBOX"))
    }

    @Test func keepsOnlyTheCredentialTheChosenMethodUsesAndPreservesTheRest() {
        let stale = ["KEEP": "y", "GEMINI_API_KEY": "old", "GOOGLE_API_KEY": "older",
                     "GOOGLE_CLOUD_PROJECT": "p", "GOOGLE_CLOUD_LOCATION": "global"]
        #expect(AntigravityConfig.buildEnv(stale, values(.oauthPersonal))
            == knobsOff.merging(["KEEP": "y", "AGY_AUTH_METHOD": "oauth-personal"]) { $1 })
        let gemini = AntigravityConfig.buildEnv(stale, values(.geminiApiKey) {
            $0.geminiApiKey = "  AIza-new  "
            $0.permissionMode = .turbo
        })
        #expect(gemini == ["KEEP": "y", "AGY_AUTH_METHOD": "gemini-api-key", "AGY_DANGEROUSLY_SKIP_PERMISSIONS": "1",
                           "AGY_SANDBOX": "0", "AGY_DISABLE_TELEMETRY": "0", "GEMINI_API_KEY": "AIza-new"])
    }

    @Test func givesGeminiEnterpriseItsProjectAndLocation() {
        let env = AntigravityConfig.buildEnv([:], values(.oauthBusiness) { $0.gcpProject = "acme"; $0.gcpLocation = "eu" })
        #expect(env == knobsOff.merging(["AGY_AUTH_METHOD": "oauth-business", "GOOGLE_CLOUD_PROJECT": "acme",
                                         "GOOGLE_CLOUD_LOCATION": "eu"]) { $1 })
    }

    @Test func letsAnAgentPlatformApiKeySuppressTheProjectAndLocation() {
        let keyed = AntigravityConfig.buildEnv([:], values(.agentPlatform) {
            $0.googleApiKey = "AIza-vertex"; $0.gcpProject = "ignored"; $0.gcpLocation = "ignored"
        })
        #expect(keyed == knobsOff.merging(["AGY_AUTH_METHOD": "agent-platform", "GOOGLE_API_KEY": "AIza-vertex"]) { $1 })
        let adc = AntigravityConfig.buildEnv([:], values(.agentPlatform) { $0.gcpProject = "p"; $0.gcpLocation = "us" })
        #expect(adc == knobsOff.merging(["AGY_AUTH_METHOD": "agent-platform", "GOOGLE_CLOUD_PROJECT": "p",
                                         "GOOGLE_CLOUD_LOCATION": "us"]) { $1 })
    }

    @Test func writesTheSandboxAndTelemetrySwitchesAsExplicit1Or0() {
        let env = AntigravityConfig.buildEnv(["AGY_SANDBOX": "1", "AGY_DISABLE_TELEMETRY": "1"],
                                             values(.oauthPersonal) { $0.sandbox = true })
        #expect(env == ["AGY_AUTH_METHOD": "oauth-personal", "AGY_DANGEROUSLY_SKIP_PERMISSIONS": "0",
                        "AGY_SANDBOX": "1", "AGY_DISABLE_TELEMETRY": "0"])
    }

    /// The iOS twin of "writes a bound provider's gateway, and deletes it
    /// without one": a new binding writes the endpoint and DROPS the stored
    /// key (the launch resolves the provider's own; this app never holds it).
    @Test func writesABoundProvidersGatewayAndDeletesItWithoutOne() {
        let stale = ["AGY_LLM_GATEWAY_URL": "https://old/gemini", "AGY_LLM_GATEWAY_API_KEY": "sk-old"]
        let rebound = AntigravityConfig.buildEnv(stale, values(.oauthPersonal), gateway: .bound(rewriteUrl: " https://gw/gemini "))
        #expect(rebound["AGY_LLM_GATEWAY_URL"] == "https://gw/gemini")
        #expect(rebound["AGY_LLM_GATEWAY_API_KEY"] == nil)

        let unbound = AntigravityConfig.buildEnv(stale, values(.oauthPersonal), gateway: .clear)
        #expect(unbound["AGY_LLM_GATEWAY_URL"] == nil)
        #expect(unbound["AGY_LLM_GATEWAY_API_KEY"] == nil)

        // A bound save leaves the Google settings exactly as stored, a legacy
        // key included, with no inferred method written next to it.
        let legacy = AntigravityConfig.buildEnv(["GEMINI_API_KEY": "AIza-legacy"], values(.oauthPersonal),
                                                gateway: .bound(rewriteUrl: "https://gw/gemini"))
        #expect(legacy == knobsOff.merging(["GEMINI_API_KEY": "AIza-legacy", "AGY_LLM_GATEWAY_URL": "https://gw/gemini"]) { $1 })

        // The same binding again: the gateway keys stay as the server keeps them.
        let same = AntigravityConfig.buildEnv(stale, values(.geminiApiKey), gateway: .bound(rewriteUrl: nil))
        #expect(same["AGY_LLM_GATEWAY_URL"] == "https://old/gemini")
        #expect(same["AGY_LLM_GATEWAY_API_KEY"] == "sk-old")
        #expect(same["AGY_AUTH_METHOD"] == nil)

        // With nothing bound, a gateway typed into the raw editor is the user's.
        let kept = AntigravityConfig.buildEnv(stale, values(.oauthPersonal))
        #expect(kept["AGY_LLM_GATEWAY_URL"] == "https://old/gemini")
        #expect(kept["AGY_LLM_GATEWAY_API_KEY"] == "sk-old")
    }

    @Test func mirrorsTheServersOwnAuthRequiredRules() {
        #expect(AntigravityConfig.incompleteReason(values(.oauthPersonal)) == nil)
        #expect(AntigravityConfig.incompleteReason(values(.geminiApiKey)) == .missingGeminiApiKey)
        #expect(AntigravityConfig.incompleteReason(values(.geminiApiKey) { $0.geminiApiKey = "  " }) == .missingGeminiApiKey)
        #expect(AntigravityConfig.incompleteReason(values(.geminiApiKey) { $0.geminiApiKey = "AIza" }) == nil)
        #expect(AntigravityConfig.incompleteReason(values(.agentPlatform)) == .missingAgentPlatformConfig)
        #expect(AntigravityConfig.incompleteReason(values(.agentPlatform) { $0.gcpProject = "p" }) == .missingAgentPlatformConfig)
        #expect(AntigravityConfig.incompleteReason(values(.agentPlatform) { $0.gcpProject = "p"; $0.gcpLocation = "us" }) == nil)
        #expect(AntigravityConfig.incompleteReason(values(.agentPlatform) { $0.googleApiKey = "AIza" }) == nil)
        #expect(AntigravityConfig.incompleteReason(values(.oauthBusiness) { $0.gcpProject = "acme" }) == .missingEnterpriseConfig)
        #expect(AntigravityConfig.incompleteReason(values(.oauthBusiness) { $0.gcpProject = "acme"; $0.gcpLocation = "eu" }) == nil)
    }

    @Test func onlyThePersonalSignInIsBrowserFree() {
        #expect(AntigravityAuthMethod.allCases.filter(\.supportsHeadlessSignIn) == [.oauthPersonal])
        #expect(AntigravityAuthMethod.allCases.filter(\.usesBrowserSignIn) == [.oauthPersonal, .oauthBusiness])
    }

    /// A field the user left alone takes the latest row's value, not the one
    /// the page opened with; a field they changed is theirs.
    @Test func mergeTakesUntouchedFieldsFromTheLatestRow() {
        let opened = AntigravityFormValues(env: ["AGY_SANDBOX": "0", "AGY_AUTH_METHOD": "gemini-api-key", "GEMINI_API_KEY": "a"])
        var draft = opened
        draft.disableTelemetry = true
        let latest = AntigravityFormValues(env: ["AGY_SANDBOX": "1", "AGY_AUTH_METHOD": "gemini-api-key", "GEMINI_API_KEY": "b"])
        let merged = AntigravityFormValues.merged(opened: opened, draft: draft, latest: latest)
        #expect(merged.sandbox)                    // the desktop's
        #expect(merged.geminiApiKey == "b")        // the desktop's
        #expect(merged.disableTelemetry)           // the user's
        // A key typed back to what it was opened with is untouched (bytes).
        draft.geminiApiKey = "a"
        #expect(AntigravityFormValues.merged(opened: opened, draft: draft, latest: latest).geminiApiKey == "b")
        draft.geminiApiKey = "c"
        #expect(AntigravityFormValues.merged(opened: opened, draft: draft, latest: latest).geminiApiKey == "c")
    }
}
