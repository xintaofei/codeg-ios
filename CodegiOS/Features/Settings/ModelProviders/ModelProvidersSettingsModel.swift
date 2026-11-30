import SwiftUI
import Observation

/// The provider calls the Model Providers page makes. `CodegClient` in the
/// app; a stand-in server in tests.
protocol ModelProvidersBackend: Sendable {
    /// The server every request goes to (nil: a stand-in that isn't tied to
    /// one).
    var serverEndpoint: ServerEndpoint? { get }
    func listModelProviders() async throws -> [ModelProviderInfo]
    func createModelProvider(_ draft: ModelProviderDraft, schema: ProviderSchema) async throws -> ProviderSchema
    func updateModelProvider(_ change: ModelProviderChange, schema: ProviderSchema) async throws -> (affected: Int, schema: ProviderSchema)
    func deleteModelProvider(id: Int) async throws
    /// The models a provider lists (the editor's "Fetch models").
    func listProviderModels(_ body: ListProviderModelsBody) async throws -> ProviderModelList
}

extension ModelProvidersBackend {
    func listProviderModels(_ body: ListProviderModelsBody) async throws -> ProviderModelList {
        throw APIError.transport("Listing models isn't available here.")
    }
}

/// Where a client's requests go: address and token.
struct ServerEndpoint: Equatable, Sendable {
    let baseURL: URL
    let token: String

    init(baseURL: URL, token: String) {
        self.baseURL = baseURL
        self.token = token
    }

    init(_ identity: ServerIdentity) { self.init(baseURL: identity.baseURL, token: identity.token) }
}

extension CodegClient: ModelProvidersBackend {
    var serverEndpoint: ServerEndpoint? { ServerEndpoint(baseURL: baseURL, token: token) }
}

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
    /// The rows shown and the reading they were listed under, as ONE value:
    /// whatever replaces or restores the rows replaces or restores their
    /// ticket with them. `generation` counts applied lists, so an optimistic
    /// edit knows whether a newer list landed under it.
    struct Listing: Equatable {
        var rows: [ModelProviderInfo] = []
        var ticket: ServerCapabilities.ReadingTicket?
        var generation = 0
    }

    private(set) var listing = Listing()

    var items: [ModelProviderInfo] { listing.rows }
    /// The reading `items` was listed under. Its shape decides a write only
    /// while that reading is still current.
    private var itemsTicket: ServerCapabilities.ReadingTicket? { listing.ticket }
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
        guard let caps = capabilities ?? self.capabilities else { return items.first?.schema ?? learnedSchema ?? .v1 }
        if let listed = items.first?.schema, let itemsTicket, isCurrent(itemsTicket, caps) { return listed }
        if let learned = caps.providerSchema { return learned }
        return caps.state(.modelProvidersV2) == .supported ? .v2 : .v1
    }

    /// The reading a request goes out under — nil when this page's client
    /// isn't the selected server's (the app moved on): such a page neither
    /// reads nor teaches anything for the current server.
    private func currentTicket() -> ServerCapabilities.ReadingTicket? {
        guard let caps = capabilities, let ticket = caps.ticket(), serves(ticket) else { return nil }
        return ticket
    }

    private func serves(_ ticket: ServerCapabilities.ReadingTicket) -> Bool {
        guard let endpoint = backend?.serverEndpoint else { return true }
        return endpoint == ServerEndpoint(ticket.snapshot.identity)
    }

    /// `ticket` is still the selected server, at the same version, and this
    /// page's client talks to it.
    private func isCurrent(_ ticket: ServerCapabilities.ReadingTicket, _ caps: ServerCapabilities) -> Bool {
        caps.isCurrent(ticket.snapshot) && caps.version == ticket.version && serves(ticket)
    }

    /// Whether this page's answers can be scoped at all (a capability reading
    /// with a server selected).
    private var isScoped: Bool { capabilities?.identity != nil }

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
    /// Narrowed to the ones serving `formatFilter` when one is picked.
    var flat: [ModelProviderInfo] {
        Self.byName(ProviderEditing.filter(items.filter { $0.schema == .v2 }, by: formatFilter))
    }

    /// The list's "Filter by message format" (nil = all).
    var formatFilter: ProviderProtocol?

    /// The models a provider lists, through this page's server (the V2
    /// editor's "Fetch models").
    ///
    /// A request using the provider's SAVED key (`kind: provider`, no key
    /// typed) is checked against the provider as the server has it NOW,
    /// re-read just before: the server resolves the current key by id, so if
    /// the desktop moved the provider to another address (with a new key),
    /// that key must not go to the address this form still shows.
    func fetchModels(_ body: ListProviderModelsBody) async throws -> ProviderModelList {
        guard let backend else { throw APIError.transport("No server selected.") }
        if case .provider(let id, nil) = body.params.keySource {
            guard let row = try await backend.listModelProviders().first(where: { $0.id == id }) else {
                throw ProviderFetchKeyError.providerGone
            }
            guard ProviderEditing.isSavedUrl(body.params.baseUrl, ProviderEditing.savedUrls(row)) else {
                throw ProviderFetchKeyError.addressChanged
            }
        }
        return try await backend.listProviderModels(body)
    }

    private static func byName(_ list: [ModelProviderInfo]) -> [ModelProviderInfo] {
        list.sorted { lhs, rhs in
            let byName = lhs.name.localizedCaseInsensitiveCompare(rhs.name)
            if byName != .orderedSame { return byName == .orderedAscending }
            return lhs.id < rhs.id
        }
    }

    func load() async {
        guard let backend else { phase = .failed("No server selected."); return }
        let ticket = currentTicket()
        // This page's client is another server's than the one now selected:
        // its list would describe that one.
        if isScoped, ticket == nil { return }
        if items.isEmpty { phase = .loading }
        do {
            let listed = try await backend.listModelProviders()
            // A list read under a reading that has moved on since (another
            // server, or this one at another version) is not this server's
            // now; the re-read the change starts brings the current one.
            if let ticket, let caps = capabilities, !isCurrent(ticket, caps) { return }
            listing = Listing(rows: listed, ticket: ticket, generation: listing.generation + 1)
            if let shape = listed.first?.schema { learn(shape, under: ticket) }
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
        let ticket = currentTicket()
        do {
            learn(try await backend.createModelProvider(draft, schema: schema), under: ticket)
        } catch let error as ProviderShapeChangedError {
            // The 422 said which shape the server speaks, but the draft had
            // no lossless form in it: nothing was written. Keep that shape, so
            // the editor reopens in it — even over an empty list.
            learn(error.serverSchema, under: ticket)
            await reloadIfStillCurrent(ticket)
            throw error
        }
        await reloadIfStillCurrent(ticket)
    }

    /// The re-read after a write — only while the server the write went to is
    /// still the selected one; otherwise this page's list belongs to a server
    /// the app has left.
    private func reloadIfStillCurrent(_ ticket: ServerCapabilities.ReadingTicket?) async {
        if isScoped {
            guard let ticket, let caps = capabilities, caps.isCurrent(ticket.snapshot), serves(ticket) else { return }
        }
        await load()
    }

    func update(_ change: ModelProviderChange, schema: ProviderSchema) async throws {
        guard let backend else { return }
        let ticket = currentTicket()
        let result: (affected: Int, schema: ProviderSchema)
        do {
            result = try await backend.updateModelProvider(change, schema: schema)
        } catch let error as ProviderShapeChangedError {
            // Nothing was written; the list now shows the provider as the
            // server has it, for the user to reopen.
            learn(error.serverSchema, under: ticket)
            await reloadIfStillCurrent(ticket)
            throw error
        }
        learn(result.schema, under: ticket)
        surfaceAffected(result.affected)
        await reloadIfStillCurrent(ticket)
    }

    private func surfaceAffected(_ n: Int) {
        guard n > 0 else { return }
        toast = String(localized: "\(n) running sessions need to reconnect to apply the change")
    }

    func delete(_ provider: ModelProviderInfo) async {
        guard let backend else { return }
        // A V2 provider names the agents bound to it: check them on the row
        // as the server has it NOW (the desktop may have bound or unbound one
        // since this list was read) before asking to delete. The server
        // refuses a bound provider anyway (`PROVIDER_IN_USE`); this says so
        // without the round trip, and with the current names.
        if provider.schema == .v2 {
            let ticket = currentTicket()
            if isScoped, ticket == nil { return }
            let fresh: [ModelProviderInfo]
            do { fresh = try await backend.listModelProviders() } catch {
                refreshError = error.localizedDescription
                return
            }
            // Answered under a reading that has moved on: not this server's now.
            if let ticket, let caps = capabilities, !isCurrent(ticket, caps) { return }
            listing = Listing(rows: fresh, ticket: ticket, generation: listing.generation + 1)
            if let shape = fresh.first?.schema { learn(shape, under: ticket) }
            // Gone already (deleted elsewhere): nothing left to do.
            guard let now = fresh.first(where: { $0.id == provider.id }) else { return }
            let blockers = ProviderEditing.deleteBlockers(now)
            if !blockers.isEmpty {
                let names = ProviderEditing.names(blockers)
                refreshError = String(localized: "\(names) is currently using this provider. Unlink it in those agents’ settings before deleting.")
                return
            }
        }
        let previous = listing
        listing.rows.removeAll { $0.id == provider.id }
        do {
            try await backend.deleteModelProvider(id: provider.id)
        } catch {
            // Put the rows back — with the ticket they were listed under —
            // unless a newer list landed meanwhile: that one is the truth now,
            // and restoring older rows over it would let their shape decide
            // the next write under its reading.
            if listing.generation == previous.generation { listing = previous }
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

/// Why a saved-key model fetch didn't go out.
enum ProviderFetchKeyError: LocalizedError, Equatable {
    case providerGone
    case addressChanged

    var errorDescription: String? {
        switch self {
        case .providerGone:
            String(localized: "This provider no longer exists on the server.")
        case .addressChanged:
            String(localized: "This provider's address changed elsewhere. Enter the API key to fetch its models, or reopen the editor.")
        }
    }
}
