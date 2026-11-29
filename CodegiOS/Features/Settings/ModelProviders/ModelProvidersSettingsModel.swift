import SwiftUI
import Observation

/// The provider calls the Model Providers page makes. `CodegClient` in the
/// app; a stand-in server in tests.
protocol ModelProvidersBackend: Sendable {
    func listModelProviders() async throws -> [ModelProviderInfo]
    func createModelProvider(_ draft: ModelProviderDraft, schema: ProviderSchema) async throws -> ProviderSchema
    func updateModelProvider(_ change: ModelProviderChange, schema: ProviderSchema) async throws -> (affected: Int, schema: ProviderSchema)
    func deleteModelProvider(id: Int) async throws
}

extension CodegClient: ModelProvidersBackend {}

/// Loads and mutates model providers in whichever shape the server speaks
/// (`ProviderSchema`). Reads tell the shape per element; writes go out in the
/// shape the list showed — with an empty list, the shape this server was last
/// seen to speak (an accepted write, or the 422 refusing the other shape),
/// else the one its version implies (V2 from codeg 0.50.1) — and
/// `ProviderShapeFlip` retries once in the other shape when that loses
/// nothing. `update` surfaces the
/// server's "N running sessions affected" count as a transient toast. Delete is
/// optimistic with rollback (the server rejects deletion while agents are
/// bound to the provider — `PROVIDER_IN_USE` → "unlink first").
@MainActor
@Observable
final class ModelProvidersSettingsModel {
    enum Phase: Equatable { case loading, loaded, failed(String) }

    private(set) var phase: Phase = .loading
    private(set) var items: [ModelProviderInfo] = []
    var refreshError: String?
    /// Transient confirmation (e.g. affected-sessions notice), auto-dismissed.
    var toast: String?
    /// The shape this server was seen to speak — only without a capability
    /// reading (outside the app shell). With one, the shape lives there,
    /// scoped to the identity and version it was seen under.
    private var learnedSchema: ProviderSchema?
    /// The selected server's capabilities (set by the view), where the shape
    /// learned for this server identity is kept.
    var capabilities: ServerCapabilities?

    private let backend: ModelProvidersBackend?

    init(client: CodegClient?) { self.backend = client }

    init(backend: ModelProvidersBackend, capabilities: ServerCapabilities?) {
        self.backend = backend
        self.capabilities = capabilities
    }

    /// The shape to write in: what the list shows, else what this server was
    /// last seen to speak, else what its version implies (V1 when it isn't
    /// known — a wrong guess costs one rejected request, never a write).
    func writeSchema(_ capabilities: ServerCapabilities?) -> ProviderSchema {
        if let listed = items.first?.schema { return listed }
        guard let caps = capabilities ?? self.capabilities else { return learnedSchema ?? .v1 }
        if let learned = caps.providerSchema { return learned }
        return caps.state(.modelProvidersV2) == .supported ? .v2 : .v1
    }

    /// The server showed it speaks `schema`, in answer to a request sent
    /// under `ticket`. An empty list shows nothing and isn't recorded.
    private func learn(_ schema: ProviderSchema, under ticket: ServerCapabilities.ReadingTicket?) {
        if let capabilities {
            capabilities.learnProviderSchema(schema, under: ticket)
        } else {
            learnedSchema = schema
        }
    }

    /// V1 providers grouped by their agent, for the sectioned list. Sections
    /// follow `modelProviderSupported` (Claude Code → Codex → Gemini); any
    /// other agent sorts last, alphabetically. Within a section, by name
    /// (case-insensitive) with `id` as a stable tiebreak.
    var grouped: [(agent: AgentType, items: [ModelProviderInfo])] {
        let order = AgentType.modelProviderSupported
        func rank(_ agent: AgentType) -> Int { order.firstIndex(of: agent) ?? order.count }
        return Dictionary(grouping: items.filter { $0.schema == .v1 }, by: { $0.legacyAgentType ?? .claudeCode })
            .map { entry in (agent: entry.key, items: Self.byName(entry.value)) }
            .sorted { lhs, rhs in
                let lr = rank(lhs.agent), rr = rank(rhs.agent)
                if lr != rr { return lr < rr }
                return lhs.agent.displayName.localizedCaseInsensitiveCompare(rhs.agent.displayName) == .orderedAscending
            }
    }

    /// V2 providers, flat, by name: a V2 provider belongs to no single agent.
    var flat: [ModelProviderInfo] { Self.byName(items.filter { $0.schema == .v2 }) }

    private static func byName(_ list: [ModelProviderInfo]) -> [ModelProviderInfo] {
        list.sorted { lhs, rhs in
            let byName = lhs.name.localizedCaseInsensitiveCompare(rhs.name)
            if byName != .orderedSame { return byName == .orderedAscending }
            return lhs.id < rhs.id
        }
    }

    func load() async {
        guard let backend else { phase = .failed("No server selected."); return }
        if items.isEmpty { phase = .loading }
        let ticket = capabilities?.ticket()
        do {
            items = try await backend.listModelProviders()
            if let listed = items.first?.schema { learn(listed, under: ticket) }
            phase = .loaded
            refreshError = nil
        } catch {
            if items.isEmpty { phase = .failed(error.localizedDescription) }
            else { refreshError = error.localizedDescription }
        }
    }

    /// Create in `schema` — the shape the editor was opened for, captured
    /// when it was presented, so a shape learned meanwhile can't swap the open
    /// editor (and its draft) for the other one; it applies at the next open.
    func create(_ draft: ModelProviderDraft, schema: ProviderSchema, capabilities: ServerCapabilities?) async throws {
        guard let backend else { return }
        if let capabilities { self.capabilities = capabilities }
        let ticket = self.capabilities?.ticket()
        do {
            learn(try await backend.createModelProvider(draft, schema: schema), under: ticket)
        } catch let error as ProviderShapeChangedError {
            // The 422 said which shape the server speaks, but the draft had
            // no lossless form in it: nothing was written. Keep that shape, so
            // the editor reopens in it — even over an empty list.
            learn(error.serverSchema, under: ticket)
            await load()
            throw error
        }
        await load()
    }

    func update(_ change: ModelProviderChange, schema: ProviderSchema) async throws {
        guard let backend else { return }
        let ticket = capabilities?.ticket()
        let result: (affected: Int, schema: ProviderSchema)
        do {
            result = try await backend.updateModelProvider(change, schema: schema)
        } catch let error as ProviderShapeChangedError {
            // Nothing was written; the list now shows the provider as the
            // server has it, for the user to reopen.
            learn(error.serverSchema, under: ticket)
            await load()
            throw error
        }
        learn(result.schema, under: ticket)
        surfaceAffected(result.affected)
        await load()
    }

    private func surfaceAffected(_ n: Int) {
        guard n > 0 else { return }
        toast = String(localized: "\(n) running sessions need to reconnect to apply the change")
    }

    func delete(_ provider: ModelProviderInfo) async {
        guard let backend else { return }
        let previous = items
        items.removeAll { $0.id == provider.id }
        do {
            try await backend.deleteModelProvider(id: provider.id)
        } catch {
            items = previous
            refreshError = Self.deleteErrorMessage(error)
        }
    }

    /// The server's `PROVIDER_IN_USE:{names}` sentinel reads as "unlink it in
    /// those agents' settings first" (`ServerErrorText`): the block comes from
    /// persisted agent *settings* that reference this provider
    /// (`model_provider_id`), not from running sessions.
    private static func deleteErrorMessage(_ error: Error) -> String {
        ServerErrorText.localized(error) ?? error.localizedDescription
    }
}
