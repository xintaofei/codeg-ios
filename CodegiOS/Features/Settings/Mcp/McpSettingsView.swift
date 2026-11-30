import SwiftUI

/// MCP servers across every agent, from the server's MCP engine (codeg ≥
/// 0.46, plan §C.3): one row per server name, grouping each agent's own entry
/// — never merged, definitions that differ kept apart. Tapping a row opens
/// its detail (definitions, each agent's switch, rename, remove); "+" adds a
/// server as JSON or from a pasted configuration.
struct McpSettingsView: View {
    @State private var model: McpSettingsModel
    @State private var sheet: McpSheetRoute?
    @Environment(\.horizontalSizeClass) private var horizontalSizeClass
    @Environment(ServerEventHub.self) private var events: ServerEventHub?
    @Environment(ServerCapabilities.self) private var capabilities: ServerCapabilities?

    init(client: CodegClient?) {
        _model = State(initialValue: McpSettingsModel(client: client))
    }

    /// Writes can be decided now: the inventory's reading is current and the
    /// server isn't known to lack the engine (an unknown version is fine —
    /// see `McpSettingsModel.ensureWritable`).
    private var writeTicket: ServerCapabilities.ReadingTicket? {
        if let capabilities, McpSettingsModel.engineRefused(capabilities) { return nil }
        return model.writeTicket
    }

    var body: some View {
        ZStack {
            CodegBackground()
            content
        }
        .screenTitle("MCP", compact: horizontalSizeClass == .compact)
        .toolbar {
            ToolbarItem(placement: .topBarTrailing) {
                Menu {
                    Button { open(.create) } label: { Label("Add by hand", systemImage: "curlybraces") }
                    Button { open(.paste) } label: { Label("Paste configuration", systemImage: "doc.on.clipboard") }
                } label: { Image(systemName: "plus") }
                    .tint(Theme.accent)
                    .disabled(writeTicket == nil || model.model == nil)
                    .accessibilityLabel("Add MCP Server")
            }
        }
        .sheet(item: $sheet) { route in McpSheet(route: route, model: model) }
        // Decided against the server shown when it opened.
        .closesOnServerIdentityChange($sheet)
        .task {
            model.capabilities = capabilities
            await model.load()
        }
        .onChange(of: capabilities?.ticket()) { _, _ in
            model.capabilities = capabilities
            Task { await model.load() }
        }
        // Changed elsewhere (the desktop, another client): re-read while this
        // screen is up, and poll while the event socket is down.
        .task {
            guard let events else { return }
            for await _ in events.events([ServerChannel.mcpChanged]) { await model.load() }
        }
        .task { await events?.fallbackPoll { await model.load() } }
    }

    private func open(_ kind: McpSheetRoute.Kind) {
        guard let ticket = writeTicket else { return }
        sheet = McpSheetRoute(kind: kind, flow: McpFlow(ticket: ticket, opened: model.model?.inventory))
    }

    @ViewBuilder
    private var content: some View {
        if let inventory = model.model {
            list(inventory)
        } else {
            switch model.phase {
            case .loading:
                LoadingView(label: "Loading MCP servers…")
            case .failed(let message):
                InlineErrorView(message: message) { Task { await model.load() } }
            case .unsupported:
                EmptyStateView(icon: "exclamationmark.triangle", title: "MCP needs a newer server",
                               message: "This server has no MCP engine. Upgrade the server to codeg 0.46 or later to manage MCP servers here.")
            case .loaded:
                EmptyView()
            }
        }
    }

    private func list(_ inventory: McpModel) -> some View {
        ScrollView {
            LazyVStack(spacing: 10) {
                if let capabilities, writeTicket == nil {
                    ServerVersionNotice(capabilities: capabilities, scope: .all)
                }
                if let error = model.refreshError {
                    RefreshErrorBanner(message: error, retry: { Task { await model.load() } },
                                       dismiss: { model.refreshError = nil })
                }
                McpRowFailureBanners(model: model, key: nil)
                // One agent's file being unreadable hides only its servers.
                ForEach(inventory.agents.filter { $0.unreadable || ($0.editBlock?.isProblem ?? false) }, id: \.id) { info in
                    McpFileProblemBanner(info: info)
                }
                if inventory.servers.isEmpty {
                    EmptyStateView(icon: "puzzlepiece.extension", title: "No MCP Servers",
                                   message: "Servers set up in any agent's configuration on this host show up here.")
                        .padding(.top, 40)
                }
                ForEach(inventory.servers) { server in
                    NavigationLink {
                        McpServerDetailView(model: model, key: server.key)
                    } label: {
                        McpServerRow(server: server)
                    }
                    .buttonStyle(.plain)
                }
            }
            .padding(.horizontal, Theme.Layout.screenHMargin)
            .padding(.top, 2)
            .padding(.bottom, 24)
        }
        .scrollContentBackground(.hidden)
        .refreshable { await model.load() }
    }
}

/// An agent whose file can't be read or edited (the old page's warnings).
private struct McpFileProblemBanner: View {
    let info: McpAgentInfo

    private var reason: String {
        let text = info.editBlock.map(McpText.block) ?? info.inventory.config.reason.map { McpText.issue($0, .file) } ?? ""
        // The parser's own words (line, column), with any source excerpt dropped.
        let issue: McpIssue? = info.inventory.config.reason ?? {
            if case .related(_, let reason)? = info.editBlock { return reason }
            return nil
        }()
        guard let issue, let detail = McpText.shownDetail(code: issue.code, issue.detail) else { return text }
        return "\(text) (\(detail))"
    }

    var body: some View {
        Label {
            VStack(alignment: .leading, spacing: 2) {
                Text(verbatim: "\(McpText.agent(info.agent)): \(reason)")
                    .fixedSize(horizontal: false, vertical: true)
                Text(verbatim: info.inventory.config.path).font(.mono(10)).foregroundStyle(Theme.textTertiary)
                    .lineLimit(1).truncationMode(.middle)
            }
        } icon: {
            Image(systemName: "exclamationmark.triangle.fill")
        }
        .font(.caption)
        .foregroundStyle(Theme.warning)
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(.horizontal, 12)
        .padding(.vertical, 10)
        .background(Theme.warning.opacity(0.08), in: RoundedRectangle(cornerRadius: Theme.Radius.sm))
    }
}

/// One server: its name, transports, how many definitions the agents hold,
/// a problem / reserved mark, and the agents holding it (on bright, off dim).
private struct McpServerRow: View {
    let server: McpServer

    var body: some View {
        GlassCard(cornerRadius: Theme.Radius.md, padding: 14) {
            VStack(alignment: .leading, spacing: 9) {
                HStack(spacing: 8) {
                    Image(systemName: server.reserved ? "lock.fill" : "puzzlepiece.extension.fill")
                        .font(.system(size: 14, weight: .semibold))
                        .foregroundStyle(server.reserved ? Theme.textTertiary : Theme.accent)
                    Text(verbatim: server.key)
                        .font(.headline)
                        .foregroundStyle(Theme.textPrimary)
                        .lineLimit(1)
                    ForEach(server.transports, id: \.self) { McpBadge(text: McpText.transport($0).uppercased()) }
                    Spacer(minLength: 4)
                    Image(systemName: "chevron.right")
                        .font(.caption.weight(.semibold))
                        .foregroundStyle(Theme.textTertiary)
                }
                HStack(spacing: 6) {
                    if server.groups.count > 1 {
                        McpBadge(text: String(localized: "\(server.groups.count) definitions"), tint: Theme.warning)
                    }
                    if server.groups.isEmpty {
                        McpBadge(text: String(localized: "Unreadable"), tint: Theme.danger)
                    }
                    if server.hasProblems {
                        McpBadge(text: String(localized: "Problem"), tint: Theme.danger)
                    }
                    if server.reserved {
                        McpBadge(text: String(localized: "Reserved name"), tint: Theme.textTertiary)
                    }
                    Spacer(minLength: 0)
                    HStack(spacing: -4) {
                        ForEach(Array(server.holders.prefix(6).enumerated()), id: \.offset) { _, holder in
                            McpAgentGlyph(agent: holder.info.agent, size: 20)
                                .opacity(holder.entry.enabled ? 1 : 0.35)
                        }
                    }
                    if server.holders.count > 6 {
                        Text(verbatim: "+\(server.holders.count - 6)").font(.caption2).foregroundStyle(Theme.textTertiary)
                    }
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
        }
        .accessibilityElement(children: .combine)
    }
}

struct McpBadge: View {
    let text: String
    var tint: Color = Theme.accent

    var body: some View {
        Text(verbatim: text)
            .font(.system(size: 10, weight: .bold))
            .tracking(0.3)
            .foregroundStyle(tint)
            .padding(.horizontal, 7)
            .padding(.vertical, 3)
            .background(tint.opacity(0.14), in: Capsule())
    }
}

// MARK: - Detail

/// One server across every agent: each distinct definition (secrets masked,
/// tap to show), each agent's switch (the desktop's `switchOf`), entries
/// Codeg can't describe with their problems, and rename / remove.
struct McpServerDetailView: View {
    let model: McpSettingsModel
    let key: String

    @State private var sheet: McpSheetRoute?
    @State private var question: McpSwitchQuestion?
    @State private var showAll = false
    @Environment(ServerCapabilities.self) private var capabilities: ServerCapabilities?

    private var writeTicket: ServerCapabilities.ReadingTicket? {
        if let capabilities, McpSettingsModel.engineRefused(capabilities) { return nil }
        return model.writeTicket
    }

    var body: some View {
        ZStack {
            CodegBackground()
            if let inventory = model.model, let server = inventory.server(key) {
                ScrollView {
                    VStack(alignment: .leading, spacing: 18) {
                        if let capabilities, writeTicket == nil {
                            ServerVersionNotice(capabilities: capabilities, scope: .all)
                        }
                        McpRowFailureBanners(model: model, key: key)
                        definitions(server, inventory)
                        if !server.undescribed.isEmpty { undescribed(server) }
                        agents(server, inventory)
                        actions(server, inventory)
                    }
                    .padding(.horizontal, Theme.Layout.screenHMargin)
                    .padding(.vertical, 12)
                }
            } else {
                VStack(spacing: 14) {
                    // A switch that failed part-way stays explained even when
                    // its server is gone from the list.
                    McpRowFailureBanners(model: model, key: key)
                        .padding(.horizontal, Theme.Layout.screenHMargin)
                    EmptyStateView(icon: "questionmark.folder", title: "Server not found",
                                   message: "It may have been renamed or removed. The list shows what every agent has now.")
                }
            }
        }
        .navigationTitle(Text(verbatim: key))
        .navigationBarTitleDisplayMode(.inline)
        .sheet(item: $sheet) { route in McpSheet(route: route, model: model) }
        .sheet(item: $question) { question in McpSwitchQuestionSheet(model: model, question: question) }
        .closesOnServerIdentityChange($sheet)
        .closesOnServerIdentityChange($question)
    }

    private func open(_ kind: McpSheetRoute.Kind) {
        guard let ticket = writeTicket else { return }
        sheet = McpSheetRoute(kind: kind, flow: McpFlow(ticket: ticket, opened: model.model?.inventory))
    }

    // MARK: Definitions

    @ViewBuilder
    private func definitions(_ server: McpServer, _ inventory: McpModel) -> some View {
        if server.groups.isEmpty {
            Text("None of the agents has a definition Codeg can read. Each agent below says what is wrong with its entry.")
                .font(.caption).foregroundStyle(Theme.textSecondary)
        }
        ForEach(Array(server.groups.enumerated()), id: \.element.fingerprint) { _, group in
            let names = McpText.list(holderNames(group.holders))
            let editable = group.holders.contains { holder in
                holder.info.known && holder.info.editBlock == nil
                    && McpRules.readOnlyReason(holder.info, holder.entry) == nil
            }
            EditorSection(title: server.groups.count > 1 ? "Definition \(group.letter)" : "Definition") {
                McpDefinitionView(definition: group.definition)
                Divider().overlay(Theme.hairline)
                HStack {
                    Text(verbatim: names).font(.caption).foregroundStyle(Theme.textSecondary).lineLimit(2)
                    Spacer(minLength: 8)
                    Button(server.groups.count > 1 ? "Edit \(group.letter)" : "Edit") {
                        open(.edit(key: server.key, fingerprint: group.fingerprint))
                    }
                    .font(.subheadline.weight(.semibold))
                    .foregroundStyle(Theme.accent)
                    .disabled(!editable || writeTicket == nil || server.reserved)
                }
                .padding(.horizontal, 16).padding(.vertical, 11)
            }
        }
    }

    private func holderNames(_ holders: [McpHolder]) -> [String] {
        var seen = Set<String>()
        return holders.filter { seen.insert($0.info.id).inserted }.map { McpText.agent($0.info.agent) }
    }

    private func undescribed(_ server: McpServer) -> some View {
        EditorSection(title: "Entries Codeg can't read") {
            ForEach(Array(server.undescribed.enumerated()), id: \.offset) { index, holder in
                if index > 0 { Divider().overlay(Theme.hairline) }
                VStack(alignment: .leading, spacing: 4) {
                    HStack(spacing: 8) {
                        McpAgentGlyph(agent: holder.info.agent, size: 20)
                        Text(verbatim: McpText.agent(holder.info.agent)).font(.subheadline.weight(.medium))
                    }
                    ForEach(Array(holder.entry.problems.enumerated()), id: \.offset) { _, issue in
                        Text(verbatim: McpText.issue(issue, .entry)).font(.caption).foregroundStyle(Theme.danger)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(.horizontal, 16).padding(.vertical, 11)
            }
        }
    }

    // MARK: Agents

    private func agents(_ server: McpServer, _ inventory: McpModel) -> some View {
        let shown = inventory.agents.filter { info in
            showAll || !info.isFolded || server.holders.contains { $0.info.id == info.id }
        }
        let folded = inventory.agents.count - shown.count
        return EditorSection(title: "Agents") {
            ForEach(Array(shown.enumerated()), id: \.element.id) { index, info in
                if index > 0 { Divider().overlay(Theme.hairline) }
                agentRow(server, info, inventory)
            }
            if folded > 0 || showAll {
                Divider().overlay(Theme.hairline)
                Button(showAll ? "Hide agents that are not installed" : "Show all agents (\(folded) not installed)") {
                    withAnimation(.snappy(duration: 0.2)) { showAll.toggle() }
                }
                .font(.subheadline)
                .foregroundStyle(Theme.accent)
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(.horizontal, 16).padding(.vertical, 12)
            }
        }
    }

    private func agentRow(_ server: McpServer, _ info: McpAgentInfo, _ inventory: McpModel) -> some View {
        let state = McpRules.state(server, info, inventory.rules)
        let toggle = McpRules.switchOf(state)
        let write = model.rowWrites[McpSettingsModel.rowID(info.id, server.key)]
        return VStack(alignment: .leading, spacing: 5) {
            HStack(spacing: 10) {
                McpAgentGlyph(agent: info.agent, size: 26)
                VStack(alignment: .leading, spacing: 2) {
                    Text(verbatim: McpText.agent(info.agent)).font(.subheadline.weight(.medium))
                        .foregroundStyle(Theme.textPrimary)
                    Text(verbatim: stateLine(state, info, server))
                        .font(.caption).foregroundStyle(Theme.textTertiary)
                        .fixedSize(horizontal: false, vertical: true)
                }
                Spacer(minLength: 8)
                if write?.state == .saving {
                    ProgressView().controlSize(.small)
                } else {
                    Toggle("", isOn: Binding(get: { toggle.checked }, set: { _ in flip(server.key, info.id) }))
                        .labelsHidden()
                        .tint(Theme.accent)
                        .disabled(toggle.action == nil || writeTicket == nil)
                }
            }
            if case .failed(let message, _)? = write?.state {
                HStack(alignment: .firstTextBaseline) {
                    Text(verbatim: message).font(.caption).foregroundStyle(Theme.danger)
                        .fixedSize(horizontal: false, vertical: true)
                    Spacer(minLength: 6)
                    Button("Dismiss") { model.dismissRow(agent: info.id, key: server.key) }
                        .font(.caption.weight(.semibold)).foregroundStyle(Theme.accent)
                }
            }
        }
        .padding(.horizontal, 16).padding(.vertical, 10)
    }

    private func stateLine(_ state: McpAgentServerState, _ info: McpAgentInfo, _ server: McpServer) -> String {
        switch state {
        case .unreadable:
            return String(localized: "Its file could not be read.")
        case .absent(_, _, let block?):
            return McpText.addBlock(block)
        case .absent:
            return String(localized: "Not set up")
        case .present(_, let holder, let readOnly):
            var parts = [holder.entry.enabled ? String(localized: "On") : String(localized: "Off")]
            if server.groups.count > 1, let group = holder.group {
                parts.append(String(localized: "Definition \(server.groups[group].letter)"))
            }
            if let readOnly { parts.append(McpText.readOnly(readOnly)) }
            else if let edit = info.editBlock { parts.append(McpText.block(edit)) }
            if McpRules.isSkippedInSessions(info, holder.entry) {
                parts.append(String(localized: "skipped in its sessions"))
            }
            if holder.entry.legacy { parts.append(McpText.issue(McpIssue(code: "legacy_location"), .entry)) }
            if !holder.entry.extra.isEmpty {
                parts.append(String(localized: "Its own fields, kept as they are: \(holder.entry.extra.keys.sorted().joined(separator: ", "))"))
            }
            return parts.joined(separator: " · ")
        }
    }

    private func flip(_ key: String, _ agent: String) {
        Task { if let asked = await model.requestSwitch(key: key, agent: agent) { question = asked } }
    }

    // MARK: Actions

    @ViewBuilder
    private func actions(_ server: McpServer, _ inventory: McpModel) -> some View {
        let editable = McpRules.editableHolders(inventory, key: server.key)
        if !editable.isEmpty {
            HStack(spacing: 12) {
                Button { open(.rename(key: server.key)) } label: { Label("Rename", systemImage: "pencil") }
                    .codegGlassButtonStyle().tint(Theme.accent)
                Button(role: .destructive) { open(.remove(key: server.key)) } label: { Label("Remove…", systemImage: "trash") }
                    .codegGlassButtonStyle().tint(Theme.danger)
            }
            .disabled(writeTicket == nil)
        }
    }
}

/// A definition, read-only: command / args / env, or URL / headers, with
/// every secret masked until "Show" (plan U6; the desktop's `secrets.ts`).
struct McpDefinitionView: View {
    let definition: McpDefinition
    @State private var revealed = false

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            switch definition {
            case .stdio(let command, let args, let env):
                field("Command", value: ([command] + args.indices.map { revealed ? args[$0] : McpSecrets.maskArg(args, $0) })
                    .joined(separator: " "))
                if !env.isEmpty { pairs("Environment", env) }
            case .http(let url, let headers), .sse(let url, let headers):
                field("Address", value: revealed ? url : McpSecrets.maskUrl(url))
                if !headers.isEmpty { pairs("Headers", headers) }
            }
            if McpSecrets.hasSecrets(definition) {
                Button(revealed ? "Hide secret values" : "Show secret values") { revealed.toggle() }
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(Theme.accent)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(.horizontal, 16).padding(.vertical, 12)
    }

    private func field(_ label: LocalizedStringKey, value: String) -> some View {
        VStack(alignment: .leading, spacing: 3) {
            Text(label).font(.caption.weight(.medium)).foregroundStyle(Theme.textSecondary)
            Text(verbatim: value).font(.mono(12)).foregroundStyle(Theme.textPrimary)
                .textSelection(.enabled)
                .fixedSize(horizontal: false, vertical: true)
        }
    }

    private func pairs(_ label: LocalizedStringKey, _ values: [String: String]) -> some View {
        VStack(alignment: .leading, spacing: 3) {
            Text(label).font(.caption.weight(.medium)).foregroundStyle(Theme.textSecondary)
            ForEach(values.keys.sorted(), id: \.self) { name in
                let value = values[name] ?? ""
                let shown = revealed || !McpSecrets.isSecretEntry(name, value) ? value : McpSecrets.mask
                Text(verbatim: "\(name) = \(shown)").font(.mono(12)).foregroundStyle(Theme.textPrimary)
                    .textSelection(.enabled)
            }
        }
    }
}

/// Switch writes that didn't save, each until dismissed — kept apart from the
/// inventory, so one that left a file changed (`restore_failed` /
/// `restore_skipped`) stays explained after a refresh, even once its row or
/// its server is gone. "Details" shows the engine's per-agent result, backup
/// paths included. `key` nil: all of them.
struct McpRowFailureBanners: View {
    let model: McpSettingsModel
    let key: String?
    @State private var details: McpSettingsModel.RowWrite?

    var body: some View {
        let rows = model.failedRows.filter { key == nil || $0.key == key }
        if !rows.isEmpty {
            VStack(spacing: 8) {
                ForEach(rows, id: \.self) { row in banner(row) }
            }
            .sheet(item: $details) { row in
                NavigationStack {
                    ScrollView {
                        if let result = row.result {
                            McpResultView(result: result, committed: true).padding(16)
                        }
                    }
                    .background(CodegBackground())
                    .navigationTitle(Text(verbatim: row.key))
                    .navigationBarTitleDisplayMode(.inline)
                    .toolbar {
                        ToolbarItem(placement: .confirmationAction) { Button("Done") { details = nil } }
                    }
                }
            }
        }
    }

    private func banner(_ row: McpSettingsModel.RowWrite) -> some View {
        let message: String = if case .failed(let text, _) = row.state { text } else { "" }
        return VStack(alignment: .leading, spacing: 6) {
            Label {
                Text(verbatim: "\(McpText.agent(McpAppType(rawValue: row.agent))) · \(row.key): \(message)")
                    .fixedSize(horizontal: false, vertical: true)
            } icon: {
                Image(systemName: "exclamationmark.triangle.fill")
            }
            .font(.caption)
            .foregroundStyle(Theme.danger)
            HStack(spacing: 14) {
                if row.result != nil {
                    Button("Details") { details = row }
                }
                Button("Dismiss") { model.dismissRow(agent: row.agent, key: row.key) }
            }
            .font(.caption.weight(.semibold))
            .foregroundStyle(Theme.accent)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(12)
        .background(Theme.danger.opacity(0.08), in: RoundedRectangle(cornerRadius: Theme.Radius.sm))
    }
}
