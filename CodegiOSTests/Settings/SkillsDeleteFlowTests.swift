import Foundation
import Testing
@testable import Codeg

/// A server stand-in for the skills page: the list and the preflight answer
/// whatever the test (another client) last set; every write is recorded.
private actor SkillsServer: SkillsBackend {
    var skills: [AgentSkillItem]
    var plan: SkillDeletePlan
    private(set) var deletes: [AgentSkillDeleteBody] = []
    private(set) var saves: [AgentSkillSaveBody] = []

    init(skills: [AgentSkillItem], plan: SkillDeletePlan) {
        self.skills = skills
        self.plan = plan
    }

    func set(plan: SkillDeletePlan) { self.plan = plan }
    func set(skills: [AgentSkillItem]) { self.skills = skills }

    func listAgents() async throws -> [AcpAgentInfo] { [try AgentFixtures.agent(.codex)] }
    func listAgentSkills(agentType: AgentType, workspacePath: String?) async throws -> AgentSkillsListResult {
        AgentSkillsListResult(supported: true, message: nil, locations: [], skills: skills)
    }
    func readAgentSkill(agentType: AgentType, scope: AgentSkillScope, skillId: String, workspacePath: String?) async throws -> AgentSkillContent {
        throw APIError.transport("unused")
    }
    func saveAgentSkill(_ body: AgentSkillSaveBody) async throws -> AgentSkillItem {
        saves.append(body)
        return skills[0]
    }
    func deleteAgentSkill(_ body: AgentSkillDeleteBody) async throws -> SkillDeletePlan? {
        deletes.append(body)
        if body.preflight == true { return plan }
        return SkillDeletePlan(deleted: true, path: plan.path, kind: plan.kind, sharedWith: plan.sharedWith, ack: nil)
    }
}

private struct HealthDown: LocalizedError {
    var errorDescription: String? { "Could not connect to the server." }
}

/// Plan §2.2 rule 3 and §3.6: the two-step delete and `create` go out only on
/// a server whose version is known to have them, and the real delete only
/// after a second preflight (and the listed `owner`) still match what the user
/// confirmed.
@MainActor
@Suite struct SkillsDeleteFlowTests {
    private static let identity = ServerIdentity(profileID: UUID(), baseURL: URL(string: "http://10.0.0.2:3080")!, token: "t")
    private static let other = ServerIdentity(profileID: identity.profileID, baseURL: identity.baseURL, token: "t2")

    private static func skill(owner: String = "agent") throws -> AgentSkillItem {
        try CodegJSON.decoder.decode(AgentSkillItem.self, from: Data(#"""
        {"id":"tidy","name":"Tidy","scope":"global","layout":"skill_directory","path":"/home/u/.agents/skills/tidy",
         "read_only":false,"owner":"\#(owner)","codeg_copy":false}
        """#.utf8))
    }

    private static let sharedPlan = SkillDeletePlan(path: "/home/u/.agents/skills/tidy", kind: "link",
                                                    sharedWith: [.cline], ack: "ack-1")

    /// Capabilities for `identity`, its `/health` answering `version` (nil =
    /// failing).
    private func capabilities(_ version: String?) async -> ServerCapabilities {
        let caps = ServerCapabilities(fetcher: { _ in
            guard let version else { throw HealthDown() }
            return version
        })
        caps.setIdentity(Self.identity)
        await caps.fetchTask?.value
        return caps
    }

    private func model(_ server: SkillsServer) async -> SkillsSettingsModel {
        let model = SkillsSettingsModel(backend: server)
        await model.load()
        return model
    }

    @Test func unknownVersionSendsNoPreflight() async throws {
        let server = SkillsServer(skills: [try Self.skill()], plan: Self.sharedPlan)
        let model = await model(server)
        let caps = await capabilities(nil)
        #expect(caps.state(.skillsCreateAndTwoStepDelete) == .unknown)
        await model.beginDelete(try Self.skill(), agent: .codex, capabilities: caps)
        #expect(await server.deletes.isEmpty)
        #expect(model.deleteFlow == nil)
        #expect(model.refreshError != nil)
    }

    @Test func belowMinimumSendsNoPreflightAndNoCreate() async throws {
        let server = SkillsServer(skills: [try Self.skill()], plan: Self.sharedPlan)
        let model = await model(server)
        let caps = await capabilities("0.45.0")
        #expect(caps.isBelowMinimum)
        await model.beginDelete(try Self.skill(), agent: .codex, capabilities: caps)
        #expect(await server.deletes.isEmpty)
        let snapshot = try #require(caps.snapshot())
        await #expect(throws: CapabilityGateError.self) {
            try await model.create(skillId: "tidy", scope: .global, content: "c", layout: nil, agent: .codex,
                                   snapshot: snapshot, capabilities: caps)
        }
        #expect(await server.saves.isEmpty)
    }

    @Test func createSendsCreateTrueOnASupportingServer() async throws {
        let server = SkillsServer(skills: [try Self.skill()], plan: Self.sharedPlan)
        let model = await model(server)
        let caps = await capabilities("0.50.1")
        let snapshot = try caps.gate(.skillsCreateAndTwoStepDelete)
        try await model.create(skillId: "tidy", scope: .global, content: "c", layout: .skillDirectory, agent: .codex,
                               snapshot: snapshot, capabilities: caps)
        #expect(await server.saves.last?.create == true)
    }

    @Test func aMatchingRecheckDeletesWithTheAck() async throws {
        let server = SkillsServer(skills: [try Self.skill()], plan: Self.sharedPlan)
        let model = await model(server)
        let caps = await capabilities("0.50.1")
        await model.beginDelete(try Self.skill(), agent: .codex, capabilities: caps)
        #expect(model.deleteFlow?.phase == .confirm(Self.sharedPlan, changed: false))
        await model.confirmDelete(capabilities: caps)
        let sent = await server.deletes
        #expect(sent.map(\.preflight) == [true, true, false])
        #expect(sent.last?.ack == "ack-1")
        #expect(model.deleteFlow == nil)
    }

    /// Between the preflight and the confirm, the shared link was replaced by
    /// a private folder of the same id elsewhere (no other reader now — the
    /// server would delete it without checking the old ack). The re-run
    /// preflight differs: nothing is deleted, and the new plan is shown.
    @Test func aSwappedTargetIsNotDeleted() async throws {
        let server = SkillsServer(skills: [try Self.skill()], plan: Self.sharedPlan)
        let model = await model(server)
        let caps = await capabilities("0.50.1")
        await model.beginDelete(try Self.skill(), agent: .codex, capabilities: caps)
        let swapped = SkillDeletePlan(path: "/home/u/.codex/skills/tidy", kind: "folder", sharedWith: [], ack: nil)
        await server.set(plan: swapped)
        await model.confirmDelete(capabilities: caps)
        #expect(await server.deletes.map(\.preflight) == [true, true])
        #expect(model.deleteFlow?.phase == .confirm(swapped, changed: true))
    }

    @Test func aChangedOwnerIsNotDeleted() async throws {
        let server = SkillsServer(skills: [try Self.skill()], plan: Self.sharedPlan)
        let model = await model(server)
        let caps = await capabilities("0.50.1")
        await model.beginDelete(try Self.skill(), agent: .codex, capabilities: caps)
        await server.set(skills: [try Self.skill(owner: "linked_elsewhere")])
        await model.confirmDelete(capabilities: caps)
        #expect(await server.deletes.map(\.preflight) == [true, true])
        #expect(model.deleteFlow?.phase == .confirm(Self.sharedPlan, changed: true))
    }

    /// The token changed after the confirmation opened: nothing more goes out.
    @Test func anIdentityChangeStopsTheDelete() async throws {
        let server = SkillsServer(skills: [try Self.skill()], plan: Self.sharedPlan)
        let model = await model(server)
        let caps = await capabilities("0.50.1")
        await model.beginDelete(try Self.skill(), agent: .codex, capabilities: caps)
        caps.setIdentity(Self.other)
        await model.confirmDelete(capabilities: caps)
        #expect(await server.deletes.map(\.preflight) == [true])
        guard case .failed? = model.deleteFlow?.phase else {
            Issue.record("expected the delete to fail, got \(String(describing: model.deleteFlow?.phase))"); return
        }
    }
}
