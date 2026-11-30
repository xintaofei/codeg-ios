import SwiftUI

/// Add / Edit a model provider on a V1 server (codeg ≤ 0.50.0), where a
/// provider belongs to one agent and holds that agent's model:
/// - agent picker limited to `AgentType.modelProviderSupported`;
/// - Claude Code shows the per-model slots, merged into the stored `model` JSON
///   so its other keys (custom model option, picker models) survive; other
///   agents show a single model field;
/// - API key uses "blank = keep" on edit (only sent when re-entered);
/// - on edit, name/apiUrl/model are sent only when changed;
/// - "Fetch models" lists the provider's models in the agent's own format,
///   with the key typed here or — at the provider's saved URL only — the
///   saved one; picking one fills the model (Claude: the main slot, the
///   other slots kept).
struct ModelProviderEditorSheet: View {
    let editing: ModelProviderInfo?
    let onCreate: (ModelProviderDraft) async throws -> Void
    let onUpdate: (ModelProviderChange) async throws -> Void
    /// Lists a provider's models (the page's server).
    var fetchModels: ((ListProviderModelsBody) async throws -> ProviderModelList)? = nil

    @State private var name: String
    @State private var apiUrl: String
    @State private var apiKey: String = ""
    @State private var agentType: AgentType
    @State private var singleModel: String
    @State private var claude: ClaudeProviderModel
    @State private var isSaving = false
    @State private var saveError: String?
    @State private var fetching = false
    @State private var fetched: [ProviderModelList.Model]?
    @State private var fetchError: String?
    @Environment(\.dismiss) private var dismiss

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
        _name = State(initialValue: editing?.name ?? "")
        _apiUrl = State(initialValue: editing?.apiUrl ?? "")
        let agent = editing?.legacyAgentType ?? AgentType.modelProviderSupported.first ?? .claudeCode
        _agentType = State(initialValue: agent)
        if agent == .claudeCode {
            _claude = State(initialValue: ClaudeProviderModel.parse(editing?.legacyModel))
            _singleModel = State(initialValue: "")
        } else {
            _claude = State(initialValue: ClaudeProviderModel())
            _singleModel = State(initialValue: editing?.legacyModel ?? "")
        }
    }

    private var isEdit: Bool { editing != nil }
    private var trimmedName: String { name.trimmingCharacters(in: .whitespacesAndNewlines) }
    private var trimmedURL: String { apiUrl.trimmingCharacters(in: .whitespacesAndNewlines) }
    private var trimmedKey: String { apiKey.trimmingCharacters(in: .whitespacesAndNewlines) }

    /// `nil` when no model is set. Claude's slots merge onto the stored object.
    private var modelValue: String? {
        if agentType == .claudeCode { return claude.merged(onto: editing?.legacyModel) }
        let t = singleModel.trimmingCharacters(in: .whitespacesAndNewlines)
        return t.isEmpty ? nil : t
    }

    private var canSave: Bool {
        guard !trimmedName.isEmpty, !trimmedURL.isEmpty, !isSaving else { return false }
        // A key is required to create; on edit a blank field keeps the stored one.
        return isEdit || !trimmedKey.isEmpty
    }

    var body: some View {
        NavigationStack {
            ZStack {
                CodegBackground()
                ScrollView {
                    VStack(spacing: 18) {
                        detailsSection
                        authSection
                        modelSection
                        fetchSection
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

    private var detailsSection: some View {
        // The agent type is immutable after creation (dependent agents bind to a
        // provider by id and rely on its agent_type), so the picker is shown only
        // when adding; on edit it's a static row and never sent in the update.
        EditorSection(title: "Provider", footer: isEdit ? "The agent can’t be changed after the provider is created." : nil) {
            FieldRow(label: "Name") {
                TextField("My provider", text: $name)
            }
            Divider().overlay(Theme.hairline)
            FieldRow(label: "Agent") {
                if isEdit {
                    Text(agentType.displayName)
                        .foregroundStyle(Theme.textSecondary)
                        .frame(maxWidth: .infinity, alignment: .leading)
                } else {
                    SelectField(selection: $agentType,
                                options: AgentType.modelProviderSupported.map { SelectOption(value: $0, label: $0.displayName) })
                }
            }
            Divider().overlay(Theme.hairline)
            FieldRow(label: "API URL") {
                TextField("https://api.example.com/v1", text: $apiUrl)
                    .font(.mono(15))
                    .keyboardType(.URL)
                    .textInputAutocapitalization(.never)
                    .autocorrectionDisabled(true)
            }
        }
    }

    private var authSection: some View {
        EditorSection(
            title: "Authentication",
            footer: isEdit ? "Leave blank to keep the stored API key." : "The API key for this provider."
        ) {
            FieldRow(label: "API Key") {
                SecureField(isEdit ? (editing?.apiKeyMasked.isEmpty == false ? "Keep current key" : "API key") : "API key", text: $apiKey)
                    .font(.mono(15))
                    .textContentType(.password)
            }
        }
    }

    @ViewBuilder
    private var modelSection: some View {
        if agentType == .claudeCode {
            EditorSection(title: "Models", footer: "Optional per-role model overrides. Leave blank to use defaults.") {
                claudeField("Main", text: $claude.main, placeholder: "claude-sonnet-4-6")
                Divider().overlay(Theme.hairline)
                claudeField("Reasoning", text: $claude.reasoning, placeholder: "claude-opus-4-8")
                Divider().overlay(Theme.hairline)
                claudeField("Haiku", text: $claude.haiku, placeholder: "claude-haiku-4-5")
                Divider().overlay(Theme.hairline)
                claudeField("Sonnet", text: $claude.sonnet, placeholder: "claude-sonnet-4-6")
                Divider().overlay(Theme.hairline)
                claudeField("Opus", text: $claude.opus, placeholder: "claude-opus-4-8")
                Divider().overlay(Theme.hairline)
                claudeField("Fable", text: $claude.fable, placeholder: "claude-fable")
            }
        } else {
            EditorSection(title: "Model", footer: structuredModel
                          ? "This binding's model list is edited on the desktop app."
                          : "Optional. Leave blank to use the provider default.") {
                FieldRow(label: "Model") {
                    TextField(modelPlaceholder, text: $singleModel)
                        .font(.mono(15))
                        .textInputAutocapitalization(.never)
                        .autocorrectionDisabled(true)
                        // A structured model list round-trips untouched.
                        .disabled(structuredModel)
                }
            }
        }
    }

    /// The request "Fetch models" would send, or nil with why not.
    static func fetchRequest(editing: ModelProviderInfo?, agentType: AgentType, apiUrl: String,
                             apiKey: String) -> ListProviderModelsBody? {
        guard let endpoint = ModelProviderInfo.legacyEndpoints(agent: agentType, apiUrl: apiUrl).first,
              let source = ProviderEditing.keySource(
                  editing: editing?.id, savedUrls: [editing?.legacyApiUrl ?? editing?.apiUrl].compactMap { $0 },
                  url: endpoint.baseUrl, typedKey: apiKey) else { return nil }
        var body = ProviderEditing.modelsBody(endpoint: endpoint, keySource: source)
        // Claude Code sends the key as `ANTHROPIC_AUTH_TOKEN` (a bearer), not
        // Anthropic's own `x-api-key`: ask the way it does (the desktop's V1).
        if agentType == .claudeCode { body = ListProviderModelsBody(params: .init(
            protocol: body.params.protocol, baseUrl: body.params.baseUrl,
            keySource: body.params.keySource, keyHeader: "bearer")) }
        return body
    }

    /// A Codex model value that is structured (`customs` / `catalog`): it is
    /// edited on the desktop only (plan U2) — never replaced with a slug.
    static func isStructuredCodexModel(_ agentType: AgentType, _ value: String?) -> Bool {
        agentType == .codex && ClaudeProviderModel.object(value) != nil
    }

    private var structuredModel: Bool {
        Self.isStructuredCodexModel(agentType, editing?.legacyModel)
    }

    /// The model a fetched one is picked as: Claude's main slot, else the model.
    private var pickedModel: String {
        agentType == .claudeCode ? claude.main : singleModel.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private func pick(_ id: String) {
        guard !structuredModel else { return }
        if agentType == .claudeCode { claude.main = id } else { singleModel = id }
    }

    @ViewBuilder
    private var fetchSection: some View {
        if fetchModels != nil {
            let request = Self.fetchRequest(editing: editing, agentType: agentType, apiUrl: trimmedURL, apiKey: trimmedKey)
            EditorSection(title: "Provider models",
                          footer: request != nil ? nil
                              : trimmedURL.isEmpty ? "Enter the API URL to fetch its models."
                              : isEdit ? "The saved key is only used at the provider's saved addresses. Enter the API key to fetch models from this one."
                              : "Enter the API key to fetch the models.") {
                Button {
                    guard let request, let fetchModels else { return }
                    fetching = true
                    fetchError = nil
                    Task {
                        do { fetched = try await fetchModels(request).models }
                        catch { fetchError = error.localizedDescription }
                        fetching = false
                    }
                } label: {
                    HStack(spacing: 8) {
                        Label("Fetch models", systemImage: "arrow.down.circle")
                        Spacer(minLength: 8)
                        if fetching { ProgressView().controlSize(.small) }
                    }
                    .padding(.horizontal, 16).padding(.vertical, 13)
                }
                .buttonStyle(.plain)
                .foregroundStyle(Theme.accent)
                .disabled(request == nil || fetching)
                if let fetchError {
                    Text(verbatim: fetchError).font(.caption).foregroundStyle(Theme.danger)
                        .fixedSize(horizontal: false, vertical: true)
                        .padding(.horizontal, 16).padding(.bottom, 11)
                }
                if let fetched, fetched.isEmpty {
                    Text("The provider listed no models.").font(.caption).foregroundStyle(Theme.textTertiary)
                        .padding(.horizontal, 16).padding(.bottom, 11)
                }
                ForEach(fetched ?? [], id: \.id) { model in
                    Divider().overlay(Theme.hairline)
                    Button { pick(model.id) } label: {
                        HStack(spacing: 10) {
                            Text(verbatim: model.id).font(.mono(13)).foregroundStyle(Theme.textPrimary)
                                .lineLimit(1).truncationMode(.middle)
                                .frame(maxWidth: .infinity, alignment: .leading)
                            if pickedModel == model.id {
                                Image(systemName: "checkmark").foregroundStyle(Theme.accent)
                            }
                        }
                        .padding(.horizontal, 16).padding(.vertical, 9)
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .disabled(structuredModel)
                }
            }
        }
    }

    private func claudeField(_ label: LocalizedStringKey, text: Binding<String>, placeholder: String) -> some View {
        FieldRow(label: label) {
            TextField(placeholder, text: text)
                .font(.mono(15))
                .textInputAutocapitalization(.never)
                .autocorrectionDisabled(true)
        }
    }

    private var modelPlaceholder: LocalizedStringKey {
        switch agentType {
        case .codex: "gpt-5-codex"
        case .gemini: "gemini-2.5-pro"
        default: "model name"
        }
    }

    // MARK: - Save

    private func save() {
        guard canSave else { return }
        isSaving = true
        Task {
            do {
                if let editing {
                    try await onUpdate(Self.change(for: editing, name: trimmedName, apiUrl: trimmedURL, apiKey: trimmedKey,
                                                   agentType: agentType, modelValue: modelValue))
                } else {
                    try await onCreate(ModelProviderDraft(
                        name: trimmedName, apiKey: trimmedKey,
                        endpoints: ModelProviderInfo.legacyEndpoints(agent: agentType, apiUrl: trimmedURL),
                        agentType: agentType, legacyModel: modelValue))
                }
                dismiss()
            } catch {
                saveError = error.localizedDescription
                isSaving = false
            }
        }
    }

    /// Build the partial update: only fields that changed (nil = keep). The model
    /// field sends an empty string to clear when it changed-to-empty (matching the
    /// web), nil to keep. The agent type is never sent — it's immutable server-side.
    /// The URL is compared trimmed on both sides: a stored URL with stray
    /// whitespace is not an edit, so a plain rename sends only the name.
    static func change(for existing: ModelProviderInfo, name trimmedName: String, apiUrl trimmedURL: String,
                       apiKey trimmedKey: String, agentType: AgentType, modelValue: String?) -> ModelProviderChange {
        var change = ModelProviderChange(id: existing.id)
        change.name = trimmedName.sameBytes(existing.name) ? nil : trimmedName
        if !trimmedURL.sameBytes(existing.apiUrl.trimmingCharacters(in: .whitespacesAndNewlines)) {
            change.endpoints = ModelProviderInfo.legacyEndpoints(agent: agentType, apiUrl: trimmedURL)
        }
        change.apiKey = trimmedKey.isEmpty ? nil : trimmedKey
        // Detect model changes SEMANTICALLY so a JSON key-order difference (a
        // web-created Claude provider stores keys in a different order than our
        // serializer) can't trigger a spurious update + server config cascade.
        let nextModel = modelValue ?? ""
        let prevModel: String
        if agentType == .claudeCode {
            prevModel = ClaudeProviderModel.parse(existing.legacyModel).merged(onto: existing.legacyModel) ?? ""
        } else {
            prevModel = (existing.legacyModel ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        }
        change.legacyModel = nextModel.sameBytes(prevModel) ? nil : nextModel
        return change
    }
}
