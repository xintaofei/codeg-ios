import Foundation
import Testing
@testable import Codeg

/// A server stand-in for the Antigravity sign-in routes. `holdStart` keeps a
/// start waiting (the CLI still printing its link) until `releaseStart()`.
actor FakeAntigravityLogin: AntigravityLoginBackend {
    nonisolated let serverEndpoint: ServerEndpoint?
    private(set) var starts: [String] = []
    private(set) var finishes: [AntigravityLoginFinishBody] = []
    private(set) var cancels: [String] = []
    private(set) var signOuts = 0
    var startResult: Result<AntigravityLoginStart, APIError>
    var finishResult: Result<AntigravityLoginOutcome, APIError> = .success(.init(signedIn: true, message: nil, retryable: false))
    var holdStart = false
    var holdFinish = false
    private var waiting: [CheckedContinuation<Void, Never>] = []
    private var finishWaiting: [CheckedContinuation<Void, Never>] = []

    func set(holdFinish: Bool) { self.holdFinish = holdFinish }
    func releaseFinish() { finishWaiting.forEach { $0.resume() }; finishWaiting = [] }

    init(endpoint: ServerEndpoint? = nil, handle: String = "h1") {
        serverEndpoint = endpoint
        startResult = .success(AntigravityLoginStart(
            handle: handle, authUrl: "https://accounts.google.com/o/oauth2/auth?state=s",
            redirectUri: "https://antigravity.google/oauth-callback", methodId: "oauth-personal", expiresInSecs: 300))
    }

    func set(hold: Bool) { holdStart = hold }
    func set(finish: Result<AntigravityLoginOutcome, APIError>) { finishResult = finish }
    func releaseStart() { waiting.forEach { $0.resume() }; waiting = [] }

    func antigravityLoginStart(methodId: String) async throws -> AntigravityLoginStart {
        starts.append(methodId)
        if holdStart { await withCheckedContinuation { waiting.append($0) } }
        return try startResult.get()
    }

    func antigravityLoginFinish(handle: String, redirect: String) async throws -> AntigravityLoginOutcome {
        finishes.append(AntigravityLoginFinishBody(handle: handle, redirect: redirect))
        if holdFinish { await withCheckedContinuation { finishWaiting.append($0) } }
        return try finishResult.get()
    }

    func antigravityLoginCancel(handle: String) async throws { cancels.append(handle) }
    func antigravitySignOut() async throws { signOuts += 1 }
}

private struct HealthDown: Error {}

@MainActor
@Suite struct AntigravityLoginTests {
    static let identity = ServerIdentity(profileID: UUID(), baseURL: URL(string: "http://h:3080")!, token: "t")
    static let other = ServerIdentity(profileID: UUID(), baseURL: URL(string: "http://other:3080")!, token: "t2")

    private final class Clock: @unchecked Sendable { var now = Date(timeIntervalSince1970: 1_000_000) }

    private func capabilities(_ version: String?) async -> ServerCapabilities {
        let caps = ServerCapabilities(fetcher: { _ in
            guard let version else { throw HealthDown() }
            return version
        })
        caps.setIdentity(Self.identity)
        await caps.fetchTask?.value
        return caps
    }

    private func eventually(_ condition: () async -> Bool) async {
        for _ in 0..<200 where !(await condition()) { await Task.yield() }
    }

    // MARK: Wire

    @Test func decodesTheCamelCaseAnswers() throws {
        let start = try CodegJSON.rawDecoder.decode(AntigravityLoginStart.self, from: Data(#"""
        {"handle":"abc","authUrl":"https://accounts.google.com/x","redirectUri":"https://antigravity.google/oauth-callback","methodId":"oauth-personal","expiresInSecs":300}
        """#.utf8))
        #expect(start == AntigravityLoginStart(handle: "abc", authUrl: "https://accounts.google.com/x",
                                               redirectUri: "https://antigravity.google/oauth-callback",
                                               methodId: "oauth-personal", expiresInSecs: 300))
        // The shared snake_case decoder reads it the same (no underscores).
        #expect(try CodegJSON.decoder.decode(AntigravityLoginStart.self, from: Data(#"{"handle":"a","authUrl":"u","expiresInSecs":5}"#.utf8)).expiresInSecs == 5)
        let outcome = try CodegJSON.rawDecoder.decode(AntigravityLoginOutcome.self,
                                                      from: Data(#"{"signedIn":false,"message":"bad code","retryable":true}"#.utf8))
        #expect(outcome == AntigravityLoginOutcome(signedIn: false, message: "bad code", retryable: true))
        let success = try CodegJSON.rawDecoder.decode(AntigravityLoginOutcome.self,
                                                      from: Data(#"{"signedIn":true,"message":null,"retryable":false}"#.utf8))
        #expect(success.signedIn && success.message == nil)
    }

    @Test func encodesTheRequestsAndNeverPrintsTheCode() throws {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        #expect(String(decoding: try encoder.encode(AntigravityLoginStartBody(methodId: "oauth-personal")), as: UTF8.self)
            == #"{"methodId":"oauth-personal"}"#)
        let finish = AntigravityLoginFinishBody(handle: "h", redirect: "4/0Acode-secret")
        #expect(String(decoding: try encoder.encode(finish), as: UTF8.self) == #"{"handle":"h","redirect":"4\/0Acode-secret"}"#)
        #expect(!String(describing: finish).contains("secret"))
        #expect(!String(reflecting: finish).contains("secret"))
        #expect(String(decoding: try encoder.encode(AntigravityLoginCancelBody(handle: "h")), as: UTF8.self) == #"{"handle":"h"}"#)
    }

    @Test func signInCallsOutlastTheServersWaits() {
        let cfg = CodegClient.loginSession.configuration
        #expect(cfg.timeoutIntervalForRequest == 250)
        #expect(cfg.timeoutIntervalForResource == 300)
        let update = CodegClient.systemUpdateSession.configuration
        #expect(update.timeoutIntervalForRequest >= 15 * 60)
        #expect(update.timeoutIntervalForResource >= 15 * 60)
    }

    // MARK: Flow

    @Test func showsTheLinkAndExpiresIt() async {
        let caps = await capabilities("0.50.0")
        let fake = FakeAntigravityLogin()
        let clock = Clock()
        let login = AntigravityLoginModel(backend: fake, capabilities: caps, now: { clock.now })
        await login.start(method: .oauthPersonal)
        #expect(await fake.starts == ["oauth-personal"])
        #expect(login.pending?.start.handle == "h1")
        #expect(login.secondsLeft() == 300)
        clock.now += 120
        #expect(login.secondsLeft() == 180)
        #expect(!login.expireIfNeeded())
        clock.now += 181
        #expect(login.expireIfNeeded())
        #expect(login.pending == nil)
        #expect(login.startError != nil)
        await eventually { await fake.cancels == ["h1"] }
        #expect(await fake.cancels == ["h1"])
    }

    /// A code sent just before the deadline: the server took it and keeps
    /// exchanging past the five minutes — its verdict is shown, not "expired".
    @Test func aCodeSentInTimeGetsItsVerdictPastTheDeadline() async {
        let caps = await capabilities("0.50.1")
        let fake = FakeAntigravityLogin()
        await fake.set(holdFinish: true)
        let clock = Clock()
        let login = AntigravityLoginModel(backend: fake, capabilities: caps, now: { clock.now })
        await login.start(method: .oauthPersonal)
        clock.now += 299
        login.redirect = "code"
        let finishing = Task { await login.finish() }
        await eventually { await fake.finishes.count == 1 }
        clock.now += 60
        #expect(!login.expireIfNeeded())
        #expect(login.pending != nil)
        await fake.releaseFinish()
        await finishing.value
        #expect(login.outcome?.signedIn == true)
        #expect(login.startError == nil)
        #expect(await fake.cancels.isEmpty)
    }

    @Test func handsThePastedAddressBackWithTheHandleItWasIssuedFor() async {
        let caps = await capabilities("0.50.1")
        let fake = FakeAntigravityLogin()
        let login = AntigravityLoginModel(backend: fake, capabilities: caps)
        await login.start(method: .oauthPersonal)
        login.redirect = "  https://antigravity.google/oauth-callback?code=abc  "
        await login.finish()
        #expect(await fake.finishes == [AntigravityLoginFinishBody(handle: "h1", redirect: "https://antigravity.google/oauth-callback?code=abc")])
        #expect(login.outcome?.signedIn == true)
        // The link is spent: the CLI consumed the code and exited.
        #expect(login.pending == nil)
        #expect(login.redirect.isEmpty)
    }

    @Test func retiresTheLinkOnceARefusedRedirectHasGoneOut() async {
        let caps = await capabilities("0.50.1")
        let fake = FakeAntigravityLogin()
        await fake.set(finish: .success(.init(signedIn: false, message: "invalid_grant", retryable: false)))
        let login = AntigravityLoginModel(backend: fake, capabilities: caps)
        await login.start(method: .oauthPersonal)
        login.redirect = "bad"
        await login.finish()
        #expect(login.outcome == AntigravityLoginOutcome(signedIn: false, message: "invalid_grant", retryable: false))
        #expect(login.pending == nil)
    }

    @Test func keepsTheLinkUsableWhenCodegRejectedThePasteItself() async {
        let caps = await capabilities("0.50.1")
        let fake = FakeAntigravityLogin()
        await fake.set(finish: .success(.init(signedIn: false, message: "one line please", retryable: true)))
        let login = AntigravityLoginModel(backend: fake, capabilities: caps)
        await login.start(method: .oauthPersonal)
        login.redirect = "x"
        await login.finish()
        #expect(login.pending?.start.handle == "h1")
        #expect(login.outcome?.retryable == true)
    }

    @Test func aFailedCallKeepsTheLinkAndSaysWhy() async {
        let caps = await capabilities("0.50.1")
        let fake = FakeAntigravityLogin()
        await fake.set(finish: .failure(.server(status: 500, code: "task_execution_failed",
                                                message: "this sign-in is no longer waiting; start it again")))
        let login = AntigravityLoginModel(backend: fake, capabilities: caps)
        await login.start(method: .oauthPersonal)
        login.redirect = "x"
        await login.finish()
        #expect(login.pending != nil)
        #expect(login.outcome?.retryable == true)
        #expect(login.outcome?.message?.contains("no longer waiting") == true)
    }

    @Test func willNotSubmitAnEmptyPaste() async {
        let caps = await capabilities("0.50.1")
        let fake = FakeAntigravityLogin()
        let login = AntigravityLoginModel(backend: fake, capabilities: caps)
        await login.start(method: .oauthPersonal)
        login.redirect = "   "
        await login.finish()
        #expect(await fake.finishes.isEmpty)
    }

    @Test func tellsTheBackendWhenTheUserGivesUp() async {
        let caps = await capabilities("0.50.1")
        let fake = FakeAntigravityLogin()
        let login = AntigravityLoginModel(backend: fake, capabilities: caps)
        await login.start(method: .oauthPersonal)
        await login.cancel()
        #expect(await fake.cancels == ["h1"])
        #expect(login.pending == nil)
        // Nothing left to cancel a second time.
        login.abandon()
        await Task.yield()
        #expect(await fake.cancels == ["h1"])
    }

    @Test func abandonsAPendingSignInWhenTheMethodChangesOrThePanelGoes() async {
        let caps = await capabilities("0.50.1")
        let fake = FakeAntigravityLogin()
        let login = AntigravityLoginModel(backend: fake, capabilities: caps)
        await login.start(method: .oauthPersonal)
        login.abandon()
        #expect(login.pending == nil)
        await eventually { await fake.cancels == ["h1"] }
        #expect(await fake.cancels == ["h1"])
    }

    @Test func cancelsASignInThatLandsAfterThePanelIsGone() async {
        let caps = await capabilities("0.50.1")
        let fake = FakeAntigravityLogin()
        await fake.set(hold: true)
        let login = AntigravityLoginModel(backend: fake, capabilities: caps)
        let started = Task { await login.start(method: .oauthPersonal) }
        await eventually { await fake.starts.count == 1 }
        login.abandon()
        await fake.releaseStart()
        await started.value
        #expect(login.pending == nil)
        #expect(await fake.cancels == ["h1"])
    }

    /// The link for the old server arrives after the selected server
    /// changed: it is cancelled, never shown.
    @Test func dropsALinkThatLandsAfterTheServerChanged() async {
        let caps = await capabilities("0.50.1")
        let fake = FakeAntigravityLogin()
        await fake.set(hold: true)
        let login = AntigravityLoginModel(backend: fake, capabilities: caps)
        let started = Task { await login.start(method: .oauthPersonal) }
        await eventually { await fake.starts.count == 1 }
        caps.setIdentity(Self.other)
        await fake.releaseStart()
        await started.value
        #expect(login.pending == nil)
        #expect(login.startError == nil)
        #expect(await fake.cancels == ["h1"])
    }

    @Test func sendsNoCodeToAServerThatIsNoLongerSelected() async {
        let caps = await capabilities("0.50.1")
        let fake = FakeAntigravityLogin()
        let login = AntigravityLoginModel(backend: fake, capabilities: caps)
        await login.start(method: .oauthPersonal)
        caps.setIdentity(Self.other)
        login.redirect = "code"
        await login.finish()
        #expect(await fake.finishes.isEmpty)
        #expect(login.pending == nil)
    }

    // MARK: Gating

    @Test func startsNothingUntilTheVersionIsConfirmed() async {
        let fake = FakeAntigravityLogin()
        let unknown = AntigravityLoginModel(backend: fake, capabilities: await capabilities(nil))
        await unknown.start(method: .oauthPersonal)
        #expect(unknown.startError != nil)
        let old = AntigravityLoginModel(backend: fake, capabilities: await capabilities("0.49.0"))
        await old.start(method: .oauthPersonal)
        #expect(old.startError != nil)
        #expect(await fake.starts.isEmpty)
        // A re-check in flight (socket reconnect) pauses it too.
        let caps = await capabilities("0.50.0")
        caps.refresh()
        let rechecking = AntigravityLoginModel(backend: fake, capabilities: caps)
        await rechecking.start(method: .oauthPersonal)
        #expect(await fake.starts.isEmpty)
        caps.fetchTask?.cancel()
    }

    @Test func refusesAnotherServersClient() async {
        let caps = await capabilities("0.50.1")
        let fake = FakeAntigravityLogin(endpoint: ServerEndpoint(Self.other))
        let login = AntigravityLoginModel(backend: fake, capabilities: caps)
        await login.start(method: .oauthPersonal)
        #expect(await fake.starts.isEmpty)
        let mine = FakeAntigravityLogin(endpoint: ServerEndpoint(Self.identity))
        await AntigravityLoginModel(backend: mine, capabilities: caps).start(method: .oauthPersonal)
        #expect(await mine.starts == ["oauth-personal"])
    }

    @Test func isNotOfferedForGeminiEnterprise() async {
        let caps = await capabilities("0.50.1")
        let fake = FakeAntigravityLogin()
        let login = AntigravityLoginModel(backend: fake, capabilities: caps)
        for method in [AntigravityAuthMethod.oauthBusiness, .geminiApiKey, .agentPlatform] {
            await login.start(method: method)
        }
        #expect(await fake.starts.isEmpty)
    }

    @Test func signsOutOnlyOnAConfirmedServer() async {
        let fake = FakeAntigravityLogin()
        let unknown = AntigravityLoginModel(backend: fake, capabilities: await capabilities(nil))
        await unknown.signOut()
        #expect(await fake.signOuts == 0)
        guard case .failure? = unknown.signOutResult else { Issue.record("no refusal shown"); return }
        let login = AntigravityLoginModel(backend: fake, capabilities: await capabilities("0.50.0"))
        await login.signOut()
        #expect(await fake.signOuts == 1)
        guard case .success? = login.signOutResult else { Issue.record("no success shown"); return }
    }
}
