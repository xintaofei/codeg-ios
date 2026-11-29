import Foundation
import Testing
@testable import Codeg

/// `/health` answers on demand: each fetch waits until the test resolves it,
/// so a test can switch servers while an old answer is still in flight.
private actor ScriptedHealth {
    private var waiting: [ServerIdentity: [CheckedContinuation<String, Error>]] = [:]
    private(set) var calls: [ServerIdentity] = []
    private var drained = false

    func fetch(_ identity: ServerIdentity) async throws -> String {
        calls.append(identity)
        if drained { throw CancellationError() }
        return try await withCheckedThrowingContinuation { waiting[identity, default: []].append($0) }
    }

    /// Answer the oldest pending fetch for `identity` (waiting for it to arrive).
    func resolve(_ identity: ServerIdentity, _ result: Result<String, Error>) async {
        while waiting[identity]?.isEmpty ?? true { await Task.yield() }
        waiting[identity]!.removeFirst().resume(with: result)
    }

    func resolve(_ identity: ServerIdentity, _ version: String) async {
        await resolve(identity, .success(version))
    }

    /// Release whatever is still waiting (a test's superseded fetches).
    func drain() {
        drained = true
        for continuations in waiting.values {
            for continuation in continuations { continuation.resume(throwing: CancellationError()) }
        }
        waiting = [:]
    }
}

private struct HealthDown: LocalizedError {
    var errorDescription: String? { "Could not connect to the server." }
}

private let profile = UUID()
private let a = ServerIdentity(profileID: profile, baseURL: URL(string: "http://10.0.0.2:3080")!, token: "tok-a")
/// Same profile, same address, another token.
private let aNewToken = ServerIdentity(profileID: profile, baseURL: URL(string: "http://10.0.0.2:3080")!, token: "tok-b")
/// Same profile and token, another address.
private let aNewURL = ServerIdentity(profileID: profile, baseURL: URL(string: "http://10.0.0.9:3080")!, token: "tok-a")

@MainActor
@Suite struct ServerCapabilitiesTests {
    private let health = ScriptedHealth()

    private func makeCapabilities() -> ServerCapabilities {
        let health = self.health
        return ServerCapabilities(fetcher: { try await health.fetch($0) })
    }

    /// Point at `identity` and let `/health` answer `version`.
    private func load(_ caps: ServerCapabilities, _ identity: ServerIdentity, _ version: String) async {
        caps.setIdentity(identity)
        let task = caps.fetchTask
        await health.resolve(identity, version)
        await task?.value
    }

    private func notImplemented(_ status: Int = 501, code: String? = "not_implemented") -> APIError {
        let body = code.map { #"{"code":"\#($0)","message":"x"}"# } ?? "Not Implemented"
        return APIError.from(status: status, body: Data(body.utf8))
    }

    // MARK: - Version parsing

    @Test func parsesVersionsLeniently() {
        #expect(SemVer(lenient: "0.50.1") == SemVer(0, 50, 1))
        #expect(SemVer(lenient: "v0.48.0") == SemVer(0, 48, 0))
        #expect(SemVer(lenient: "0.50.1-dev") == SemVer(0, 50, 1))
        #expect(SemVer(lenient: " 0.46.0+build.7 ") == SemVer(0, 46, 0))
        #expect(SemVer(lenient: "0.46.0.1") == SemVer(0, 46, 0))
        #expect(SemVer(lenient: "0.50") == nil)
        #expect(SemVer(lenient: "garbage") == nil)
        #expect(SemVer(lenient: "") == nil)
        #expect(SemVer(lenient: "0.x.1") == nil)
        #expect(SemVer(0, 50, 10) > SemVer(0, 50, 9))
        #expect(SemVer(lenient: "0.50.10")! > SemVer(lenient: "0.50.1")!)
        #expect(SemVer(1, 0, 0) > SemVer(0, 99, 99))
    }

    // MARK: - Three states

    @Test func everythingIsUnknownUntilTheVersionArrives() async {
        let caps = makeCapabilities()
        #expect(caps.status == .noServer)
        #expect(caps.atLeast("0.46.0") == .unknown)
        caps.setIdentity(a)
        #expect(caps.status == .checking)
        for feature in ServerFeature.allCases { #expect(caps.state(feature) == .unknown) }
        #expect(caps.atLeast("0.46.0") == .unknown)
        #expect(throws: CapabilityGateError.versionUnknown) { try caps.gate(.skillsCreateAndTwoStepDelete) }
        await health.drain()
    }

    @Test func gatesFollowTheVersion() async {
        let caps = makeCapabilities()
        await load(caps, a, "0.49.0")
        #expect(caps.version == SemVer(0, 49, 0))
        #expect(!caps.isBelowMinimum)
        #expect(caps.state(.skillsCreateAndTwoStepDelete) == .supported)
        #expect(caps.state(.codexSuppressWarningSwitch) == .supported)
        #expect(caps.state(.antigravityPanel) == .unsupported)
        #expect(caps.state(.workTaskExpectRunSeq) == .unsupported)
        #expect(caps.atLeast("0.49.0") == .supported)
        #expect(caps.atLeast("0.49.1") == .unsupported)
        let snapshot = try? caps.gate(.workTasks)
        #expect(snapshot?.identity == a)
        #expect(throws: CapabilityGateError.unsupported(.antigravityPanel)) { try caps.gate(.antigravityPanel) }
    }

    @Test func belowTheMinimumEverythingGatedIsOff() async {
        let caps = makeCapabilities()
        await load(caps, a, "0.45.0")
        #expect(caps.isBelowMinimum)
        #expect(caps.reportedVersion == "0.45.0")
        for feature in ServerFeature.allCases { #expect(caps.state(feature) == .unsupported) }
        // Even a gate the old server would pass by number.
        #expect(caps.atLeast("0.40.0") == .unsupported)
        #expect(throws: CapabilityGateError.unsupported(.skillsCreateAndTwoStepDelete)) {
            try caps.gate(.skillsCreateAndTwoStepDelete)
        }
    }

    // MARK: - Identity

    @Test func anIdentityChangeIsUnknownAtOnceAndTheOldAnswerIsDropped() async {
        let caps = makeCapabilities()
        await load(caps, a, "0.50.1")
        #expect(caps.state(.skillsCreateAndTwoStepDelete) == .supported)
        let decided = caps.snapshot()!

        // The same profile, edited to another address — re-read, and while
        // the re-read is out the old server's answer must not leak through.
        caps.refresh()
        let staleRead = caps.fetchTask
        caps.setIdentity(aNewURL)
        #expect(caps.status == .checking)
        #expect(caps.state(.skillsCreateAndTwoStepDelete) == .unknown)
        #expect(throws: CapabilityGateError.identityChanged) { try caps.verify(decided) }

        // The old connection's /health lands after the switch: discarded.
        await health.resolve(a, "0.50.1")
        await staleRead?.value
        #expect(caps.status == .checking)
        #expect(caps.state(.skillsCreateAndTwoStepDelete) == .unknown)

        // The new connection is an old server: upgrade notice, no gated writes.
        let current = caps.fetchTask
        await health.resolve(aNewURL, "0.45.0")
        await current?.value
        #expect(caps.isBelowMinimum)
        #expect(caps.state(.skillsCreateAndTwoStepDelete) == .unsupported)
        #expect(!caps.isCurrent(decided))
    }

    @Test func aTokenOnlyChangeIsANewIdentity() async {
        let caps = makeCapabilities()
        await load(caps, a, "0.50.1")
        let epoch = caps.identityEpoch
        let decided = caps.snapshot()!
        caps.setIdentity(aNewToken)
        #expect(caps.identityEpoch == epoch + 1)
        #expect(caps.state(.skillsCreateAndTwoStepDelete) == .unknown)
        #expect(!caps.isCurrent(decided))
        #expect(a != aNewToken)
        #expect(!a.description.contains("tok-a"))
        await health.drain()
    }

    @Test func comingBackToTheSameServerStillVoidsOlderSnapshots() async {
        let caps = makeCapabilities()
        await load(caps, a, "0.50.1")
        let decided = caps.snapshot()!
        await load(caps, aNewToken, "0.50.1")
        await load(caps, a, "0.50.1")
        // Same identity value as when decided — but a confirmation opened
        // before the round trip is still stale.
        #expect(!caps.isCurrent(decided))
        #expect(caps.isCurrent(caps.snapshot()!))
    }

    @Test func settingTheSameIdentityAgainChangesNothing() async {
        let caps = makeCapabilities()
        await load(caps, a, "0.50.1")
        let epoch = caps.identityEpoch
        caps.setIdentity(a)
        #expect(caps.identityEpoch == epoch)
        #expect(caps.state(.workTasks) == .supported)
        #expect(await health.calls.count == 1)
    }

    @Test func noServerIsUnknown() async {
        let caps = makeCapabilities()
        await load(caps, a, "0.50.1")
        caps.setIdentity(nil)
        #expect(caps.status == .noServer)
        #expect(caps.snapshot() == nil)
        #expect(caps.state(.workTasks) == .unknown)
    }

    // MARK: - /health failing

    @Test func aFailedHealthIsUnknownWithAReasonAndRetryOnlyRereadsHealth() async {
        let caps = makeCapabilities()
        caps.setIdentity(a)
        var task = caps.fetchTask
        await health.resolve(a, .failure(HealthDown()))
        await task?.value
        #expect(caps.failureReason == "Could not connect to the server.")
        #expect(caps.state(.skillsCreateAndTwoStepDelete) == .unknown)

        caps.refresh()
        #expect(caps.status == .checking)
        task = caps.fetchTask
        await health.resolve(a, "0.50.1")
        await task?.value
        #expect(caps.state(.skillsCreateAndTwoStepDelete) == .supported)
        #expect(await health.calls == [a, a])
    }

    @Test func anUnreadableVersionIsAFailure() async {
        let caps = makeCapabilities()
        await load(caps, a, "dev-build")
        #expect(caps.version == nil)
        #expect(caps.failureReason?.contains("dev-build") == true)
        #expect(caps.state(.workTasks) == .unknown)
    }

    @Test func aFailedRereadKeepsTheKnownVersion() async {
        let caps = makeCapabilities()
        await load(caps, a, "0.50.1")
        caps.refresh()
        let task = caps.fetchTask
        await health.resolve(a, .failure(HealthDown()))
        await task?.value
        #expect(caps.version == SemVer(0, 50, 1))
        // …for display only: until a re-read succeeds, gated writes stay off.
        #expect(caps.state(.skillsCreateAndTwoStepDelete) == .unknown)
        #expect(caps.failureReason == "Could not connect to the server.")
    }

    // MARK: - 501 marks

    @Test func onlyCodegsOwn501MarksARoute() async {
        let caps = makeCapabilities()
        await load(caps, a, "0.50.0")
        let sent = caps.snapshot()
        #expect(caps.state(.mcpEngine) == .supported)
        // A proxy's bare 501, or the code under another status: no downgrade.
        #expect(!caps.markUnsupported(route: "mcp_inventory", after: notImplemented(code: nil), sentUnder: sent))
        #expect(!caps.markUnsupported(route: "mcp_inventory", after: notImplemented(500), sentUnder: sent))
        #expect(!caps.markUnsupported(route: "mcp_inventory", after: APIError.transport("x"), sentUnder: sent))
        #expect(caps.state(.mcpEngine) == .supported)

        #expect(caps.markUnsupported(route: "mcp_inventory", after: notImplemented(), sentUnder: sent))
        #expect(caps.isUnsupported(route: "mcp_inventory"))
        #expect(caps.state(.mcpEngine) == .unsupported)
        #expect(caps.state(.skillsCreateAndTwoStepDelete) == .supported)

        // The same version re-read keeps the mark; a new version clears it.
        caps.refresh()
        var task = caps.fetchTask
        await health.resolve(a, "0.50.0")
        await task?.value
        #expect(caps.state(.mcpEngine) == .unsupported)
        caps.refresh()
        task = caps.fetchTask
        await health.resolve(a, "0.50.1")
        await task?.value
        #expect(caps.state(.mcpEngine) == .supported)
    }

    @Test func aStale501DoesNotMarkTheNewServer() async {
        let caps = makeCapabilities()
        await load(caps, a, "0.50.0")
        let sent = caps.snapshot()
        await load(caps, aNewURL, "0.50.0")
        #expect(!caps.markUnsupported(route: "mcp_inventory", after: notImplemented(), sentUnder: sent))
        #expect(caps.state(.mcpEngine) == .supported)
    }
}
