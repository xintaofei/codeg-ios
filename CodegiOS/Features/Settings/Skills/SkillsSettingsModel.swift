import SwiftUI
import Observation

/// The skill calls the Skills page makes. `CodegClient` in the app; a recorder
/// in tests.
protocol SkillsBackend: Sendable {
    func listAgents() async throws -> [AcpAgentInfo]
    func listAgentSkills(agentType: AgentType, workspacePath: String?) async throws -> AgentSkillsListResult
    func readAgentSkill(agentType: AgentType, scope: AgentSkillScope, skillId: String, workspacePath: String?) async throws -> AgentSkillContent
    func saveAgentSkill(_ body: AgentSkillSaveBody) async throws -> AgentSkillItem
    func deleteAgentSkill(_ body: AgentSkillDeleteBody) async throws -> SkillDeletePlan?
}

extension CodegClient: SkillsBackend {}

/// Per-agent skill files. Loads the server's usable agents, then the selected
/// agent's skills (global scope — folder-scoped skills are deferred to a later
/// pass, since they need a workspace picker). CRUD mirrors the web's skills page.
///
/// Creating and deleting use codeg 0.46's semantics only, and only when the
/// server's version says it has them (`.skillsCreateAndTwoStepDelete`) — an
/// older server ignores `create` (overwriting a skill of the same id) and
/// `preflight` (really deleting), so neither is ever tried to find out. With
/// the version unknown or below the minimum, new and delete are unavailable.
/// The capability snapshot is taken when the action starts and verified
/// before every request it sends.
@MainActor
@Observable
final class SkillsSettingsModel {
    enum Phase: Equatable { case loading, loaded, failed(String) }

    private(set) var phase: Phase = .loading
    private(set) var agents: [AgentType] = []
    private(set) var selectedAgent: AgentType?
    private(set) var result: AgentSkillsListResult?
    /// The agent `result` actually belongs to — mutations target THIS, not
    /// `selectedAgent`, so a fast agent switch can't retarget a read/save/delete.
    private(set) var resultAgent: AgentType?
    private(set) var skillsLoading = false
    var refreshError: String?
    /// The two-step delete in progress (nil = none). Closed when the server
    /// identity changes.
    var deleteFlow: SkillDeleteFlow?

    /// Monotonic token so a slow `listAgentSkills` for a previously-selected
    /// agent can't overwrite the current selection's results.
    private var loadToken = 0

    private let backend: SkillsBackend?

    init(client: CodegClient?) { self.backend = client }

    init(backend: SkillsBackend) { self.backend = backend }

    func load() async {
        guard let backend else { phase = .failed("No server selected."); return }
        if agents.isEmpty { phase = .loading }
        do {
            let list = try await backend.listAgents()
            CustomAgentRegistry.shared.ingest(list)
            // `supportsSkills` gates the matrix the way the web does: every
            // built-in has a codeg-known skill store, but a user-registered ACP
            // agent only does once its definition declares one (shared
            // `.agents/skills` or a dedicated dir). Listing one that hasn't would
            // offer an editor with nowhere to write.
            agents = list.filter { $0.available && $0.enabled && $0.supportsSkills }
                .sorted { $0.sortOrder < $1.sortOrder }
                .map(\.agentType)
            phase = .loaded
            if selectedAgent == nil || !(agents.contains(selectedAgent!)) {
                selectedAgent = agents.first
            }
            if let agent = selectedAgent { await loadSkills(agent) }
        } catch {
            phase = .failed(error.localizedDescription)
        }
    }

    func select(_ agent: AgentType) async {
        guard agent != selectedAgent else { return }
        selectedAgent = agent
        result = nil
        resultAgent = nil
        await loadSkills(agent)
    }

    private func loadSkills(_ agent: AgentType) async {
        guard let backend else { return }
        loadToken += 1
        let token = loadToken
        skillsLoading = true
        defer { if token == loadToken { skillsLoading = false } }
        do {
            let loaded = try await backend.listAgentSkills(agentType: agent, workspacePath: nil)
            guard token == loadToken else { return } // superseded by a newer selection
            result = loaded
            resultAgent = agent
            refreshError = nil
        } catch {
            guard token == loadToken else { return }
            refreshError = error.localizedDescription
        }
    }

    func reloadCurrent() async {
        if let agent = selectedAgent { await loadSkills(agent) }
    }

    /// Skills grouped by scope (global first), each sorted by name.
    var grouped: [(scope: AgentSkillScope, items: [AgentSkillItem])] {
        let skills = result?.skills ?? []
        let order: [AgentSkillScope] = [.global, .project]
        return order.compactMap { scope in
            let items = skills.filter { $0.scope == scope }.sorted { $0.name < $1.name }
            return items.isEmpty ? nil : (scope, items)
        }
    }

    // read/save/delete take the agent EXPLICITLY (captured by the view at
    // interaction time) rather than reading `selectedAgent` at execution time, so
    // a fast agent switch can't retarget the mutation. The post-mutation refresh
    // is applied only if that agent is still selected.

    func content(of skill: AgentSkillItem, agent: AgentType) async throws -> String {
        guard let backend else { return "" }
        return try await backend.readAgentSkill(agentType: agent, scope: skill.scope, skillId: skill.id, workspacePath: nil).content
    }

    /// Save an existing skill's edit (no `create`: the id is the skill's own),
    /// to the agent and server the editor opened on — refused when the server
    /// changed since (`snapshot`) or that agent is no longer listed: a refresh
    /// that swapped the list under an open editor must not land its draft on
    /// another agent's same-id skill.
    func save(skillId: String, scope: AgentSkillScope, content: String, layout: AgentSkillLayout?, agent: AgentType,
              snapshot: CapabilitySnapshot, capabilities: ServerCapabilities) async throws {
        guard let backend else { return }
        try capabilities.verify(snapshot)
        try ensureListed(agent)
        _ = try await backend.saveAgentSkill(AgentSkillSaveBody(
            agentType: agent, scope: scope, skillId: skillId, content: content, layout: layout))
        if agent == selectedAgent { await loadSkills(agent) }
    }

    /// Create a skill: `create: true`, so an id already in use is refused
    /// (`id_taken`) rather than overwritten. `snapshot` is the capability
    /// reading the editor opened under; a changed server refuses the save.
    func create(skillId: String, scope: AgentSkillScope, content: String, layout: AgentSkillLayout?, agent: AgentType,
                snapshot: CapabilitySnapshot, capabilities: ServerCapabilities) async throws {
        guard let backend else { return }
        try Self.ensureGated(snapshot, capabilities)
        try ensureListed(agent)
        _ = try await backend.saveAgentSkill(AgentSkillSaveBody(
            agentType: agent, scope: scope, skillId: skillId, content: content, layout: layout, create: true))
        if agent == selectedAgent { await loadSkills(agent) }
    }

    // MARK: - Two-step delete

    /// Start deleting `skill`: on a server with two-step delete, ask the server
    /// what the delete would do (`preflight`) and open the confirmation on it.
    /// Elsewhere nothing is sent.
    func beginDelete(_ skill: AgentSkillItem, agent: AgentType, capabilities: ServerCapabilities) async {
        guard let backend else { return }
        let snapshot: CapabilitySnapshot
        do { snapshot = try capabilities.gate(.skillsCreateAndTwoStepDelete) }
        catch {
            refreshError = error.localizedDescription
            return
        }
        let flow = SkillDeleteFlow(skill: skill, agent: agent, snapshot: snapshot, phase: .checking)
        deleteFlow = flow
        do {
            let plan = try await preflight(skill, agent: agent, snapshot: snapshot, capabilities: capabilities, backend: backend)
            guard deleteFlow?.id == flow.id else { return }
            deleteFlow?.phase = .confirm(plan, changed: false)
        } catch {
            guard deleteFlow?.id == flow.id else { return }
            deleteFlow?.phase = .failed(Self.message(error))
            if agent == selectedAgent { await loadSkills(agent) }
        }
    }

    /// The user confirmed `deleteFlow`'s plan. The target may have changed
    /// since it was shown — the server finds it by id again, and with no other
    /// reader it deletes without checking the old `ack` — so first the same
    /// preflight runs again and the skill's `owner` is re-read: any difference
    /// and nothing is deleted; the new plan is shown to confirm instead.
    func confirmDelete(capabilities: ServerCapabilities) async {
        guard let backend, var flow = deleteFlow, case .confirm(let shown, _) = flow.phase else { return }
        let agent = flow.agent
        let skill = flow.skill
        flow.phase = .deleting
        deleteFlow = flow
        do {
            let again = try await preflight(skill, agent: agent, snapshot: flow.snapshot, capabilities: capabilities, backend: backend)
            let listed = try await backend.listAgentSkills(agentType: agent, workspacePath: nil)
            guard deleteFlow?.id == flow.id else { return }
            let now = listed.skills.first { $0.id == skill.id && $0.scope == skill.scope }
            if !again.describesSameDelete(as: shown) || now?.owner != skill.owner {
                if agent == selectedAgent { result = listed; resultAgent = agent }
                // What is there now becomes what is confirmed next — the entry
                // as listed now and the plan just read, together — as long as
                // it is still something this page may delete.
                guard let now, now.isDeletable else {
                    deleteFlow?.phase = .failed(String(localized: "This skill changed elsewhere and can no longer be deleted here."))
                    return
                }
                deleteFlow?.skill = now
                deleteFlow?.phase = .confirm(again, changed: true)
                return
            }
            try Self.ensureGated(flow.snapshot, capabilities)
            let deleted = try await backend.deleteAgentSkill(AgentSkillDeleteBody(
                agentType: agent, scope: skill.scope, skillId: skill.id, preflight: false, ack: again.ack))
            guard deleteFlow?.id == flow.id else { return }
            if deleted?.deleted == false {
                deleteFlow?.phase = .failed(String(localized: "The skill wasn’t deleted."))
            } else {
                deleteFlow = nil
            }
            if agent == selectedAgent { await loadSkills(agent) }
        } catch {
            guard deleteFlow?.id == flow.id else { return }
            // The server refused for what the delete would reach (it changed
            // between the check and the delete): nothing was deleted; show what
            // it would do now.
            if let api = error as? APIError,
               api.reason == ServerErrorText.Reason.acknowledgementRequired || api.reason == ServerErrorText.Reason.effectsChanged,
               let fresh = try? await preflight(skill, agent: agent, snapshot: flow.snapshot, capabilities: capabilities, backend: backend) {
                deleteFlow?.phase = .confirm(fresh, changed: true)
            } else {
                deleteFlow?.phase = .failed(Self.message(error))
            }
            if agent == selectedAgent { await loadSkills(agent) }
        }
    }

    func cancelDelete() { deleteFlow = nil }

    private func preflight(_ skill: AgentSkillItem, agent: AgentType, snapshot: CapabilitySnapshot,
                           capabilities: ServerCapabilities, backend: SkillsBackend) async throws -> SkillDeletePlan {
        try Self.ensureGated(snapshot, capabilities)
        guard let plan = try await backend.deleteAgentSkill(AgentSkillDeleteBody(
            agentType: agent, scope: skill.scope, skillId: skill.id, preflight: true)) else {
            // A server that answers a preflight with `null` didn't preflight.
            throw APIError.decoding("acp_delete_agent_skill: the preflight returned no plan")
        }
        return plan
    }

    /// The agent a write targets is still one this page lists.
    private func ensureListed(_ agent: AgentType) throws {
        guard agents.contains(agent) else {
            throw APIError.transport(String(localized: "This agent is no longer available on the server. Close the editor and open it again."))
        }
    }

    /// Right before a gated request: still the server the action started on,
    /// and one that has the feature.
    private static func ensureGated(_ snapshot: CapabilitySnapshot, _ capabilities: ServerCapabilities) throws {
        try capabilities.verify(snapshot)
        _ = try capabilities.gate(.skillsCreateAndTwoStepDelete)
    }

    private static func message(_ error: Error) -> String {
        ServerErrorText.localized(error) ?? error.localizedDescription
    }
}

/// A two-step delete: the skill as listed when the user asked (its `owner`
/// is compared again before the delete), the agent, the capability snapshot it
/// was decided under, and where it stands.
struct SkillDeleteFlow: Identifiable, Equatable {
    let id = UUID()
    /// The entry as listed when it was last confirmed (its `owner` is checked
    /// again before the delete).
    var skill: AgentSkillItem
    let agent: AgentType
    let snapshot: CapabilitySnapshot
    var phase: Phase

    enum Phase: Equatable {
        /// The preflight is out.
        case checking
        /// What the delete would do; `changed` = it differs from what was shown
        /// before, and needs confirming again.
        case confirm(SkillDeletePlan, changed: Bool)
        /// Re-checking, then deleting.
        case deleting
        case failed(String)
    }
}
