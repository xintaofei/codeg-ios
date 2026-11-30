import SwiftUI
import Observation

/// The agent-settings calls whose order and freshness decide what a write
/// sends: every `acp_update_agent_env` carries the binding triple, which a
/// codeg ≥ 0.50.1 server overwrites wholesale, so each write re-reads the row
/// first. `CodegClient` in the app; a recorder in tests.
protocol AgentSettingsBackend: Sendable {
    /// The server this backend talks to (nil = unknown, e.g. a test double).
    var serverEndpoint: ServerEndpoint? { get }
    func listAgents() async throws -> [AcpAgentInfo]
    func listModelProviders() async throws -> [ModelProviderInfo]
    func updateAgentEnv(_ body: UpdateAgentEnvBody) async throws -> Int
    func updateAgentConfig(_ body: UpdateAgentConfigBody) async throws -> Int
}

extension AgentSettingsBackend {
    var serverEndpoint: ServerEndpoint? { nil }
}

extension CodegClient: AgentSettingsBackend {}

/// Loads + manages the server's agents. The list supports drag-reorder; the
/// detail edits enabled + env vars + model-provider link via the single
/// `acp_update_agent_env` call (which replaces all three together — so each
/// write must carry the agent's current env).
@MainActor
@Observable
final class AgentsSettingsModel {
    enum Phase: Equatable { case loading, loaded, failed(String) }

    private(set) var phase: Phase = .loading
    private(set) var agents: [AcpAgentInfo] = []
    var refreshError: String?
    /// The last enable switch the server refused, shown over the list.
    var toggleFailure: ToggleFailure?
    var toast: String?
    /// Agents whose instant enable/disable write is in flight (disables the
    /// toggle so a double-tap can't race two writes).
    private(set) var togglingEnabled: Set<AgentType> = []
    /// Agents with an install/upgrade/uninstall in flight (drives the detail's
    /// progress state + a per-agent reentrancy guard).
    private(set) var installing: Set<AgentType> = []

    /// System-agent upgrades through the vendor's own updater, by agent: the
    /// streamed log and, once answered, how it ended. Kept here, not in the
    /// detail view, so leaving and reopening the detail keeps showing it.
    private(set) var systemUpdates: [AgentType: SystemUpdateProgress] = [:]
    /// The selected server's capabilities and event socket (set by the view):
    /// gated panel writes are verified against the former, and a system
    /// update's progress streams from the latter.
    var capabilities: ServerCapabilities?
    var events: ServerEventHub?

    private let client: CodegClient?
    private let backend: AgentSettingsBackend?

    /// Runs `acp_update_system_agent` (agent type, task id) → the new version.
    typealias SystemUpdater = @Sendable (AgentType, String) async throws -> String?
    private let systemUpdater: SystemUpdater?

    /// Tail of a serial chain that ALL agent round-trips (load + enable/env writes)
    /// append to, so they run in call order and never interleave: a refresh can't
    /// land a stale snapshot over a confirmed toggle, and a quick toggle's
    /// persisted-env write can't clobber a concurrent Save's edited env. Reorder
    /// touches a different field (`sort_order`) and keeps its own coalescing sender.
    private var opTail: Task<Void, Never> = Task {}

    /// A trivial `Error` carrying just a message (Task results must be `Sendable`,
    /// and `any Error` isn't), so a serialized `update` can relay its failure.
    private struct OpError: LocalizedError { let message: String; var errorDescription: String? { message } }

    init(client: CodegClient?) {
        self.client = client
        self.backend = client
        self.systemUpdater = client.map { client in
            { @Sendable agentType, taskId in try await client.updateSystemAgent(agentType: agentType, taskId: taskId) }
        }
    }

    /// For tests: the binding writes go to `backend`, a system update to `systemUpdater`.
    init(backend: AgentSettingsBackend, systemUpdater: SystemUpdater? = nil) {
        self.client = nil
        self.backend = backend
        self.systemUpdater = systemUpdater
    }

    /// The outcome of a detail save.
    enum SaveOutcome: Sendable, Equatable {
        case saved
        case failed(String)
        /// The user edited the binding, and since the page opened it was
        /// changed elsewhere: nothing was written. Saving again with
        /// `overwriteBinding` replaces it with the user's.
        case bindingChangedElsewhere
        /// A panel save would overwrite these, each edited here and changed
        /// elsewhere since the panel opened: nothing was written. Saving
        /// again with them all `approved` writes the user's.
        case changedElsewhere(Set<PanelConflict>)
    }

    func load() async {
        let prior = opTail
        let task = Task { @MainActor in
            await prior.value
            await self.loadBody()
        }
        opTail = task
        await task.value
    }

    private func loadBody() async {
        guard let backend else { phase = .failed("No server selected."); return }
        if agents.isEmpty { phase = .loading }
        do {
            adopt(try await backend.listAgents())
            phase = .loaded
            refreshError = nil
        } catch {
            if agents.isEmpty { phase = .failed(error.localizedDescription) }
            else { refreshError = error.localizedDescription }
        }
    }

    private func adopt(_ list: [AcpAgentInfo]) {
        agents = list.sorted { $0.sortOrder < $1.sortOrder }
        // Free refresh of the custom-agent name/icon cache the session rows and
        // timeline avatars read from — this page's list is the authoritative one.
        CustomAgentRegistry.shared.ingest(agents)
    }

    /// The agent's row as the server has it NOW (plan §3.6). Every
    /// `acp_update_agent_env` re-reads it first and sends ITS binding triple
    /// (unless the user edited the binding): a V2 server overwrites the three
    /// columns from the request, so a row loaded minutes ago would quietly
    /// undo a binding the desktop just saved. A failed read aborts the write.
    private func latestRow(_ agentType: AgentType, _ backend: AgentSettingsBackend) async throws -> AcpAgentInfo {
        adopt(try await backend.listAgents())
        guard let row = agents.first(where: { $0.agentType == agentType }) else {
            throw OpError(message: String(localized: "This agent is no longer registered on the server."))
        }
        return row
    }

    /// The env write an instant toggle sends: just `enabled` flipped, the env
    /// and the binding triple exactly as in `latest` (the row just re-read).
    static func toggleBody(latest: AcpAgentInfo, enabled: Bool) -> UpdateAgentEnvBody {
        UpdateAgentEnvBody(agentType: latest.agentType, enabled: enabled, env: latest.env ?? [:],
                           binding: latest.savedBinding)
    }

    /// Replace the agent's env only (the Pi panel's runtime save), keeping its
    /// enabled flag and binding as the server has them now. Serialized with the
    /// toggles and saves; on success the list reloads.
    func updateEnv(_ agentType: AgentType, env: [String: String]) async throws {
        let prior = opTail
        let task = Task { @MainActor () -> String? in
            await prior.value
            guard let backend = self.backend else { return nil }
            do {
                let latest = try await self.latestRow(agentType, backend)
                let affected = try await backend.updateAgentEnv(UpdateAgentEnvBody(
                    agentType: agentType, enabled: latest.enabled, env: env, binding: latest.savedBinding))
                self.surfaceAffected(affected)
                await self.loadBody()
                return nil
            } catch {
                return error.localizedDescription
            }
        }
        opTail = Task { @MainActor in _ = await task.value }
        if let message = await task.value { throw OpError(message: message) }
    }

    /// Live accessor for the detail, which navigates by agent type and reads fresh
    /// data after a save/install reload rather than holding a stale push snapshot.
    func agent(_ agentType: AgentType) -> AcpAgentInfo? {
        agents.first { $0.agentType == agentType }
    }

    /// Full structured save: enabled + flat env + binding via `acp_update_agent_env`,
    /// then — strictly AFTER (codex needs it; safe for all) — the native config via
    /// `acp_update_agent_config`. Serialized on `opTail` so it can't interleave with
    /// an enable toggle; surfaces ONE affected-sessions toast (max of the two
    /// calls). Hermes saves via its own path.
    ///
    /// Both writes share ONE final binding, decided against the row re-read at
    /// this slot (plan §3.6): the user didn't touch a binding field → the row's
    /// binding as it is now; they did, and it's unchanged since the page opened
    /// (or `overwriteBinding`) → theirs; they did, and it changed elsewhere →
    /// `.bindingChangedElsewhere`, nothing written. With a provider bound, the
    /// native config's binding-managed model keys follow that final binding —
    /// never the draft the page opened with, which a stale local value would
    /// otherwise put back over the new binding at the next launch.
    ///
    /// `openedDraft` is the draft the page opened with: a Codex save whose
    /// only change is the under-development warning switch writes just that
    /// root line, over the config.toml the server has now — no env write, no
    /// rebuilt file.
    func saveAgentConfig(_ agentType: AgentType, draft: AgentDraft, overwriteBinding: Bool = false,
                         openedDraft: AgentDraft? = nil) async -> SaveOutcome {
        let prior = opTail
        let task = Task { @MainActor () -> SaveOutcome in
            await prior.value
            guard let backend = self.backend,
                  let original = self.agents.first(where: { $0.agentType == agentType }) else { return .saved }
            // Reject an unparseable native-config edit BEFORE any write — otherwise a
            // merge agent would diff against `[:]` and emit a destructive delete-all.
            if let parseError = JSONConfig.parse(draft.configText).error { return .failed(parseError) }
            // Likewise a structured Codex change over a config.toml whose
            // structure can't be read: refused before any write.
            if agentType == .codex, draft.codexSuppressWarningEdit != nil,
               !AgentTOML.isWellFormed(draft.codexConfigTomlText) {
                return .failed(Self.malformedCodexToml)
            }
            do {
                if agentType == .codex, let on = draft.codexSuppressWarningEdit, let openedDraft {
                    var rest = draft
                    rest.codexSuppressWarningEdit = nil
                    if rest == openedDraft {
                        return try await self.saveCodexWarningOnly(on, backend: backend)
                    }
                }
                let latest = try await self.latestRow(agentType, backend)
                guard let plan = try await Self.planBinding(
                    agentType, draft: draft, latest: latest, overwrite: overwriteBinding, backend: backend
                ) else { return .bindingChangedElsewhere }

                // Enforce the linked-provider scrub at SAVE time (not just on a
                // structured edit) so a linked save can't re-emit stale
                // provider-managed secrets — then the binding's own model keys.
                var payload = draft
                payload.modelProviderId = plan.binding?.providerId
                if payload.modelProviderId != nil { payload.reapply(agentType) }
                if let keys = plan.configModelEnv {
                    payload.configText = AgentConfig.applyBindingModelKeys(payload.configText, keys)
                }
                let envMap = EnvText.parse(payload.envText)
                let affectedEnv = try await backend.updateAgentEnv(UpdateAgentEnvBody(
                    agentType: agentType, enabled: latest.enabled, env: envMap, binding: plan.binding))
                // A user-registered ACP agent has no config file for the server to
                // write (`agent_local_config_path` returns None for it), and its
                // editor surfaces the environment only — so the env write above is
                // the whole save. Skip the second call rather than posting an
                // all-nil body at an endpoint that has nothing to do with it.
                guard agentType.isBuiltin else {
                    self.surfaceAffected(affectedEnv)
                    await self.loadBody()
                    return .saved
                }
                var body = self.makeConfigBody(agentType, draft: payload, original: original)
                if agentType == .codex, let on = draft.codexSuppressWarningEdit {
                    body.codexConfigToml = AgentTOML.setRootBoolOrRemove(
                        body.codexConfigToml ?? "", AgentTOML.codexSuppressUnstableFeaturesWarningKey, on ? true : nil)
                }
                let affectedConfig: Int
                do {
                    affectedConfig = try await backend.updateAgentConfig(body)
                } catch {
                    // The two writes are not one transaction. For an agent whose env
                    // and native config are two halves of ONE permission decision, a
                    // half-applied save is worse than a failed one: Cursor's "Run
                    // Everything" rides the env while its deny rules live in
                    // cli-config.json, so a rejected config write (e.g. hand-edited
                    // invalid JSON under Advanced) would otherwise leave commands
                    // auto-approved with the new rules never applied. Put the env back
                    // exactly as it was, then report the original failure. Mirrors the
                    // web Cursor panel's explicit rollback. The rollback re-reads the
                    // row too, and sends its binding as it is now.
                    if agentType == .cursor, let previousEnv = latest.env,
                       let now = try? await self.latestRow(agentType, backend) {
                        _ = try? await backend.updateAgentEnv(UpdateAgentEnvBody(
                            agentType: agentType, enabled: now.enabled, env: previousEnv,
                            binding: now.savedBinding))
                    }
                    throw error
                }
                self.surfaceAffected(max(affectedEnv, affectedConfig))
                await self.loadBody()
                return .saved
            } catch {
                return .failed(error.localizedDescription)
            }
        }
        opTail = Task { @MainActor in _ = await task.value }
        return await task.value
    }

    static var malformedCodexToml: String {
        String(localized: "config.toml has a value that never closes. Fix it in the raw editor first.")
    }

    /// The warning switch alone: that one root line, patched over the
    /// config.toml the server has NOW (re-read just before), so nothing the
    /// desktop changed since the page opened is sent back.
    private func saveCodexWarningOnly(_ on: Bool, backend: AgentSettingsBackend) async throws -> SaveOutcome {
        let latest = try await latestRow(.codex, backend)
        let current = latest.codexConfigToml ?? ""
        // A file whose structure can't be read is not patched.
        guard AgentTOML.isWellFormed(current) else { return .failed(Self.malformedCodexToml) }
        let next = AgentTOML.setRootBoolOrRemove(current, AgentTOML.codexSuppressUnstableFeaturesWarningKey, on ? true : nil)
        if !next.sameBytes(current) {
            surfaceAffected(try await backend.updateAgentConfig(UpdateAgentConfigBody(agentType: .codex, codexConfigToml: next)))
        }
        await loadBody()
        return .saved
    }

    /// The binding a detail save sends, and what it does to the native config.
    struct BindingPlan: Sendable {
        /// The triple for `acp_update_agent_env` (nil = unbind).
        let binding: ProviderBindingArgs?
        /// The binding-managed model keys for the config patch (nil = leave the
        /// config's model keys to the draft — nothing is bound, or the agent's
        /// native config isn't one this app writes them into).
        let configModelEnv: [String: String?]?
    }

    /// Decide a detail save's final binding against `latest` (the row as
    /// re-read for this save). Nil when the user's binding edit collides with a
    /// change made elsewhere and `overwrite` isn't set. Reads the providers
    /// list when it needs a provider: the format and model value of an edited
    /// binding follow the provider as it is now, and on a V1 server the
    /// model keys come from the bound provider's own `model`.
    static func planBinding(
        _ agentType: AgentType, draft: AgentDraft, latest: AcpAgentInfo,
        overwrite: Bool, backend: AgentSettingsBackend
    ) async throws -> BindingPlan? {
        let saved = latest.savedBinding
        let touched = draft.bindingTouched(agentType)
        if touched, saved != draft.bindingOrigin, !overwrite { return nil }

        let wantsModelKeys = !ProviderBinding.configModelEnv(agentType, raw: nil).isEmpty
        let boundId = touched ? draft.modelProviderId : saved?.providerId
        guard let boundId else { return BindingPlan(binding: nil, configModelEnv: nil) }
        if !touched && !wantsModelKeys { return BindingPlan(binding: saved, configModelEnv: nil) }

        let providers = try await backend.listModelProviders()
        let provider = providers.first { $0.id == boundId }
        let binding: ProviderBindingArgs
        if touched {
            guard let provider else {
                throw OpError(message: String(localized: "The selected model provider no longer exists. Pick another one."))
            }
            binding = ProviderBindingArgs(
                providerId: boundId,
                protocol: provider.schema == .v2
                    ? ProviderBinding.effectiveProtocol(agentType, provider, stored: draft.modelProviderProtocol)?.wire
                    : draft.modelProviderProtocol,
                model: AgentConfig.bindingModel(agentType, draft, schema: provider.schema))
        } else {
            binding = saved!
        }
        guard wantsModelKeys else { return BindingPlan(binding: binding, configModelEnv: nil) }
        // The model the server writes for this binding: a V2 binding carries
        // it; a V1 server reads it off the bound provider (`model`) — never
        // "none" just because a V1 binding has no model field.
        let modelValue = provider?.schema == .v1 ? provider?.legacyModel : binding.model
        return BindingPlan(binding: binding,
                           configModelEnv: ProviderBinding.configModelEnv(agentType, raw: modelValue))
    }

    /// Build the `acp_update_agent_config` payload, applying the per-type save rules
    /// (codex → toml+auth; open_code → never-null "{}" + auth.json; merge agents →
    /// markRemovedKeysNull against the stored config; others → replace).
    private func makeConfigBody(_ agentType: AgentType, draft: AgentDraft, original: AcpAgentInfo) -> UpdateAgentConfigBody {
        var body = UpdateAgentConfigBody(agentType: agentType)
        switch agentType {
        case .codex:
            let normalized = JSONConfig.normalize(draft.configText)
            body.configJson = normalized.isEmpty ? nil : normalized
            // As the page holds it: `disable_response_storage` is no longer
            // forced in (or over a value the user wrote).
            body.codexConfigToml = draft.codexConfigTomlText
            body.codexAuthJson = draft.codexAuthJsonText
        case .openCode:
            let withNpm = AgentConfig.ensureOpenCodeProviderNpm(draft.configText)
            let normalized = JSONConfig.normalize(withNpm)
            body.configJson = normalized.isEmpty ? "{}" : normalized
            // Empty auth → "{}" (replace the file with an empty object) so cleared
            // provider secrets are actually removed, not left untouched by a null.
            body.opencodeAuthJson = draft.openCodeAuthJsonText.isEmpty ? "{}" : draft.openCodeAuthJsonText
        case .grok:
            // Grok has no config.json (leave configJson nil). The structured
            // controls always go; the raw toml only when the user edited it, so the
            // backend merges the controls onto FRESH on-disk config in the common
            // case (web `buildGrokSaveOptions`). `""` clears a control's key.
            body.grokStructured = GrokStructuredConfig(
                permissionMode: draft.grokPermissionMode.isEmpty ? nil : draft.grokPermissionMode,
                defaultReasoningEffort: draft.grokReasoningEffort.isEmpty ? nil : draft.grokReasoningEffort)
            if !draft.grokConfigTomlText.sameBytes(original.grokConfigToml ?? "") {
                body.grokConfigToml = draft.grokConfigTomlText
            }
        case .cursor:
            // Same split as Grok: Cursor has no config.json, the structured patch
            // always goes, and the raw cli-config.json only when the user edited it
            // — otherwise the backend merges the rules onto the FRESH on-disk file
            // instead of a snapshot the Cursor CLI's own `/config` UI may have
            // moved on from. `""` sandbox means "leave sandbox.mode alone"; the rule
            // lists are replaced wholesale, so an emptied list is sent as `[]`.
            body.cursorStructured = CursorStructuredConfig(
                sandboxMode: draft.cursorSandboxMode.isEmpty ? nil : draft.cursorSandboxMode,
                permissionsAllow: draft.cursorAllowRules.map { $0.trimmingCharacters(in: .whitespaces) }
                    .filter { !$0.isEmpty },
                permissionsDeny: draft.cursorDenyRules.map { $0.trimmingCharacters(in: .whitespaces) }
                    .filter { !$0.isEmpty })
            if !draft.cursorCliConfigText.sameBytes(original.cursorCliConfigJson ?? "") {
                body.cursorCliConfigJson = draft.cursorCliConfigText
            }
        default:
            var configForPersist = JSONConfig.normalize(draft.configText)
            if AgentConfig.usesMerge(agentType) {
                // Mark removed keys null against the STORED config so deletions (incl.
                // emptying the whole config) actually delete on disk — run it whenever
                // the original was non-empty, even if the edited config is now empty.
                let originalConfig = original.configJson.map { JSONConfig.parse($0).config } ?? [:]
                if !originalConfig.isEmpty {
                    let current = JSONConfig.parse(draft.configText).config
                    configForPersist = JSONConfig.serialize(
                        JSONConfig.markRemovedKeysNull(original: originalConfig, current: current))
                }
            }
            body.configJson = configForPersist.isEmpty ? nil : configForPersist
        }
        return body
    }

    /// Save Hermes via its dedicated endpoint, then reload so the caller can rebuild
    /// the draft from the fresh backend projection (structured + raw are two views
    /// of the same data — never trust the stale local draft after a save).
    func saveHermesConfig(_ body: UpdateHermesConfigBody) async throws {
        let prior = opTail
        let task = Task { @MainActor () -> String? in
            await prior.value
            guard let client = self.client else { return nil }
            do {
                try await client.updateHermesConfig(body)
                await self.loadBody()
                return nil
            } catch { return error.localizedDescription }
        }
        opTail = Task { @MainActor in _ = await task.value }
        if let message = await task.value { throw OpError(message: message) }
    }

    /// Save Kimi Code via its dedicated endpoint (apikey/login/raw), then reload so
    /// the gate-status banner + `configJson` projection reflect the fresh backend
    /// state. Serialized on `opTail` (like Hermes) so it can't race a toggle.
    /// `reasoning` is the panel's reasoning card; its untouched fields go out as
    /// they are on disk.
    func saveKimiCodeConfig(_ body: UpdateKimiCodeConfigBody, reasoning: KimiReasoningEdit? = nil) async throws {
        let prior = opTail
        let task = Task { @MainActor () -> String? in
            await prior.value
            guard let client = self.client else { return nil }
            do {
                // An `apikey` save rebuilds the managed model block, so it has to
                // carry every reasoning field the card didn't change. Read them
                // from the LIVE projection right before the write (not the
                // panel's snapshot), and before anything is written, so a failed
                // read aborts with nothing persisted instead of wiping them.
                var payload = body
                if body.mode == "apikey" {
                    let fresh = try await client.listAgents().first { $0.agentType == .kimiCode }
                    do {
                        payload = try kimiBodyForSave(body, reasoning: reasoning, freshConfigJson: fresh?.configJson)
                    } catch {
                        // The card's edit collides with a change made elsewhere.
                        // Nothing is written; reload so the card re-seeds from
                        // what is on disk now, or every retry would collide again.
                        await self.loadBody()
                        throw error
                    }
                }
                let affected = try await client.updateKimiCodeConfig(payload)
                self.surfaceAffected(affected)
                await self.loadBody()
                return nil
            } catch { return error.localizedDescription }
        }
        opTail = Task { @MainActor in _ = await task.value }
        if let message = await task.value { throw OpError(message: message) }
    }

    /// Install / upgrade / uninstall. Awaits the (blocking) server call, then
    /// reconciles version state. Serialized on `opTail`; per-agent reentrancy guard.
    /// `customVersion` is a validated free-text version (upgrade-with-override).
    @discardableResult
    func runInstall(_ agentType: AgentType, _ action: AgentInstallAction, customVersion: String? = nil) async -> Bool {
        guard client != nil, !installing.contains(agentType) else { return false }
        installing.insert(agentType)
        let prior = opTail
        let task = Task { @MainActor () -> Bool in
            await prior.value
            guard let client = self.client,
                  let agent = self.agents.first(where: { $0.agentType == agentType }) else { return false }
            let didClearCache = action.isUpgrade || customVersion != nil
            do {
                let taskId = UUID().uuidString
                var expected: String? = nil   // the version we expect detect to report
                switch action {
                case .downloadBinary, .upgradeBinary:
                    if didClearCache { try await client.clearBinaryCache(agentType: agentType) }
                    try await client.downloadAgentBinary(agentType: agentType, taskId: taskId, version: customVersion)
                    expected = customVersion ?? agent.registryVersion
                case .installNpx, .upgradeNpx:
                    let installed = try await client.prepareNpxAgent(
                        agentType: agentType, registryVersion: agent.registryVersion,
                        taskId: taskId, cleanFirst: action == .upgradeNpx, version: customVersion)
                    expected = customVersion ?? (installed.isEmpty ? agent.registryVersion : installed)
                case .uninstallBinary, .uninstallNpx:
                    try await client.uninstallAgent(agentType: agentType, taskId: taskId)
                case .customInstall:
                    return false   // resolved by the caller to upgrade* + customVersion
                }
                await self.reconcileAfterInstall(agentType, uninstall: action.isUninstall, expected: expected)
                self.toast = action.isUninstall ? "Removed \(agent.name)." : "\(agent.name) is ready."
                return true
            } catch {
                // A failed upgrade/custom-install may have cleared a working binary —
                // re-detect so the UI doesn't show a phantom installed version.
                if didClearCache { await self.reconcileAfterInstall(agentType, uninstall: false, expected: nil) }
                self.refreshError = error.localizedDescription
                return false
            }
        }
        opTail = Task { @MainActor in _ = await task.value }
        let ok = await task.value
        installing.remove(agentType)
        return ok
    }

    // MARK: - System agents (the vendor's own updater)

    /// Upgrade a `system` agent through its own updater
    /// (`acp_update_system_agent`), streaming its log from the event socket
    /// into `systemUpdates[agentType]` — subscribed before the request goes
    /// out, filtered by this run's task id. The outcome stays until dismissed.
    /// Serialized with the other agent writes; one run per agent at a time.
    @discardableResult
    func runSystemUpdate(_ agentType: AgentType) async -> Bool {
        guard let updater = systemUpdater, !installing.contains(agentType) else { return false }
        let snapshot = capabilities?.snapshot()
        let taskId = UUID().uuidString.lowercased()
        let previous = agent(agentType)?.installedVersion
        installing.insert(agentType)
        systemUpdates[agentType] = SystemUpdateProgress(taskId: taskId, snapshot: snapshot)

        let stream = events?.events([ServerChannel.agentInstall], buffer: 256)
        let listener = Task { @MainActor [weak self] in
            guard let stream else { return }
            for await event in stream {
                guard case .message(_, let payload) = event, let frame = AgentInstallEvent(payload),
                      self?.systemUpdates[agentType]?.taskId == frame.taskId else { continue }
                self?.systemUpdates[agentType]?.apply(frame)
            }
        }

        let prior = opTail
        let task = Task { @MainActor () -> Result<String?, OpError> in
            await prior.value
            do {
                // Decided against the server shown when the button was tapped.
                if let snapshot, let caps = self.capabilities { try caps.verify(snapshot) }
                return .success(try await updater(agentType, taskId))
            } catch {
                return .failure(OpError(message: error.localizedDescription))
            }
        }
        opTail = Task { @MainActor in _ = await task.value }
        let result = await task.value
        // Let frames already delivered land before the listener stops.
        await Task.yield()
        listener.cancel()

        let ok: Bool
        if systemUpdates[agentType]?.taskId == taskId {
            switch result {
            case .success(let version):
                systemUpdates[agentType]?.state = .succeeded(version: version, previous: previous)
                ok = true
            case .failure(let error):
                systemUpdates[agentType]?.state = .failed(error.message)
                ok = false
            }
        } else {
            ok = false
        }
        await load()
        installing.remove(agentType)
        return ok
    }

    /// Put away a finished system update's outcome.
    func dismissSystemUpdate(_ agentType: AgentType) {
        guard systemUpdates[agentType]?.isRunning == false else { return }
        systemUpdates[agentType] = nil
    }

    // MARK: - Antigravity and DeepSeek panels

    /// Throws unless a write decided on a panel loaded under `ticket` may go
    /// out now (see `ServerCapabilities.verify(_:for:endpoint:)`). No ticket
    /// = no capabilities to check against (tests).
    private func checkTicket(_ ticket: ServerCapabilities.ReadingTicket?, _ features: [ServerFeature]) throws {
        guard let ticket else { return }
        guard let caps = capabilities else { throw CapabilityGateError.versionUnknown }
        try caps.verify(ticket, for: features, endpoint: backend?.serverEndpoint)
    }

    /// Save the Antigravity panel (codeg ≥ 0.50.0): one `acp_update_agent_env`
    /// over the row as re-read now, planned by `planAntigravity`. Verified
    /// against the panel's reading before the first request and again right
    /// before the write.
    func saveAntigravity(_ save: AntigravitySave, ticket: ServerCapabilities.ReadingTicket?,
                         approved: Set<PanelConflict> = []) async -> SaveOutcome {
        var features: [ServerFeature] = [.antigravityPanel]
        if case .provider = save.binding { features.append(.antigravityProviderBinding) }
        return await serializedSave(.antigravity, ticket: ticket, features: features) { latest, backend in
            try await Self.planAntigravity(save, latest: latest, approved: approved, backend: backend)
        }
    }

    /// Save the DeepSeek panel's key / endpoint / binding: one
    /// `acp_update_agent_env` over the row as re-read now (see `planDeepSeek`).
    func saveDeepSeek(_ save: DeepSeekSave, ticket: ServerCapabilities.ReadingTicket?,
                      approved: Set<PanelConflict> = []) async -> SaveOutcome {
        await serializedSave(.deepSeek, ticket: ticket, features: []) { latest, backend in
            try await Self.planDeepSeek(save, latest: latest, approved: approved, backend: backend)
        }
    }

    /// An env write a panel planned against the latest row, serialized with
    /// every other agent write (the enable switches included) on `opTail`, so
    /// no re-read + write can interleave with another's.
    private func serializedSave(
        _ agentType: AgentType, ticket: ServerCapabilities.ReadingTicket?, features: [ServerFeature],
        plan: @escaping @MainActor (AcpAgentInfo, AgentSettingsBackend) async throws -> PanelPlan
    ) async -> SaveOutcome {
        let prior = opTail
        let task = Task { @MainActor () -> SaveOutcome in
            await prior.value
            guard let backend = self.backend else { return .failed(String(localized: "No server selected.")) }
            do {
                try self.checkTicket(ticket, features)
                let latest = try await self.latestRow(agentType, backend)
                let write: PanelWrite
                switch try await plan(latest, backend) {
                case .write(let planned): write = planned
                case .conflicts(let found): return .changedElsewhere(found)
                }
                try self.checkTicket(ticket, features)
                let affected = try await backend.updateAgentEnv(UpdateAgentEnvBody(
                    agentType: agentType, enabled: latest.enabled, env: write.env, binding: write.binding))
                self.surfaceAffected(affected)
                await self.loadBody()
                return .saved
            } catch {
                return .failed(error.localizedDescription)
            }
        }
        opTail = Task { @MainActor in _ = await task.value }
        return await task.value
    }

    /// What a panel save writes: the env and the binding triple.
    struct PanelWrite: Equatable, Sendable {
        let env: [String: String]
        let binding: ProviderBindingArgs?
    }

    /// A panel save decided against the latest row.
    enum PanelPlan: Equatable, Sendable {
        case write(PanelWrite)
        /// Edits that would overwrite changes made elsewhere and aren't
        /// approved yet — every one of them, so a single prompt lists all.
        case conflicts(Set<PanelConflict>)
    }

    /// The pieces a save edited here would overwrite, unapproved: `found`
    /// minus `approved`, or nil when there's nothing left to ask about.
    private static func unapproved(_ found: Set<PanelConflict>, _ approved: Set<PanelConflict>) -> PanelPlan? {
        let open = found.subtracting(approved)
        return open.isEmpty ? nil : .conflicts(open)
    }

    /// Decide an Antigravity save against `latest` (the row re-read for it).
    /// - The switches: each one the user flipped, the rest as the server has
    ///   them now.
    /// - The Google sign-in block (method and credentials) is one unit: left
    ///   alone → the server's now; edited → the user's whole block. A save
    ///   that leaves it active (nothing bound) must be complete for its method.
    /// - Binding untouched: the row's binding as it is now; bound → the
    ///   Google block and the gateway keys stay as stored.
    /// - Back to Google (or Google fields edited) / a provider picked.
    ///   Unbinding drops the gateway keys; binding reads the providers NOW —
    ///   the format is the one picked while the provider still serves it,
    ///   else its first one Antigravity talks — and a new provider or format
    ///   writes its endpoint and drops the stored key.
    /// - The levels: the user's edited rows, else the rows `latest` stores
    ///   for that provider, else its models.
    /// Conflicts — all found, listed together, written only once all are
    /// `approved`: the binding edited here and changed elsewhere; the Google
    /// block edited here and changed elsewhere, when the save makes it active.
    static func planAntigravity(_ save: AntigravitySave, latest: AcpAgentInfo, approved: Set<PanelConflict>,
                                backend: AgentSettingsBackend) async throws -> PanelPlan {
        let latestEnv = latest.env ?? [:]
        let latestValues = AntigravityFormValues(env: latestEnv)
        var values = AntigravityFormValues.merged(opened: save.opened, draft: save.draft, latest: latestValues)
        let googleEdited = save.draft.googleDiffers(from: save.opened)
        if googleEdited { values.takeGoogle(from: save.draft) }
        let saved = latest.savedBinding

        var found = Set<PanelConflict>()
        if save.binding != .untouched, saved != save.bindingOrigin { found.insert(.binding) }
        let googleActive: Bool
        switch save.binding {
        case .untouched: googleActive = saved == nil
        case .google: googleActive = true
        case .provider: googleActive = false
        }
        if googleActive, googleEdited, latestValues.googleDiffers(from: save.opened) { found.insert(.googleSignIn) }
        if let stop = unapproved(found, approved) { return stop }
        if googleActive, let reason = AntigravityConfig.incompleteReason(values) {
            throw OpError(message: reason.message)
        }

        switch save.binding {
        case .untouched:
            if saved != nil {
                return .write(PanelWrite(env: AntigravityConfig.buildEnv(latestEnv, values, gateway: .bound(rewriteUrl: nil)),
                                         binding: saved))
            }
            return .write(PanelWrite(env: AntigravityConfig.buildEnv(latestEnv, values, gateway: .keep), binding: nil))
        case .google:
            return .write(PanelWrite(env: AntigravityConfig.buildEnv(latestEnv, values, gateway: saved != nil ? .clear : .keep),
                                     binding: nil))
        case .provider(let id, let choice, let levels):
            let providers = try await backend.listModelProviders()
            guard let provider = providers.first(where: { $0.id == id }), provider.schema == .v2 else {
                throw OpError(message: String(localized: "The selected model provider no longer exists. Pick another one."))
            }
            guard let proto = ProviderBinding.effectiveProtocol(.antigravity, provider, stored: choice),
                  let url = ProviderBinding.endpointUrl(provider, proto) else {
                throw OpError(message: String(localized: "The bound provider no longer serves a format this agent speaks. Pick another provider."))
            }
            let sameBinding = saved?.providerId == id && saved?.protocol == proto.wire
            var env = AntigravityConfig.buildEnv(latestEnv, values, gateway: .bound(rewriteUrl: sameBinding ? nil : url))
            let shown = levels.map { (rows: $0, owned: true) }
                ?? AntigravityLevels.rowsFor(boundProviderId: latest.modelProviderId,
                                             bindingModel: latest.modelProviderModel, provider: provider)
            let value = AntigravityLevels.bindingModel(env: env, rows: shown.rows, owned: shown.owned,
                                                       movingProvider: id != latest.modelProviderId)
            if value.dropDefault { env.removeValue(forKey: AntigravityEnvKeys.defaultModel) }
            return .write(PanelWrite(env: env, binding: ProviderBindingArgs(providerId: id, protocol: proto.wire, model: value.model)))
        }
    }

    /// Decide a DeepSeek save against `latest`.
    /// - Untouched: the row as re-read — its binding, key and endpoint as
    ///   they are now (minus a URL left in `DEEPSEEK_ACP_PROVIDER`), whatever
    ///   the panel showed; nothing of the phone's is written.
    /// - Custom: the phone's key + endpoint pair, as one unit — unbinding
    ///   writes only what was typed (a bound row's pair is the provider's
    ///   copy, shown blank).
    /// - A provider: its Anthropic Messages endpoint (checked as a typed one
    ///   is), only for a bridge that talks it by the row re-read NOW; a new
    ///   provider writes that endpoint and drops the stored key (the launch
    ///   resolves the provider's own); the model is the raw env's
    ///   `DEEPSEEK_ACP_MODEL`.
    /// Conflicts — all found, listed together, written only once all are
    /// `approved`: the binding edited here and changed elsewhere; the pair
    /// a Custom save over a pair the row shows now (blank while bound) that
    /// differs from the one the panel showed — typed here or not.
    static func planDeepSeek(_ save: DeepSeekSave, latest: AcpAgentInfo, approved: Set<PanelConflict>,
                             backend: AgentSettingsBackend) async throws -> PanelPlan {
        let latestEnv = latest.env ?? [:]
        let saved = latest.savedBinding
        if save.binding == .untouched {
            return .write(PanelWrite(env: DeepSeekConfig.dropLegacyProvider(latestEnv), binding: saved))
        }

        var found = Set<PanelConflict>()
        if saved != save.bindingOrigin { found.insert(.binding) }
        if case .custom = save.binding {
            // Custom writes the phone's pair over whatever is stored — even
            // a blank one: a pair changed since the panel opened is asked
            // about, whether or not anything was typed.
            let now = DeepSeekConfig.shownPair(latest)
            if !now.key.sameBytes(save.openedApiKey) || !now.url.sameBytes(save.openedBaseUrl) {
                found.insert(.deepSeekCredentials)
            }
        }
        if let stop = unapproved(found, approved) { return stop }

        switch save.binding {
        case .untouched:
            preconditionFailure("handled above")
        case .custom:
            guard DeepSeekConfig.isValidBaseUrl(save.draftBaseUrl) else { throw OpError(message: DeepSeekSave.invalidUrlMessage) }
            return .write(PanelWrite(env: DeepSeekConfig.buildEnv(latestEnv, apiKey: save.draftApiKey, baseUrl: save.draftBaseUrl),
                                     binding: nil))
        case .provider(let id):
            guard DeepSeekConfig.speaksAnthropicMessages(DeepSeekConfig.agentVersion(latest)) else {
                throw OpError(message: DeepSeekSave.oldAdapterMessage)
            }
            let providers = try await backend.listModelProviders()
            guard let provider = providers.first(where: { $0.id == id }), provider.schema == .v2 else {
                throw OpError(message: String(localized: "The selected model provider no longer exists. Pick another one."))
            }
            guard let url = ProviderBinding.endpointUrl(provider, DeepSeekConfig.providerProtocol) else {
                throw OpError(message: String(localized: "The bound provider no longer serves a format this agent speaks. Pick another provider."))
            }
            guard DeepSeekConfig.isValidBaseUrl(url) else { throw OpError(message: DeepSeekSave.invalidUrlMessage) }
            let wire = DeepSeekConfig.providerProtocol.wire
            var env = DeepSeekConfig.dropLegacyProvider(latestEnv)
            if !(saved?.providerId == id && saved?.protocol == wire) {
                env[DeepSeekEnvKeys.baseUrl] = DeepSeekConfig.stripTrailingSlashes(url.trimmingCharacters(in: .whitespacesAndNewlines))
                env.removeValue(forKey: DeepSeekEnvKeys.apiKey)
            }
            let model = latestEnv[DeepSeekEnvKeys.model]?.trimmingCharacters(in: .whitespacesAndNewlines)
            return .write(PanelWrite(env: env, binding: ProviderBindingArgs(
                providerId: id, protocol: wire, model: (model?.isEmpty ?? true) ? nil : model)))
        }
    }

    /// Install the `uv` runtime (the `install_uv` preflight fix for uvx agents).
    @discardableResult
    func runUvInstall(_ agentType: AgentType) async -> Bool {
        guard client != nil, !installing.contains(agentType) else { return false }
        installing.insert(agentType)
        let prior = opTail
        let task = Task { @MainActor () -> Bool in
            await prior.value
            guard let client = self.client else { return false }
            do {
                try await client.installUvTool(taskId: UUID().uuidString)
                await self.reconcileAfterInstall(agentType, uninstall: false, expected: nil)
                self.toast = "uv runtime installed."
                return true
            } catch {
                self.refreshError = error.localizedDescription
                return false
            }
        }
        opTail = Task { @MainActor in _ = await task.value }
        let ok = await task.value
        installing.remove(agentType)
        return ok
    }

    /// After an install resolves, confirm the end-state. The server call already
    /// blocks until done, so the first detect normally returns the final version
    /// and we break immediately; the bounded poll only matters if a handler ever
    /// returns early. Then reload the list so the version row reflects reality.
    private func reconcileAfterInstall(_ agentType: AgentType, uninstall: Bool, expected: String?) async {
        guard let client = self.client else { return }
        for attempt in 0..<8 {
            let version: String? = (try? await client.detectAgentLocalVersion(agentType: agentType)) ?? nil
            let reached: Bool
            if uninstall {
                reached = version == nil || version?.isEmpty == true
            } else if let expected, AgentVersion.hasComparable(expected) {
                // Wait for the SPECIFIC version (an upgrade's first read can return the
                // old version before the install lands).
                reached = AgentVersion.hasComparable(version) && AgentVersion.compare(version ?? "", expected) == 0
            } else {
                reached = version != nil && version?.isEmpty == false
            }
            if reached { break }
            if attempt < 7 { try? await Task.sleep(for: .seconds(1.5)) }
        }
        await self.loadBody()
    }

    /// Outcome of an instant enable/disable, so a caller with its own optimistic
    /// state (the detail toggle) can tell a real success from a no-op (a write was
    /// already in flight, or the agent vanished) and revert if nothing happened.
    enum ToggleOutcome: Sendable {
        case applied
        case noChange
        case failed(String)
    }

    /// Instant enable/disable (the list row + detail toggle). Flips just `enabled`
    /// while preserving the agent's *persisted* env + provider (so a quick toggle
    /// never commits an unsaved env draft). Runs inside the serial chain, so the
    /// optimistic write + reconcile happen atomically relative to any `load()` or
    /// Save — no stale snapshot or env clobber. Reconciles by id (never a captured
    /// index). Mirrors the web's instant enable switch.
    func setEnabled(_ agent: AcpAgentInfo, _ enabled: Bool) async -> ToggleOutcome {
        guard backend != nil else { return .failed("No server selected.") }
        // Reentrancy guard (the toggle is also disabled in-flight in the UI).
        guard !togglingEnabled.contains(agent.agentType),
              agents.contains(where: { $0.id == agent.id }) else { return .noChange }
        togglingEnabled.insert(agent.agentType)
        let prior = opTail
        let task = Task { @MainActor () -> ToggleOutcome in
            await prior.value
            guard let backend = self.backend,
                  let index = self.agents.firstIndex(where: { $0.id == agent.id }) else { return .noChange }
            var previous = self.agents[index].enabled
            self.agents[index].enabled = enabled   // optimistic, at this slot in the chain
            do {
                // Re-read the row from the server right before the write and send
                // ITS env and binding triple (plan §3.6): a row from this page's
                // last load — or a detail's snapshot — may predate a binding the
                // desktop just saved, and a codeg ≥ 0.50.1 server overwrites the
                // binding from whatever this request carries. Only `enabled` flips.
                let latest = try await self.latestRow(agent.agentType, backend)
                previous = latest.enabled
                if let now = self.agents.firstIndex(where: { $0.id == agent.id }) { self.agents[now].enabled = enabled }
                let affected = try await backend.updateAgentEnv(Self.toggleBody(latest: latest, enabled: enabled))
                self.surfaceAffected(affected)
                if let now = self.agents.firstIndex(where: { $0.id == agent.id }) { self.agents[now].enabled = enabled }
                return .applied
            } catch {
                if let now = self.agents.firstIndex(where: { $0.id == agent.id }) { self.agents[now].enabled = previous }
                self.toggleFailure = ToggleFailure(agentType: agent.agentType, message: error.localizedDescription)
                return .failed(error.localizedDescription)
            }
        }
        opTail = Task { @MainActor in _ = await task.value }
        let outcome = await task.value
        togglingEnabled.remove(agent.agentType)
        return outcome
    }

    private func surfaceAffected(_ n: Int) {
        if n > 0 { toast = "\(n) running session\(n == 1 ? "" : "s") will use the new config after restart." }
    }

    func clearCache(_ agent: AcpAgentInfo) async {
        guard let client else { return }
        do {
            try await client.clearBinaryCache(agentType: agent.agentType)
            toast = "Cleared \(agent.name)'s binary cache."
        } catch {
            refreshError = error.localizedDescription
        }
    }

    // MARK: - Reorder (coalescing serial sender, like Quick Messages)

    private var reorderInFlight = false
    private var pendingOrder: [AgentType]?

    func move(from source: IndexSet, to destination: Int) {
        agents.move(fromOffsets: source, toOffset: destination)
        pendingOrder = agents.map(\.agentType)
        Task { await drainReorder() }
    }

    private func drainReorder() async {
        guard !reorderInFlight, let client else { return }
        reorderInFlight = true
        defer { reorderInFlight = false }
        while let order = pendingOrder {
            pendingOrder = nil
            do { try await client.reorderAgents(order) }
            catch {
                refreshError = error.localizedDescription
                await load()
                return
            }
        }
    }
}

// MARK: - Panel saves

/// What an Antigravity panel save asks for: the form as the panel opened
/// (from the row then) and as it is now — only the fields that differ are
/// the user's — and the binding.
struct AntigravitySave: Sendable, Equatable {
    var opened: AntigravityFormValues
    var draft: AntigravityFormValues
    /// The binding the panel opened with (to tell a change made elsewhere).
    var bindingOrigin: ProviderBindingArgs?
    var binding: Binding

    /// The save a panel's state asks for. Only the active mode's fields are
    /// the user's: with a provider picked, Google fields edited and then
    /// left behind go out as opened (the switches always count).
    static func make(toProvider: Bool, opened: AntigravityFormValues, typed: AntigravityFormValues,
                     bindingOrigin: ProviderBindingArgs?, binding: Binding) -> AntigravitySave {
        var draft = typed
        if toProvider { draft.takeGoogle(from: opened) }
        return AntigravitySave(opened: opened, draft: draft, bindingOrigin: bindingOrigin, binding: binding)
    }

    enum Binding: Sendable, Equatable {
        /// Nothing about the source edited: the row's binding as it is now.
        case untouched
        /// Google: unbind, or stay unbound with the Google fields edited.
        case google
        /// Bind this provider in the picked format (nil = the stored one /
        /// the first served). `levels` = the user's edited rows; nil = not
        /// edited (the stored rows, else the provider's models).
        case provider(id: Int, protocolChoice: String?, levels: [AntigravityModelLevels]?)
    }

    /// The binding edit a panel's state makes:
    /// - Google: untouched while nothing was bound and no Google field
    ///   changed; else `.google` (unbinding, or Google edits that a binding
    ///   made elsewhere meanwhile must not silently swallow).
    /// - A provider: untouched while it is the one opened with, in the same
    ///   stored format, with the levels left alone — and that format still
    ///   served (`staleFormat`); else bind it in the format it would talk now.
    static func bindingEdit(toProvider: Bool, openedBinding: ProviderBindingArgs?, provider: ModelProviderInfo?,
                            protocolChoice: String?, levels: [AntigravityModelLevels]?,
                            googleChanged: Bool) -> Binding {
        guard toProvider else {
            return openedBinding == nil && !googleChanged ? .untouched : .google
        }
        guard let provider else { return .untouched }
        let effective = ProviderBinding.effectiveProtocol(.antigravity, provider, stored: protocolChoice)
        if openedBinding?.providerId == provider.id, protocolChoice == openedBinding?.protocol, levels == nil,
           !staleFormat(openedBinding: openedBinding, provider: provider) {
            return .untouched
        }
        return .provider(id: provider.id, protocolChoice: effective?.wire ?? protocolChoice, levels: levels)
    }

    /// The binding opened with stores a format its provider no longer serves
    /// (while it serves another Antigravity talks).
    static func staleFormat(openedBinding: ProviderBindingArgs?, provider: ModelProviderInfo?) -> Bool {
        guard let openedBinding, let provider, provider.id == openedBinding.providerId,
              let effective = ProviderBinding.effectiveProtocol(.antigravity, provider, stored: openedBinding.protocol)
        else { return false }
        return effective.wire != openedBinding.protocol
    }
}

/// What a DeepSeek panel save asks for.
struct DeepSeekSave: Sendable, Equatable {
    /// The key and endpoint the panel opened with (blank while bound — see
    /// `DeepSeekConfig.shownPair`), and as they are now.
    var openedApiKey: String
    var openedBaseUrl: String
    var draftApiKey: String
    var draftBaseUrl: String
    var bindingOrigin: ProviderBindingArgs?
    var binding: Binding

    /// The save a panel's state asks for. Only the active mode's fields are
    /// the user's: with a provider picked, a key or endpoint typed and then
    /// left behind goes out as opened.
    static func make(toProvider: Bool, opened: (key: String, url: String), typed: (key: String, url: String),
                     bindingOrigin: ProviderBindingArgs?, binding: Binding) -> DeepSeekSave {
        let draft = toProvider ? opened : typed
        return DeepSeekSave(openedApiKey: opened.key, openedBaseUrl: opened.url, draftApiKey: draft.key,
                            draftBaseUrl: draft.url, bindingOrigin: bindingOrigin, binding: binding)
    }

    enum Binding: Sendable, Equatable {
        case untouched
        /// The typed key and endpoint (unbinds a provider).
        case custom
        /// This provider's Anthropic Messages endpoint.
        case provider(id: Int)
    }

    static var oldAdapterMessage: String {
        String(localized: "This deepseek-acp release speaks OpenAI Chat Completions, not a provider's Anthropic Messages endpoint. Upgrade it to 0.10.0 or later to bind a model provider.")
    }

    static var invalidUrlMessage: String {
        String(localized: "Enter a full http(s) URL with no query string, for example https://api.deepseek.com/anthropic")
    }
}

/// An enable switch the server refused. `staleBinding`: it refused the
/// binding the row stores — a format its provider no longer serves (plan
/// U4). The switch doesn't retry with another format (that would quietly
/// move Antigravity to another one); the user re-saves from the agent's
/// page, which shows the format the binding would talk now.
struct ToggleFailure: Equatable, Sendable {
    let agentType: AgentType
    let message: String

    var staleBinding: Bool { Self.isStaleBinding(message) }

    /// The server's words for a stored format it can't use
    /// (`acp_update_agent_env`: "model provider 7 has no gemini endpoint",
    /// "… cannot talk openai_chat to model provider 7").
    static func isStaleBinding(_ message: String) -> Bool {
        message.range(of: #"model provider \d+ has no \S+ endpoint"#, options: .regularExpression) != nil
            || message.range(of: #"cannot talk \S+ to model provider \d+"#, options: .regularExpression) != nil
    }
}

/// A piece of a panel save that was edited here and changed elsewhere since
/// the panel opened — listed together in one prompt.
enum PanelConflict: String, Hashable, Sendable, CaseIterable, Comparable {
    /// The model-provider binding.
    case binding
    /// Antigravity's Google sign-in block (method and credentials).
    case googleSignIn
    /// DeepSeek's API key and endpoint.
    case deepSeekCredentials

    var label: String {
        switch self {
        case .binding: String(localized: "The model provider binding")
        case .googleSignIn: String(localized: "The Google sign-in settings")
        case .deepSeekCredentials: String(localized: "The endpoint and API key")
        }
    }

    static func < (lhs: Self, rhs: Self) -> Bool {
        allCases.firstIndex(of: lhs)! < allCases.firstIndex(of: rhs)!
    }

    /// The prompt's text for `conflicts`, one per line.
    static func summary(_ conflicts: Set<PanelConflict>) -> String {
        conflicts.sorted().map { "• \($0.label)" }.joined(separator: "\n")
    }
}
