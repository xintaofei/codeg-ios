import Foundation
import Observation

/// The DeepSeek provider-routes editor's state (codeg ≥ 0.47.0, deepseek-acp
/// ≥ 0.10.0): `llm-pi-ai.providers` in the bridge's own settings document.
///
/// A save replaces the whole list, and the server has no compare-and-swap,
/// so it re-reads the document first: if the routes (or their readability)
/// changed since this editor loaded them, nothing is written and the newer
/// routes are held as a `conflict` — shown, with Save off, until the user
/// loads them (dropping the draft) or explicitly overwrites them with the
/// draft. A second Save can't quietly drop a route added elsewhere. Loads
/// and writes are tied to the reading they were made under; a late answer
/// for another server is dropped.
@MainActor
@Observable
final class DeepSeekRoutesModel {
    enum Phase: Equatable {
        case loading
        case loaded
        case failed(String)
    }

    enum SaveOutcome: Equatable {
        case saved
        /// The stored routes changed since they were loaded: reloaded, nothing written.
        case changedElsewhere
        case failed(String)
    }

    private(set) var phase: Phase = .loading
    /// The stored state the draft was started from (the save's basis).
    private(set) var stored: DeepSeekProviderRoutes?
    var draft: [DeepSeekProviderRoute] = []
    private(set) var saving = false
    /// The routes as stored now, found changed since `stored` by a save.
    private(set) var conflict: DeepSeekProviderRoutes?
    /// The conflict was found by "Remove all routes": resolving it by
    /// overwriting clears them, never writes the draft.
    private(set) var conflictClears = false
    /// The reading `stored` was loaded under.
    private(set) var ticket: ServerCapabilities.ReadingTicket?

    @ObservationIgnored private let backend: DeepSeekRoutesBackend?
    @ObservationIgnored var capabilities: ServerCapabilities?

    init(backend: DeepSeekRoutesBackend?, capabilities: ServerCapabilities?) {
        self.backend = backend
        self.capabilities = capabilities
    }

    var issue: DeepSeekRouteIssue? { DeepSeekRoutes.validate(draft) }

    var changed: Bool {
        guard let stored else { return false }
        return !DeepSeekRoutes.same(draft, stored.routes)
    }

    /// Saving is offered for a change, or to repair routes the agent refuses
    /// (the repair can be invisible here — a duplicated id, a bad protocol).
    var canSave: Bool {
        guard let stored, stored.error == nil, issue == nil, !saving, conflict == nil else { return false }
        return changed || stored.invalid != nil
    }

    private func currentTicket() -> ServerCapabilities.ReadingTicket? { capabilities?.ticket() }

    private func isCurrent(_ ticket: ServerCapabilities.ReadingTicket?) -> Bool {
        guard let ticket, let caps = capabilities else { return true }
        return caps.isCurrent(ticket.snapshot) && caps.version == ticket.version
    }

    func load() async {
        guard let backend else { phase = .failed(String(localized: "No server selected.")); return }
        let ticket = currentTicket()
        if stored == nil { phase = .loading }
        do {
            let next = try await backend.loadDeepSeekProviderRoutes()
            guard isCurrent(ticket) else { return }
            adopt(next, ticket: ticket, keepDraft: false)
            conflict = nil
        } catch {
            guard isCurrent(ticket) else { return }
            if stored == nil { phase = .failed(error.localizedDescription) }
        }
    }

    private func adopt(_ next: DeepSeekProviderRoutes, ticket: ServerCapabilities.ReadingTicket?, keepDraft: Bool) {
        stored = next
        self.ticket = ticket
        if !keepDraft { draft = next.routes }
        phase = .loaded
    }

    /// Save the draft (pruned), or clear every route — over the stored
    /// routes this editor loaded. Refused while a conflict is open.
    func save(clearing: Bool = false) async -> SaveOutcome {
        guard backend != nil, let basis = stored, !saving else { return .failed(String(localized: "No server selected.")) }
        guard conflict == nil else { return .changedElsewhere }
        guard clearing || canSave else { return .failed(issue?.message ?? String(localized: "Nothing to save.")) }
        return await write(clearing: clearing, over: basis)
    }

    /// Write the draft, or no routes, if the document still holds `basis`.
    /// A different document opens (or replaces) the conflict; only a write
    /// that went through closes it.
    private func write(clearing: Bool, over basis: DeepSeekProviderRoutes) async -> SaveOutcome {
        guard let backend else { return .failed(String(localized: "No server selected.")) }
        saving = true
        defer { saving = false }
        do {
            try verify()
            let fresh = try await backend.loadDeepSeekProviderRoutes()
            try verify()
            if !DeepSeekRoutes.sameStored(fresh.routes, basis.routes) || fresh.error != basis.error
                || fresh.path != basis.path {
                if fresh.error != nil {
                    // Unreadable now: nothing to overwrite safely.
                    adopt(fresh, ticket: self.ticket, keepDraft: false)
                    conflict = nil
                    conflictClears = false
                } else {
                    conflict = fresh
                    conflictClears = clearing
                }
                return .changedElsewhere
            }
            if let error = fresh.error { return .failed(error) }
            // The bridge as the server has it now: a downgrade to a release
            // that reads no routes since the editor opened stops the write.
            guard DeepSeekConfig.readsProviderRoutes(try await backend.deepSeekAgentVersion()) else {
                return .failed(Self.noRoutesMessage)
            }
            let routes = clearing ? nil : draft.map(DeepSeekRoutes.prune)
            try verify()
            try await backend.updateDeepSeekProviderRoutes(routes)
            conflict = nil
            conflictClears = false
            let after = try await backend.loadDeepSeekProviderRoutes()
            if isCurrent(ticket) { adopt(after, ticket: ticket, keepDraft: false) }
            return .saved
        } catch {
            return .failed(error.localizedDescription)
        }
    }

    /// A write decided under the editor's reading may go out now.
    private func verify() throws {
        guard let ticket else { return }
        guard let caps = capabilities else { throw CapabilityGateError.versionUnknown }
        try caps.verify(ticket, for: [.deepseekProviderRoutes], endpoint: backend?.serverEndpoint)
    }

    // MARK: A conflict

    /// Show the routes as stored now, dropping the draft.
    func loadTheirs() {
        guard let conflict else { return }
        adopt(conflict, ticket: ticket, keepDraft: false)
        self.conflict = nil
        conflictClears = false
    }

    /// Overwrite the routes stored now (shown in `conflict`) — the user's
    /// explicit choice — with what was asked for when the conflict was found:
    /// the draft, or (from "Remove all routes") no routes at all. Re-read and
    /// checked against them again before writing.
    ///
    /// The approval covers exactly the routes shown in the conflict: the
    /// write goes out only over that snapshot, and the conflict stays open
    /// (the editor's own basis untouched) unless the write goes through — a
    /// failed attempt can't leave a later plain Save free to overwrite.
    func overwriteTheirs() async -> SaveOutcome {
        guard let snapshot = conflict, !saving else { return .failed(String(localized: "Nothing to save.")) }
        let clearing = conflictClears
        if !clearing, let issue { return .failed(issue.message) }
        return await write(clearing: clearing, over: snapshot)
    }

    static var noRoutesMessage: String {
        String(localized: "The DeepSeek bridge on the server doesn't read provider routes (it needs deepseek-acp 0.10.0 or later).")
    }

    // MARK: Draft edits

    func addRoute() {
        guard let next = DeepSeekRoutes.addable(draft) else { return }
        draft.append(DeepSeekProviderRoute(id: next.id))
    }

    func removeRoute(at index: Int) {
        guard draft.indices.contains(index) else { return }
        draft.remove(at: index)
    }
}
