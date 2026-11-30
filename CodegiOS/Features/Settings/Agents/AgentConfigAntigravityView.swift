import SwiftUI
import UIKit

/// The Antigravity panel (codeg ≥ 0.50.0, `agy acp`), self-contained like Kimi
/// and Pi: its own Save, its own browser-free sign-in and sign-out. Port of
/// the desktop's `AntigravityConfigPanel`.
///
/// - Model source: Google (sign-in or a Google key), or — on codeg ≥ 0.50.1 —
///   a model provider's OpenAI Chat or Gemini endpoint, with the format
///   picker when the provider serves both, and per-model reasoning levels.
/// - Authentication method and its credentials; Turbo; sandbox; telemetry.
///
/// The panel belongs to the server reading it opened under (`ticket`): the
/// parent rebuilds it when the selected server's identity or version changes,
/// every write is verified against that reading right before it goes out,
/// and a save writes only what was changed here over the row as the server
/// has it then.
struct AntigravityConfigSection: View {
    let model: AgentsSettingsModel
    /// The live row.
    let agent: AcpAgentInfo
    let client: CodegClient?
    /// The providers Antigravity can bind (by the formats they serve).
    let providers: [ModelProviderInfo]

    @Environment(ServerCapabilities.self) private var capabilities: ServerCapabilities?
    @Environment(\.openURL) private var openURL

    enum Source: Hashable { case google, provider }

    /// The provider's level rows the user edited (for that provider only).
    private struct LevelEdit: Equatable {
        let providerId: Int
        var rows: [AntigravityModelLevels]
    }

    struct Banner: Equatable { let text: String; let isError: Bool }

    // What the panel opened with (re-seeded after a save, or when the row
    // changes under an untouched form).
    @State private var opened: AntigravityFormValues
    @State private var openedBinding: ProviderBindingArgs?
    @State private var ticket: ServerCapabilities.ReadingTicket?

    // The form.
    @State private var values: AntigravityFormValues
    @State private var source: Source
    @State private var providerId: Int?
    @State private var protocolChoice: String?
    @State private var levelEdit: LevelEdit?
    @State private var typedModels = ""
    @State private var fetchedModels: [String] = []
    @State private var fetchingModels = false

    @State private var saving = false
    @State private var banner: Banner?
    /// What the last save found changed elsewhere, still to approve.
    @State private var conflicts: Set<PanelConflict> = []
    /// What the user already approved overwriting in this round of saves.
    @State private var approved: Set<PanelConflict> = []
    @State private var confirmSignOut = false
    @State private var login: AntigravityLoginModel

    init(model: AgentsSettingsModel, agent: AcpAgentInfo, client: CodegClient?, providers: [ModelProviderInfo]) {
        self.model = model
        self.agent = agent
        self.client = client
        self.providers = providers
        let values = AntigravityFormValues(env: agent.env ?? [:])
        _opened = State(initialValue: values)
        _values = State(initialValue: values)
        _openedBinding = State(initialValue: agent.savedBinding)
        _source = State(initialValue: agent.modelProviderId != nil ? .provider : .google)
        _providerId = State(initialValue: agent.modelProviderId)
        _protocolChoice = State(initialValue: agent.modelProviderProtocol)
        _login = State(initialValue: AntigravityLoginModel(backend: client, capabilities: nil))
    }

    // MARK: Derived

    private var bindingShown: Bool {
        (capabilities?.shows(.antigravityProviderBinding) ?? false)
            && (!providers.isEmpty || agent.modelProviderId != nil)
    }

    /// The provider shown: the chosen one; with none chosen yet, the first.
    private var selectedProvider: ModelProviderInfo? {
        if let providerId { return providers.first { $0.id == providerId } }
        return source == .provider ? providers.first : nil
    }

    private var protocols: [ProviderProtocol] {
        selectedProvider.map { ProviderBinding.sharedProtocols(.antigravity, $0) } ?? []
    }

    private var effectiveProtocol: ProviderProtocol? {
        ProviderBinding.effectiveProtocol(.antigravity, selectedProvider, stored: protocolChoice)
    }

    private var levelRows: [AntigravityModelLevels] {
        guard let provider = selectedProvider else { return [] }
        if let levelEdit, levelEdit.providerId == provider.id { return levelEdit.rows }
        return AntigravityLevels.rowsFor(boundProviderId: agent.modelProviderId,
                                         bindingModel: agent.modelProviderModel, provider: provider).rows
    }

    /// What the save does to the binding (see `AntigravitySave.Binding`).
    private var bindingEdit: AntigravitySave.Binding {
        let provider = selectedProvider
        return AntigravitySave.bindingEdit(
            toProvider: source == .provider, openedBinding: openedBinding, provider: provider,
            protocolChoice: protocolChoice,
            levels: provider.flatMap { p in levelEdit?.providerId == p.id ? levelEdit?.rows : nil },
            googleChanged: values.googleDiffers(from: opened))
    }

    /// The stored format is one the bound provider no longer serves (U4 —
    /// the list's enable switch then fails): the panel shows the format the
    /// binding would talk now, and a save writes that one.
    private var staleFormat: Bool {
        AntigravitySave.staleFormat(openedBinding: openedBinding, provider: selectedProvider) && bindingShown
    }

    private var dirty: Bool { values != opened || bindingEdit != .untouched }

    private var incomplete: AntigravityIncomplete? {
        source == .google ? AntigravityConfig.incompleteReason(values) : nil
    }

    /// Writes wait for a confirmed version (a re-check in flight, or none yet).
    private var writesReady: Bool { capabilities?.state(.antigravityPanel) == .supported }

    private var saveBlocked: Bool {
        if saving || !writesReady || incomplete != nil { return true }
        if source == .provider, bindingEdit != .untouched, selectedProvider == nil || effectiveProtocol == nil { return true }
        return false
    }

    /// The stored row signs in with a different setup than the form shows:
    /// the server's sign-in uses what is stored, so it must be saved first.
    private var signInNeedsSave: Bool {
        let stored = agent.env ?? [:]
        return AntigravityConfig.inferMethod(stored) != values.method || agent.modelProviderId != nil
    }

    private var divider: some View { Divider().overlay(Theme.hairline) }

    // MARK: Body

    var body: some View {
        VStack(spacing: 16) {
            if let capabilities { ServerVersionNotice(capabilities: capabilities, scope: .all) }
            sourceCard
            if source == .provider, bindingShown, selectedProvider != nil { levelsCard }
            permissionsCard
            telemetryCard
            saveRow
            if let banner { resultBanner(banner) }
        }
        .task {
            if ticket == nil { ticket = capabilities?.ticket() }
            login.capabilities = capabilities
        }
        .task(id: login.pending?.start.handle) {
            // Count the link down; back to the start once it runs out.
            while login.pending != nil, !Task.isCancelled {
                if login.expireIfNeeded() { break }
                try? await Task.sleep(for: .seconds(1))
            }
        }
        .task(id: banner) {
            guard banner != nil else { return }
            try? await Task.sleep(for: .seconds(5))
            if !Task.isCancelled { banner = nil }
        }
        // The panel or the method going away gives up a pending sign-in.
        .onDisappear { login.abandon() }
        .onChange(of: values.method) { _, _ in login.abandon() }
        .onChange(of: source) { _, _ in login.abandon() }
        .onChange(of: agent) { _, row in
            // The stored row changed under an untouched form: show it.
            if !dirty, !saving { reseed(row) }
        }
        .confirmationDialog("Sign out of Antigravity?", isPresented: $confirmSignOut, titleVisibility: .visible) {
            Button("Sign Out", role: .destructive) { Task { await login.signOut() } }
            Button("Cancel", role: .cancel) {}
        } message: {
            Text("This ends running Antigravity sessions.")
        }
        .closesOnServerIdentityChange($confirmSignOut)
        .panelConflictPrompt($conflicts, overwrite: {
            approved.formUnion(conflicts)
            save(approved: approved)
        }, loadTheirs: { if let row = model.agent(.antigravity) { reseed(row) } })
    }

    private func reseed(_ row: AcpAgentInfo) {
        let next = AntigravityFormValues(env: row.env ?? [:])
        opened = next
        values = next
        openedBinding = row.savedBinding
        source = row.modelProviderId != nil ? .provider : .google
        providerId = row.modelProviderId
        protocolChoice = row.modelProviderProtocol
        levelEdit = nil
    }

    // MARK: Source + Google

    private var sourceCard: some View {
        EditorSection(title: "Configuration") {
            if bindingShown {
                FieldRow(label: "Model source") {
                    SelectField(selection: $source, options: [
                        SelectOption(value: Source.google, label: "Google sign-in or Google API key"),
                        SelectOption(value: Source.provider, label: "Model Provider"),
                    ])
                }
                .disabled(saving)
                divider
            }
            if source == .provider {
                providerRows
            } else {
                googleRows
            }
        }
    }

    @ViewBuilder
    private var providerRows: some View {
        if !bindingShown {
            // A binding this build can't edit on this server: kept as it is.
            hint("Models come from a model provider; the Google settings are kept but not used. Change the binding in the desktop app.")
        } else if providers.isEmpty {
            hint("No model provider serves a message format this agent speaks. Add one in Model Providers.")
        } else {
            FieldRow(label: "Provider") {
                SelectField(selection: Binding(get: { selectedProvider?.id }, set: { id in
                                                   providerId = id
                                                   protocolChoice = nil
                                               }),
                            options: [SelectOption(value: Int?.none, label: "Select…")]
                                + providers.map { SelectOption(value: Optional($0.id), label: $0.name) })
            }
            .disabled(saving)
            if let provider = selectedProvider {
                if protocols.count > 1 {
                    divider
                    FieldRow(label: "Message format") {
                        SelectField(selection: Binding(get: { effectiveProtocol?.wire ?? "" },
                                                       set: { protocolChoice = $0 }),
                                    options: protocols.map { SelectOption(value: $0.wire, label: $0.displayName) })
                    }
                    .disabled(saving)
                }
                if staleFormat, let effective = effectiveProtocol {
                    warning("The provider no longer serves the format this binding stores. Save to switch it to \(effective.displayName).")
                }
                divider
                readonly("Endpoint", ProviderBinding.endpointUrl(provider, effectiveProtocol) ?? "")
                divider
                readonly("Key", provider.apiKeyMasked)
                divider
                hint("Sessions send the model list and every turn to this provider's endpoint, with its key as a Bearer token. The Google authentication settings are kept and apply again when you switch back.")
                if effectiveProtocol == .gemini {
                    warning("In the Gemini format Antigravity sends a Vertex-style \"labels\" object and its key as a Bearer token; most Gemini-compatible gateways reject that. Use OpenAI Chat Completions unless the gateway is built for Antigravity.")
                }
            } else if providerId != nil {
                divider
                hint("The bound provider no longer serves a format this agent speaks. Pick another provider.")
            }
        }
    }

    @ViewBuilder
    private var googleRows: some View {
        FieldRow(label: "Authentication method") {
            SelectField(selection: $values.method, options: AntigravityAuthMethod.allCases.map {
                SelectOption(value: $0, label: Self.methodLabel($0))
            })
        }
        .disabled(saving)
        hint(Self.methodHint(values.method))
        switch values.method {
        case .geminiApiKey:
            divider
            FieldRow(label: "Gemini API key") { SecretField(placeholder: "AIza…", text: $values.geminiApiKey) }
        case .agentPlatform:
            divider
            FieldRow(label: "Google API key") { SecretField(placeholder: "AIza…", text: $values.googleApiKey) }
            hint("Optional. If set, project and location below are ignored; empty uses Application Default Credentials.")
            if values.googleApiKey.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty { projectRows }
        case .oauthBusiness:
            projectRows
        case .oauthPersonal:
            EmptyView()
        }
        if let incomplete {
            warningText(incomplete.message)
        }
        if values.method.supportsHeadlessSignIn {
            divider
            signInRows
        } else if values.method == .oauthBusiness {
            hint("Gemini Enterprise signs in when a session starts, in a browser on the server's machine.")
        }
        if values.method.usesBrowserSignIn {
            divider
            signOutRow
        }
        if let path = agent.configFilePath, !path.isEmpty {
            divider
            VStack(alignment: .leading, spacing: 4) {
                Text("Antigravity CLI's own settings file (read-only reference — codeg does not overwrite it).")
                    .font(.caption).foregroundStyle(Theme.textTertiary)
                    .fixedSize(horizontal: false, vertical: true)
                Text(verbatim: path).font(.mono(11)).foregroundStyle(Theme.textTertiary)
                    .lineLimit(1).truncationMode(.middle).textSelection(.enabled)
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(.horizontal, 16).padding(.vertical, 11)
        }
    }

    @ViewBuilder
    private var projectRows: some View {
        divider
        FieldRow(label: "GCP project") { TextField("my-project", text: $values.gcpProject).agentField() }
        divider
        FieldRow(label: "GCP location") { TextField("global", text: $values.gcpLocation).agentField() }
    }

    // MARK: Sign-in

    @ViewBuilder
    private var signInRows: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text("Sign in with a code").font(.subheadline.weight(.semibold)).foregroundStyle(Theme.textPrimary)
            Text("Antigravity CLI prints a Google sign-in link on the server and waits for the authorization code. Open the link on this phone or any device, approve access, then paste the authorization code (or the full address you land on) back here.")
                .font(.caption).foregroundStyle(Theme.textTertiary)
                .fixedSize(horizontal: false, vertical: true)
            if let pending = login.pending {
                pendingSignIn(pending)
            } else {
                if signInNeedsSave {
                    Text("Save first — the sign-in uses the stored settings, not what is typed above.")
                        .font(.caption).foregroundStyle(Theme.warning)
                        .fixedSize(horizontal: false, vertical: true)
                }
                actionButton("Get sign-in link", icon: "link", busy: login.busy,
                             disabled: login.busy || saving || signInNeedsSave || !writesReady) {
                    Task { await login.start(method: values.method) }
                }
            }
            if let error = login.startError {
                Text(verbatim: error).font(.caption).foregroundStyle(Theme.danger)
                    .fixedSize(horizontal: false, vertical: true)
            }
            if let outcome = login.outcome { outcomeBox(outcome) }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(.horizontal, 16).padding(.vertical, 13)
    }

    @ViewBuilder
    private func pendingSignIn(_ pending: AntigravityLoginModel.Pending) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            Text("1. Open this link and sign in to Google.").font(.caption).foregroundStyle(Theme.textSecondary)
            Text(verbatim: pending.start.authUrl)
                .font(.mono(11)).foregroundStyle(Theme.textSecondary)
                .lineLimit(3).truncationMode(.middle)
                .textSelection(.enabled)
                .padding(8)
                .frame(maxWidth: .infinity, alignment: .leading)
                .background(Theme.bgElevated, in: RoundedRectangle(cornerRadius: Theme.Radius.sm))
            HStack(spacing: 10) {
                actionButton("Open Link", icon: "safari", busy: false, disabled: false) {
                    if let url = URL(string: pending.start.authUrl) { openURL(url) }
                }
                actionButton("Copy Link", icon: "doc.on.doc", busy: false, disabled: false) {
                    UIPasteboard.general.string = pending.start.authUrl
                    banner = Banner(text: String(localized: "Link copied"), isError: false)
                }
                Spacer(minLength: 0)
            }
            Text("2. Approve access. You'll land on \(pending.start.redirectUri); paste the authorization code (or that full address) here.")
                .font(.caption).foregroundStyle(Theme.textSecondary)
                .fixedSize(horizontal: false, vertical: true)
            HStack(spacing: 8) {
                TextField("Authorization code or URL", text: $login.redirect)
                    .agentField()
                    .textContentType(.oneTimeCode)
                    .submitLabel(.go)
                    .onSubmit { Task { await login.finish() } }
                Button {
                    if let text = UIPasteboard.general.string { login.redirect = text }
                } label: { Image(systemName: "doc.on.clipboard") }
                    .accessibilityLabel("Paste")
                    .tint(Theme.accent)
            }
            .padding(10)
            .background(Theme.bgElevated, in: RoundedRectangle(cornerRadius: Theme.Radius.sm))
            TimelineView(.periodic(from: .now, by: 1)) { context in
                Text("Link expires in \(login.secondsLeft(at: context.date)) s")
                    .font(.caption.monospacedDigit()).foregroundStyle(Theme.textTertiary)
            }
            HStack(spacing: 10) {
                Spacer(minLength: 0)
                actionButton("Cancel", icon: "xmark", busy: false, disabled: login.busy) {
                    Task { await login.cancel() }
                }
                actionButton("Complete sign-in", icon: "checkmark", busy: login.busy,
                             disabled: login.busy || login.redirect.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
                             prominent: true) {
                    Task { await login.finish() }
                }
            }
        }
    }

    private func outcomeBox(_ outcome: AntigravityLoginOutcome) -> some View {
        let tone = outcome.signedIn ? Theme.accent : Theme.warning
        return VStack(alignment: .leading, spacing: 4) {
            Text(outcome.signedIn ? "Signed in. New sessions will use this account." : "Sign-in did not complete.")
                .font(.caption.weight(.semibold)).foregroundStyle(tone)
            if let message = outcome.message, !message.isEmpty {
                Text(verbatim: message).font(.caption).foregroundStyle(Theme.textSecondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
            if !outcome.signedIn, !outcome.retryable {
                Text("Get a new link to try again.").font(.caption).foregroundStyle(Theme.textTertiary)
            }
        }
        .padding(10)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(tone.opacity(0.10), in: RoundedRectangle(cornerRadius: Theme.Radius.sm))
    }

    private var signOutRow: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(alignment: .top, spacing: 12) {
                VStack(alignment: .leading, spacing: 3) {
                    Text("Signed in as the wrong account?").font(.subheadline).foregroundStyle(Theme.textPrimary)
                    Text("Antigravity silently reuses the cached account, so signing in again can't switch accounts. Signing out deletes the credential and ends running Antigravity sessions first.")
                        .font(.caption).foregroundStyle(Theme.textTertiary)
                        .fixedSize(horizontal: false, vertical: true)
                }
                Spacer(minLength: 0)
                actionButton("Sign Out", icon: "rectangle.portrait.and.arrow.right", busy: login.signingOut,
                             disabled: login.signingOut || saving || !writesReady) {
                    confirmSignOut = true
                }
            }
            switch login.signOutResult {
            case .success?:
                Text("Signed out. Sign in again to pick a different account.").font(.caption).foregroundStyle(Theme.accent)
            case .failure(let error)?:
                Text("Could not sign out: \(error.message)").font(.caption).foregroundStyle(Theme.danger)
                    .fixedSize(horizontal: false, vertical: true)
            case nil:
                EmptyView()
            }
        }
        .padding(.horizontal, 16).padding(.vertical, 13)
    }

    // MARK: Levels

    private var levelsCard: some View {
        EditorSection(title: "Reasoning levels",
                      footer: "Antigravity offers a reasoning level only for models listed as level variants, and gateways list bare model ids. Tick the levels each model takes: once any model has one, sessions use this list in place of the gateway's.") {
            let rows = levelRows
            if rows.isEmpty {
                hint("No models yet. Fetch the provider's models or add one.")
            }
            ForEach(Array(rows.enumerated()), id: \.element.id) { index, row in
                if index > 0 { divider }
                levelRow(row)
            }
            divider
            addModelRow(rows)
        }
        .disabled(saving)
    }

    private func setRows(_ rows: [AntigravityModelLevels]) {
        guard let provider = selectedProvider else { return }
        levelEdit = LevelEdit(providerId: provider.id, rows: rows)
    }

    private func levelRow(_ row: AntigravityModelLevels) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 8) {
                Text(verbatim: row.id).font(.mono(13)).foregroundStyle(Theme.textPrimary)
                    .lineLimit(1).truncationMode(.middle)
                Spacer(minLength: 4)
                if row.levels.count > 1 {
                    Menu {
                        Picker("Default", selection: Binding(
                            get: { row.defaultLevel ?? AntigravityLevels.defaultLevel(of: row.levels) ?? .high },
                            set: { level in
                                setRows(levelRows.map { $0.id == row.id ? AntigravityModelLevels(id: $0.id, levels: $0.levels, defaultLevel: level) : $0 })
                            })) {
                            ForEach(row.levels, id: \.self) { Text(verbatim: $0.label).tag($0) }
                        }
                    } label: {
                        let level = row.defaultLevel ?? AntigravityLevels.defaultLevel(of: row.levels)
                        Text("Default: \(level?.label ?? "")").font(.caption.weight(.medium))
                    }
                    .tint(Theme.accent)
                    .accessibilityLabel("Default reasoning level for \(row.id)")
                }
                Button {
                    setRows(levelRows.filter { $0.id != row.id })
                } label: { Image(systemName: "xmark.circle.fill").foregroundStyle(Theme.textTertiary) }
                    .buttonStyle(.plain)
                    .accessibilityLabel("Remove \(row.id)")
            }
            HStack(spacing: 6) {
                ForEach(AntigravityLevel.allCases, id: \.self) { level in
                    let on = row.levels.contains(level)
                    Button {
                        setRows(levelRows.map { $0.id == row.id ? AntigravityLevels.toggled($0, level) : $0 })
                    } label: {
                        Text(verbatim: level.label).font(.caption)
                            .padding(.horizontal, 9).padding(.vertical, 4)
                            .foregroundStyle(on ? Theme.textPrimary : Theme.textTertiary)
                            .background(on ? Theme.accent.opacity(0.16) : Color.clear, in: Capsule())
                            .overlay(Capsule().stroke(on ? Theme.accent : Theme.hairline))
                    }
                    .buttonStyle(.plain)
                    .accessibilityAddTraits(on ? .isSelected : [])
                }
            }
            if !row.levels.isEmpty, !AntigravityLevels.splitVerified.contains(row.id) {
                Text("Antigravity may send this model as “\(row.id)-high” rather than as \(row.id) with the level, which the gateway may reject.")
                    .font(.caption).foregroundStyle(Theme.warning)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
        .padding(.horizontal, 16).padding(.vertical, 11)
    }

    /// Models the provider lists (its saved ones, and any fetched) not yet in the rows.
    private func suggestions(_ rows: [AntigravityModelLevels]) -> [String] {
        let have = Set(rows.map(\.id))
        let saved = selectedProvider?.models.map(\.id) ?? []
        return AntigravityLevels.normalizeIds(saved + fetchedModels).filter { !have.contains($0) }
    }

    private func addModelRow(_ rows: [AntigravityModelLevels]) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 8) {
                TextField("Add model IDs", text: $typedModels)
                    .agentField()
                    .submitLabel(.done)
                    .onSubmit { addTyped() }
                Button("Add") { addTyped() }
                    .disabled(typedModels.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                    .tint(Theme.accent)
            }
            HStack(spacing: 12) {
                let offered = suggestions(rows)
                if !offered.isEmpty {
                    Menu {
                        Button("Add All") { setRows(AntigravityLevels.rows(for: rows.map(\.id) + offered, keeping: rows)) }
                        ForEach(offered, id: \.self) { id in
                            Button { setRows(AntigravityLevels.rows(for: rows.map(\.id) + [id], keeping: rows)) } label: {
                                Text(verbatim: id)
                            }
                        }
                    } label: {
                        Label("Provider's models", systemImage: "list.bullet").font(.caption.weight(.medium))
                    }
                    .tint(Theme.accent)
                }
                Button {
                    Task { await fetchModels() }
                } label: {
                    HStack(spacing: 4) {
                        if fetchingModels { ProgressView().controlSize(.mini) }
                        Text("Fetch models").font(.caption.weight(.medium))
                    }
                }
                .disabled(fetchingModels || client == nil)
                .tint(Theme.accent)
                Spacer(minLength: 0)
            }
        }
        .padding(.horizontal, 16).padding(.vertical, 11)
    }

    private func addTyped() {
        let rows = levelRows
        let next = AntigravityLevels.rows(for: rows.map(\.id) + AntigravityLevels.splitTyped(typedModels), keeping: rows)
        if next != rows { setRows(next) }
        typedModels = ""
    }

    /// List the bound provider's models with ITS saved key — only after
    /// re-reading the provider and finding the address still one it is saved
    /// with (the server sends the stored key to whatever URL it is given).
    private func fetchModels() async {
        guard let client, let provider = selectedProvider, let proto = effectiveProtocol,
              let url = ProviderBinding.endpointUrl(provider, proto) else { return }
        fetchingModels = true
        defer { fetchingModels = false }
        do {
            guard let ticket, let caps = capabilities, caps.isCurrent(ticket.snapshot),
                  client.serverEndpoint == ServerEndpoint(ticket.snapshot.identity) else {
                throw CapabilityGateError.identityChanged
            }
            guard let row = try await client.listModelProviders().first(where: { $0.id == provider.id }) else {
                throw ProviderFetchKeyError.providerGone
            }
            guard ProviderEditing.isSavedUrl(url, ProviderEditing.savedUrls(row)) else {
                throw ProviderFetchKeyError.addressChanged
            }
            let list = try await client.listProviderModels(ListProviderModelsBody(params: .init(
                protocol: proto.modelsProtocol, baseUrl: url.trimmingCharacters(in: .whitespacesAndNewlines),
                keySource: .provider(id: provider.id, apiKey: nil), keyHeader: "bearer")))
            fetchedModels = list.models.map(\.id)
            if fetchedModels.isEmpty { banner = Banner(text: String(localized: "The provider listed no models."), isError: false) }
        } catch {
            banner = Banner(text: error.localizedDescription, isError: true)
        }
    }

    // MARK: Switches

    private var permissionsCard: some View {
        EditorSection(title: "Permissions") {
            FieldRow(label: "Permission mode") {
                SelectField(selection: $values.permissionMode, options: [
                    SelectOption(value: AntigravityPermissionMode.default, label: "Follow session mode (default)"),
                    SelectOption(value: AntigravityPermissionMode.turbo, label: "Turbo (--dangerously-skip-permissions)"),
                ])
            }
            hint(values.permissionMode == .turbo
                 ? "Launches `agy acp --dangerously-skip-permissions`: auto-approves all tool permission requests without prompting (explicit deny rules and system denylist still apply). Takes effect for new sessions."
                 : "Launches `agy acp` normally so the composer mode selector (default, accept-edits, auto, plan) and your permission rules govern tool approvals.")
            divider
            toggleRow("Terminal sandbox",
                      "Launches `agy acp --sandbox`: the agent's terminal commands run under the CLI's sandbox restrictions. Takes effect for new sessions.",
                      isOn: $values.sandbox)
        }
        .disabled(saving)
    }

    private var telemetryCard: some View {
        EditorSection(title: "Telemetry") {
            toggleRow("Disable telemetry",
                      "Launches `agy acp --disable-telemetry`, so the CLI sends no usage telemetry. Takes effect for new sessions.",
                      isOn: $values.disableTelemetry)
        }
        .disabled(saving)
    }

    private func toggleRow(_ title: LocalizedStringKey, _ caption: LocalizedStringKey, isOn: Binding<Bool>) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            Toggle(title, isOn: isOn).tint(Theme.accent).foregroundStyle(Theme.textPrimary)
            Text(caption).font(.caption).foregroundStyle(Theme.textTertiary)
                .fixedSize(horizontal: false, vertical: true)
        }
        .padding(.horizontal, 16).padding(.vertical, 11)
    }

    // MARK: Save

    private var saveRow: some View {
        HStack(spacing: 10) {
            if !writesReady {
                Text("Checking the server version…").font(.caption).foregroundStyle(Theme.textTertiary)
            }
            Spacer(minLength: 0)
            actionButton("Save", icon: "square.and.arrow.down", busy: saving, disabled: saveBlocked, prominent: true) {
                save()
            }
        }
    }

    /// Save; `approved` = the overwrites the user confirmed (none for a
    /// fresh tap of Save).
    private func save(approved: Set<PanelConflict> = []) {
        self.approved = approved
        let request = AntigravitySave.make(toProvider: source == .provider, opened: opened, typed: values,
                                           bindingOrigin: openedBinding, binding: bindingEdit)
        let submitted = (values, source, providerId, protocolChoice, levelEdit)
        saving = true
        Task {
            let outcome = await model.saveAntigravity(request, ticket: ticket, approved: approved)
            saving = false
            switch outcome {
            case .saved:
                banner = Banner(text: String(localized: "Antigravity config saved"), isError: false)
                // What just landed is no longer an edit; anything changed
                // while the request was in flight still is.
                if let row = model.agent(.antigravity),
                   submitted == (values, source, providerId, protocolChoice, levelEdit) {
                    reseed(row)
                }
            case .failed(let message):
                banner = Banner(text: String(localized: "Failed to save Antigravity config: \(message)"), isError: true)
            case .changedElsewhere(let found):
                conflicts = found
            case .bindingChangedElsewhere:
                conflicts = [.binding]
            }
        }
    }

    // MARK: Pieces

    static func methodLabel(_ method: AntigravityAuthMethod) -> String {
        switch method {
        case .oauthPersonal: "Sign in with Google"
        case .oauthBusiness: "Gemini Enterprise"
        case .geminiApiKey: "Gemini API key"
        case .agentPlatform: "Gemini Enterprise Agent Platform"
        }
    }

    static func methodHint(_ method: AntigravityAuthMethod) -> LocalizedStringKey {
        switch method {
        case .oauthPersonal:
            "Your Google account, on any Antigravity plan including the free tier. The Antigravity CLI caches the sign-in and reuses it for agy acp. Use the sign-in with a code below — it needs no browser on the server."
        case .oauthBusiness:
            "Your Gemini Enterprise account. Needs a GCP project and location. The Antigravity CLI signs in when a session starts, in a browser on the machine codeg runs on — its browser-free sign-in covers personal Google accounts only."
        case .geminiApiKey:
            "A key for the Gemini Developer API, passed to the agent as GEMINI_API_KEY."
        case .agentPlatform:
            "Use an API key, or a project and location with Application Default Credentials. Run gcloud auth application-default login if needed."
        }
    }

    private func hint(_ text: LocalizedStringKey) -> some View {
        Text(text).font(.caption).foregroundStyle(Theme.textTertiary)
            .fixedSize(horizontal: false, vertical: true)
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(.horizontal, 16).padding(.vertical, 8)
    }

    private func warningText(_ text: String) -> some View {
        Text(verbatim: text).font(.caption).foregroundStyle(Theme.warning)
            .fixedSize(horizontal: false, vertical: true)
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(.horizontal, 16).padding(.vertical, 8)
    }

    private func warning(_ text: LocalizedStringKey) -> some View {
        Text(text).font(.caption).foregroundStyle(Theme.warning)
            .fixedSize(horizontal: false, vertical: true)
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(.horizontal, 16).padding(.vertical, 8)
    }

    private func readonly(_ label: LocalizedStringKey, _ value: String) -> some View {
        FieldRow(label: label) {
            Text(verbatim: value.isEmpty ? "—" : value)
                .font(.mono(13)).foregroundStyle(Theme.textSecondary)
                .lineLimit(1).truncationMode(.middle)
                .frame(maxWidth: .infinity, alignment: .leading)
        }
    }

    private func resultBanner(_ b: Banner) -> some View {
        HStack(alignment: .top, spacing: 8) {
            Image(systemName: b.isError ? "xmark.circle.fill" : "checkmark.circle.fill")
                .foregroundStyle(b.isError ? Theme.danger : Theme.accent)
            Text(verbatim: b.text).font(.caption)
                .foregroundStyle(b.isError ? Theme.danger : Theme.textSecondary)
                .fixedSize(horizontal: false, vertical: true)
            Spacer(minLength: 0)
        }
        .padding(.horizontal, 16).padding(.vertical, 12)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(Theme.bgElevated, in: RoundedRectangle(cornerRadius: Theme.Radius.md))
    }

    @ViewBuilder
    private func actionButton(_ title: LocalizedStringKey, icon: String, busy: Bool, disabled: Bool,
                              prominent: Bool = false, action: @escaping () -> Void) -> some View {
        let label = Button(action: action) {
            HStack(spacing: 6) {
                if busy { ProgressView().controlSize(.small) } else { Image(systemName: icon) }
                Text(title).fontWeight(.semibold)
            }
            .font(.subheadline)
            .padding(.horizontal, 12).padding(.vertical, 5)
        }
        if prominent {
            label.codegGlassButtonStyle(prominent: true).tint(Theme.accent).disabled(disabled)
        } else {
            label.codegGlassButtonStyle().tint(Theme.accent).disabled(disabled)
        }
    }
}

// MARK: - The panels' conflict prompt

extension View {
    /// One prompt for everything a panel save would overwrite that was
    /// changed elsewhere since the panel opened (`conflicts`): overwrite all
    /// of it with the user's, load what is saved now, or cancel. Closed on a
    /// server identity change — it was decided against the old server.
    func panelConflictPrompt(_ conflicts: Binding<Set<PanelConflict>>, overwrite: @escaping () -> Void,
                             loadTheirs: @escaping () -> Void) -> some View {
        let shown = Binding<Bool>(get: { !conflicts.wrappedValue.isEmpty },
                                  set: { if !$0 { conflicts.wrappedValue = [] } })
        let summary = PanelConflict.summary(conflicts.wrappedValue)
        return confirmationDialog("Changed elsewhere", isPresented: shown, titleVisibility: .visible) {
            Button("Overwrite with Mine", role: .destructive, action: overwrite)
            Button("Load Theirs", action: loadTheirs)
            Button("Cancel", role: .cancel) {}
        } message: {
            Text("These were changed on another device after you opened this page. Overwrite them with yours, or load what is saved now:\n\(summary)")
        }
        .closesOnServerIdentityChange(shown)
    }
}
