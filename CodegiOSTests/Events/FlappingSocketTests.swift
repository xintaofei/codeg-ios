import Foundation
import Testing
@testable import Codeg

/// Counts `/health` reads and answers each after a delay, in scaled time.
private actor Health {
    private(set) var calls = 0
    let answer: @Sendable (Int) async -> String

    init(answer: @escaping @Sendable (Int) async -> String) { self.answer = answer }

    func next() -> Int {
        calls += 1
        return calls - 1
    }
}

/// A socket that reaches `__ready__` and drops `upFor` seconds later, every
/// time it is opened.
@MainActor
private final class FlappingSocket {
    private(set) var opens = 0
    let upFor: TimeInterval

    init(upFor: TimeInterval) { self.upFor = upFor }

    func connect(_ identity: ServerIdentity) -> (frames: AsyncStream<EventStream.Frame>, close: @Sendable () -> Void) {
        opens += 1
        let (frames, continuation) = AsyncStream<EventStream.Frame>.makeStream()
        continuation.yield(.ready)
        let upFor = self.upFor
        Task {
            try? await Task.sleep(for: .seconds(upFor))
            continuation.finish()
        }
        return (frames, { continuation.finish() })
    }
}

/// The event socket of a healthy server keeps dropping 0.75 s after it
/// connects, and `/health` answers in 1.5 s (all scaled by 1/50 here). Every
/// drop and reconnect re-reads `/health`, superseding the read before it. If
/// a drop that came quickly reset the backoff, the socket would be back
/// every second and each read would be superseded before it answers — gated
/// writes off for good. A connection that didn't stay up `stableAfter` counts
/// as a failure, so the reconnects back off and a read gets through.
@MainActor
@Suite struct FlappingSocketTests {
    private static let identity = ServerIdentity(profileID: UUID(), baseURL: URL(string: "http://10.0.0.2:3080")!, token: "t")
    /// 1/2/5/10/30 s and 10 s, scaled by 1/50.
    private static let timing = ServerEventHub.Timing(backoff: [0.02, 0.04, 0.1, 0.2, 0.6], stableAfter: 0.2)

    private func run(_ hub: ServerEventHub, _ caps: ServerCapabilities,
                     until done: @MainActor () -> Bool, timeout: TimeInterval) async {
        hub.onReconnect = { caps.refresh() }
        hub.onDisconnect = { caps.connectionLost(identity: $0) }
        let maintain = Task { @MainActor in await hub.maintain(Self.identity) }
        let deadline = ContinuousClock.now + .seconds(timeout)
        while !done(), ContinuousClock.now < deadline {
            try? await Task.sleep(for: .milliseconds(5))
        }
        maintain.cancel()
        await maintain.value
    }

    @Test func aQuicklyDroppedConnectionIsAFailure() {
        #expect(ServerEventHub.failures(after: 0, upFor: 0.75, stableAfter: 10) == 1)
        #expect(ServerEventHub.failures(after: 3, upFor: 0.75, stableAfter: 10) == 4)
        #expect(ServerEventHub.failures(after: 3, upFor: nil, stableAfter: 10) == 4)
        #expect(ServerEventHub.failures(after: 4, upFor: 12, stableAfter: 10) == 1)
    }

    @Test func writesRecoverWhileTheSocketFlaps() async {
        let health = Health { _ in
            try? await Task.sleep(for: .milliseconds(30))
            return "0.50.1"
        }
        let caps = ServerCapabilities(fetcher: { _ in
            let n = await health.next()
            return await health.answer(n)
        })
        caps.setIdentity(Self.identity)
        let socket = FlappingSocket(upFor: 0.015)
        let hub = ServerEventHub(timing: Self.timing, connector: { socket.connect($0) })
        var recoveredAfterDrops = false
        await run(hub, caps, until: {
            // Supported again after the socket has dropped and come back.
            if socket.opens >= 3, caps.state(.skillsCreateAndTwoStepDelete) == .supported { recoveredAfterDrops = true }
            return recoveredAfterDrops
        }, timeout: 4)
        #expect(recoveredAfterDrops)
    }

    /// The same flapping, during a rollback: a read sent before it answers
    /// 0.50.1 late; every read since answers 0.45.0. No moment lets a skill
    /// preflight out.
    @Test func aStaleAnswerCantReopenWritesDuringARollback() async throws {
        let health = Health { n in
            switch n {
            case 0: return "0.50.1"                                   // before the rollback
            case 1:
                try? await Task.sleep(for: .milliseconds(300))        // sent before it, answers late
                return "0.50.1"
            default:
                try? await Task.sleep(for: .milliseconds(30))
                return "0.45.0"
            }
        }
        let caps = ServerCapabilities(fetcher: { _ in
            let n = await health.next()
            return await health.answer(n)
        })
        caps.setIdentity(Self.identity)
        await caps.fetchTask?.value
        #expect(caps.state(.skillsCreateAndTwoStepDelete) == .supported)

        let skill = try CodegJSON.decoder.decode(AgentSkillItem.self, from: Data(#"""
        {"id":"tidy","name":"Tidy","scope":"global","layout":"skill_directory","path":"/p","read_only":false,"owner":"agent","codeg_copy":false}
        """#.utf8))
        let server = SkillsServer(skills: [skill], plan: SkillDeletePlan(path: "/p", kind: "folder"))
        let skills = SkillsSettingsModel(backend: server)
        await skills.load()

        caps.refresh()   // read #1 goes out (foreground) — the rollback happens now
        let socket = FlappingSocket(upFor: 0.015)
        let hub = ServerEventHub(timing: Self.timing, connector: { socket.connect($0) })
        let start = ContinuousClock.now
        await run(hub, caps, until: {
            if caps.state(.skillsCreateAndTwoStepDelete) == .supported {
                Task { await skills.beginDelete(skill, agent: .codex, capabilities: caps) }
            }
            return ContinuousClock.now - start > .milliseconds(600)
        }, timeout: 2)
        #expect(await server.deletes.isEmpty)
        #expect(caps.state(.skillsCreateAndTwoStepDelete) != .supported)
    }
}
