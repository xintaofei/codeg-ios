import Foundation
import Testing
@testable import Codeg

/// A server stand-in for the MCP engine: the inventory is whatever the test
/// (another client) last set; every apply is recorded and answered from a
/// queue.
actor McpServerStub: McpBackend {
    nonisolated let serverEndpoint: ServerEndpoint?
    var inventory: McpInventory
    var inventoryError: Error?
    var answers: [McpApplyResult] = []
    var snippet: McpSnippet?
    private(set) var applies: [McpApplyBody] = []
    private(set) var inventoryReads = 0
    /// Runs while an apply is in flight (before it answers).
    var duringApply: (@Sendable () async -> Void)?

    init(_ inventory: McpInventory, endpoint: ServerEndpoint? = nil) {
        self.inventory = inventory
        serverEndpoint = endpoint
    }

    func set(_ inventory: McpInventory) { self.inventory = inventory }
    func set(error: Error?) { inventoryError = error }
    func queue(_ results: McpApplyResult...) { answers.append(contentsOf: results) }
    func set(snippet: McpSnippet) { self.snippet = snippet }
    func set(duringApply: (@Sendable () async -> Void)?) { self.duringApply = duringApply }

    func mcpInventory() async throws -> McpInventory {
        inventoryReads += 1
        if let inventoryError { throw inventoryError }
        return inventory
    }

    func mcpApply(_ body: McpApplyBody) async throws -> McpApplyResult {
        applies.append(body)
        if let duringApply { await duringApply() }
        guard !answers.isEmpty else { throw APIError.transport("no answer queued") }
        return answers.removeFirst()
    }

    func mcpParseSnippet(_ text: String) async throws -> McpSnippet {
        if let snippet { return snippet }
        throw APIError.transport("no snippet")
    }
}

private struct HealthDown: LocalizedError { var errorDescription: String? { "down" } }

/// Plan §2.2 rule 3, §3.1, §C.3.3: every mcp_apply (preflight or write) is
/// gated on the engine's version and bound to the reading its inventory was
/// listed under; the review → commit flow carries the preflight's basis and
/// re-reviews on `changed_elsewhere`; the switch writes nothing optimistic.
@MainActor
@Suite struct McpSettingsFlowTests {
    private static let a = ServerIdentity(profileID: UUID(), baseURL: URL(string: "http://10.0.0.2:3080")!, token: "t")
    private static let b = ServerIdentity(profileID: a.profileID, baseURL: a.baseURL, token: "t2")

    private func caps(_ version: String?) async -> ServerCapabilities {
        let caps = ServerCapabilities(fetcher: { _ in
            guard let version else { throw HealthDown() }
            return version
        })
        caps.setIdentity(Self.a)
        await caps.fetchTask?.value
        return caps
    }

    private func loaded(_ version: String? = "0.50.1") async throws -> (McpSettingsModel, McpServerStub, ServerCapabilities) {
        let server = McpServerStub(try McpFixtures.decodedInventory())
        let caps = await caps(version)
        let model = McpSettingsModel(backend: server, capabilities: caps)
        await model.load()
        return (model, server, caps)
    }

    private static let removeCodex: (McpModel) -> [McpOp]? = { _ in McpOps.remove("github", [.codex]) }

    // MARK: Gating

    /// Review #9: the engine's minimum is the app's, and a server without it
    /// 501s — so behind a proxy that blocks /health, MCP still writes once
    /// the inventory has been read on the current connection.
    @Test func unknownVersionStillWrites() async throws {
        let (model, server, caps) = try await loaded(nil)
        #expect(caps.state(.mcpEngine) == .unknown)
        let flow = McpFlow(ticket: try #require(model.writeTicket), opened: model.model?.inventory)
        await server.queue(try McpFixtures.result(McpFixtures.preflightReady), try McpFixtures.result(McpFixtures.applied))
        await model.review(flow, build: Self.removeCodex)
        #expect(flow.failure == nil && flow.canCommit)
        await model.commit(flow, build: Self.removeCodex)
        #expect(await server.applies.map(\.preflight) == [true, false])
        #expect(flow.result?.isSaved == true)
    }

    @Test func noInventoryNoWrite() async throws {
        let server = McpServerStub(try McpFixtures.decodedInventory())
        await server.set(error: APIError.transport("down"))
        let caps = await caps(nil)
        let model = McpSettingsModel(backend: server, capabilities: caps)
        await model.load()
        #expect(model.writeTicket == nil)
        let flow = McpFlow(ticket: try #require(caps.ticket()))
        await model.review(flow, build: Self.removeCodex)
        #expect(await server.applies.isEmpty)
    }

    @Test func belowMinimumSendsNoApply() async throws {
        let (model, server, caps) = try await loaded("0.45.0")
        #expect(caps.state(.mcpEngine) == .unsupported)
        let flow = McpFlow(ticket: try #require(model.writeTicket))
        await model.review(flow, build: Self.removeCodex)
        _ = await model.requestSwitch(key: "github", agent: "claude_code")
        #expect(await server.applies.isEmpty)
    }

    /// A dialog opened on one connection, the token changed, the new
    /// connection's /health is slow: nothing reaches the server.
    @Test func identityChangeVoidsAnOpenDialog() async throws {
        let (model, server, caps) = try await loaded()
        let flow = McpFlow(ticket: try #require(model.writeTicket))
        await server.queue(try McpFixtures.result(McpFixtures.preflightReady))
        await model.review(flow, build: Self.removeCodex)
        #expect(flow.canCommit)
        caps.setIdentity(Self.b)
        await model.commit(flow, build: Self.removeCodex)
        #expect(flow.failure == CapabilityGateError.identityChanged.localizedDescription)
        #expect(await server.applies.count == 1)   // the preflight only
        #expect(await server.applies.allSatisfy(\.preflight))
    }

    /// A /health re-read in flight (socket dropped) doesn't hold MCP: the
    /// connection is still the one the inventory was read on.
    @Test func aRecheckInFlightDoesntHoldTheCommit() async throws {
        let (model, server, caps) = try await loaded()
        let flow = McpFlow(ticket: try #require(model.writeTicket))
        await server.queue(try McpFixtures.result(McpFixtures.preflightReady), try McpFixtures.result(McpFixtures.applied))
        await model.review(flow, build: Self.removeCodex)
        caps.connectionLost(identity: Self.a)
        #expect(caps.awaitingRecheck)
        await model.commit(flow, build: Self.removeCodex)
        #expect(await server.applies.count == 2)
    }

    // MARK: Review and commit

    @Test func commitCarriesThePreflightsBasis() async throws {
        let (model, server, _) = try await loaded()
        let flow = McpFlow(ticket: try #require(model.writeTicket))
        await server.queue(try McpFixtures.result(McpFixtures.preflightReady), try McpFixtures.result(McpFixtures.applied))
        await model.review(flow, build: Self.removeCodex)
        #expect(flow.step == .review && flow.canCommit)
        await model.commit(flow, build: Self.removeCodex)
        let applies = await server.applies
        #expect(applies.map(\.preflight) == [true, false])
        #expect(applies[0].basis == ["codex": "b-codex"])
        #expect(applies[1].basis == ["codex": "b-codex-2"])
        #expect(applies[1].ops == McpOps.remove("github", [.codex]))
        #expect(flow.step == .result && flow.result?.isSaved == true)
        // The inventory was read again after the write.
        #expect(await server.inventoryReads == 2)
    }

    @Test func blockedPreflightCannotBeCommitted() async throws {
        let (model, server, _) = try await loaded()
        let flow = McpFlow(ticket: try #require(model.writeTicket))
        await server.queue(try McpFixtures.result(#"{"outcome":"preflight","ok":false,"agents":[]}"#))
        await model.review(flow, build: Self.removeCodex)
        #expect(!flow.canCommit)
        await model.commit(flow, build: Self.removeCodex)
        #expect(await server.applies.count == 1)
    }

    @Test func changedElsewhereRereadsAndReviewsOnce() async throws {
        let (model, server, _) = try await loaded()
        let flow = McpFlow(ticket: try #require(model.writeTicket))
        await server.queue(try McpFixtures.result(McpFixtures.changedElsewhere),
                           try McpFixtures.result(McpFixtures.changedElsewhere))
        await model.review(flow, build: Self.removeCodex)
        #expect(await server.applies.count == 2)
        #expect(await server.inventoryReads == 2)
        #expect(flow.notice == .changedElsewhere)
        #expect(flow.preflight?.outcome == "changed_elsewhere")
        #expect(!flow.canCommit)
    }

    // MARK: Drift (review #2)

    private static func inventory(_ rows: [McpAgentInventory]) -> McpInventory { McpInventory(agents: rows) }
    private static func row(_ agent: McpAppType, basis: String = "b", _ entries: [McpEntry]) -> McpAgentInventory {
        McpAgentInventory(agent: agent, config: McpConfigFile(path: "/\(agent.rawValue)", basis: basis),
                          transports: ["stdio", "http"], canDisable: true, entries: entries)
    }
    private static let mine = McpDefinition.stdio(command: "mine", args: [], env: [:])
    private static let theirs = McpDefinition.stdio(command: "theirs", args: [], env: [:])

    /// The desktop added a server under the name being created, after the
    /// dialog opened: the review stops and names the agent, nothing is sent
    /// until the user keeps their version.
    @Test func aServerAddedElsewhereUnderTheNewNameStopsTheReview() async throws {
        let server = McpServerStub(Self.inventory([Self.row(.codex, []), Self.row(.gemini, [])]))
        let model = McpSettingsModel(backend: server, capabilities: await caps("0.50.1"))
        await model.load()
        let flow = McpFlow(ticket: try #require(model.writeTicket), opened: model.model?.inventory)
        await server.set(Self.inventory([Self.row(.codex, basis: "b2", [McpEntry(key: "fs", definition: Self.theirs)]),
                                         Self.row(.gemini, [])]))
        await model.load()
        let build: (McpModel) -> [McpOp]? = { _ in McpOps.set("fs", Self.mine, [.codex, .gemini]) }
        await model.review(flow, build: build)
        #expect(flow.driftedAgents == [.codex] && flow.step == .input)
        #expect(await server.applies.isEmpty)
        // Kept on purpose: now the newer basis may be used.
        model.keepMyVersion(flow)
        await server.queue(try McpFixtures.result(McpFixtures.preflightReady))
        await model.review(flow, build: build)
        #expect(await server.applies.first?.basis == ["codex": "b2", "gemini": "b"])
    }

    @Test func removeOfADefinitionReplacedElsewhereStops() async throws {
        let server = McpServerStub(Self.inventory([Self.row(.codex, [McpEntry(key: "fs", definition: Self.mine)])]))
        let model = McpSettingsModel(backend: server, capabilities: await caps("0.50.1"))
        await model.load()
        let flow = McpFlow(ticket: try #require(model.writeTicket), opened: model.model?.inventory)
        await server.set(Self.inventory([Self.row(.codex, basis: "b2", [McpEntry(key: "fs", definition: Self.theirs)])]))
        await model.load()
        await model.review(flow, build: { McpOps.remove("fs", McpRules.editableHolders($0, key: "fs")) })
        #expect(flow.driftedAgents == [.codex])
        #expect(await server.applies.isEmpty)
    }

    /// Round 3 #2: any move of the file's basis needs the user's say for a
    /// remove — another entry visibly edited in the same file doesn't
    /// explain away a shadowed `[mcp.servers.fs]` added beside it.
    @Test func aVisibleEditDoesntExplainABasisMove() async throws {
        let server = McpServerStub(Self.inventory([Self.row(.codex, [McpEntry(key: "fs", definition: Self.mine)])]))
        let model = McpSettingsModel(backend: server, capabilities: await caps("0.50.1"))
        await model.load()
        let flow = McpFlow(ticket: try #require(model.writeTicket), opened: model.model?.inventory)
        await server.set(Self.inventory([Self.row(.codex, basis: "b2", [McpEntry(key: "fs", definition: Self.mine),
                                                                         McpEntry(key: "other", definition: Self.theirs)])]))
        await model.load()
        await model.review(flow, build: { _ in McpOps.remove("fs", [.codex]) })
        #expect(flow.driftedTargets == [McpDrift.Target(agent: .codex, key: "fs", depth: .file)])
        #expect(await server.applies.isEmpty)
    }

    /// Round 4 #1: the server renames every entry under the source key it
    /// finds in the file — a shadowed one too: a moved basis under a rename
    /// asks, separately from a change to the visible entry.
    @Test func aBasisMoveStopsARename() async throws {
        let server = McpServerStub(Self.inventory([Self.row(.codex, [McpEntry(key: "fs", definition: Self.mine)])]))
        let model = McpSettingsModel(backend: server, capabilities: await caps("0.50.1"))
        await model.load()
        let flow = McpFlow(ticket: try #require(model.writeTicket), opened: model.model?.inventory)
        await server.set(Self.inventory([Self.row(.codex, basis: "b2", [McpEntry(key: "fs", definition: Self.mine)])]))
        await model.load()
        let build: (McpModel) -> [McpOp]? = { _ in McpOps.rename("fs", to: "files", [.codex]) }
        await model.review(flow, build: build)
        #expect(flow.driftedTargets == [McpDrift.Target(agent: .codex, key: "fs", depth: .file)])
        #expect(await server.applies.isEmpty)
        // The visible entry changing too is its own, separate item.
        await server.set(Self.inventory([Self.row(.codex, basis: "b3", [McpEntry(key: "fs", definition: Self.theirs)])]))
        await model.load()
        await model.review(flow, build: build)
        #expect(flow.driftedTargets == [McpDrift.Target(agent: .codex, key: "fs", depth: .entry),
                                        McpDrift.Target(agent: .codex, key: "fs", depth: .file)])
    }

    /// A preflight's changed_elsewhere re-reads — and when that shows the
    /// target itself changed, it stops instead of re-preflighting.
    @Test func theRetryChecksForDriftToo() async throws {
        let (model, server, _) = try await loaded()
        let flow = McpFlow(ticket: try #require(model.writeTicket), opened: model.model?.inventory)
        await server.queue(try McpFixtures.result(McpFixtures.changedElsewhere))
        var changed = try McpFixtures.decodedInventory()
        changed = McpInventory(agents: changed.agents.map { row in
            row.agent == .codex ? Self.row(.codex, basis: "b9", [McpEntry(key: "github", definition: Self.theirs)]) : row
        })
        await server.set(changed)
        await model.review(flow, build: Self.removeCodex)
        #expect(flow.driftedAgents == [.codex])
        #expect(await server.applies.count == 1)
    }

    /// A remove takes the whole entry: a desktop edit to one of its own
    /// fields (same definition, same fingerprint) is a change. A set keeps
    /// those fields, so for it only the definition counts.
    @Test func removeComparesTheWholeEntry() throws {
        let before = McpEntry(key: "fs", definition: Self.mine, extra: ["tool_timeout_sec": .number(30)])
        let after = McpEntry(key: "fs", definition: Self.mine, extra: ["tool_timeout_sec": .number(90)])
        #expect(before.fingerprint == after.fingerprint)
        let opened = Self.inventory([Self.row(.codex, [before])])
        let now = Self.inventory([Self.row(.codex, [after])])
        #expect(McpDrift.changedAgents(McpOps.remove("fs", [.codex]), opened: opened, now: now) == [.codex])
        #expect(McpDrift.changedAgents(McpOps.set("fs", Self.mine, [.codex]), opened: opened, now: now).isEmpty)
        let toggled = Self.inventory([Self.row(.codex, [McpEntry(key: "fs", definition: Self.mine,
                                                                 extra: ["tool_timeout_sec": .number(30)], enabled: false)])])
        #expect(McpDrift.changedAgents(McpOps.remove("fs", [.codex]), opened: opened, now: toggled) == [.codex])
    }

    /// "Keep my version" accepts exactly what that warning named; a later
    /// change — to another target, or to the accepted one again — warns again.
    @Test func keepingMyVersionAcceptsOnlyWhatWasShown() async throws {
        let server = McpServerStub(Self.inventory([Self.row(.codex, []), Self.row(.gemini, [])]))
        let model = McpSettingsModel(backend: server, capabilities: await caps("0.50.1"))
        await model.load()
        let flow = McpFlow(ticket: try #require(model.writeTicket), opened: model.model?.inventory)
        let build: (McpModel) -> [McpOp]? = { _ in McpOps.set("fs", Self.mine, [.codex, .gemini]) }
        await server.set(Self.inventory([Self.row(.codex, [McpEntry(key: "fs", definition: Self.theirs)]),
                                         Self.row(.gemini, [])]))
        await model.load()
        await model.review(flow, build: build)
        #expect(flow.driftedAgents == [.codex])
        model.keepMyVersion(flow)
        // Then Gemini gets one too: that one wasn't seen.
        await server.set(Self.inventory([Self.row(.codex, [McpEntry(key: "fs", definition: Self.theirs)]),
                                         Self.row(.gemini, [McpEntry(key: "fs", definition: Self.theirs)])]))
        await model.load()
        await model.review(flow, build: build)
        #expect(flow.driftedAgents == [.gemini])
        model.keepMyVersion(flow)
        // And Codex's changes again after it was accepted.
        let other = McpDefinition.stdio(command: "third", args: [], env: [:])
        await server.set(Self.inventory([Self.row(.codex, [McpEntry(key: "fs", definition: other)]),
                                         Self.row(.gemini, [McpEntry(key: "fs", definition: Self.theirs)])]))
        await model.load()
        await model.review(flow, build: build)
        #expect(flow.driftedAgents == [.codex])
        #expect(await server.applies.isEmpty)
    }

    // MARK: Changes the list can't show (round 2 #2)

    /// Codex's `[mcp.servers.fs]` added beside a listed `[mcp_servers.fs]`:
    /// the basis moves, no listed entry does — and a remove over the new
    /// basis would delete both. It stops, naming the agent and the key.
    @Test func aHiddenChangeStopsARemove() async throws {
        let entry = McpEntry(key: "fs", definition: Self.mine)
        let server = McpServerStub(Self.inventory([Self.row(.codex, basis: "b1", [entry])]))
        let model = McpSettingsModel(backend: server, capabilities: await caps("0.50.1"))
        await model.load()
        let flow = McpFlow(ticket: try #require(model.writeTicket), opened: model.model?.inventory)
        await server.set(Self.inventory([Self.row(.codex, basis: "b2", [entry])]))
        await model.load()
        let build: (McpModel) -> [McpOp]? = { _ in McpOps.remove("fs", [.codex]) }
        await model.review(flow, build: build)
        #expect(flow.driftedTargets == [McpDrift.Target(agent: .codex, key: "fs", depth: .file)])
        #expect(await server.applies.isEmpty)
        model.keepMyVersion(flow)
        await server.queue(try McpFixtures.result(McpFixtures.preflightReady))
        await model.review(flow, build: build)
        #expect(await server.applies.first?.basis == ["codex": "b2"])
    }

    @Test func aHiddenChangeStopsASetThatReplacesButNotOneThatCreates() throws {
        let entry = McpEntry(key: "fs", definition: Self.mine)
        let opened = Self.inventory([Self.row(.codex, basis: "b1", [entry])])
        let hidden = Self.inventory([Self.row(.codex, basis: "b2", [entry])])
        #expect(McpDrift.changedAgents(McpOps.set("fs", Self.theirs, [.codex]), opened: opened, now: hidden) == [.codex])
        #expect(McpDrift.changedAgents(McpOps.set("new", Self.theirs, [.codex]), opened: opened, now: hidden).isEmpty)
        // A move the list does show (another entry) still asks, for a remove.
        let shown = Self.inventory([Self.row(.codex, basis: "b2", [entry, McpEntry(key: "other", definition: Self.theirs)])])
        #expect(McpDrift.changedAgents(McpOps.remove("fs", [.codex]), opened: opened, now: shown) == [.codex])
    }

    // MARK: Engine refused without /health (round 2 #5)

    /// Codeg's own 501 on an engine route is definitive even while /health
    /// says nothing: no write goes out.
    @Test func aRecorded501RefusesWritesWithoutHealth() async throws {
        let (model, server, caps) = try await loaded(nil)
        let ticket = try #require(model.writeTicket)
        #expect(caps.state(.mcpEngine) == .unknown)
        #expect(caps.markUnsupported(route: "mcp_apply",
                                     after: APIError.from(status: 501, body: Data(#"{"code":"not_implemented","message":"x"}"#.utf8)),
                                     sentUnder: ticket.snapshot))
        #expect(caps.state(.mcpEngine) == .unsupported)
        #expect(McpSettingsModel.engineRefused(caps))
        let flow = McpFlow(ticket: ticket)
        await model.review(flow, build: Self.removeCodex)
        #expect(await server.applies.isEmpty)
    }

    /// Known below the minimum stays refused during a /health re-check.
    @Test func belowMinimumStaysRefusedDuringARecheck() async throws {
        let (model, server, caps) = try await loaded("0.45.0")
        caps.connectionLost(identity: Self.a)
        #expect(caps.awaitingRecheck && caps.state(.mcpEngine) == .unknown)
        #expect(McpSettingsModel.engineRefused(caps))
        let flow = McpFlow(ticket: try #require(model.writeTicket))
        await model.review(flow, build: Self.removeCodex)
        #expect(await server.applies.isEmpty)
    }

    @Test func renameChecksItsTargetName() throws {
        let opened = Self.inventory([Self.row(.codex, [McpEntry(key: "old", definition: Self.mine)])])
        let now = Self.inventory([Self.row(.codex, [McpEntry(key: "old", definition: Self.mine),
                                                    McpEntry(key: "new", definition: Self.theirs)])])
        #expect(McpDrift.changedAgents(McpOps.rename("old", to: "new", [.codex]), opened: opened, now: now) == [.codex])
    }

    @Test func commitChangedElsewhereReviewsAgain() async throws {
        let (model, server, _) = try await loaded()
        let flow = McpFlow(ticket: try #require(model.writeTicket))
        await server.queue(try McpFixtures.result(McpFixtures.preflightReady),
                           try McpFixtures.result(McpFixtures.changedElsewhere),
                           try McpFixtures.result(McpFixtures.preflightReady))
        await model.review(flow, build: Self.removeCodex)
        await model.commit(flow, build: Self.removeCodex)
        #expect(await server.applies.map(\.preflight) == [true, false, true])
        #expect(flow.step == .review && flow.notice == .changedElsewhere && flow.canCommit)
    }

    @Test func aBusySaveCanBeRetried() async throws {
        let (model, server, _) = try await loaded()
        let flow = McpFlow(ticket: try #require(model.writeTicket))
        await server.queue(try McpFixtures.result(McpFixtures.preflightReady), try McpFixtures.result(McpFixtures.busy),
                           try McpFixtures.result(McpFixtures.applied))
        await model.review(flow, build: Self.removeCodex)
        await model.commit(flow, build: Self.removeCodex)
        #expect(flow.step == .result && flow.canCommit)
        await model.commit(flow, build: Self.removeCodex)
        #expect(flow.result?.isSaved == true)
    }

    @Test func aPartWayFailureKeepsEachAgentsResult() async throws {
        let (model, server, _) = try await loaded()
        let flow = McpFlow(ticket: try #require(model.writeTicket))
        await server.queue(try McpFixtures.result(McpFixtures.preflightReady), try McpFixtures.result(McpFixtures.writeFailed))
        await model.review(flow, build: Self.removeCodex)
        await model.commit(flow, build: Self.removeCodex)
        #expect(flow.step == .result && flow.result?.isSaved == false)
        #expect(flow.result?.agents.flatMap(\.backupPaths).count == 3)
        #expect(flow.result?.agents.map(\.status).contains("restore_skipped") == true)
    }

    // MARK: Switches

    @Test func aSwitchWritesOneOpWithItsBasisAndNoOptimisticFlip() async throws {
        let (model, server, _) = try await loaded()
        await server.queue(try McpFixtures.result(#"{"outcome":"applied","ok":true,"agents":[]}"#))
        #expect(await model.requestSwitch(key: "github", agent: "claude_code") == nil)
        let applies = await server.applies
        #expect(applies.count == 1)
        #expect(applies[0] == McpApplyBody(basis: ["claude_code": "b-claude"],
                                           ops: [McpOps.enable("github", .claudeCode, false)], preflight: false))
        // Read again; the row shows what the server has (still on in the stub).
        #expect(model.rowWrites.isEmpty)
        #expect(model.model?.server("github")?.holders.first?.entry.enabled == true)
    }

    @Test func offWithoutAnOffFlagAsksFirst() async throws {
        let (model, server, _) = try await loaded()
        let question = try #require(await model.requestSwitch(key: "github", agent: "codex"))
        #expect(question.action == .remove && question.basis == "b-codex")
        #expect(await server.applies.isEmpty)
        await server.queue(try McpFixtures.result(#"{"outcome":"applied","ok":true,"agents":[]}"#))
        await model.confirm(question, choice: nil)
        #expect(await server.applies.first?.ops == [McpOp(agent: .codex, key: "github", action: .remove)])
    }

    /// Review #5: a switch that failed part-way keeps the engine's per-agent
    /// result — backup paths included — after the refresh, even once the row
    /// is gone from the inventory.
    @Test func aPartWaySwitchFailureKeepsItsResult() async throws {
        let (model, server, _) = try await loaded()
        await server.queue(try McpFixtures.result(McpFixtures.writeFailed))
        await server.set(McpInventory(agents: []))   // the refresh no longer lists it
        _ = await model.requestSwitch(key: "github", agent: "claude_code")
        let failed = try #require(model.failedRows.first)
        #expect(failed.agent == "claude_code" && failed.key == "github")
        #expect(failed.result?.agents.flatMap(\.backupPaths).count == 3)
        #expect(failed.result?.agents.map(\.status).contains("restore_skipped") == true)
        #expect(model.model?.server("github") == nil)
        model.dismissRow(agent: "claude_code", key: "github")
        #expect(model.failedRows.isEmpty)
    }

    @Test func aBusySwitchSaysSo() async throws {
        let (model, server, _) = try await loaded()
        await server.queue(try McpFixtures.result(McpFixtures.busy))
        _ = await model.requestSwitch(key: "github", agent: "claude_code")
        guard case .failed(let message, _)? = model.rowWrites[McpSettingsModel.rowID("claude_code", "github")]?.state else {
            Issue.record("no failure"); return
        }
        #expect(message == McpSettingsModel.rowFailure(try McpFixtures.result(McpFixtures.busy)))
    }

    /// A question opened on one connection, answered after the identity
    /// changed: it doesn't reach the server.
    @Test func aStaleQuestionNeverWrites() async throws {
        let (model, server, caps) = try await loaded()
        let question = try #require(await model.requestSwitch(key: "github", agent: "codex"))
        caps.setIdentity(Self.b)
        await model.confirm(question, choice: nil)
        #expect(await server.applies.isEmpty)
    }

    // MARK: Reading

    @Test func codegs501MarksTheEngineMissing() async throws {
        let server = McpServerStub(try McpFixtures.decodedInventory())
        await server.set(error: APIError.from(status: 501, body: Data(#"{"code":"not_implemented","message":"no route"}"#.utf8)))
        let caps = await caps("0.50.1")
        let model = McpSettingsModel(backend: server, capabilities: caps)
        await model.load()
        #expect(model.phase == .unsupported)
        #expect(caps.state(.mcpEngine) == .unsupported)
        #expect(caps.isUnsupported(route: "mcp_inventory"))
    }

    /// A proxy's bare 501, or `not_implemented` under another status, is an
    /// ordinary failure — never "the engine is missing".
    @Test func aBare501IsJustAFailure() async throws {
        for error in [APIError.from(status: 501, body: Data("Not Implemented".utf8)),
                      APIError.from(status: 500, body: Data(#"{"code":"not_implemented","message":"x"}"#.utf8))] {
            let server = McpServerStub(try McpFixtures.decodedInventory())
            await server.set(error: error)
            let caps = await caps("0.50.1")
            let model = McpSettingsModel(backend: server, capabilities: caps)
            await model.load()
            #expect(model.phase != .unsupported)
            #expect(caps.state(.mcpEngine) == .supported)
        }
    }

    @Test func aListAnsweringUnderAnotherReadingIsDropped() async throws {
        let server = McpServerStub(try McpFixtures.decodedInventory())
        let caps = await caps("0.50.1")
        let model = McpSettingsModel(backend: server, capabilities: caps)
        await server.set(duringApply: nil)
        // The identity changes while the inventory is being read.
        let slow = SlowInventory(inventory: try McpFixtures.decodedInventory()) {
            await MainActor.run { caps.setIdentity(Self.b) }
        }
        let stale = McpSettingsModel(backend: slow, capabilities: caps)
        await stale.load()
        #expect(stale.model == nil)
        _ = model
    }

    @Test func aPageForAnotherServerDoesntRead() async throws {
        let other = ServerEndpoint(baseURL: URL(string: "http://other")!, token: "t")
        let server = McpServerStub(try McpFixtures.decodedInventory(), endpoint: other)
        let model = McpSettingsModel(backend: server, capabilities: await caps("0.50.1"))
        await model.load()
        #expect(await server.inventoryReads == 0)
        #expect(model.writeTicket == nil)
    }
}

private actor SlowInventory: McpBackend {
    nonisolated let serverEndpoint: ServerEndpoint? = nil
    let inventory: McpInventory
    let during: @Sendable () async -> Void
    init(inventory: McpInventory, during: @escaping @Sendable () async -> Void) {
        self.inventory = inventory
        self.during = during
    }
    func mcpInventory() async throws -> McpInventory {
        await during()
        return inventory
    }
    func mcpApply(_ body: McpApplyBody) async throws -> McpApplyResult { throw APIError.transport("unused") }
    func mcpParseSnippet(_ text: String) async throws -> McpSnippet { throw APIError.transport("unused") }
}
