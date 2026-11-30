import SwiftUI

/// The DeepSeek Harness panel, self-contained (its own Saves): the endpoint
/// and key (any supported server), a model provider's Anthropic Messages
/// endpoint instead (codeg ≥ 0.50.1), and the provider routes (codeg ≥ 0.47.0
/// with deepseek-acp ≥ 0.10.0). Port of the desktop's `DeepSeekConfigPanel`
/// and `DeepSeekProviderRoutesEditor`.
///
/// Like the Antigravity panel it belongs to the server reading it opened
/// under, and a save writes only what changed here over the row as the
/// server has it then.
struct DeepSeekConfigSection: View {
    let model: AgentsSettingsModel
    let agent: AcpAgentInfo
    let client: CodegClient?
    /// The providers DeepSeek can bind (serving Anthropic Messages).
    let providers: [ModelProviderInfo]

    @Environment(ServerCapabilities.self) private var capabilities: ServerCapabilities?

    enum Source: Hashable { case custom, provider }
    struct Banner: Equatable { let text: String; let isError: Bool }

    @State private var openedApiKey: String
    @State private var openedBaseUrl: String
    @State private var openedBinding: ProviderBindingArgs?
    @State private var ticket: ServerCapabilities.ReadingTicket?

    @State private var apiKey: String
    @State private var baseUrl: String
    @State private var source: Source
    @State private var providerId: Int?

    @State private var saving = false
    @State private var banner: Banner?
    @State private var bindingConflict = false
    @State private var fieldsConflict = false
    /// The binding overwrite the user already confirmed for this save.
    @State private var overwroteBinding = false

    init(model: AgentsSettingsModel, agent: AcpAgentInfo, client: CodegClient?, providers: [ModelProviderInfo]) {
        self.model = model
        self.agent = agent
        self.client = client
        self.providers = providers
        let fields = Self.fields(agent)
        _openedApiKey = State(initialValue: fields.key)
        _openedBaseUrl = State(initialValue: fields.url)
        _apiKey = State(initialValue: fields.key)
        _baseUrl = State(initialValue: fields.url)
        _openedBinding = State(initialValue: agent.savedBinding)
        _source = State(initialValue: agent.modelProviderId != nil ? .provider : .custom)
        _providerId = State(initialValue: agent.modelProviderId)
    }

    // MARK: Derived

    private var version: String? { DeepSeekConfig.agentVersion(agent) }

    /// Binding a provider is offered on a server whose providers serve formats
    /// (codeg ≥ 0.50.1, by the list's own shape), once there is one to pick.
    private var bindingShown: Bool {
        (capabilities?.shows(.modelProvidersV2) ?? false || providers.contains { $0.schema == .v2 })
            && (!providers.isEmpty || agent.modelProviderId != nil)
            && (speaksAnthropic || agent.modelProviderId != nil)
    }

    /// deepseek-acp 0.9.x talks OpenAI Chat: no Anthropic Messages binding
    /// is offered to it (an existing one can still be cleared).
    private var speaksAnthropic: Bool { DeepSeekConfig.speaksAnthropicMessages(version) }

    private var selectedProvider: ModelProviderInfo? {
        if let providerId { return providers.first { $0.id == providerId } }
        return source == .provider ? providers.first : nil
    }

    private var providerUrl: String? {
        selectedProvider.flatMap { ProviderBinding.endpointUrl($0, DeepSeekConfig.providerProtocol) }
    }

    private var fieldsTouched: Bool { !apiKey.sameBytes(openedApiKey) || !baseUrl.sameBytes(openedBaseUrl) }

    private var bindingEdit: DeepSeekSave.Binding {
        switch source {
        case .custom:
            return openedBinding == nil && !fieldsTouched ? .untouched : .custom
        case .provider:
            guard let provider = selectedProvider else { return .untouched }
            return openedBinding?.providerId == provider.id ? .untouched : .provider(id: provider.id)
        }
    }

    private var urlValid: Bool {
        source == .provider ? DeepSeekConfig.isValidBaseUrl(providerUrl ?? "") : DeepSeekConfig.isValidBaseUrl(baseUrl)
    }

    private var dirty: Bool { fieldsTouched || bindingEdit != .untouched }

    private var saveBlocked: Bool {
        saving || !urlValid
            || (source == .provider && bindingEdit != .untouched && (selectedProvider == nil || !speaksAnthropic))
    }

    /// The routes editor: a server with the routes API and a bridge that reads them.
    private var routesShown: Bool {
        (capabilities?.shows(.deepseekProviderRoutes) ?? false) && DeepSeekConfig.readsProviderRoutes(version)
    }

    private var divider: some View { Divider().overlay(Theme.hairline) }

    var body: some View {
        VStack(spacing: 16) {
            EditorSection(title: "DeepSeek Harness Configuration",
                          footer: "Endpoint and key are env vars read at launch. Pick model and reasoning effort in the composer.") {
                if bindingShown {
                    FieldRow(label: "Connection") {
                        SelectField(selection: $source, options: [
                            SelectOption(value: Source.custom, label: "Custom Endpoint"),
                            SelectOption(value: Source.provider, label: "Model Provider"),
                        ])
                    }
                    divider
                }
                if source == .provider { providerRows } else { customRows }
            }
            .disabled(saving)
            HStack {
                Spacer(minLength: 0)
                actionButton("Save", icon: "square.and.arrow.down", busy: saving, disabled: saveBlocked) { save() }
            }
            if let banner { bannerView(banner) }
            if routesShown {
                DeepSeekRoutesEditor(client: client, capabilities: capabilities)
            }
        }
        .task { if ticket == nil { ticket = capabilities?.ticket() } }
        .task(id: banner) {
            guard banner != nil else { return }
            try? await Task.sleep(for: .seconds(5))
            if !Task.isCancelled { banner = nil }
        }
        .onChange(of: agent) { _, row in
            if !dirty, !saving { reseed(row) }
        }
        .confirmationDialog("The binding was changed elsewhere", isPresented: $bindingConflict, titleVisibility: .visible) {
            Button("Overwrite with Mine", role: .destructive) { save(overwriteBinding: true) }
            Button("Cancel", role: .cancel) {}
        } message: {
            Text("This agent’s model provider binding was changed on another device after you opened this page. Overwrite it with your changes, or cancel and leave it as it is.")
        }
        .closesOnServerIdentityChange($bindingConflict)
        .confirmationDialog("Changed elsewhere", isPresented: $fieldsConflict, titleVisibility: .visible) {
            Button("Overwrite with Mine", role: .destructive) { save(overwriteBinding: overwroteBinding, overwriteFields: true) }
            Button("Load Theirs") { if let row = model.agent(.deepSeek) { reseed(row) } }
            Button("Cancel", role: .cancel) {}
        } message: {
            Text("The endpoint or API key was changed on another device after you opened this page. Overwrite both with yours, or load the ones saved now.")
        }
        .closesOnServerIdentityChange($fieldsConflict)
    }

    /// The key and endpoint fields as a row opens them. A bound row's env
    /// holds the PROVIDER's endpoint and key (the server copies them in), so
    /// its fields open empty: unbinding must never carry the provider's key
    /// to an endpoint typed here.
    static func fields(_ row: AcpAgentInfo) -> (key: String, url: String) {
        guard row.modelProviderId == nil else { return ("", "") }
        let env = row.env ?? [:]
        return (env[DeepSeekEnvKeys.apiKey] ?? "", env[DeepSeekEnvKeys.baseUrl] ?? "")
    }

    private func reseed(_ row: AcpAgentInfo) {
        let fields = Self.fields(row)
        openedApiKey = fields.key
        openedBaseUrl = fields.url
        apiKey = openedApiKey
        baseUrl = openedBaseUrl
        openedBinding = row.savedBinding
        source = row.modelProviderId != nil ? .provider : .custom
        providerId = row.modelProviderId
    }

    @ViewBuilder
    private var customRows: some View {
        FieldRow(label: "API endpoint") {
            TextField(DeepSeekConfig.basePlaceholder(version), text: $baseUrl)
                .agentField().keyboardType(.URL)
        }
        Text(DeepSeekConfig.isValidBaseUrl(baseUrl)
             ? "Leave empty for the official endpoint. A custom one must serve DeepSeek's Anthropic-compatible Messages API."
             : "Enter a full http(s) URL with no query string, for example https://api.deepseek.com/anthropic")
            .font(.caption).foregroundStyle(DeepSeekConfig.isValidBaseUrl(baseUrl) ? Theme.textTertiary : Theme.danger)
            .fixedSize(horizontal: false, vertical: true)
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(.horizontal, 16).padding(.bottom, 8)
        divider
        FieldRow(label: "API key") { SecretField(placeholder: "sk-…", text: $apiKey) }
        keyHint
    }

    @ViewBuilder
    private var providerRows: some View {
        if !bindingShown {
            caption("This agent uses a model provider. Change the binding in the desktop app.")
        } else if providers.isEmpty {
            caption("No model provider serves a message format this agent speaks. Add one in Model Providers.")
        } else {
            if !speaksAnthropic {
                Text(verbatim: DeepSeekSave.oldAdapterMessage)
                    .font(.caption).foregroundStyle(Theme.warning)
                    .fixedSize(horizontal: false, vertical: true)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(.horizontal, 16).padding(.vertical, 8)
            }
            FieldRow(label: "Provider") {
                SelectField(selection: Binding(get: { selectedProvider?.id }, set: { providerId = $0 }),
                            options: [SelectOption(value: Int?.none, label: "Select…")]
                                + providers.map { SelectOption(value: Optional($0.id), label: $0.name) })
            }
            .disabled(!speaksAnthropic)
            if let provider = selectedProvider {
                divider
                readonly("Endpoint", providerUrl ?? "")
                divider
                readonly("Key", provider.apiKeyMasked)
                if !urlValid {
                    Text("Enter a full http(s) URL with no query string, for example https://api.deepseek.com/anthropic")
                        .font(.caption).foregroundStyle(Theme.danger)
                        .fixedSize(horizontal: false, vertical: true)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .padding(.horizontal, 16).padding(.vertical, 8)
                }
            } else if providerId != nil {
                divider
                caption("The bound provider no longer serves a format this agent speaks. Pick another provider.")
            }
            keyHint
        }
    }

    private var keyHint: some View {
        caption("Passed as DEEPSEEK_API_KEY. A key saved by deepseek-acp --setup takes precedence; to change it, sign in again there.")
    }

    private func save(overwriteBinding: Bool = false, overwriteFields: Bool = false) {
        overwroteBinding = overwriteBinding
        let request = DeepSeekSave(agentVersion: version, openedApiKey: openedApiKey, openedBaseUrl: openedBaseUrl, draftApiKey: apiKey,
                                   draftBaseUrl: baseUrl, bindingOrigin: openedBinding, binding: bindingEdit)
        let submitted = (apiKey, baseUrl, source, providerId)
        saving = true
        Task {
            let outcome = await model.saveDeepSeek(request, ticket: ticket, overwriteBinding: overwriteBinding,
                                                  overwriteFields: overwriteFields)
            saving = false
            switch outcome {
            case .saved:
                banner = Banner(text: String(localized: "DeepSeek config saved"), isError: false)
                if let row = model.agent(.deepSeek), submitted == (apiKey, baseUrl, source, providerId) { reseed(row) }
            case .failed(let message):
                banner = Banner(text: String(localized: "Failed to save DeepSeek config: \(message)"), isError: true)
            case .bindingChangedElsewhere:
                bindingConflict = true
            case .fieldsChangedElsewhere:
                fieldsConflict = true
            }
        }
    }

    // MARK: Pieces

    private func caption(_ text: LocalizedStringKey) -> some View {
        Text(text).font(.caption).foregroundStyle(Theme.textTertiary)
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

    private func bannerView(_ b: Banner) -> some View {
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

    private func actionButton(_ title: LocalizedStringKey, icon: String, busy: Bool, disabled: Bool,
                              action: @escaping () -> Void) -> some View {
        Button(action: action) {
            HStack(spacing: 6) {
                if busy { ProgressView().controlSize(.small) } else { Image(systemName: icon) }
                Text(title).fontWeight(.semibold)
            }
            .font(.subheadline)
            .padding(.horizontal, 12).padding(.vertical, 5)
        }
        .codegGlassButtonStyle(prominent: true).tint(Theme.accent).disabled(disabled)
    }
}

/// The provider-routes editor: one row per route (provider, key reference;
/// display name, protocol and endpoint under "More"), add / remove, save and
/// remove-all. Read-only while the document can't be read.
private struct DeepSeekRoutesEditor: View {
    @State private var routes: DeepSeekRoutesModel
    @State private var expanded: Int?
    @State private var message: String?
    @State private var confirmClear = false

    init(client: CodegClient?, capabilities: ServerCapabilities?) {
        _routes = State(initialValue: DeepSeekRoutesModel(backend: client, capabilities: capabilities))
    }

    private var divider: some View { Divider().overlay(Theme.hairline) }

    var body: some View {
        EditorSection(title: "Model providers",
                      footer: "Other providers a DeepSeek session can switch models from. Each route adds that provider's pi-ai model catalog to the composer's model picker. Sessions started after saving pick it up.") {
            content
        }
        .task { await routes.load() }
        .confirmationDialog("Remove all routes?", isPresented: $confirmClear, titleVisibility: .visible) {
            Button("Remove all routes", role: .destructive) { Task { await run(clearing: true) } }
            Button("Cancel", role: .cancel) {}
        }
        .closesOnServerIdentityChange($confirmClear)
    }

    @ViewBuilder
    private var content: some View {
        switch routes.phase {
        case .loading:
            HStack(spacing: 8) {
                ProgressView().controlSize(.small)
                Text("Reading the provider settings document…").font(.caption).foregroundStyle(Theme.textTertiary)
                Spacer(minLength: 0)
            }
            .padding(16)
        case .failed(let error):
            VStack(alignment: .leading, spacing: 6) {
                Text("Could not read the provider settings document.").font(.caption).foregroundStyle(Theme.danger)
                Text(verbatim: error).font(.caption).foregroundStyle(Theme.textTertiary)
                Button("Retry") { Task { await routes.load() } }.font(.caption.weight(.semibold)).tint(Theme.accent)
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(16)
        case .loaded:
            if let stored = routes.stored {
                if let error = stored.error {
                    unreadable(error, file: stored.source ?? stored.path)
                } else {
                    editor(stored)
                }
            }
        }
    }

    private func unreadable(_ error: String, file: String) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            Text("This settings document cannot be edited from here without risking what it already holds. Edit it by hand instead.")
                .font(.caption).foregroundStyle(Theme.warning).fixedSize(horizontal: false, vertical: true)
            Text(verbatim: error).font(.mono(11)).foregroundStyle(Theme.textTertiary).textSelection(.enabled)
            Text(verbatim: file).font(.mono(11)).foregroundStyle(Theme.textTertiary).textSelection(.enabled)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(16)
    }

    @ViewBuilder
    private func editor(_ stored: DeepSeekProviderRoutes) -> some View {
        if let invalid = stored.invalid {
            VStack(alignment: .leading, spacing: 4) {
                Text("The agent refuses these stored routes, so sessions keep the routes they had until they are fixed:")
                    .font(.caption).foregroundStyle(Theme.warning).fixedSize(horizontal: false, vertical: true)
                Text(verbatim: invalid).font(.mono(11)).foregroundStyle(Theme.textTertiary)
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(16)
            divider
        }
        if routes.draft.isEmpty {
            Text("No provider routes. Add one, or leave this empty to serve only the official DeepSeek models.")
                .font(.caption).foregroundStyle(Theme.textTertiary)
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(16)
        }
        ForEach(routes.draft.indices, id: \.self) { index in
            if index > 0 { divider }
            routeRow(index)
        }
        divider
        VStack(alignment: .leading, spacing: 8) {
            Button {
                routes.addRoute()
                expanded = nil
            } label: { Label("Add provider", systemImage: "plus") }
                .font(.subheadline.weight(.medium)).tint(Theme.accent)
                .disabled(routes.saving || DeepSeekRoutes.addable(routes.draft) == nil)
            if let issue = routes.issue {
                Text(verbatim: issue.message).font(.caption).foregroundStyle(Theme.danger)
            }
            Text("The key reference is resolved from the harness credential store (~/.dsh/.credentials.yaml). Leave it empty to use the provider's own environment variable — for example OPENCODE_API_KEY — from the agent's environment. A route whose key cannot be resolved contributes no models.")
                .font(.caption).foregroundStyle(Theme.textTertiary).fixedSize(horizontal: false, vertical: true)
            if let source = stored.source, source != stored.path {
                Text("Imported from a legacy document the agent imports until this panel writes its own: \(source)")
                    .font(.caption).foregroundStyle(Theme.textTertiary).fixedSize(horizontal: false, vertical: true)
            }
            Text("Stored in the bridge's own settings document. Fields this panel does not model are kept as they are. File: \(stored.path)")
                .font(.caption).foregroundStyle(Theme.textTertiary).fixedSize(horizontal: false, vertical: true)
            if let conflict = routes.conflict {
                conflictBox(conflict)
            } else if let message {
                Text(verbatim: message).font(.caption).foregroundStyle(Theme.warning).fixedSize(horizontal: false, vertical: true)
            }
            HStack(spacing: 10) {
                Spacer(minLength: 0)
                if stored.configured {
                    Button("Remove all routes", role: .destructive) { confirmClear = true }
                        .font(.subheadline).disabled(routes.saving)
                }
                Button {
                    Task { await run(clearing: false) }
                } label: {
                    HStack(spacing: 6) {
                        if routes.saving { ProgressView().controlSize(.small) }
                        Text("Save providers").fontWeight(.semibold)
                    }
                    .font(.subheadline).padding(.horizontal, 12).padding(.vertical, 5)
                }
                .codegGlassButtonStyle(prominent: true).tint(Theme.accent)
                .disabled(!routes.canSave)
            }
        }
        .padding(16)
    }

    /// The routes changed elsewhere since they were loaded: what they are
    /// now, and the two ways on — nothing is saved until one is picked.
    private func conflictBox(_ now: DeepSeekProviderRoutes) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            Text("The provider routes were changed elsewhere since they were loaded. Load them, or overwrite them with yours.")
                .font(.caption).foregroundStyle(Theme.warning).fixedSize(horizontal: false, vertical: true)
            Text(verbatim: now.routes.isEmpty ? "—" : now.routes.map(\.id).joined(separator: ", "))
                .font(.mono(11)).foregroundStyle(Theme.textSecondary)
            HStack(spacing: 16) {
                Button("Load Theirs") { routes.loadTheirs(); expanded = nil }
                    .font(.caption.weight(.semibold)).foregroundStyle(Theme.accent)
                Button("Overwrite with Mine", role: .destructive) { Task { await overwrite() } }
                    .font(.caption.weight(.semibold)).foregroundStyle(Theme.danger)
            }
            .buttonStyle(.plain)
            .disabled(routes.saving)
        }
        .padding(10)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(Theme.warning.opacity(0.10), in: RoundedRectangle(cornerRadius: Theme.Radius.sm))
    }

    private func overwrite() async {
        message = nil
        if case .failed(let error) = await routes.overwriteTheirs() { message = error }
    }

    private func run(clearing: Bool) async {
        message = nil
        switch await routes.save(clearing: clearing) {
        case .saved:
            message = nil
            expanded = nil
        case .changedElsewhere:
            // Shown by the conflict box (or, unreadable now, by the editor).
            message = nil
        case .failed(let error):
            message = error
        }
    }

    private func binding(_ index: Int, _ kp: WritableKeyPath<DeepSeekProviderRoute, String?>) -> Binding<String> {
        Binding(get: { routes.draft.indices.contains(index) ? routes.draft[index][keyPath: kp] ?? "" : "" },
                set: { value in
                    guard routes.draft.indices.contains(index) else { return }
                    routes.draft[index][keyPath: kp] = value.isEmpty ? nil : value
                })
    }

    private func routeRow(_ index: Int) -> some View {
        let route = routes.draft[index]
        let id = route.id.trimmingCharacters(in: .whitespacesAndNewlines)
        let choices = DeepSeekRoutes.choices(routes.draft)
        let invalidRow = routes.issue?.index == index
        return VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 8) {
                SelectField(selection: Binding(get: { id }, set: { value in
                                                   guard routes.draft.indices.contains(index) else { return }
                                                   routes.draft[index].id = value
                                               }),
                            options: choices.map { SelectOption(value: $0.id, label: $0.label) },
                            placeholder: "Choose a provider")
                Button(role: .destructive) {
                    expanded = nil
                    routes.removeRoute(at: index)
                } label: { Image(systemName: "trash") }
                    .accessibilityLabel("Remove provider")
                    .tint(Theme.danger)
            }
            TextField(DeepSeekRoutes.providerEnv[id] ?? String(localized: "Provider's own environment variable"),
                      text: binding(index, \.apiKeyEnv))
                .agentField()
                .accessibilityLabel("API key reference")
            Button {
                withAnimation(.snappy(duration: 0.2)) { expanded = expanded == index ? nil : index }
            } label: {
                Label("More", systemImage: expanded == index ? "chevron.down" : "chevron.right")
                    .font(.caption.weight(.medium))
            }
            .tint(Theme.textSecondary)
            if expanded == index {
                TextField("Shown in the picker", text: binding(index, \.displayName))
                    .agentField().accessibilityLabel("Display name")
                SelectField(selection: Binding(get: { route.api ?? "" }, set: { value in
                                                   guard routes.draft.indices.contains(index) else { return }
                                                   routes.draft[index].api = value.isEmpty ? nil : value
                                               }),
                            options: [SelectOption(value: "", label: "Catalog default")]
                                + DeepSeekRoutes.apis.map { SelectOption(value: $0, label: $0) }
                                + ((route.api.map { DeepSeekRoutes.apis.contains($0) ? [] : [SelectOption(value: $0, label: $0)] }) ?? []))
                TextField("Catalog default", text: binding(index, \.baseURL))
                    .agentField().keyboardType(.URL).accessibilityLabel("Endpoint")
            }
        }
        .padding(.horizontal, 16).padding(.vertical, 11)
        .overlay(alignment: .leading) {
            if invalidRow { Rectangle().fill(Theme.danger).frame(width: 3) }
        }
        .disabled(routes.saving)
    }
}
