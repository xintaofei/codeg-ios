import SwiftUI

/// The task page (`Route.workTask`, `codeg://task/<id>`), appendix E §E.2.2:
/// header, actions, live line, problem, result, changed files and diff, the
/// conversation, description, timeline and details.
struct TaskDetailView: View {
    @State private var model: TaskDetailModel
    @State private var token = UUID()
    @State private var showingDeleted = false
    @Environment(ServerCapabilities.self) private var capabilities
    @Environment(ServerEventHub.self) private var hub
    @Environment(\.openTaskConversation) private var openTaskConversation
    @Environment(\.openURL) private var openURL
    @Environment(\.dismiss) private var dismiss
    private let store: WorkTaskStore

    init(taskID: Int, store: WorkTaskStore, capabilities: ServerCapabilities) {
        self.store = store
        _model = State(initialValue: TaskDetailModel(taskID: taskID, capabilities: capabilities, store: store))
    }

    var body: some View {
        ZStack {
            CodegBackground()
            content
        }
        .navigationTitle(model.task.map { Text(verbatim: "#\($0.id)") } ?? Text("To-do"))
        .navigationBarTitleDisplayMode(.inline)
        .toolbar { toolbar }
        .task { await model.reload() }
        .task {
            for await event in hub.events([ServerChannel.taskChanged]) { model.handle(event) }
        }
        .task {
            await hub.fallbackPoll(every: .seconds(30), whileConnectedEvery: .seconds(60)) { model.scheduleReload() }
        }
        .onAppear { store.setVisible(token, true) }
        .onDisappear { store.setVisible(token, false) }
        .onChange(of: capabilities.ticket()) { _, _ in
            model.readingChanged()
            Task { await model.reload() }
        }
        .onChange(of: model.deleted || store.deletedIDs.contains(model.taskID)) { _, gone in
            if gone { showingDeleted = true }
        }
        .alert("This to-do was deleted elsewhere", isPresented: $showingDeleted) {
            Button("OK") { dismiss() }
        }
        .taskWriteSheets(model.writes, folders: model.folders)
        .taskNotices(model.writes)
        .onChange(of: model.writes.navigations, initial: true) { _, _ in
            while let nav = model.writes.takeNavigation() {
                switch nav {
                case .openConversation(let conversation, let task): openTaskConversation?(conversation, task)
                case .deleted: dismiss()
                case .created: break
                }
            }
        }
        .sheet(item: Binding(get: { model.diff.map(DiffToken.init) }, set: { if $0 == nil { model.closeDiff() } })) { _ in
            TaskDiffSheet(model: model)
        }
    }

    private struct DiffToken: Identifiable {
        let id: String
        init(_ diff: TaskDiffState) { id = diff.file ?? "\u{0}all" }
    }

    @ToolbarContentBuilder
    private var toolbar: some ToolbarContent {
        if let task = model.task {
            let set = taskActions(task, folderRemoteSupported: model.folderRemote?.supported == true).limited(to: TaskActionSet.implemented)
            if !set.menu.isEmpty || set.secondaries.contains(.edit) {
                ToolbarItem(placement: .topBarTrailing) {
                    Menu {
                        TaskActionMenu(task: task, writes: model.writes, pending: model.writes.pending.contains(task.id),
                                       folderRemote: model.folderRemote)
                    } label: {
                        Image(systemName: "ellipsis.circle")
                    }
                    .accessibilityLabel("More actions")
                }
            }
        }
    }

    // MARK: Content

    @ViewBuilder
    private var content: some View {
        if let task = model.task {
            ScrollView {
                VStack(alignment: .leading, spacing: Theme.Layout.sectionSpacing) {
                    header(task)
                    actions(task)
                    liveLine(task)
                    problem(task)
                    result(task)
                    changedFiles(task)
                    conversation(task)
                    description(task)
                    timeline
                    details(task)
                }
                .padding(.horizontal, Theme.Layout.screenHMargin)
                .padding(.vertical, 12)
            }
            .scrollContentBackground(.hidden)
            .refreshable { await model.refresh() }
        } else if model.deleted {
            EmptyStateView(icon: "trash", title: "This to-do was deleted elsewhere")
        } else if let error = model.error {
            InlineErrorView(message: error) { Task { await model.reload() } }
        } else {
            LoadingView(label: "Loading…")
        }
    }

    private func header(_ task: WorkTask) -> some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(alignment: .firstTextBaseline, spacing: 8) {
                Text(verbatim: task.title)
                    .font(.title3.weight(.semibold))
                    .foregroundStyle(Theme.textPrimary)
                    .textSelection(.enabled)
                    .frame(maxWidth: .infinity, alignment: .leading)
                TaskStatusChip(task: task)
            }
            FlowRow {
                if let folder = model.folderName {
                    TaskBadge(text: Text(verbatim: folder), systemImage: "folder")
                }
                if let agent = task.agent {
                    AgentBadge(agent: agent)
                }
                if let branch = branchText(task) {
                    TaskBadge(text: Text(verbatim: branch), systemImage: "arrow.triangle.branch")
                }
                if let source = task.sourceLabel {
                    Button {
                        if let url = task.sourceURL.flatMap(URL.init(string:)) { openURL(url) }
                    } label: {
                        TaskBadge(text: Text(verbatim: source), systemImage: "number", tint: Theme.accent)
                    }
                    .buttonStyle(.plain)
                }
                if let pr = task.pullRequestURL, let url = URL(string: pr) {
                    Button { openURL(url) } label: {
                        TaskBadge(text: Text("Pull request"), systemImage: "arrow.up.right.square", tint: Theme.accent)
                    }
                    .buttonStyle(.plain)
                }
            }
        }
    }

    private func branchText(_ task: WorkTask) -> String? {
        let base = task.baseBranch ?? task.requestedBaseBranch
        switch (base, task.workBranch) {
        case let (base?, work?): return "\(base) → \(work)"
        case let (base?, nil): return base
        case let (nil, work?): return work
        default: return nil
        }
    }

    @ViewBuilder
    private func actions(_ task: WorkTask) -> some View {
        let set = taskActions(task, folderRemoteSupported: model.folderRemote?.supported == true).limited(to: TaskActionSet.implemented)
        let pending = model.writes.pending.contains(task.id)
        let canWrite = model.writes.writable == .supported && !pending
        let buttons = (set.primary.map { [$0] } ?? []) + set.secondaries
        if !buttons.isEmpty {
            VStack(alignment: .leading, spacing: 8) {
                ServerVersionNotice(capabilities: capabilities, scope: .all, retry: { Task { await model.writes.retryVersionCheck() } })
                FlowRow {
                    ForEach(buttons, id: \.self) { action in
                        let enabled = canWrite || action.isRead
                        Button(role: action.isDestructive ? .destructive : nil) {
                            perform(action, writes: model.writes, task: task, openURL: openURL)
                        } label: {
                            Label(action.label(for: task, folderProvider: model.folderRemote?.provider), systemImage: action.systemImage)
                                .font(.subheadline.weight(.semibold))
                        }
                        .buttonStyle(.bordered)
                        .tint(action == set.primary ? Theme.accent : Theme.textSecondary)
                        .disabled(!enabled)
                    }
                    if pending { ProgressView().controlSize(.small) }
                }
            }
        }
    }

    @ViewBuilder
    private func liveLine(_ task: WorkTask) -> some View {
        if task.isLive {
            if task.compacting {
                section("Progress") { Text("Compacting the session context…").font(.subheadline) }
            } else if let wait = task.backgroundWait {
                section("Progress") {
                    VStack(alignment: .leading, spacing: 4) {
                        Text("Waiting for \(wait.tasks.count) background task(s) to finish…").font(.subheadline)
                        ForEach(wait.tasks, id: \.self) { item in
                            Text(verbatim: "• \(item)").font(.caption.monospaced()).foregroundStyle(Theme.textSecondary)
                        }
                    }
                }
            } else if let progress = task.latestProgress, !progress.isEmpty {
                section("Progress") { Text(verbatim: progress).font(.subheadline) }
            }
        }
    }

    @ViewBuilder
    private func problem(_ task: WorkTask) -> some View {
        if task.status == .failed || task.lastError != nil {
            if task.lastError != nil || task.failureReason != nil {
                section("Problem") {
                    VStack(alignment: .leading, spacing: 6) {
                        if task.failureReason == "interrupted" {
                            Text("Interrupted").font(.subheadline.weight(.semibold)).foregroundStyle(Theme.danger)
                        } else if let reason = task.failureReason {
                            Text(verbatim: reason).font(.caption.monospaced()).foregroundStyle(Theme.textTertiary)
                        }
                        if let error = task.lastError {
                            Text(verbatim: error)
                                .font(.caption.monospaced())
                                .foregroundStyle(Theme.danger)
                                .textSelection(.enabled)
                        }
                    }
                }
            }
        }
    }

    @ViewBuilder
    private func result(_ task: WorkTask) -> some View {
        let preflight = task.preflight
        if task.resultSummary != nil || task.verdict != nil || preflight != nil {
            section("Result") {
                VStack(alignment: .leading, spacing: 8) {
                    if let verdict = task.verdict {
                        labeled("Verdict", Text(verbatim: verdict))
                    }
                    if let summary = task.resultSummary {
                        MarkdownText(raw: summary, font: .subheadline)
                    }
                    if let preflight, let status = preflight["status"]?.stringValue {
                        labeled("Preflight", Text(verbatim: [preflight["command"]?.stringValue, status].compactMap { $0 }.joined(separator: " · ")))
                        if status != "passed", let tail = preflight["output_tail"]?.stringValue, !tail.isEmpty {
                            DisclosureGroup("Output") {
                                Text(verbatim: tail)
                                    .font(.caption2.monospaced())
                                    .textSelection(.enabled)
                                    .frame(maxWidth: .infinity, alignment: .leading)
                            }
                            .tint(Theme.textSecondary)
                        }
                    }
                }
            }
        }
    }

    @ViewBuilder
    private func changedFiles(_ task: WorkTask) -> some View {
        if !task.isWorktreeGone, let files = model.files {
            section("Changed files") {
                VStack(alignment: .leading, spacing: 0) {
                    if files.isEmpty {
                        Text("No changes vs the base yet").font(.subheadline).foregroundStyle(Theme.textTertiary)
                    } else {
                        ForEach(files) { file in
                            Button {
                                Task { await model.openDiff(file.file) }
                            } label: {
                                HStack(spacing: 8) {
                                    Text(verbatim: file.file)
                                        .font(.caption.monospaced())
                                        .lineLimit(1)
                                        .truncationMode(.head)
                                        .frame(maxWidth: .infinity, alignment: .leading)
                                    Text(verbatim: "+\(file.additions)").font(.caption2.monospaced()).foregroundStyle(DiffPalette.addText)
                                    Text(verbatim: "−\(file.deletions)").font(.caption2.monospaced()).foregroundStyle(DiffPalette.delText)
                                    Image(systemName: "chevron.right").font(.caption2).foregroundStyle(Theme.textTertiary)
                                }
                                .padding(.vertical, 7)
                                .contentShape(Rectangle())
                            }
                            .buttonStyle(.plain)
                        }
                        Button("View full diff") { Task { await model.openDiff(nil) } }
                            .font(.subheadline.weight(.semibold))
                            .tint(Theme.accent)
                            .padding(.top, 6)
                    }
                }
            }
        }
    }

    @ViewBuilder
    private func conversation(_ task: WorkTask) -> some View {
        if task.conversationId != nil || task.conversationSelection != nil {
            section("Conversation") {
                VStack(alignment: .leading, spacing: 8) {
                    Button {
                        Task { await model.writes.openConversation(task) }
                    } label: {
                        Label("Open conversation", systemImage: "bubble.left.and.text.bubble.right")
                            .font(.subheadline.weight(.semibold))
                    }
                    .tint(Theme.accent)
                    if capabilities.shows(.workTaskSelection), let selection = task.conversationSelection {
                        Text("This conversation's model & options").font(.caption.weight(.medium)).foregroundStyle(Theme.textSecondary)
                        if let agent = selection.agentType.flatMap(AgentType.init(rawValue:)) {
                            AgentBadge(agent: agent)
                        }
                        if selection.legacy {
                            Text("Not recorded yet — the conversation keeps these from its next connect")
                                .font(.caption).foregroundStyle(Theme.textTertiary)
                        } else if selection.configValues.isEmpty {
                            Text("Agent defaults").font(.caption).foregroundStyle(Theme.textTertiary)
                        } else {
                            ForEach(selection.configValues.sorted { $0.key < $1.key }, id: \.key) { key, value in
                                Text(verbatim: "\(key): \(value)").font(.caption.monospaced()).foregroundStyle(Theme.textSecondary)
                            }
                        }
                        Text("Change them in the conversation; the next retry, return or merge continues it with them.")
                            .font(.caption).foregroundStyle(Theme.textTertiary)
                    }
                }
            }
        }
    }

    @ViewBuilder
    private func description(_ task: WorkTask) -> some View {
        if !task.displayText.isEmpty {
            section("Description") {
                MarkdownText(raw: task.displayText, font: .subheadline)
            }
        }
    }

    private var timeline: some View {
        section("Progress") {
            let groups = timelineGroups(model.events)
            if groups.isEmpty {
                Text("No activity yet").font(.subheadline).foregroundStyle(Theme.textTertiary)
            } else {
                VStack(alignment: .leading, spacing: 10) {
                    ForEach(groups) { group in
                        VStack(alignment: .leading, spacing: 4) {
                            if let header = group.header {
                                HStack(spacing: 6) {
                                    if let to = statusChangedTo(header) {
                                        Text(to.label).font(.caption.weight(.semibold)).foregroundStyle(Theme.textPrimary)
                                    } else {
                                        Text("Status changed").font(.caption.weight(.semibold))
                                    }
                                    Spacer()
                                    eventTime(header)
                                }
                            }
                            ForEach(group.entries) { event in
                                VStack(alignment: .leading, spacing: 2) {
                                    HStack(spacing: 6) {
                                        if let label = eventKindLabel(event.kind) {
                                            Text(label)
                                        } else {
                                            Text(verbatim: event.kind)
                                        }
                                        Spacer()
                                        eventTime(event)
                                    }
                                    .font(.caption)
                                    .foregroundStyle(Theme.textSecondary)
                                    if let detail = timelineDetail(event) {
                                        Text(verbatim: detail)
                                            .font(.caption2)
                                            .foregroundStyle(Theme.textTertiary)
                                            .lineLimit(4)
                                            .textSelection(.enabled)
                                    }
                                }
                                .padding(.leading, group.header == nil ? 0 : 10)
                            }
                        }
                    }
                }
            }
        }
    }

    @ViewBuilder
    private func eventTime(_ event: WorkTaskEvent) -> some View {
        if let at = event.createdAt {
            Text(at.formatted(date: .omitted, time: .shortened)).font(.caption2).foregroundStyle(Theme.textTertiary)
        }
    }

    private func details(_ task: WorkTask) -> some View {
        section("Details") {
            VStack(alignment: .leading, spacing: 6) {
                if let at = task.createdAt { labeled("Created", Text(at.formatted(date: .abbreviated, time: .shortened))) }
                if let at = task.startedAt { labeled("Started", Text(at.formatted(date: .abbreviated, time: .shortened))) }
                if let at = task.finishedAt { labeled("Finished", Text(at.formatted(date: .abbreviated, time: .shortened))) }
                if let at = task.scheduledAt { labeled("Scheduled start", Text(at.formatted(date: .abbreviated, time: .shortened))) }
                if let commit = task.mergeCommit { labeled("Merge commit", Text(verbatim: String(commit.prefix(12)))) }
                if let kind = task.completionKind {
                    labeled("Outcome", completionKindLabel(kind).map { Text($0) } ?? Text(verbatim: kind))
                }
            }
        }
    }

    // MARK: Pieces

    private func section<Content: View>(_ title: LocalizedStringKey, @ViewBuilder _ content: () -> Content) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            Text(title)
                .textCase(.uppercase)
                .font(.caption.weight(.semibold))
                .foregroundStyle(Theme.textTertiary)
                .tracking(0.6)
            content()
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(12)
                .background(Theme.bgElevated, in: RoundedRectangle(cornerRadius: Theme.Radius.md, style: .continuous))
        }
    }

    private func labeled(_ label: LocalizedStringKey, _ value: Text) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: 8) {
            Text(label).font(.caption).foregroundStyle(Theme.textTertiary).frame(width: 110, alignment: .leading)
            value.font(.caption).foregroundStyle(Theme.textPrimary).textSelection(.enabled)
        }
    }
}

/// A file's diff, or the whole task's.
private struct TaskDiffSheet: View {
    let model: TaskDetailModel
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        NavigationStack {
            ScrollView {
                Group {
                    if let diff = model.diff {
                        if diff.loading {
                            LoadingView(label: "Loading diff…")
                        } else if let error = diff.error {
                            InlineErrorView(message: error) { Task { await model.openDiff(diff.file) } }
                        } else if let raw = diff.raw, let files = UnifiedDiff.parse(raw), !files.isEmpty {
                            DiffView(files: files)
                        } else {
                            EmptyStateView(icon: "doc.plaintext", title: "No Textual Diff",
                                           message: "This change has no line-level diff to show (it may be a binary or mode change).")
                        }
                    }
                }
                .frame(maxWidth: .infinity)
                .padding(.horizontal, Theme.Layout.screenHMargin)
                .padding(.vertical, 12)
            }
            .scrollContentBackground(.hidden)
            .background(CodegBackground())
            .navigationTitle(model.diff?.file.map { Text(verbatim: ($0 as NSString).lastPathComponent) } ?? Text("Diff"))
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .confirmationAction) { Button("Done") { dismiss() } }
            }
        }
    }
}

/// A row that wraps onto more lines when it runs out of width.
struct FlowRow: Layout {
    var spacing: CGFloat = 6

    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
        let width = proposal.width ?? .infinity
        var x: CGFloat = 0, y: CGFloat = 0, rowHeight: CGFloat = 0, maxX: CGFloat = 0
        for view in subviews {
            let size = view.sizeThatFits(.unspecified)
            if x > 0 && x + size.width > width {
                y += rowHeight + spacing
                x = 0
                rowHeight = 0
            }
            x += size.width + spacing
            maxX = max(maxX, x - spacing)
            rowHeight = max(rowHeight, size.height)
        }
        return CGSize(width: min(maxX, width), height: y + rowHeight)
    }

    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
        var x = bounds.minX, y = bounds.minY, rowHeight: CGFloat = 0
        for view in subviews {
            let size = view.sizeThatFits(.unspecified)
            if x > bounds.minX && x + size.width > bounds.maxX {
                y += rowHeight + spacing
                x = bounds.minX
                rowHeight = 0
            }
            view.place(at: CGPoint(x: x, y: y), proposal: ProposedViewSize(size))
            x += size.width + spacing
            rowHeight = max(rowHeight, size.height)
        }
    }
}
