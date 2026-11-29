import SwiftUI

/// A dialog on the MCP page, with the flow it saves through — created when it
/// opens, bound to the reading of the inventory on show then.
struct McpSheetRoute: Identifiable {
    enum Kind {
        case create
        case paste
        /// One definition of a server (by fingerprint).
        case edit(key: String, fingerprint: String)
        case rename(key: String)
        case remove(key: String)
    }

    let id = UUID()
    let kind: Kind
    let flow: McpFlow
}

struct McpSheet: View {
    let route: McpSheetRoute
    let model: McpSettingsModel

    var body: some View {
        switch route.kind {
        case .create:
            McpEditorSheet(model: model, flow: route.flow, editing: nil)
        case .edit(let key, let fingerprint):
            McpEditorSheet(model: model, flow: route.flow, editing: (key, fingerprint))
        case .paste:
            McpPasteSheet(model: model, flow: route.flow)
        case .rename(let key):
            McpRenameSheet(model: model, flow: route.flow, key: key)
        case .remove(let key):
            McpRemoveSheet(model: model, flow: route.flow, key: key)
        }
    }
}

/// The frame every MCP dialog shares: a scrolling form, the review / result
/// below it once the flow has one, and the flow's buttons.
private struct McpDialogFrame<Content: View>: View {
    let title: Text
    @Bindable var flow: McpFlow
    let canReview: Bool
    let review: () -> Void
    let commit: () -> Void
    @ViewBuilder var content: () -> Content
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        NavigationStack {
            ZStack {
                CodegBackground()
                ScrollView {
                    VStack(alignment: .leading, spacing: 18) {
                        if flow.notice == .drifted {
                            Label("This server was changed elsewhere. Review it again.", systemImage: "arrow.triangle.2.circlepath")
                                .font(.caption).foregroundStyle(Theme.warning)
                                .fixedSize(horizontal: false, vertical: true)
                        }
                        content()
                            .disabled(flow.step != .input)
                            .opacity(flow.step == .input ? 1 : 0.6)
                        McpPlanSection(flow: flow)
                        McpFlowButtons(flow: flow, canReview: canReview, review: review, commit: commit,
                                       done: { dismiss() })
                    }
                    .padding(16)
                }
                .scrollDismissesKeyboard(.interactively)
            }
            .navigationTitle(title)
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button(flow.result?.isSaved == true ? "Done" : "Cancel") { dismiss() }
                        .tint(Theme.textSecondary)
                        .disabled(flow.step == .saving)
                }
            }
        }
        .presentationDragIndicator(.visible)
        .interactiveDismissDisabled(flow.step == .saving)
    }
}

/// The agents a definition goes to: tickable where it can be written, and,
/// where it can't, why.
private struct McpTargetList: View {
    let model: McpModel
    let transport: String
    let key: String?
    let newKey: Bool
    @Binding var selected: Set<McpAppType>

    var body: some View {
        ForEach(Array(model.agents.filter { $0.known }.enumerated()), id: \.element.id) { index, info in
            if index > 0 { Divider().overlay(Theme.hairline) }
            let block = McpRules.setTargetBlock(info, transport: transport, key: key, rules: model.rules, newKey: newKey)
            HStack(spacing: 10) {
                McpAgentGlyph(agent: info.agent, size: 22)
                VStack(alignment: .leading, spacing: 2) {
                    Text(verbatim: McpText.agent(info.agent)).font(.subheadline)
                        .foregroundStyle(block == nil ? Theme.textPrimary : Theme.textTertiary)
                    if let block {
                        Text(verbatim: McpText.targetBlock(block)).font(.caption2).foregroundStyle(Theme.textTertiary)
                            .fixedSize(horizontal: false, vertical: true)
                    } else if info.inventory.config.commentsLostOnWrite {
                        Text("Saving removes the comments in its file").font(.caption2).foregroundStyle(Theme.warning)
                    } else if info.installed == false {
                        Text("Not installed").font(.caption2).foregroundStyle(Theme.textTertiary)
                    }
                }
                Spacer(minLength: 8)
                Toggle("", isOn: Binding(
                    get: { block == nil && selected.contains(info.agent) },
                    set: { on in if on { selected.insert(info.agent) } else { selected.remove(info.agent) } }))
                    .labelsHidden().tint(Theme.accent)
                    .disabled(block != nil)
            }
            .padding(.horizontal, 16).padding(.vertical, 9)
        }
    }
}

// MARK: - Editor (JSON)

/// Add a server, or edit one of its definitions, as JSON text (plan U7: no
/// form). The text is read the way the engine reads a pasted entry
/// (`mcp_parse_snippet`), so `{"command": …}` without a type, a
/// `{"mcpServers": {…}}` block with one server, or a TOML table all work;
/// the definition it yields is what is written — the entry's other fields
/// never are. The editor is plain text, secrets included (plan U6).
private struct McpEditorSheet: View {
    let model: McpSettingsModel
    @Bindable var flow: McpFlow
    /// The server key and the definition's fingerprint; nil to add one.
    let editing: (key: String, fingerprint: String)?

    @State private var key = ""
    @State private var text: String
    @State private var targets: Set<McpAppType>
    @State private var origin: McpEditorOrigin?
    @State private var parsing = false
    @State private var readError: [String] = []
    @State private var parsed: McpDefinition?

    init(model: McpSettingsModel, flow: McpFlow, editing: (key: String, fingerprint: String)?) {
        self.model = model
        self.flow = flow
        self.editing = editing
        let inventory = model.model
        if let editing, let server = inventory?.server(editing.key),
           let group = server.groups.first(where: { $0.fingerprint == editing.fingerprint }) {
            _key = State(initialValue: editing.key)
            _text = State(initialValue: group.definition.prettyJSON)
            _origin = State(initialValue: McpEditorOrigin(server: server, group: group))
            _targets = State(initialValue: Set(group.holders.compactMap { $0.info.known ? $0.info.agent : nil }))
        } else {
            _text = State(initialValue: "{\n  \"command\": \"\",\n  \"args\": []\n}")
            _targets = State(initialValue: Set(inventory.map { McpRules.defaultCreateTargets($0, transport: "stdio") } ?? []))
        }
    }

    private var isEdit: Bool { editing != nil }
    private var trimmedKey: String { isEdit ? key : key.trimmingCharacters(in: .whitespaces) }
    private var transport: String { McpJSONDraft.transport(text) ?? "stdio" }

    private func effectiveTargets(_ inventory: McpModel, transport: String) -> [McpAppType] {
        inventory.agents.compactMap { info in
            guard info.known, targets.contains(info.agent),
                  McpRules.setTargetBlock(info, transport: transport, key: trimmedKey, rules: inventory.rules, newKey: isEdit) == nil
            else { return nil }
            return info.agent
        }
    }

    private var keyProblem: McpKeyProblem? {
        guard !isEdit, let inventory = model.model else { return nil }
        return inventory.rules.problem(trimmedKey)
    }

    private var jsonProblem: Bool { !(JSONValue.parse(text)?.isObject ?? false) && !text.trimmingCharacters(in: .whitespacesAndNewlines).hasPrefix("[") }

    private var canReview: Bool {
        guard let inventory = model.model else { return false }
        return keyProblem == nil && !parsing && !effectiveTargets(inventory, transport: transport).isEmpty
    }

    var body: some View {
        McpDialogFrame(
            title: isEdit ? (origin?.letter.map { Text("Edit definition \($0) of \(key)") } ?? Text("Edit \(key)"))
                          : Text("Add an MCP server"),
            flow: flow, canReview: canReview, review: review, commit: commit
        ) {
            if !isEdit {
                EditorSection(title: "Name",
                              footer: "Letters, digits, - and _, up to 64 characters: agents such as Claude Code build the names of its tools from it.") {
                    FieldRow(label: "Name") {
                        TextField("server-name", text: $key)
                            .font(.mono(15)).textInputAutocapitalization(.never).autocorrectionDisabled(true)
                    }
                }
                if let keyProblem, !key.isEmpty {
                    Text(verbatim: McpText.keyProblem(keyProblem)).font(.caption).foregroundStyle(Theme.danger)
                }
            }
            EditorSection(title: "Definition as JSON",
                          footer: "A command (stdio) with args and env, or a url (http, sse) with headers. Each agent's own fields stay as they are in its file.") {
                TextEditor(text: $text)
                    .font(.mono(13))
                    .textInputAutocapitalization(.never)
                    .autocorrectionDisabled(true)
                    .frame(minHeight: 180)
                    .scrollContentBackground(.hidden)
                    .padding(10)
                    .onChange(of: text) { _, _ in readError = []; parsed = nil }
            }
            ForEach(readError, id: \.self) { message in
                Text(verbatim: message).font(.caption).foregroundStyle(Theme.danger)
                    .fixedSize(horizontal: false, vertical: true)
            }
            if let inventory = model.model {
                EditorSection(title: "Apply to",
                              footer: isEdit ? "Only the agents you tick change; the others keep what they have."
                                             : "It is written only to the agents you tick below.") {
                    McpTargetList(model: inventory, transport: transport, key: trimmedKey.isEmpty ? nil : trimmedKey,
                                  newKey: isEdit, selected: $targets)
                }
            }
        }
    }

    /// Read the text through the engine, then preflight what it yields.
    private func review() {
        parsing = true
        readError = []
        let ticket = flow.ticket
        Task {
            defer { parsing = false }
            let snippet: McpSnippet
            do { snippet = try await model.parseSnippet(text, ticket: ticket) } catch {
                readError = [McpText.failure(error)]
                return
            }
            switch McpJSONDraft.reading(snippet) {
            case .several:
                readError = [String(localized: "This holds more than one server. Use Paste configuration to add several.")]
            case .problems(let issues):
                readError = issues.isEmpty ? [String(localized: "This is not a server definition.")]
                    : issues.map { McpText.issue($0, .snippet) }
            case .definition(let definition):
                parsed = definition
                await model.review(flow, build: build, drifted: drifted)
            }
        }
    }

    private func commit() {
        Task { await model.commit(flow, build: build, drifted: drifted) }
    }

    private var build: (McpModel) -> [McpOp]? {
        { [parsed, targets, trimmedKey, isEdit] inventory in
            guard let parsed else { return nil }
            let agents = inventory.agents.compactMap { info -> McpAppType? in
                guard info.known, targets.contains(info.agent),
                      McpRules.setTargetBlock(info, transport: parsed.transport, key: trimmedKey,
                                              rules: inventory.rules, newKey: isEdit) == nil else { return nil }
                return info.agent
            }
            return McpOps.set(trimmedKey, parsed, agents)
        }
    }

    private var drifted: ((McpModel) -> Bool)? {
        guard let origin, let editing else { return nil }
        return { inventory in origin.drift(inventory.server(editing.key)) != nil }
    }
}

// MARK: - Paste

/// Paste a configuration (a README's `mcpServers` block, another agent's
/// entry, Codex's `mcp_servers` tables): the engine reads which servers it
/// names; tick the ones to add, name the ones without one, pick the agents.
private struct McpPasteSheet: View {
    let model: McpSettingsModel
    @Bindable var flow: McpFlow

    @State private var text = ""
    @State private var snippet: McpSnippet?
    @State private var choices: [McpPasteChoice] = []
    @State private var targets: Set<McpAppType> = []
    @State private var reading = false
    @State private var readError: String?

    var body: some View {
        McpDialogFrame(title: Text("Paste configuration"), flow: flow, canReview: canReview,
                       review: review, commit: commit) {
            if let snippet, let inventory = model.model {
                servers(snippet, inventory)
                EditorSection(title: "Add to") {
                    ForEach(Array(inventory.agents.filter(\.known).enumerated()), id: \.element.id) { index, info in
                        if index > 0 { Divider().overlay(Theme.hairline) }
                        HStack(spacing: 10) {
                            McpAgentGlyph(agent: info.agent, size: 22)
                            VStack(alignment: .leading, spacing: 2) {
                                Text(verbatim: McpText.agent(info.agent)).font(.subheadline)
                                if let block = info.editBlock {
                                    Text(verbatim: McpText.block(block)).font(.caption2).foregroundStyle(Theme.textTertiary)
                                }
                            }
                            Spacer(minLength: 8)
                            Toggle("", isOn: Binding(
                                get: { info.editBlock == nil && targets.contains(info.agent) },
                                set: { on in if on { targets.insert(info.agent) } else { targets.remove(info.agent) } }))
                                .labelsHidden().tint(Theme.accent).disabled(info.editBlock != nil)
                        }
                        .padding(.horizontal, 16).padding(.vertical, 9)
                    }
                }
                Text("Secret values in these servers are written in plain text into the configuration file of each ticked agent.")
                    .font(.caption).foregroundStyle(Theme.textTertiary)
                Button("Edit the text") { self.snippet = nil }
                    .font(.subheadline).foregroundStyle(Theme.accent)
            } else {
                EditorSection(title: "Configuration",
                              footer: "A mcpServers block from a README or another agent's file, one server's entry, or Codex's mcp_servers tables.") {
                    TextEditor(text: $text)
                        .font(.mono(13)).textInputAutocapitalization(.never).autocorrectionDisabled(true)
                        .frame(minHeight: 200).scrollContentBackground(.hidden).padding(10)
                }
                if let readError {
                    Text(verbatim: readError).font(.caption).foregroundStyle(Theme.danger)
                        .fixedSize(horizontal: false, vertical: true)
                }
                Button { read() } label: {
                    HStack { if reading { ProgressView().controlSize(.small) }; Text("Read it") }
                }
                .codegGlassButtonStyle().tint(Theme.accent)
                .disabled(text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty || reading)
            }
        }
    }

    private func servers(_ snippet: McpSnippet, _ inventory: McpModel) -> some View {
        EditorSection(title: "Servers found") {
            ForEach(Array(snippet.servers.enumerated()), id: \.offset) { index, server in
                if index > 0 { Divider().overlay(Theme.hairline) }
                VStack(alignment: .leading, spacing: 6) {
                    if server.definition != nil, choices.indices.contains(index) {
                        HStack(spacing: 10) {
                            TextField("server-name", text: $choices[index].name)
                                .font(.mono(14)).textInputAutocapitalization(.never).autocorrectionDisabled(true)
                            Toggle("", isOn: $choices[index].chosen).labelsHidden().tint(Theme.accent)
                        }
                        if let definition = server.definition {
                            McpDefinitionView(definition: definition)
                        }
                        if let issue = McpPaste.issue(snippet, choices, index, inventory.rules) {
                            Text(verbatim: issue == .repeated ? String(localized: "Another server here has the same name.")
                                 : (issue == .key(.empty) ? String(localized: "Give it a name.")
                                    : McpText.keyProblem({ if case .key(let p) = issue { return p }; return .invalid }())))
                                .font(.caption).foregroundStyle(Theme.danger)
                        } else if choices[index].chosen {
                            let placed = McpPaste.targets(snippet, index, name: choices[index].name, Array(targets), inventory)
                            if !placed.skipped.isEmpty {
                                Text("Not added to \(McpText.list(placed.skipped.map { McpText.agent($0.0) })).")
                                    .font(.caption).foregroundStyle(Theme.textTertiary)
                            }
                        }
                        if !server.extra.isEmpty {
                            Text("Its other fields are not written: \(server.extra.keys.sorted().joined(separator: ", "))")
                                .font(.caption).foregroundStyle(Theme.textTertiary)
                        }
                    } else {
                        Text(server.key.map { "\($0) — " } ?? "").font(.mono(13)) + Text("Not a server")
                        ForEach(Array(server.problems.enumerated()), id: \.offset) { _, issue in
                            Text(verbatim: McpText.issue(issue, .entry)).font(.caption).foregroundStyle(Theme.danger)
                        }
                    }
                }
                .padding(.horizontal, 16).padding(.vertical, 10)
            }
        }
    }

    private var canReview: Bool {
        guard let snippet, let inventory = model.model else { return false }
        return McpPaste.ready(snippet, choices, Array(targets), inventory)
    }

    private func read() {
        reading = true
        readError = nil
        let ticket = flow.ticket
        Task {
            defer { reading = false }
            do {
                let read = try await model.parseSnippet(text, ticket: ticket)
                if read.servers.isEmpty {
                    readError = read.problems.first.map { McpText.issue($0, .snippet) }
                        ?? String(localized: "Codeg found no MCP servers in this text.")
                    return
                }
                snippet = read
                choices = McpPaste.choices(read)
                if targets.isEmpty, let inventory = model.model { targets = Set(McpPaste.defaultTargets(inventory)) }
            } catch {
                readError = McpText.failure(error)
            }
        }
    }

    private var build: (McpModel) -> [McpOp]? {
        { [snippet, choices, targets] inventory in
            guard let snippet else { return nil }
            // In the agents' order, so the plan lists them as the page does.
            let ordered = inventory.agents.map(\.agent).filter(targets.contains)
            return McpPaste.ops(snippet, choices, ordered, inventory)
        }
    }

    private func review() { Task { await model.review(flow, build: build) } }
    private func commit() { Task { await model.commit(flow, build: build) } }
}

// MARK: - Rename / remove

/// Rename a server in every agent that has it and can take the edit, so it
/// stays one server; the others keep the old name.
private struct McpRenameSheet: View {
    let model: McpSettingsModel
    @Bindable var flow: McpFlow
    let key: String
    @State private var newKey: String

    init(model: McpSettingsModel, flow: McpFlow, key: String) {
        self.model = model
        self.flow = flow
        self.key = key
        _newKey = State(initialValue: key)
    }

    private var trimmed: String { newKey.trimmingCharacters(in: .whitespaces) }

    private var problem: McpKeyProblem? { model.model?.rules.problem(trimmed) }

    var body: some View {
        let inventory = model.model
        let renamed = inventory.map { McpRules.editableHolders($0, key: key) } ?? []
        let kept = (inventory?.server(key)?.holderAgentIds ?? []).filter { id in !renamed.contains { $0.rawValue == id } }
        McpDialogFrame(title: Text("Rename \(key)"), flow: flow,
                       canReview: problem == nil && trimmed != key && !renamed.isEmpty,
                       review: review, commit: commit) {
            EditorSection(title: "New name",
                          footer: "Every agent that has it is renamed together, so it stays one server.") {
                FieldRow(label: "New name") {
                    TextField("server-name", text: $newKey)
                        .font(.mono(15)).textInputAutocapitalization(.never).autocorrectionDisabled(true)
                }
            }
            if let problem, trimmed != key {
                Text(verbatim: McpText.keyProblem(problem)).font(.caption).foregroundStyle(Theme.danger)
            }
            Text("Renamed in: \(McpText.list(renamed.map(McpText.agent)))")
                .font(.caption).foregroundStyle(Theme.textSecondary)
            if !kept.isEmpty {
                Text("Keeps the old name: \(McpText.list(kept.map { McpText.agent(McpAppType(rawValue: $0)) })) (Codeg cannot change it there).")
                    .font(.caption).foregroundStyle(Theme.textTertiary)
            }
        }
    }

    private var build: (McpModel) -> [McpOp]? {
        { [key, trimmed] inventory in
            guard !trimmed.isEmpty, trimmed != key else { return nil }
            return McpOps.rename(key, to: trimmed, McpRules.editableHolders(inventory, key: key))
        }
    }

    private func review() { Task { await model.review(flow, build: build) } }
    private func commit() { Task { await model.commit(flow, build: build) } }
}

/// Remove a server from the ticked agents (all that can take it, by
/// default); the others keep it.
private struct McpRemoveSheet: View {
    let model: McpSettingsModel
    @Bindable var flow: McpFlow
    let key: String
    @State private var agents: Set<McpAppType>

    init(model: McpSettingsModel, flow: McpFlow, key: String) {
        self.model = model
        self.flow = flow
        self.key = key
        _agents = State(initialValue: Set(model.model.map { McpRules.editableHolders($0, key: key) } ?? []))
    }

    var body: some View {
        let removable = model.model.map { McpRules.editableHolders($0, key: key) } ?? []
        McpDialogFrame(title: Text("Remove \(key)"), flow: flow,
                       canReview: !agents.intersection(removable).isEmpty, review: review, commit: commit) {
            EditorSection(title: "Remove from", footer: "Agents left unticked keep it.") {
                ForEach(Array(removable.enumerated()), id: \.element) { index, agent in
                    if index > 0 { Divider().overlay(Theme.hairline) }
                    HStack(spacing: 10) {
                        McpAgentGlyph(agent: agent, size: 22)
                        Text(verbatim: McpText.agent(agent)).font(.subheadline)
                        Spacer(minLength: 8)
                        Toggle("", isOn: Binding(get: { agents.contains(agent) },
                                                 set: { on in if on { agents.insert(agent) } else { agents.remove(agent) } }))
                            .labelsHidden().tint(Theme.danger)
                    }
                    .padding(.horizontal, 16).padding(.vertical, 9)
                }
            }
            Text("This deletes the server's entry from the configuration file of each agent ticked below.")
                .font(.caption).foregroundStyle(Theme.textTertiary)
        }
    }

    private var build: (McpModel) -> [McpOp]? {
        { [key, agents] inventory in
            let removable = McpRules.editableHolders(inventory, key: key)
            return McpOps.remove(key, removable.filter(agents.contains))
        }
    }

    private func review() { Task { await model.review(flow, build: build) } }
    private func commit() { Task { await model.commit(flow, build: build) } }
}

// MARK: - A switch's question

/// What a switch asks before it saves: off = removing the entry, which of
/// several definitions to add, or saving a YAML file whose comments go.
struct McpSwitchQuestionSheet: View {
    let model: McpSettingsModel
    let question: McpSwitchQuestion
    @State private var choice: String?
    @Environment(\.dismiss) private var dismiss

    init(model: McpSettingsModel, question: McpSwitchQuestion) {
        self.model = model
        self.question = question
        _choice = State(initialValue: question.choices.count == 1 ? question.choices[0].fingerprint : nil)
    }

    private var agent: String { McpText.agent(question.agent) }

    var body: some View {
        NavigationStack {
            ZStack {
                CodegBackground()
                ScrollView {
                    VStack(alignment: .leading, spacing: 14) {
                        switch question.action {
                        case .remove:
                            Text("\(agent) has no setting to switch a server off, so switching it off removes the entry from its configuration file. The other agents keep theirs.")
                        case .add where question.choices.count > 1:
                            Text("The agents that have this server do not agree on what it is. Which definition should \(agent) get?")
                            ForEach(question.choices, id: \.fingerprint) { option in
                                Button { choice = option.fingerprint } label: {
                                    VStack(alignment: .leading, spacing: 4) {
                                        HStack {
                                            Text("Definition \(option.letter)").font(.subheadline.weight(.semibold))
                                            Spacer()
                                            if choice == option.fingerprint {
                                                Image(systemName: "checkmark.circle.fill").foregroundStyle(Theme.accent)
                                            }
                                        }
                                        Text(verbatim: McpText.list(option.agents.map { McpText.agent(McpAppType(rawValue: $0)) }))
                                            .font(.caption).foregroundStyle(Theme.textSecondary)
                                        McpDefinitionView(definition: option.definition)
                                    }
                                    .padding(12)
                                    .background(Theme.surface, in: RoundedRectangle(cornerRadius: Theme.Radius.md))
                                }
                                .buttonStyle(.plain)
                            }
                        default:
                            EmptyView()
                        }
                        if question.commentsLost {
                            Label("This file has comments, and saving removes them.", systemImage: "exclamationmark.triangle.fill")
                                .font(.caption).foregroundStyle(Theme.warning)
                        }
                    }
                    .font(.subheadline)
                    .foregroundStyle(Theme.textPrimary)
                    .padding(16)
                }
            }
            .navigationTitle(title)
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button("Cancel") { dismiss() }.tint(Theme.textSecondary) }
                ToolbarItem(placement: .confirmationAction) {
                    Button(actionTitle, role: question.action == .remove ? .destructive : nil) {
                        let chosen = choice
                        dismiss()
                        Task { await model.confirm(question, choice: chosen) }
                    }
                    .disabled(question.action == .add && choice == nil)
                }
            }
        }
        .presentationDetents([.medium, .large])
    }

    private var title: Text {
        switch question.action {
        case .remove, .disable: Text("Switch \(question.key) off in \(agent)?")
        case .enable: Text("Switch \(question.key) on in \(agent)?")
        case .add: Text("Add \(question.key) to \(agent)")
        }
    }

    private var actionTitle: LocalizedStringKey {
        switch question.action {
        case .remove: "Remove from \(agent)"
        case .add: "Add"
        case .enable: "Switch on"
        case .disable: "Switch off"
        }
    }
}
