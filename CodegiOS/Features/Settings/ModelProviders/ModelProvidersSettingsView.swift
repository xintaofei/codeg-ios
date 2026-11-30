import SwiftUI

/// Model providers, in whichever shape the server speaks: on codeg ≥ 0.50.1 a
/// flat list of providers serving message formats; on older servers grouped by
/// the agent each belongs to. List + add / edit / delete; no reordering, so it
/// uses the ScrollView + LazyVStack glass pattern. Tapping a row opens its
/// editor; long-press offers edit / delete.
struct ModelProvidersSettingsView: View {
    @State private var model: ModelProvidersSettingsModel
    @State private var editorRoute: EditorRoute?
    @State private var pendingDelete: ModelProviderInfo?
    @Environment(\.horizontalSizeClass) private var horizontalSizeClass
    @Environment(ServerCapabilities.self) private var capabilities: ServerCapabilities?

    enum EditorRoute: Identifiable {
        /// A new provider, in the shape decided when the sheet was presented —
        /// kept for that sheet's whole life, so a shape learned meanwhile (a
        /// 422 on its own save) can't swap the editor and lose the draft.
        case add(ProviderSchema)
        case edit(ModelProviderInfo)
        var id: String {
            switch self {
            case .add: "add"
            case .edit(let p): "edit-\(p.id)"
            }
        }
    }

    init(client: CodegClient?) {
        _model = State(initialValue: ModelProvidersSettingsModel(client: client))
    }

    var body: some View {
        ZStack {
            CodegBackground()
            content
        }
        // A standard large title (matches Experts / Skills / Agents): big at the
        // top on compact, collapsing to a centered inline title as the list
        // scrolls. iPad keeps the system default for a detail pane.
        .navigationTitle("Model Providers")
        .navigationBarTitleDisplayMode(horizontalSizeClass == .compact ? .large : .automatic)
        .toolbar {
            if model.items.contains(where: { $0.schema == .v2 }) {
                ToolbarItem(placement: .topBarTrailing) { formatFilterMenu }
            }
            ToolbarItem(placement: .topBarTrailing) {
                Button { editorRoute = .add(model.writeSchema(capabilities)) } label: { Image(systemName: "plus") }
                    .tint(Theme.accent)
                    .accessibilityLabel("Add Model Provider")
            }
        }
        .sheet(item: $editorRoute) { editorSheet($0) }
        .confirmationDialog(
            "Delete Provider",
            isPresented: deleteDialogBinding,
            titleVisibility: .visible,
            presenting: pendingDelete
        ) { provider in
            Button("Delete \(provider.name)", role: .destructive) {
                Task { await model.delete(provider) }
                pendingDelete = nil
            }
            Button("Cancel", role: .cancel) {}
        } message: { provider in
            Text("Remove “\(provider.name)”. Running sessions that use it must be restarted.")
        }
        // Decided against the server shown when it opened.
        .closesOnServerIdentityChange($pendingDelete)
        .overlay(alignment: .bottom) { toastView }
        .animation(.snappy(duration: 0.25), value: model.toast)
        .task {
            model.capabilities = capabilities
            await model.load()
        }
        // Another server, or this one at another version: the list read
        // before belongs to what was there then — read it again.
        .onChange(of: capabilities?.ticket()) { _, _ in
            Task { await model.load() }
        }
    }

    @ViewBuilder
    private var content: some View {
        if model.items.isEmpty {
            switch model.phase {
            case .loading:
                LoadingView(label: "Loading providers…")
            case .failed(let message):
                InlineErrorView(message: message) { Task { await model.load() } }
            case .loaded:
                EmptyStateView(
                    icon: "server.rack",
                    title: "No Model Providers",
                    message: "Add a custom OpenAI-compatible endpoint to route an agent through your own model.",
                    actionTitle: "Add Provider",
                    action: { editorRoute = .add(model.writeSchema(capabilities)) }
                )
            }
        } else {
            ScrollView {
                LazyVStack(alignment: .leading, spacing: 10) {
                    if let error = model.refreshError {
                        RefreshErrorBanner(
                            message: error,
                            retry: { Task { await model.load() } },
                            dismiss: { model.refreshError = nil }
                        )
                    }
                    if model.formatFilter != nil, model.flat.isEmpty, model.grouped.isEmpty {
                        Text("No provider serves this format.")
                            .font(.subheadline).foregroundStyle(Theme.textSecondary)
                            .frame(maxWidth: .infinity).padding(.vertical, 24)
                    }
                    ForEach(model.flat) { provider in
                        providerCard(ModelProviderV2Row(provider: provider), provider)
                    }
                    ForEach(model.grouped, id: \.agent) { group in
                        Text("\(group.agent.label.uppercased()) · \(group.items.count)")
                            .font(.caption.weight(.semibold))
                            .foregroundStyle(Theme.textTertiary)
                            .tracking(0.5)
                            .padding(.top, 6)
                            .padding(.leading, 4)
                        ForEach(group.items) { provider in
                            providerCard(ModelProviderRow(provider: provider), provider)
                        }
                    }
                }
                .padding(.horizontal, Theme.Layout.screenHMargin)
                .padding(.top, 4)
                .padding(.bottom, 24)
            }
            .scrollContentBackground(.hidden)
            .refreshable { await model.load() }
        }
    }

    /// "Filter by message format": all, or the providers serving one format.
    private var formatFilterMenu: some View {
        Menu {
            Picker("Filter by message format", selection: Binding(
                get: { model.formatFilter }, set: { model.formatFilter = $0 })) {
                Text("All formats").tag(ProviderProtocol?.none)
                ForEach(ProviderProtocol.known) { proto in
                    Text(verbatim: proto.displayName).tag(Optional(proto))
                }
            }
        } label: {
            Image(systemName: model.formatFilter == nil
                  ? "line.3.horizontal.decrease.circle" : "line.3.horizontal.decrease.circle.fill")
        }
        .tint(Theme.accent)
        .accessibilityLabel("Filter by message format")
    }

    private func providerCard(_ card: some View, _ provider: ModelProviderInfo) -> some View {
        card
            .contentShape(.rect)
            .onTapGesture { editorRoute = .edit(provider) }
            .contextMenu {
                Button { editorRoute = .edit(provider) } label: { Label("Edit", systemImage: "pencil") }
                Divider()
                Button(role: .destructive) { pendingDelete = provider } label: { Label("Delete", systemImage: "trash") }
            }
    }

    @ViewBuilder
    private var toastView: some View {
        if let toast = model.toast {
            Text(toast)
                .font(.caption.weight(.medium))
                .foregroundStyle(Theme.textPrimary)
                .multilineTextAlignment(.center)
                .padding(.horizontal, 16)
                .padding(.vertical, 11)
                .codegGlassEffect(tint: Theme.accent.opacity(0.18), in: Capsule())
                .padding(.horizontal, 24)
                .padding(.bottom, 18)
                .transition(.move(edge: .bottom).combined(with: .opacity))
                .task(id: toast) {
                    try? await Task.sleep(for: .seconds(3.5))
                    // Don't clear a newer toast (the replacement task dismisses it).
                    if !Task.isCancelled { model.toast = nil }
                }
        }
    }

    @ViewBuilder
    private func editorSheet(_ route: EditorRoute) -> some View {
        switch route {
        case .add(let schema):
            // The editor for the shape the server was believed to speak when
            // it opened; a wrong guess is retried once in the other shape on
            // save when that loses nothing.
            let create: (ModelProviderDraft) async throws -> Void = { draft in
                try await self.model.create(draft, schema: schema, capabilities: capabilities)
            }
            if schema == .v2 {
                ModelProviderEditorV2Sheet(editing: nil, onCreate: create, onUpdate: { _ in },
                                           fetchModels: { try await self.model.fetchModels($0) })
            } else {
                ModelProviderEditorSheet(editing: nil, onCreate: create, onUpdate: { _ in },
                                         fetchModels: { try await self.model.fetchModels($0) })
            }
        case .edit(let provider):
            let update: (ModelProviderChange) async throws -> Void = { change in
                try await self.model.update(change, schema: provider.schema)
            }
            if provider.schema == .v2 {
                ModelProviderEditorV2Sheet(editing: provider, onCreate: { _ in }, onUpdate: update,
                                           fetchModels: { try await self.model.fetchModels($0) })
            } else {
                ModelProviderEditorSheet(editing: provider, onCreate: { _ in }, onUpdate: update,
                                         fetchModels: { try await self.model.fetchModels($0) })
            }
        }
    }

    private var deleteDialogBinding: Binding<Bool> {
        Binding(get: { pendingDelete != nil }, set: { if !$0 { pendingDelete = nil } })
    }
}

/// One provider card: the agent's brand avatar, the provider name, its configured
/// model (when set), and the API endpoint — with a chevron hinting it opens. The
/// agent itself is carried by the enclosing section header + the avatar; the
/// masked key never appears inline (it lives in the editor).
private struct ModelProviderRow: View {
    let provider: ModelProviderInfo

    var body: some View {
        GlassCard(cornerRadius: Theme.Radius.md, padding: 13) {
            HStack(spacing: 13) {
                AgentAvatar(agent: provider.legacyAgentType ?? .claudeCode, size: 40)
                VStack(alignment: .leading, spacing: 3) {
                    Text(provider.name)
                        .font(.headline)
                        .foregroundStyle(Theme.textPrimary)
                        .lineLimit(1)
                    if let summary = modelSummary {
                        HStack(spacing: 5) {
                            Image(systemName: "cpu")
                                .font(.caption2)
                                .foregroundStyle(Theme.accent)
                            summary
                                .font(.subheadline)
                                .foregroundStyle(Theme.textSecondary)
                                .lineLimit(1)
                                .truncationMode(.tail)
                        }
                    }
                    HStack(spacing: 5) {
                        Image(systemName: "network")
                            .font(.caption2)
                            .foregroundStyle(Theme.textTertiary)
                        Text(provider.apiUrl)
                            .font(.mono(11))
                            .foregroundStyle(Theme.textTertiary)
                            .lineLimit(1)
                            .truncationMode(.middle)
                    }
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                Image(systemName: "chevron.right")
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(Theme.textTertiary)
            }
        }
        .contentShape(Rectangle())
    }

    /// A compact summary of the provider's configured model(s), or nil when it
    /// uses the provider default. For Claude Code the `model` field is a per-role
    /// JSON object (`{main,reasoning,haiku,sonnet,opus}`): prefer the `main`
    /// model, appending `+N` for any other overrides; if `main` is unset show the
    /// lone override or an "N model overrides" count. Other agents store a plain
    /// model name. Reads only `model` — never any key material.
    private var modelSummary: Text? {
        if provider.legacyAgentType == .claudeCode {
            let m = ClaudeProviderModel.parse(provider.legacyModel)
            let set = [m.main, m.reasoning, m.haiku, m.sonnet, m.opus, m.fable].filter { !$0.isEmpty }
            guard !set.isEmpty else { return nil }
            if !m.main.isEmpty {
                return Text(verbatim: set.count == 1 ? m.main : "\(m.main) +\(set.count - 1)")
            }
            return set.count == 1 ? Text(verbatim: set[0]) : Text("\(set.count) model overrides")
        } else {
            let trimmed = (provider.legacyModel ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
            return trimmed.isEmpty ? nil : Text(verbatim: trimmed)
        }
    }
}

/// One V2 provider card: the name, a badge per message format it serves with
/// that endpoint's URL, and how many models it lists. The masked key never
/// appears inline (it lives in the editor).
private struct ModelProviderV2Row: View {
    let provider: ModelProviderInfo

    var body: some View {
        GlassCard(cornerRadius: Theme.Radius.md, padding: 13) {
            HStack(spacing: 13) {
                VStack(alignment: .leading, spacing: 5) {
                    HStack(spacing: 6) {
                        Text(provider.name)
                            .font(.headline)
                            .foregroundStyle(Theme.textPrimary)
                            .lineLimit(1)
                        // The template, when the name doesn't already say it.
                        if let preset = ProviderPreset.find(provider.presetId), preset.label != provider.name {
                            Text(verbatim: preset.label)
                                .font(.caption)
                                .foregroundStyle(Theme.textTertiary)
                                .lineLimit(1)
                        }
                    }
                    ForEach(provider.endpoints, id: \.protocol) { endpoint in
                        HStack(spacing: 6) {
                            Text(verbatim: endpoint.protocol.displayName)
                                .font(.caption2.weight(.semibold))
                                .foregroundStyle(Theme.accent)
                                .padding(.horizontal, 6).padding(.vertical, 2)
                                .background(Theme.accent.opacity(0.12), in: Capsule())
                            Text(verbatim: endpoint.baseUrl)
                                .font(.mono(11))
                                .foregroundStyle(Theme.textTertiary)
                                .lineLimit(1)
                                .truncationMode(.middle)
                        }
                    }
                    if !provider.models.isEmpty {
                        HStack(spacing: 5) {
                            Image(systemName: "cpu")
                                .font(.caption2)
                                .foregroundStyle(Theme.textTertiary)
                            Text("\(provider.models.count) models")
                                .font(.caption)
                                .foregroundStyle(Theme.textSecondary)
                        }
                    }
                    let bound = ProviderEditing.deleteBlockers(provider)
                    if !bound.isEmpty {
                        HStack(spacing: 5) {
                            Text("Used by")
                                .font(.caption)
                                .foregroundStyle(Theme.textSecondary)
                            ForEach(bound, id: \.self) { agent in
                                AgentAvatar(agent: agent, size: 18)
                                    .accessibilityLabel(Text(verbatim: agent.displayName))
                            }
                        }
                        .accessibilityElement(children: .combine)
                    }
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                Image(systemName: "chevron.right")
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(Theme.textTertiary)
            }
        }
        .contentShape(Rectangle())
    }
}
