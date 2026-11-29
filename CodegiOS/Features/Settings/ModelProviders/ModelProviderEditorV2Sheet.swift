import SwiftUI

/// Add / Edit a model provider on a codeg ≥ 0.50.1 server, where a provider
/// serves one base URL per message format and agents are matched to it by
/// those formats (the desktop's `model-provider-dialog`, minus templates and
/// model fetching):
/// - name and API key (required to create; on edit blank keeps the stored key
///   — never the masked one, never "", which the server would store and
///   cascade into every bound agent's env);
/// - endpoint rows (format + base URL), at most one per format; an endpoint
///   in a format this build doesn't know is kept as it is;
/// - model ids (suggestions for the agents bound to it).
/// On edit only what changed is sent: unchanged endpoints / models aren't, so
/// nothing the server holds that this screen doesn't show can be lost.
struct ModelProviderEditorV2Sheet: View {
    let editing: ModelProviderInfo?
    let onCreate: (ModelProviderDraft) async throws -> Void
    let onUpdate: (ModelProviderChange) async throws -> Void

    private struct EndpointRow: Identifiable, Equatable {
        let id = UUID()
        var proto: ProviderProtocol
        var baseUrl: String
    }

    @State private var name: String
    @State private var apiKey = ""
    @State private var rows: [EndpointRow]
    @State private var modelIds: [String]
    @State private var newModelId = ""
    @State private var isSaving = false
    @State private var saveError: String?
    @Environment(\.dismiss) private var dismiss

    init(
        editing: ModelProviderInfo?,
        onCreate: @escaping (ModelProviderDraft) async throws -> Void,
        onUpdate: @escaping (ModelProviderChange) async throws -> Void
    ) {
        self.editing = editing
        self.onCreate = onCreate
        self.onUpdate = onUpdate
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

    private var endpointsSection: some View {
        EditorSection(
            title: "API endpoints",
            footer: validationMessage ?? "One base URL per message format the provider serves. Agents are matched to a provider by these formats."
        ) {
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
                                                   endpoints: endpoints, modelIds: modelIds))
                } else {
                    try await onCreate(ModelProviderDraft(
                        name: trimmedName, apiKey: trimmedKey, endpoints: endpoints,
                        models: modelIds.map { ProviderModelEntry(id: $0) }))
                }
                dismiss()
            } catch {
                saveError = error.localizedDescription
                isSaving = false
            }
        }
    }

    /// The edit to send: only what changed. A kept model keeps the name and
    /// context window the server knows for it.
    static func change(
        for existing: ModelProviderInfo, name: String, apiKey: String,
        endpoints: [ProviderEndpoint], modelIds: [String]
    ) -> ModelProviderChange {
        var change = ModelProviderChange(id: existing.id)
        change.name = name != existing.name ? name : nil
        change.apiKey = apiKey.isEmpty ? nil : apiKey
        change.endpoints = endpoints != existing.endpoints ? endpoints : nil
        if modelIds != existing.models.map(\.id) {
            let known = Dictionary(existing.models.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
            change.models = modelIds.map { known[$0] ?? ProviderModelEntry(id: $0) }
        }
        return change
    }
}
