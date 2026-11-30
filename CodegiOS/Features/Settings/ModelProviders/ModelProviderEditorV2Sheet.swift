import SwiftUI

/// Add / Edit a model provider on a codeg ≥ 0.50.1 server, where a provider
/// serves one base URL per message format and agents are matched to it by
/// those formats (the desktop's `model-provider-dialog`):
/// - a template (`ProviderPreset`): picking one fills the endpoint rows, and
///   the name until the user types their own; "Get API key" opens the
///   vendor's key page;
/// - name and API key (required to create; on edit blank keeps the stored key
///   — never the masked one, never "", which the server would store and
///   cascade into every bound agent's env);
/// - endpoint rows (format + base URL), at most one per format; an endpoint
///   in a format this build doesn't know is kept as it is. An edit that would
///   leave a bound agent with no format it speaks is flagged before saving
///   (the server refuses it with `PROVIDER_ENDPOINT_IN_USE`);
/// - model ids (suggestions for the agents bound to it), typed or fetched
///   from the provider through the first endpoint — with the key typed here
///   or, on an edit, the saved one (`kind: provider`).
/// On edit only what changed is sent: unchanged endpoints / models aren't, so
/// nothing the server holds that this screen doesn't show can be lost.
struct ModelProviderEditorV2Sheet: View {
    let editing: ModelProviderInfo?
    let onCreate: (ModelProviderDraft) async throws -> Void
    let onUpdate: (ModelProviderChange) async throws -> Void
    /// Lists a provider's models (the page's server).
    var fetchModels: ((ListProviderModelsBody) async throws -> ProviderModelList)? = nil

    private struct EndpointRow: Identifiable, Equatable {
        let id = UUID()
        var proto: ProviderProtocol
        var baseUrl: String
    }

    @State private var presetId: String?
    @State private var name: String
    @State private var apiKey = ""
    @State private var rows: [EndpointRow]
    @State private var modelIds: [String]
    @State private var newModelId = ""
    @State private var isSaving = false
    @State private var saveError: String?
    @State private var fetch: FetchState = .idle
    @Environment(\.dismiss) private var dismiss

    private enum FetchState: Equatable {
        case idle
        case loading
        case loaded([ProviderModelList.Model])
        case failed(String)
    }

    init(
        editing: ModelProviderInfo?,
        onCreate: @escaping (ModelProviderDraft) async throws -> Void,
        onUpdate: @escaping (ModelProviderChange) async throws -> Void,
        fetchModels: ((ListProviderModelsBody) async throws -> ProviderModelList)? = nil
    ) {
        self.editing = editing
        self.onCreate = onCreate
        self.onUpdate = onUpdate
        self.fetchModels = fetchModels
        // Kept as stored even when this build doesn't know it (a newer
        // desktop's template): an edit that doesn't touch the template must
        // not clear it.
        _presetId = State(initialValue: editing?.presetId.flatMap { $0.isEmpty ? nil : $0 })
        _name = State(initialValue: editing?.name ?? "")
        let existing = editing?.endpoints.map { EndpointRow(proto: $0.protocol, baseUrl: $0.baseUrl) } ?? []
        _rows = State(initialValue: existing.isEmpty ? [EndpointRow(proto: .anthropicMessages, baseUrl: "")] : existing)
        _modelIds = State(initialValue: editing?.models.map(\.id) ?? [])
    }

    private var isEdit: Bool { editing != nil }
    private var trimmedName: String { name.trimmingCharacters(in: .whitespacesAndNewlines) }
    private var trimmedKey: String { apiKey.trimmingCharacters(in: .whitespacesAndNewlines) }

    /// The endpoints to save: rows with a URL, in order.
    private var endpoints: [ProviderEndpoint] {
        rows.compactMap { row in
            let url = row.baseUrl.trimmingCharacters(in: .whitespacesAndNewlines)
            return url.isEmpty ? nil : ProviderEndpoint(protocol: row.proto, baseUrl: url)
        }
    }

    /// The known formats no other row uses yet.
    private func freeProtocols(excluding row: EndpointRow? = nil) -> [ProviderProtocol] {
        let used = Set(rows.filter { $0.id != row?.id }.map(\.proto))
        return ProviderProtocol.known.filter { !used.contains($0) }
    }

    private var validationMessage: LocalizedStringKey? {
        if endpoints.isEmpty { return "At least one endpoint with a base URL is required." }
        if !isEdit && trimmedKey.isEmpty { return "API Key is required." }
        return nil
    }

    private var canSave: Bool { !trimmedName.isEmpty && validationMessage == nil && !isSaving }

    var body: some View {
        NavigationStack {
            ZStack {
                CodegBackground()
                ScrollView {
                    VStack(spacing: 18) {
                        templateSection
                        detailsSection
                        endpointsSection
                        modelsSection
                    }
                    .padding(.horizontal, 16)
                    .padding(.top, 8)
                    .padding(.bottom, 28)
                }
                .scrollDismissesKeyboard(.interactively)
            }
            .navigationTitle(isEdit ? "Edit Provider" : "Add Provider")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Cancel") { dismiss() }.tint(Theme.textSecondary)
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button("Save") { save() }
                        .fontWeight(.semibold)
                        .tint(Theme.accent)
                        .disabled(!canSave)
                }
            }
        }
        .presentationDragIndicator(.visible)
        .alert("Couldn’t Save Provider", isPresented: Binding(
            get: { saveError != nil },
            set: { if !$0 { saveError = nil } }
        )) {
            Button("OK", role: .cancel) { saveError = nil }
        } message: {
            Text(saveError ?? "")
        }
    }

    // MARK: - Sections

    private var divider: some View { Divider().overlay(Theme.hairline) }

    private var preset: ProviderPreset? { ProviderPreset.find(presetId) }

    private var templateSection: some View {
        EditorSection(title: "Template") {
            FieldRow(label: "Template") {
                SelectField(selection: Binding(get: { presetId }, set: applyPreset),
                            options: [SelectOption(value: String?.none, label: String(localized: "Custom"))]
                                + ProviderPreset.all.map { SelectOption(value: Optional($0.id), label: $0.label) }
                                + (presetId.map { id in preset == nil ? [SelectOption(value: Optional(id), label: id)] : [] } ?? []))
            }
            if let preset, let url = URL(string: preset.keysUrl) {
                divider
                Link(destination: url) {
                    Label("Get API key", systemImage: "arrow.up.right.square")
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .padding(.horizontal, 16).padding(.vertical, 13)
                }
                .foregroundStyle(Theme.accent)
            }
        }
    }

    /// Pick a template: its endpoints replace the rows; the name follows it
    /// until the user typed their own. "Custom" keeps everything as it is.
    private func applyPreset(_ id: String?) {
        guard let id else {
            presetId = nil
            return
        }
        guard let next = ProviderPreset.find(id) else { return }
        name = ProviderEditing.nameAfterPreset(current: name, previous: preset, next: next)
        presetId = next.id
        rows = next.endpoints.map { EndpointRow(proto: $0.protocol, baseUrl: $0.baseUrl) }
    }

    private var detailsSection: some View {
        EditorSection(
            title: "Provider",
            footer: isEdit ? "Leave blank to keep the stored API key." : nil
        ) {
            FieldRow(label: "Name") {
                TextField("My provider", text: $name)
            }
            divider
            FieldRow(label: "API Key") {
                SecureField(isEdit ? (editing?.apiKeyMasked.isEmpty == false ? "Keep current key" : "API key") : "API key", text: $apiKey)
                    .font(.mono(15))
                    .textContentType(.password)
            }
        }
    }

    /// The bound agents this edit would leave with no format they speak here.
    private var agentsLosingAllFormats: [AgentType] {
        guard let editing, endpoints != editing.endpoints else { return [] }
        return ProviderEditing.agentsLosingAllFormats(editing.boundAgents, endpoints: endpoints)
    }

    private var endpointsSection: some View {
        EditorSection(
            title: "API endpoints",
            footer: validationMessage ?? "One base URL per message format the provider serves. Agents are matched to a provider by these formats."
        ) {
            let losing = agentsLosingAllFormats
            if !losing.isEmpty {
                Label {
                    Text("After this change \(ProviderEditing.names(losing)) would have no message format it can use on this provider. Bind it to another provider in its settings first.")
                        .fixedSize(horizontal: false, vertical: true)
                } icon: {
                    Image(systemName: "exclamationmark.triangle.fill")
                }
                .font(.caption)
                .foregroundStyle(Theme.warning)
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(.horizontal, 16).padding(.vertical, 11)
                divider
            }
            ForEach($rows) { $row in
                if row.id != rows.first?.id { divider }
                endpointRow($row)
            }
            if !freeProtocols().isEmpty {
                divider
                Button {
                    if let next = freeProtocols().first { rows.append(EndpointRow(proto: next, baseUrl: "")) }
                } label: {
                    Label("Add endpoint", systemImage: "plus")
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .padding(.horizontal, 16).padding(.vertical, 13)
                }
                .buttonStyle(.plain)
                .foregroundStyle(Theme.accent)
            }
        }
    }

    @ViewBuilder
    private func endpointRow(_ row: Binding<EndpointRow>) -> some View {
        let current = row.wrappedValue
        VStack(alignment: .leading, spacing: 0) {
            FieldRow(label: "Message format") {
                HStack(spacing: 10) {
                    if current.proto.isKnown {
                        SelectField(selection: row.proto,
                                    options: ([current.proto] + freeProtocols(excluding: current).filter { $0 != current.proto })
                                        .sorted { (ProviderProtocol.known.firstIndex(of: $0) ?? 0) < (ProviderProtocol.known.firstIndex(of: $1) ?? 0) }
                                        .map { SelectOption(value: $0, label: $0.displayName) })
                    } else {
                        // A newer server's format: shown and kept as it is.
                        Text(verbatim: current.proto.displayName)
                            .font(.mono(13)).foregroundStyle(Theme.textSecondary)
                            .frame(maxWidth: .infinity, alignment: .leading)
                    }
                    if rows.count > 1 {
                        Button(role: .destructive) {
                            rows.removeAll { $0.id == current.id }
                        } label: {
                            Image(systemName: "minus.circle.fill")
                        }
                        .buttonStyle(.plain)
                        .foregroundStyle(Theme.danger)
                        .accessibilityLabel("Remove endpoint")
                    }
                }
            }
            FieldRow(label: "Base URL") {
                TextField(urlPlaceholder(current.proto), text: row.baseUrl)
                    .font(.mono(15))
                    .keyboardType(.URL)
                    .textInputAutocapitalization(.never)
                    .autocorrectionDisabled(true)
                    .disabled(!current.proto.isKnown)
            }
            usableBy(current.proto)
                .padding(.horizontal, 16)
                .padding(.bottom, 12)
        }
    }

    private func usableBy(_ proto: ProviderProtocol) -> some View {
        let agents = ProviderBinding.agentsTalking(proto)
        let names = agents.map(\.displayName).joined(separator: ", ")
        return Group {
            if agents.isEmpty {
                Text("No agent uses this format yet.")
            } else {
                Text("Usable by: \(names)")
            }
        }
        .font(.caption)
        .foregroundStyle(Theme.textTertiary)
        .fixedSize(horizontal: false, vertical: true)
    }

    private func urlPlaceholder(_ proto: ProviderProtocol) -> String {
        switch proto {
        case .anthropicMessages: "https://api.anthropic.com"
        case .openaiChat, .openaiResponses: "https://api.openai.com/v1"
        case .gemini: "https://generativelanguage.googleapis.com"
        case .unknown: "https://"
        }
    }

    private var modelsSection: some View {
        EditorSection(title: "Models", footer: "The models this provider serves, offered as suggestions on each agent's settings page.") {
            ForEach(modelIds, id: \.self) { id in
                HStack(spacing: 10) {
                    Text(verbatim: id)
                        .font(.mono(14))
                        .foregroundStyle(Theme.textPrimary)
                        .lineLimit(1).truncationMode(.middle)
                        .frame(maxWidth: .infinity, alignment: .leading)
                    Button(role: .destructive) {
                        modelIds.removeAll { $0 == id }
                    } label: {
                        Image(systemName: "minus.circle.fill")
                    }
                    .buttonStyle(.plain)
                    .foregroundStyle(Theme.danger)
                    .accessibilityLabel("Remove")
                }
                .padding(.horizontal, 16).padding(.vertical, 11)
                divider
            }
            fetchedModels
            HStack(spacing: 10) {
                TextField("Add model ID", text: $newModelId)
                    .font(.mono(14))
                    .textInputAutocapitalization(.never)
                    .autocorrectionDisabled(true)
                    .onSubmit(addModelId)
                Button(action: addModelId) { Image(systemName: "plus.circle.fill") }
                    .buttonStyle(.plain)
                    .foregroundStyle(Theme.accent)
                    .disabled(newModelId.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                    .accessibilityLabel("Add model ID")
            }
            .padding(.horizontal, 16).padding(.vertical, 11)
        }
    }

    /// "Fetch models" and what it found: tap a model to add or drop it.
    @ViewBuilder private var fetchedModels: some View {
        if fetchModels != nil {
            let listing = ProviderEditing.listingEndpoint(endpoints)
            let source = listing.flatMap {
                ProviderEditing.keySource(editing: editing?.id, savedUrls: editing?.endpoints.map(\.baseUrl) ?? [],
                                          url: $0.baseUrl, typedKey: trimmedKey)
            }
            Button {
                if let listing, let source { runFetch(listing, source) }
            } label: {
                HStack(spacing: 8) {
                    Label("Fetch models", systemImage: "arrow.down.circle")
                    Spacer(minLength: 8)
                    if fetch == .loading { ProgressView().controlSize(.small) }
                }
                .padding(.horizontal, 16).padding(.vertical, 13)
            }
            .buttonStyle(.plain)
            .foregroundStyle(Theme.accent)
            .disabled(listing == nil || source == nil || fetch == .loading)
            if listing == nil || source == nil {
                Text(listing == nil ? "Add an endpoint with a base URL to fetch its models."
                     : editing == nil ? "Enter the API key to fetch the models."
                     : "The saved key is only used at the provider's saved addresses. Enter the API key to fetch models from this one.")
                    .font(.caption).foregroundStyle(Theme.textTertiary)
                    .padding(.horizontal, 16).padding(.bottom, 11)
            }
            switch fetch {
            case .failed(let message):
                Text(verbatim: message)
                    .font(.caption).foregroundStyle(Theme.danger)
                    .fixedSize(horizontal: false, vertical: true)
                    .padding(.horizontal, 16).padding(.bottom, 11)
            case .loaded(let models) where models.isEmpty:
                Text("The provider listed no models.")
                    .font(.caption).foregroundStyle(Theme.textTertiary)
                    .padding(.horizontal, 16).padding(.bottom, 11)
            case .loaded(let models):
                ForEach(models, id: \.id) { model in
                    divider
                    Button { toggle(model.id) } label: {
                        HStack(spacing: 10) {
                            VStack(alignment: .leading, spacing: 2) {
                                Text(verbatim: model.id).font(.mono(13)).foregroundStyle(Theme.textPrimary)
                                    .lineLimit(1).truncationMode(.middle)
                                if let display = model.displayName, display != model.id {
                                    Text(verbatim: display).font(.caption).foregroundStyle(Theme.textTertiary).lineLimit(1)
                                }
                            }
                            .frame(maxWidth: .infinity, alignment: .leading)
                            Image(systemName: modelIds.contains(model.id) ? "checkmark.circle.fill" : "plus.circle")
                                .foregroundStyle(Theme.accent)
                        }
                        .padding(.horizontal, 16).padding(.vertical, 9)
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                }
            default:
                EmptyView()
            }
            divider
        }
    }

    private func toggle(_ id: String) {
        if modelIds.contains(id) { modelIds.removeAll { $0 == id } } else { modelIds.append(id) }
    }

    private func runFetch(_ endpoint: ProviderEndpoint, _ source: ListProviderModelsBody.KeySource) {
        guard let fetchModels else { return }
        fetch = .loading
        let body = ProviderEditing.modelsBody(endpoint: endpoint, keySource: source)
        Task {
            do { fetch = .loaded(try await fetchModels(body).models) }
            catch { fetch = .failed(error.localizedDescription) }
        }
    }

    /// The fetched models, as entries carrying what the provider said about them.
    private var fetchedEntries: [ProviderModelEntry] {
        if case .loaded(let models) = fetch { return models.map(ProviderEditing.entry) }
        return []
    }

    private func addModelId() {
        let id = newModelId.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !id.isEmpty else { return }
        if !modelIds.contains(id) { modelIds.append(id) }
        newModelId = ""
    }

    // MARK: - Save

    private func save() {
        guard canSave else { return }
        isSaving = true
        Task {
            do {
                if let editing {
                    try await onUpdate(Self.change(for: editing, name: trimmedName, apiKey: trimmedKey,
                                                   endpoints: endpoints, modelIds: modelIds,
                                                   presetId: .some(presetId), fetched: fetchedEntries))
                } else {
                    try await onCreate(ModelProviderDraft(
                        name: trimmedName, apiKey: trimmedKey, endpoints: endpoints,
                        models: ProviderEditing.entries(modelIds, known: fetchedEntries),
                        presetId: presetId))
                }
                dismiss()
            } catch {
                saveError = error.localizedDescription
                isSaving = false
            }
        }
    }

    /// The edit to send: only what changed. A kept model keeps the name and
    /// context window the server knows for it; a fetched one, what the
    /// provider said. `presetId` is the template on screen (`.some(nil)` =
    /// Custom, which clears a stored one with `""`); nil leaves it alone.
    static func change(
        for existing: ModelProviderInfo, name: String, apiKey: String,
        endpoints: [ProviderEndpoint], modelIds: [String],
        presetId: String?? = nil, fetched: [ProviderModelEntry] = []
    ) -> ModelProviderChange {
        var change = ModelProviderChange(id: existing.id)
        // Byte for byte: an edit to canonically equivalent text is an edit.
        change.name = name.sameBytes(existing.name) ? nil : name
        change.apiKey = apiKey.isEmpty ? nil : apiKey
        let sameEndpoints = endpoints.count == existing.endpoints.count
            && zip(endpoints, existing.endpoints).allSatisfy { $0.sameBytes($1) }
        change.endpoints = sameEndpoints ? nil : endpoints
        if !modelIds.sameBytes(existing.models.map(\.id)) {
            change.models = ProviderEditing.entries(modelIds, known: existing.models + fetched)
        }
        // `presetId` nil: the template wasn't part of this edit.
        if let chosen = presetId {
            change.presetId = ProviderEditing.presetChange(existing: existing.presetId, chosen: chosen)
        }
        return change
    }
}
