import SwiftUI
import Observation

/// Loads and mutates model providers in whichever shape the server speaks
/// (`ProviderSchema`). Reads tell the shape per element; writes go out in the
/// shape the list showed — with an empty list, the one the server's version
/// implies (V2 from codeg 0.50.1) — and `CodegClient` flips once on the 422 a
/// server answers a body in the other shape with. `update` surfaces the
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
    /// The shape a write was last accepted in, while the list is empty (so
    /// there's no element to tell it by).
    private var acceptedSchema: ProviderSchema?

    private let client: CodegClient?

    init(client: CodegClient?) { self.client = client }

    /// The shape to write in: what the list shows, else what a write was last
    /// accepted in, else what the server's version implies (V1 when it isn't
    /// known — a wrong guess costs one rejected request, never a write).
    func writeSchema(_ capabilities: ServerCapabilities?) -> ProviderSchema {
        if let listed = items.first?.schema { return listed }
        if let acceptedSchema { return acceptedSchema }
        return capabilities?.state(.modelProvidersV2) == .supported ? .v2 : .v1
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
        guard let client else { phase = .failed("No server selected."); return }
        if items.isEmpty { phase = .loading }
        do {
            items = try await client.listModelProviders()
            if !items.isEmpty { acceptedSchema = nil }
            phase = .loaded
            refreshError = nil
        } catch {
            if items.isEmpty { phase = .failed(error.localizedDescription) }
            else { refreshError = error.localizedDescription }
        }
    }

    func create(_ draft: ModelProviderDraft, capabilities: ServerCapabilities?) async throws {
        guard let client else { return }
        let schema = writeSchema(capabilities)
        do {
            acceptedSchema = try await client.createModelProvider(draft, schema: schema)
        } catch {
            // Even the retry in the other shape failed, or there was none to
            // make: read the shape afresh from the list rather than trusting
            // this guess.
            acceptedSchema = nil
            if error is ProviderShapeChangedError { await load() }
            throw error
        }
        await load()
    }

    func update(_ change: ModelProviderChange, schema: ProviderSchema) async throws {
        guard let client else { return }
        let result: (affected: Int, schema: ProviderSchema)
        do {
            result = try await client.updateModelProvider(change, schema: schema)
        } catch let error as ProviderShapeChangedError {
            // Nothing was written; the list now shows the provider as the
            // server has it, for the user to reopen.
            await load()
            throw error
        }
        surfaceAffected(result.affected)
        await load()
    }

    private func surfaceAffected(_ n: Int) {
        guard n > 0 else { return }
        toast = String(localized: "\(n) running sessions need to reconnect to apply the change")
    }

    func delete(_ provider: ModelProviderInfo) async {
        guard let client else { return }
        let previous = items
        items.removeAll { $0.id == provider.id }
        do {
            try await client.deleteModelProvider(id: provider.id)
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
