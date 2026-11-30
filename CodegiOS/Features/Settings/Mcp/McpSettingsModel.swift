import SwiftUI
import Observation

/// The MCP engine calls the page makes. `CodegClient` in the app; a
/// stand-in server in tests.
protocol McpBackend: Sendable {
    /// The server every request goes to (nil: a stand-in tied to none).
    var serverEndpoint: ServerEndpoint? { get }
    func mcpInventory() async throws -> McpInventory
    func mcpApply(_ body: McpApplyBody) async throws -> McpApplyResult
    func mcpParseSnippet(_ text: String) async throws -> McpSnippet
}

extension CodegClient: McpBackend {}

/// One dialog's way to a save (the desktop's `McpFlow`): what the user put
/// in, the preflight's account of what would be written, the save, and each
/// agent's result. Bound to the capability reading it opened under: nothing
/// it holds reaches another server, or this one once its identity changed.
@MainActor
@Observable
final class McpFlow {
    enum Step: Equatable { case input, review, saving, result }
    enum Notice: Equatable {
        /// Shown again because a file changed after it was read.
        case changedElsewhere
        /// What these agents hold under a name this dialog writes changed
        /// since it opened (an entry added, removed or redefined elsewhere):
        /// nothing goes out until the user keeps their version or starts over.
        /// The targets say which agent and name, and whether the change is
        /// one the list can't show (`McpDrift.Depth.file`).
        case drifted([McpDrift.Target])
    }

    let ticket: ServerCapabilities.ReadingTicket
    /// The inventory when the dialog opened: what every entry it touches is
    /// measured against before each review (`McpDrift`).
    var opened: McpInventory?
    /// Entries the user saw changed and kept their version over, with the
    /// state they accepted — only those; everything else is still measured
    /// against `opened`.
    var accepted: [McpDrift.Target: McpDrift.State] = [:]
    /// The changes the last drift warning named (with what they were then):
    /// what "keep my version" accepts.
    var pendingDrift: [McpDrift.Target: McpDrift.State] = [:]

    /// What a target is measured against.
    func baseline(_ target: McpDrift.Target) -> McpDrift.State {
        if let state = accepted[target] { return state }
        guard let opened else { return McpDrift.State(value: nil) }
        return McpDrift.state(opened, target)
    }
    var step: Step = .input
    var plan: McpPlan?
    var preflight: McpApplyResult?
    var result: McpApplyResult?
    /// The request never reached the engine (or was refused before it went).
    var failure: String?
    var notice: Notice?
    var request = 0

    init(ticket: ServerCapabilities.ReadingTicket, opened: McpInventory? = nil) {
        self.ticket = ticket
        self.opened = opened
    }

    var driftedTargets: [McpDrift.Target] {
        if case .drifted(let targets)? = notice { return targets }
        return []
    }

    /// The agents the drift warning names, each once, in order.
    var driftedAgents: [McpAppType] {
        var seen = Set<McpAppType>()
        return driftedTargets.map(\.agent).filter { seen.insert($0).inserted }
    }

    /// The save can go: a preflight that says everything would be written,
    /// or a save the lock turned away, to try again.
    var canCommit: Bool {
        guard plan != nil else { return false }
        switch step {
        case .review: return preflight?.ok == true
        case .result: return result?.outcome == "busy"
        default: return false
        }
    }

    func backToInput() {
        guard step != .saving else { return }
        step = .input
        plan = nil
        preflight = nil
        result = nil
        failure = nil
        request += 1
    }
}

/// A switch's question before it saves: off means removing the entry (an
/// agent without an off flag), which definition to add when several differ,
/// or whether to save a YAML file whose comments the save drops. Holds the
/// agent's basis from when it opened, so a file changed while it was open is
/// reported rather than written over.
struct McpSwitchQuestion: Identifiable {
    enum Action: Hashable { case enable, disable, remove, add }
    struct Choice: Hashable {
        let fingerprint: String
        let letter: String
        let agents: [String]
        let definition: McpDefinition
    }

    let id = UUID()
    let agent: McpAppType
    let key: String
    let action: Action
    let choices: [Choice]
    let commentsLost: Bool
    let basis: String?
    let ticket: ServerCapabilities.ReadingTicket
}

/// The MCP page on the engine (codeg ≥ 0.46): the inventory, one row per
/// agent and never merged; switch writes; and the dialog flows — preflight,
/// review, commit with the preflight's basis, re-review on
/// `changed_elsewhere`. Replaces the retired `mcp_scan_local` /
/// `mcp_upsert_local_server` / `mcp_remove_server` page.
///
/// Every write is verified against the reading its inventory — and so its
/// basis — was listed under, and refused on a server known to lack the
/// engine (`ensureWritable`); an answer that lands under a reading that has
/// moved on is dropped.
@MainActor
@Observable
final class McpSettingsModel {
    enum Phase: Equatable {
        case loading
        case loaded
        case failed(String)
        /// The server answered `mcp_inventory` with codeg's own 501.
        case unsupported
    }

    /// The inventory shown and the reading it was listed under, as one value.
    struct Listing {
        var model: McpModel?
        var ticket: ServerCapabilities.ReadingTicket?
        var generation = 0
    }

    struct RowWrite: Hashable, Identifiable {
        enum State: Hashable {
            case saving
            /// Why it wasn't saved, and the engine's own per-agent result when
            /// there is one — kept until dismissed, whatever the inventory
            /// shows after: a part-way failure's `restore_failed` /
            /// `restore_skipped` and backup paths are how to recover.
            case failed(String, result: McpApplyResult?)
        }
        let agent: String
        let key: String
        var state: State

        var result: McpApplyResult? {
            if case .failed(_, let result) = state { return result }
            return nil
        }

        var id: String { McpSettingsModel.rowID(agent, key) }
    }

    /// The switch writes that failed, newest last, for the banners.
    var failedRows: [RowWrite] {
        rowWrites.values.filter { if case .failed = $0.state { return true }; return false }
            .sorted { ($0.key, $0.agent) < ($1.key, $1.agent) }
    }

    private(set) var phase: Phase = .loading
    private(set) var listing = Listing()
    var refreshError: String?
    /// The selected server's capabilities (set by the view).
    var capabilities: ServerCapabilities?
    /// Per agent + key, a switch write in flight or its failure.
    private(set) var rowWrites: [String: RowWrite] = [:]

    private let backend: McpBackend?

    init(client: CodegClient?) { backend = client }

    init(backend: McpBackend, capabilities: ServerCapabilities?) {
        self.backend = backend
        self.capabilities = capabilities
    }

    var model: McpModel? { listing.model }

    nonisolated static func rowID(_ agent: String, _ key: String) -> String { "\(agent)\u{1F}\(key)" }

    // MARK: Readings

    private func serves(_ ticket: ServerCapabilities.ReadingTicket) -> Bool {
        guard let endpoint = backend?.serverEndpoint else { return true }
        return endpoint == ServerEndpoint(ticket.snapshot.identity)
    }

    /// The reading a request goes out under — nil when there is none, or this
    /// page's client isn't the selected server's.
    private func currentTicket() -> ServerCapabilities.ReadingTicket? {
        guard let caps = capabilities, let ticket = caps.ticket(), serves(ticket) else { return nil }
        return ticket
    }

    private func isCurrent(_ ticket: ServerCapabilities.ReadingTicket) -> Bool {
        guard let caps = capabilities else { return false }
        return caps.isCurrent(ticket.snapshot) && caps.version == ticket.version && serves(ticket)
    }

    /// The reading a write decided now is bound to: the inventory's own, if
    /// it is still the current reading.
    var writeTicket: ServerCapabilities.ReadingTicket? {
        guard let ticket = listing.ticket, isCurrent(ticket) else { return nil }
        return ticket
    }

    /// A write may go out under `ticket`: the selected server is still the
    /// one it was decided against, and the inventory on show (whose basis the
    /// write carries) was read under that same connection.
    ///
    /// The version need NOT be confirmed: the engine's minimum is the app's
    /// minimum, and a server without it answers every engine route with
    /// codeg's own 501 — nothing an older server would misread as something
    /// else. So a successful `mcp_inventory` on the current identity is
    /// enough, and the page keeps working behind a proxy that blocks
    /// `/health`. Only a server KNOWN to be below the minimum (or whose
    /// engine 501'd) is refused.
    func ensureWritable(_ ticket: ServerCapabilities.ReadingTicket) throws {
        guard let caps = capabilities else { throw CapabilityGateError.versionUnknown }
        try caps.verify(ticket.snapshot)
        guard serves(ticket), listing.ticket?.snapshot == ticket.snapshot, listing.model != nil else {
            throw CapabilityGateError.identityChanged
        }
        if Self.engineRefused(caps) { throw CapabilityGateError.unsupported(.mcpEngine) }
    }

    /// The server is known not to have the engine — by codeg's own 501 on an
    /// engine route, or a version below the minimum — whatever state the
    /// /health reading is in (a re-check in flight, or failing).
    static func engineRefused(_ caps: ServerCapabilities) -> Bool {
        caps.isBelowMinimum || caps.state(.mcpEngine) == .unsupported
            || ServerFeature.mcpEngine.routes.contains(where: caps.isUnsupported(route:))
    }

    // MARK: Loading

    func load() async {
        guard let backend else { phase = .failed(String(localized: "No server selected.")); return }
        let ticket = currentTicket()
        if capabilities?.identity != nil, ticket == nil { return }
        if listing.model == nil, phase != .unsupported { phase = .loading }
        do {
            let inventory = try await backend.mcpInventory()
            if let ticket, !isCurrent(ticket) { return }
            listing = Listing(model: McpModel(inventory), ticket: ticket, generation: listing.generation + 1)
            phase = .loaded
            refreshError = nil
        } catch {
            if let ticket, !isCurrent(ticket) { return }
            if capabilities?.markUnsupported(route: "mcp_inventory", after: error, sentUnder: ticket?.snapshot) == true {
                listing = Listing(model: nil, ticket: ticket, generation: listing.generation + 1)
                phase = .unsupported
                return
            }
            if listing.model == nil { phase = .failed(McpText.failure(error)) }
            else { refreshError = McpText.failure(error) }
        }
    }

    // MARK: Switches

    /// An agent's switch for a server was flipped. Most flips save at once;
    /// the ones with a question return it for the page to ask.
    func requestSwitch(key: String, agent id: String) async -> McpSwitchQuestion? {
        guard let model, let ticket = writeTicket, let server = model.server(key), let info = model.agent(id),
              info.known, rowWrites[Self.rowID(id, key)]?.state != .saving else { return nil }
        guard let action = McpRules.switchOf(McpRules.state(server, info, model.rules)).action else { return nil }
        let comments = info.inventory.config.commentsLostOnWrite
        let basis = info.inventory.config.basis
        func question(_ action: McpSwitchQuestion.Action, _ choices: [McpSwitchQuestion.Choice] = []) -> McpSwitchQuestion {
            McpSwitchQuestion(agent: info.agent, key: key, action: action, choices: choices,
                              commentsLost: comments, basis: basis, ticket: ticket)
        }
        switch action {
        case .enable, .disable:
            let on = action == .enable
            if comments { return question(on ? .enable : .disable) }
            await writeRow(agent: info.agent, key: key, op: McpOps.enable(key, info.agent, on), basis: basis, ticket: ticket)
            return nil
        case .removeToDisable:
            return question(.remove)
        case .add(let indexes):
            let choices = indexes.map { index in
                let group = server.groups[index]
                var seen = Set<String>()
                return McpSwitchQuestion.Choice(
                    fingerprint: group.fingerprint, letter: group.letter,
                    agents: group.holders.map(\.info.id).filter { seen.insert($0).inserted },
                    definition: group.definition)
            }
            if choices.count > 1 || comments { return question(.add, choices) }
            guard let only = choices.first else { return nil }
            await writeRow(agent: info.agent, key: key, op: McpOp(agent: info.agent, key: key, action: .set(only.definition)),
                           basis: basis, ticket: ticket)
            return nil
        }
    }

    /// Carry out a confirmed switch, held to the basis it opened with.
    func confirm(_ question: McpSwitchQuestion, choice fingerprint: String?) async {
        let op: McpOp
        switch question.action {
        case .enable: op = McpOps.enable(question.key, question.agent, true)
        case .disable: op = McpOps.enable(question.key, question.agent, false)
        case .remove: op = McpOp(agent: question.agent, key: question.key, action: .remove)
        case .add:
            guard let chosen = question.choices.first(where: { $0.fingerprint == fingerprint }) else { return }
            op = McpOp(agent: question.agent, key: question.key, action: .set(chosen.definition))
        }
        await writeRow(agent: question.agent, key: question.key, op: op, basis: question.basis, ticket: question.ticket)
    }

    /// One op, to one agent, with that agent's basis; the row shows its
    /// progress and its own answer. No optimistic flip: the row is marked
    /// saving, and the inventory read again after is what it then shows.
    func writeRow(agent: McpAppType, key: String, op: McpOp, basis: String?, ticket: ServerCapabilities.ReadingTicket) async {
        guard let backend else { return }
        let id = Self.rowID(agent.rawValue, key)
        do { try ensureWritable(ticket) } catch {
            rowWrites[id] = RowWrite(agent: agent.rawValue, key: key, state: .failed(error.localizedDescription, result: nil))
            return
        }
        rowWrites[id] = RowWrite(agent: agent.rawValue, key: key, state: .saving)
        let body = McpApplyBody(basis: basis.map { [agent.rawValue: $0] } ?? [:], ops: [op], preflight: false)
        var outcome: Result<McpApplyResult, Error>
        do { outcome = .success(try await backend.mcpApply(body)) } catch { outcome = .failure(error) }
        // A file changed elsewhere is shown as it is now; a busy lock may
        // have been someone else's save.
        await load()
        guard isCurrent(ticket) else {
            // Another server now: but a write that left a file changed is
            // still worth knowing about.
            if case .success(let result) = outcome, !result.isSaved, result.agents.contains(where: \.changedFile) {
                rowWrites[id] = RowWrite(agent: agent.rawValue, key: key, state: .failed(Self.rowFailure(result), result: result))
            } else {
                rowWrites[id] = nil
            }
            return
        }
        switch outcome {
        case .success(let result) where result.isSaved:
            rowWrites[id] = nil
        case .success(let result):
            rowWrites[id] = RowWrite(agent: agent.rawValue, key: key, state: .failed(Self.rowFailure(result), result: result))
        case .failure(let error):
            capabilities?.markUnsupported(route: "mcp_apply", after: error, sentUnder: ticket.snapshot)
            rowWrites[id] = RowWrite(agent: agent.rawValue, key: key, state: .failed(McpText.failure(error), result: nil))
        }
    }

    func dismissRow(agent: String, key: String) {
        let id = Self.rowID(agent, key)
        if rowWrites[id]?.state != .saving { rowWrites[id] = nil }
    }

    static func rowFailure(_ result: McpApplyResult) -> String {
        switch result.outcome {
        case "changed_elsewhere":
            return String(localized: "Not saved: the file changed after it was read. It is shown as it is now; switch again if you still want this.")
        case "busy":
            return String(localized: "Not saved: another save was in progress.")
        default:
            if result.outcome == "write_failed" {
                return McpText.headline(.writeFailed, committed: true)
            }
            let reason = result.agents.lazy.flatMap(\.issues).first.map { McpText.issue($0, .op) }
            return reason.map { String(localized: "Not saved: \($0)") } ?? String(localized: "Not saved.")
        }
    }

    // MARK: Dialogs

    /// Show what a dialog would write: a preflight, built against the
    /// inventory on show. First, every entry the ops touch is compared with
    /// what it was when the dialog opened (`McpDrift`): one added, removed or
    /// redefined elsewhere stops it, naming the agents, until the user keeps
    /// their version (`keepMyVersion`) — a newer basis is never used to write
    /// over a change the user hasn't seen. If a file changed since it was
    /// read, read them again and ask once more, saying why.
    func review(_ flow: McpFlow, notice: McpFlow.Notice? = nil, retry: Bool = true,
                build: (McpModel) -> [McpOp]?) async {
        guard let backend else { return }
        do { try ensureWritable(flow.ticket) } catch {
            flow.failure = error.localizedDescription
            return
        }
        guard let model, let ops = build(model), !ops.isEmpty else { return }
        if stopsOnDrift(flow, ops, model) { return }
        let plan = McpPlan(ops: ops, inventory: model.inventory)
        flow.request += 1
        let request = flow.request
        flow.step = .review
        flow.plan = plan
        flow.preflight = nil
        flow.result = nil
        flow.failure = nil
        flow.notice = notice
        do {
            let preflight = try await backend.mcpApply(McpApplyBody(basis: plan.basis, ops: plan.ops, preflight: true))
            guard flow.request == request, isCurrent(flow.ticket) else { return }
            if preflight.outcome == "changed_elsewhere", retry {
                await load()
                guard flow.request == request else { return }
                await review(flow, notice: .changedElsewhere, retry: false, build: build)
                return
            }
            flow.preflight = preflight
        } catch {
            guard flow.request == request else { return }
            capabilities?.markUnsupported(route: "mcp_apply", after: error, sentUnder: flow.ticket.snapshot)
            flow.failure = McpText.failure(error)
        }
    }

    /// Back to editing, naming the agents, when an entry the ops touch is no
    /// longer what the dialog opened on.
    private func stopsOnDrift(_ flow: McpFlow, _ ops: [McpOp], _ model: McpModel) -> Bool {
        guard flow.opened != nil else { return false }
        let changes = McpDrift.changes(ops, baseline: flow.baseline, opened: flow.opened, now: model.inventory)
        guard !changes.isEmpty else { return false }
        flow.pendingDrift = changes
        flow.request += 1
        flow.step = .input
        flow.plan = nil
        flow.preflight = nil
        flow.result = nil
        flow.notice = .drifted(McpDrift.targets(ops).filter { changes[$0] != nil })
        return true
    }

    /// The user saw what changed elsewhere and keeps their version: exactly
    /// the entries that warning named are accepted as they were when it was
    /// shown. Everything else is still measured against what the dialog
    /// opened on — a later change, there or elsewhere, warns again.
    func keepMyVersion(_ flow: McpFlow) {
        flow.accepted.merge(flow.pendingDrift) { _, shown in shown }
        flow.pendingDrift = [:]
        flow.notice = nil
    }

    /// Save what the review showed, with the basis the preflight found. A
    /// file changed in between is not written: read again and review again
    /// (which checks for drift first).
    func commit(_ flow: McpFlow, build: @escaping (McpModel) -> [McpOp]?) async {
        guard let backend, flow.canCommit, let plan = flow.plan else { return }
        do { try ensureWritable(flow.ticket) } catch {
            flow.failure = error.localizedDescription
            return
        }
        var basis = plan.basis
        if let preflight = flow.preflight {
            basis.merge(McpOps.basis(from: preflight)) { _, found in found }
        }
        flow.request += 1
        let request = flow.request
        flow.step = .saving
        flow.failure = nil
        var outcome: Result<McpApplyResult, Error>
        do { outcome = .success(try await backend.mcpApply(McpApplyBody(basis: basis, ops: plan.ops, preflight: false))) }
        catch { outcome = .failure(error) }
        await load()
        guard flow.request == request else { return }
        switch outcome {
        case .success(let result) where result.outcome == "changed_elsewhere":
            await review(flow, notice: .changedElsewhere, build: build)
        case .success(let result):
            flow.step = .result
            flow.result = result
        case .failure(let error):
            capabilities?.markUnsupported(route: "mcp_apply", after: error, sentUnder: flow.ticket.snapshot)
            flow.step = .result
            flow.failure = McpText.failure(error)
        }
    }

    /// What pasted text (or the editor's JSON) names. Writes nothing.
    func parseSnippet(_ text: String, ticket: ServerCapabilities.ReadingTicket) async throws -> McpSnippet {
        guard let backend else { throw APIError.transport("No server selected.") }
        guard isCurrent(ticket) else { throw CapabilityGateError.identityChanged }
        do {
            let snippet = try await backend.mcpParseSnippet(text)
            guard isCurrent(ticket) else { throw CapabilityGateError.identityChanged }
            return snippet
        } catch let error as APIError {
            capabilities?.markUnsupported(route: "mcp_parse_snippet", after: error, sentUnder: ticket.snapshot)
            throw error
        }
    }
}
