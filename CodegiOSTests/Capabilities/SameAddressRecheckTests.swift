import Foundation
import Testing
@testable import Codeg

/// `/health` answered on demand, so a test holds a re-check open.
private actor HeldHealth {
    private var waiting: [CheckedContinuation<String, Error>] = []
    private(set) var calls = 0

    func fetch() async throws -> String {
        calls += 1
        return try await withCheckedThrowingContinuation { waiting.append($0) }
    }

    func resolve(_ result: Result<String, Error>) async {
        while waiting.isEmpty { await Task.yield() }
        waiting.removeFirst().resume(with: result)
    }
}

private struct HealthDown: LocalizedError {
    var errorDescription: String? { "Could not connect to the server." }
}

/// The server at the same address, token and profile was rolled back from
/// 0.50.1 to 0.45.0 — which ignores `preflight` (a real delete) and `create`
/// (an overwrite). A reconnect, a dropped socket or a return to the
/// foreground re-checks `/health`, and until a fresh answer confirms the
/// version no gated write goes out — whether the answer is late or fails.
/// The ungated agent toggle keeps working, with the latest binding.
@MainActor
@Suite struct SameAddressRecheckTests {
    private static let identity = ServerIdentity(profileID: UUID(), baseURL: URL(string: "http://10.0.0.2:3080")!, token: "t")

    private static func skill() throws -> AgentSkillItem {
        try CodegJSON.decoder.decode(AgentSkillItem.self, from: Data(#"""
        {"id":"tidy","name":"Tidy","scope":"global","layout":"skill_directory","path":"/p/tidy","read_only":false,"owner":"agent","codeg_copy":false}
        """#.utf8))
    }

    private let health = HeldHealth()

    private func supportingCapabilities() async -> ServerCapabilities {
        let health = self.health
        let caps = ServerCapabilities(fetcher: { _ in try await health.fetch() })
        caps.setIdentity(Self.identity)
        let first = caps.fetchTask
        await health.resolve(.success("0.50.1"))
        await first?.value
        return caps
    }

    /// Nothing gated may go out: no preflight, no create.
    private func expectNoGatedWrites(_ caps: ServerCapabilities, _ skills: SkillsSettingsModel,
                                     _ server: SkillsServer, snapshot: CapabilitySnapshot) async throws {
        #expect(caps.state(.skillsCreateAndTwoStepDelete) == .unknown)
        await skills.beginDelete(try Self.skill(), agent: .codex, capabilities: caps)
        await #expect(throws: CapabilityGateError.versionUnknown) {
            try await skills.create(skillId: "tidy", scope: .global, content: "c", layout: nil, agent: .codex,
                                    snapshot: snapshot, capabilities: caps)
        }
        #expect(await server.deletes.isEmpty)
        #expect(await server.saves.isEmpty)
    }

    @Test func aDelayedOrFailedRecheckAfterAReconnectSendsNoGatedWrite() async throws {
        let caps = await supportingCapabilities()
        #expect(caps.state(.skillsCreateAndTwoStepDelete) == .supported)
        let snapshot = try caps.gate(.skillsCreateAndTwoStepDelete)
        let server = SkillsServer(skills: [try Self.skill()], plan: SkillDeletePlan(path: "/p/tidy", kind: "folder"))
        let skills = SkillsSettingsModel(backend: server)
        await skills.load()

        // The event socket reconnected (`AppModel` wires `onReconnect` to
        // this): the re-check is out and hasn't answered.
        caps.refresh()
        #expect(caps.version == SemVer(0, 50, 1))   // still shown
        #expect(caps.isChecking)
        try await expectNoGatedWrites(caps, skills, server, snapshot: snapshot)

        // It fails: the version stays on display, writes stay off.
        let recheck = caps.fetchTask
        await health.resolve(.failure(HealthDown()))
        await recheck?.value
        #expect(caps.version == SemVer(0, 50, 1))
        #expect(caps.failureReason == "Could not connect to the server.")
        try await expectNoGatedWrites(caps, skills, server, snapshot: snapshot)

        // Retried: the rolled-back server answers. Still nothing gated.
        caps.refresh()
        let retry = caps.fetchTask
        await health.resolve(.success("0.45.0"))
        await retry?.value
        #expect(caps.isBelowMinimum)
        #expect(caps.state(.skillsCreateAndTwoStepDelete) == .unsupported)
        await skills.beginDelete(try Self.skill(), agent: .codex, capabilities: caps)
        #expect(await server.deletes.isEmpty)
    }

    /// A socket that dropped turns writes off right away (`onDisconnect`),
    /// before any reconnect; a drop reported for a server already left
    /// doesn't touch the current one.
    @Test func aDroppedSocketTurnsGatedWritesOffAtOnce() async throws {
        let caps = await supportingCapabilities()
        let elsewhere = ServerIdentity(profileID: UUID(), baseURL: Self.identity.baseURL, token: "t")
        caps.connectionLost(identity: elsewhere)
        #expect(caps.state(.skillsCreateAndTwoStepDelete) == .supported)
        caps.connectionLost(identity: Self.identity)
        #expect(caps.state(.skillsCreateAndTwoStepDelete) == .unknown)
        #expect(throws: CapabilityGateError.versionUnknown) { try caps.gate(.skillsCreateAndTwoStepDelete) }
        // The drop itself re-reads /health: its answer confirming the version
        // turns writes back on while the socket is still down — no reconnect,
        // no retry needed.
        let recheck = caps.fetchTask
        await health.resolve(.success("0.50.1"))
        await recheck?.value
        #expect(caps.state(.skillsCreateAndTwoStepDelete) == .supported)
    }

    /// A /health sent BEFORE the drop answers after it: it may be the old
    /// server's, so it is ignored — only the read the drop sent counts.
    @Test func anAnswerToAReadSentBeforeTheDropIsIgnored() async throws {
        let caps = await supportingCapabilities()
        let server = SkillsServer(skills: [try Self.skill()], plan: SkillDeletePlan(path: "/p/tidy", kind: "folder"))
        let skills = SkillsSettingsModel(backend: server)
        await skills.load()
        let snapshot = try #require(caps.snapshot())

        caps.refresh()                                  // e.g. back in the foreground: read #2 out
        let beforeDrop = caps.fetchTask
        caps.connectionLost(identity: Self.identity)    // the socket drops: read #3 out
        let afterDrop = caps.fetchTask
        await health.resolve(.success("0.50.1"))        // read #2's answer lands late…
        await beforeDrop?.value                         // …and has been applied (or not)
        try await expectNoGatedWrites(caps, skills, server, snapshot: snapshot)

        await health.resolve(.success("0.45.0"))        // read #3: the rolled-back server
        await afterDrop?.value
        #expect(caps.state(.skillsCreateAndTwoStepDelete) == .unsupported)
        await skills.beginDelete(try Self.skill(), agent: .codex, capabilities: caps)
        #expect(await server.deletes.isEmpty)
    }

    /// The same during the very first check: a drop supersedes it too.
    @Test func aDropDuringTheFirstCheckSupersedesIt() async throws {
        let health = self.health
        let caps = ServerCapabilities(fetcher: { _ in try await health.fetch() })
        caps.setIdentity(Self.identity)
        let first = caps.fetchTask
        caps.connectionLost(identity: Self.identity)
        let afterDrop = caps.fetchTask
        await health.resolve(.success("0.50.1"))        // the first read, sent before the drop
        await first?.value
        #expect(caps.state(.skillsCreateAndTwoStepDelete) == .unknown)
        await health.resolve(.success("0.50.1"))        // the drop's own read
        await afterDrop?.value
        #expect(caps.state(.skillsCreateAndTwoStepDelete) == .supported)
    }

    /// The agent toggle isn't gated: it still goes out during the re-check,
    /// carrying the row's binding as the server has it now.
    @Test func theToggleStillSendsTheLatestBindingDuringARecheck() async throws {
        let caps = await supportingCapabilities()
        caps.refresh()
        #expect(caps.state(.skillsCreateAndTwoStepDelete) == .unknown)

        let stale = try AgentFixtures.agent(.claudeCode, providerId: 7, protocol: "anthropic_messages", model: #"{"main":"a"}"#)
        let backend = RecordingBackend(agents: [stale])
        let agents = AgentsSettingsModel(backend: backend)
        await agents.load()
        let latest = try AgentFixtures.agent(.claudeCode, providerId: 7, protocol: "anthropic_messages", model: #"{"main":"b"}"#)
        await backend.set(agents: [latest])
        guard case .applied = await agents.setEnabled(stale, false) else { Issue.record("toggle not applied"); return }
        #expect(await backend.envWrites.last?.binding == latest.savedBinding)
        await health.resolve(.success("0.50.1"))   // release the held re-check
    }
}
