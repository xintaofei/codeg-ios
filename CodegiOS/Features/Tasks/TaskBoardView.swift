import SwiftUI

/// The to-do board (appendix E §E.2.2): search, folder and filter menus, the
/// four columns — a segmented picker over paged columns on a phone, side by
/// side in regular width — the cards with their actions, and the
/// confirmations. Hosted by the Activity tab's 待办 segment, the iPad
/// sidebar's 待办 row, and a project's 待办 tab (`fixedFolderID`).
struct TaskBoardView: View {
    @State private var model: TaskBoardModel
    @Environment(ServerCapabilities.self) private var capabilities
    @Environment(\.horizontalSizeClass) private var sizeClass
    @Environment(\.openTaskConversation) private var openTaskConversation
    @Environment(\.openWorkTask) private var openWorkTask
    @Environment(\.locale) private var locale

    init(store: WorkTaskStore, capabilities: ServerCapabilities, fixedFolderID: Int? = nil) {
        _model = State(initialValue: TaskBoardModel(store: store, capabilities: capabilities, fixedFolderID: fixedFolderID))
    }

    var body: some View {
        VStack(spacing: 0) {
            if model.tooOld {
                EmptyStateView(
                    icon: "arrow.up.circle",
                    title: "To-dos",
                    message: "This server is too old for to-dos (needs \(ServerCapabilities.minimumVersion.description) or later)"
                )
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                toolbar
                // Unconfirmed: why, and a Retry — never a dead end.
                ServerVersionNotice(capabilities: capabilities, scope: .all, retry: { Task { await model.writes.retryVersionCheck() } })
                    .padding(.horizontal, 16)
                    .padding(.bottom, 4)
                content
            }
        }
        .onAppear { model.setVisible(true) }
        .onDisappear { model.setVisible(false) }
        .onChange(of: capabilities.identity) { _, _ in model.loadFilter() }
        .taskWriteSheets(model.writes, folders: model.folders)
        .taskNotices(model.writes)
        .sheet(isPresented: Binding(get: { model.settings.state != nil }, set: { if !$0 { model.settings.dismiss() } })) {
            TaskSettingsView(editor: model.settings,
                             folderName: model.settings.state.flatMap { $0.folderID == globalTaskSettings ? nil : model.store.folderNames[$0.folderID] })
                .interactiveDismissDisabled(model.settings.state?.saving == true)
        }
        .sheet(isPresented: Binding(get: { model.forge.state != nil }, set: { if !$0 { model.forge.dismiss() } })) {
            ForgeCreateView(creator: model.forge, folders: model.folders) { id in openWorkTask?(id) }
                .interactiveDismissDisabled(model.forge.state?.trigger?.creating == true)
        }
        .onChange(of: capabilities.ticket()) { _, _ in
            model.settings.readingChanged()
            model.forge.readingChanged()
        }
        .onChange(of: model.forge.created) { _, _ in
            while let id = model.forge.takeCreated() { openWorkTask?(id) }
        }
        .onChange(of: model.writes.navigations, initial: true) { _, _ in
            while let nav = model.writes.takeNavigation() {
                if case .openConversation(let conversation, let task) = nav { openTaskConversation?(conversation, task) }
            }
        }
    }

    // MARK: Toolbar

    private var toolbar: some View {
        HStack(spacing: 8) {
            HStack(spacing: 6) {
                Image(systemName: "magnifyingglass").foregroundStyle(Theme.textTertiary)
                TextField("Search to-dos", text: $model.query)
                    .textInputAutocapitalization(.never)
                    .autocorrectionDisabled()
                if !model.query.isEmpty {
                    Button { model.query = "" } label: {
                        Image(systemName: "xmark.circle.fill").foregroundStyle(Theme.textTertiary)
                    }
                    .buttonStyle(.plain)
                }
            }
            .padding(.horizontal, 10)
            .padding(.vertical, 8)
            .background(Theme.surface, in: RoundedRectangle(cornerRadius: Theme.Radius.sm))

            if model.fixedFolderID == nil { folderMenu }
            filterMenu
            Button {
                Task { await model.settings.open(folderID: model.settingsFolder) }
            } label: {
                Image(systemName: "gearshape").foregroundStyle(Theme.textSecondary)
            }
            .disabled(model.writable != .supported)
            .accessibilityLabel("Task settings")
            Menu {
                Button("New to-do", systemImage: "square.and.pencil") {
                    model.writes.openNew(folderID: model.newTaskFolder)
                }
                if let folder = model.newTaskFolder {
                    Button("From an issue or pull request", systemImage: "number") {
                        Task { await model.forge.open(folderID: folder) }
                    }
                }
            } label: {
                Image(systemName: "plus")
                    .font(.body.weight(.semibold))
            } primaryAction: {
                model.writes.openNew(folderID: model.newTaskFolder)
            }
            .disabled(model.writable != .supported)
            .tint(Theme.accent)
            .accessibilityLabel("New to-do")
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 8)
    }

    private var folderMenu: some View {
        let effective = model.view.effectiveFolder
        return Menu {
            Picker("Folder", selection: Binding(
                get: { effective ?? -1 },
                set: { value in model.updateFilter { $0.folderID = value < 0 ? nil : value } }
            )) {
                Text("All folders").tag(-1)
                ForEach(model.folders) { folder in
                    Text(verbatim: folder.name).tag(folder.id)
                }
            }
        } label: {
            Image(systemName: effective == nil ? "folder" : "folder.fill")
                .foregroundStyle(effective == nil ? Theme.textSecondary : Theme.accent)
        }
        .accessibilityLabel("All folders")
    }

    private var filterMenu: some View {
        Menu {
            Picker("Updated", selection: Binding(
                get: { model.filter.time },
                set: { value in model.updateFilter { $0.time = value } }
            )) {
                ForEach(TaskTimeRange.allCases, id: \.self) { range in
                    Text(range.label).tag(range)
                }
            }
            Divider()
            Toggle("Show canceled", isOn: Binding(
                get: { model.filter.showCanceled },
                set: { value in model.updateFilter { $0.showCanceled = value } }
            ))
            Toggle("Show archived", isOn: Binding(
                get: { model.filter.showArchived },
                set: { value in model.updateFilter { $0.showArchived = value } }
            ))
        } label: {
            Image(systemName: "line.3.horizontal.decrease.circle")
                .foregroundStyle(model.filter.isNarrowed ? Theme.accent : Theme.textSecondary)
        }
        .accessibilityLabel("Filter")
    }

    // MARK: Content

    @ViewBuilder
    private var content: some View {
        let store = model.store
        if !model.loaded, let error = store.error {
            InlineErrorView(message: error) { model.refresh() }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
        } else if !model.loaded {
            LoadingView(label: "Loading…")
                .frame(maxWidth: .infinity, maxHeight: .infinity)
        } else if model.isEmpty {
            ScrollView {
                EmptyStateView(
                    icon: "tray",
                    title: "No to-dos yet",
                    message: "Add a to-do, then run it — the agent works in an isolated worktree and you review and merge the result.",
                    actionTitle: model.writable == .supported ? "New to-do" : nil,
                    action: { model.writes.openNew(folderID: model.newTaskFolder) }
                )
                .frame(maxWidth: .infinity, minHeight: 360)
            }
            .refreshable { model.refresh() }
        } else {
            VStack(spacing: 0) {
                if let error = store.error {
                    Group {
                        if let updated = store.lastUpdated {
                            Text("Updated \(RelativeTime.string(from: updated, locale: locale))") + Text(verbatim: " · \(error)")
                        } else {
                            Text(verbatim: error)
                        }
                    }
                    .font(.caption)
                    .foregroundStyle(Theme.danger)
                    .lineLimit(2)
                    .padding(.horizontal, 16)
                    .padding(.bottom, 4)
                }
                if sizeClass == .regular {
                    wideColumns
                } else {
                    pagedColumns
                }
            }
        }
    }

    private var wideColumns: some View {
        let view = model.view
        return HStack(alignment: .top, spacing: 10) {
            ForEach(BoardColumn.allCases) { column in
                VStack(alignment: .leading, spacing: 0) {
                    columnHeader(column, view: view)
                        .padding(.horizontal, 4)
                        .padding(.vertical, 8)
                    columnList(column, view: view)
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
            }
        }
        .padding(.horizontal, 10)
    }

    private var pagedColumns: some View {
        let view = model.view
        let selection = Binding<BoardColumn>(
            get: { model.column ?? defaultColumn(view) },
            set: { model.column = $0 }
        )
        return VStack(spacing: 6) {
            Picker("Column", selection: selection) {
                ForEach(BoardColumn.allCases) { column in
                    Text("\(Text(column.title)) \(view.tasks(in: column).count)").tag(column)
                }
            }
            .pickerStyle(.segmented)
            .padding(.horizontal, 16)
            TabView(selection: selection) {
                ForEach(BoardColumn.allCases) { column in
                    columnList(column, view: view).tag(column)
                }
            }
            .tabViewStyle(.page(indexDisplayMode: .never))
        }
        .onAppear { if model.column == nil { model.column = defaultColumn(view) } }
    }

    private func columnHeader(_ column: BoardColumn, view: BoardView) -> some View {
        let accent = column == .attention && view.attentionCount > 0
        return HStack(spacing: 6) {
            Text(column.title).font(.headline)
                .foregroundStyle(accent ? Theme.accent : Theme.textPrimary)
            CountBadge(count: view.tasks(in: column).count)
        }
    }

    private func columnList(_ column: BoardColumn, view: BoardView) -> some View {
        let rows = view.tasks(in: column)
        let names = model.store.folderNames
        let showFolder = model.fixedFolderID == nil && view.effectiveFolder == nil
        let pending = model.writes.pending
        let ranks = model.mergeRanks
        let reorder = column == .todo && view.reorderable && model.writable == .supported
        return List {
            if let bulk = bulkAction(column) {
                Button {
                    if column == .todo { model.requestStartAll() } else { model.requestArchiveAll() }
                } label: {
                    Label(bulk, systemImage: column == .todo ? "play.fill" : "archivebox")
                        .font(.subheadline.weight(.semibold))
                }
                .buttonStyle(.bordered)
                .tint(Theme.accent)
                .disabled(model.writable != .supported)
                .listRowBackground(Color.clear)
                .listRowSeparator(.hidden)
                .listRowInsets(EdgeInsets(top: 4, leading: sizeClass == .regular ? 0 : 16, bottom: 4, trailing: 16))
            }
            if rows.isEmpty {
                Text(model.query.trimmingCharacters(in: .whitespaces).isEmpty ? column.emptyText : "No matches")
                    .font(.subheadline)
                    .foregroundStyle(Theme.textTertiary)
                    .frame(maxWidth: .infinity)
                    .padding(24)
                    .listRowBackground(Color.clear)
                    .listRowSeparator(.hidden)
            }
            ForEach(rows) { task in
                let folderRows = reorder ? rows.filter { $0.folderId == task.folderId } : []
                let index = folderRows.firstIndex { $0.id == task.id }
                let isPending = pending.contains(task.id)
                let swipes = taskSwipeActions(taskActions(task).limited(to: TaskActionSet.implemented))
                TaskCardView(
                    task: task,
                    folderName: showFolder ? names[task.folderId] : nil,
                    mergeRank: ranks[task.id],
                    pending: isPending
                )
                // The page opens from the whole card, without a list row's chevron.
                .background(NavigationLink(value: Route.workTask(task.id)) { EmptyView() }.opacity(0))
                .listRowBackground(Color.clear)
                .listRowSeparator(.hidden)
                .listRowInsets(EdgeInsets(top: 4, leading: sizeClass == .regular ? 0 : 16, bottom: 4, trailing: sizeClass == .regular ? 0 : 16))
                // A swipe only reveals the action: the tap runs it, and one that asks still asks.
                .swipeActions(edge: .trailing, allowsFullSwipe: false) {
                    if let action = swipes.trailing { swipeButton(action, task, pending: isPending) }
                }
                .swipeActions(edge: .leading, allowsFullSwipe: false) {
                    if let action = swipes.leading { swipeButton(action, task, pending: isPending) }
                }
                .contextMenu {
                    TaskActionMenu(task: task, writes: model.writes, pending: isPending)
                    if reorder, let index {
                        Divider()
                        // The column as this menu shows it, not as it reads by the tap.
                        Button("Move up", systemImage: "arrow.up") { Task { await model.move(task, by: -1, shown: rows) } }
                            .disabled(index == 0 || isPending)
                        Button("Move down", systemImage: "arrow.down") { Task { await model.move(task, by: 1, shown: rows) } }
                            .disabled(index >= folderRows.count - 1 || isPending)
                    }
                }
            }
        }
        .listStyle(.plain)
        .scrollContentBackground(.hidden)
        .environment(\.defaultMinListRowHeight, 0)
        .refreshable { model.refresh() }
    }

    /// "Start all" over the to-do column, "Archive all" over Done — when there is anything to take.
    private func bulkAction(_ column: BoardColumn) -> LocalizedStringKey? {
        switch column {
        case .todo: model.offersStartAll ? "Start all" : nil
        case .done: model.offersArchiveAll ? "Archive all" : nil
        default: nil
        }
    }

    private func swipeButton(_ action: TaskAction, _ task: WorkTask, pending: Bool) -> some View {
        let enabled = (model.writes.writable == .supported && !pending) || action.isRead
        return Button {
            perform(action, writes: model.writes, task: task)
        } label: {
            Label(action.label(for: task), systemImage: action.systemImage)
        }
        .tint(action.isDestructive ? Theme.danger : action == .archive || action == .defer ? Theme.textSecondary : Theme.accent)
        .disabled(!enabled)
    }
}

/// The actions this build offers for `task`, in the state machine's order.
/// Writes are off while the version is unconfirmed or a write of this task is
/// out; opening the conversation or the pull request never is.
struct TaskActionMenu: View {
    let task: WorkTask
    let writes: TaskWrites
    let pending: Bool
    /// The project's `origin` is a forge (the task page reads it): an ordinary
    /// reviewed task can be delivered too.
    var folderRemote: ForgeRemote?
    @Environment(\.openURL) private var openURL

    var body: some View {
        let set = taskActions(task, folderRemoteSupported: folderRemote?.supported == true).limited(to: TaskActionSet.implemented)
        let canWrite = writes.writable == .supported && !pending
        ForEach(set.all, id: \.self) { action in
            Button(role: action == .delete ? .destructive : nil) {
                perform(action, writes: writes, task: task, openURL: openURL)
            } label: {
                Label(action.label(for: task, folderProvider: folderRemote?.provider), systemImage: action.systemImage)
            }
            .disabled(!(canWrite || action.isRead))
        }
    }
}

/// Run one action of `task`: a confirmation for the ones that ask, the editor
/// for an edit, the request itself for a one-tap one (still after a re-read),
/// the conversation or the pull request for a read.
@MainActor
func perform(_ action: TaskAction, writes: TaskWrites, task: WorkTask, openURL: OpenURLAction? = nil) {
    switch action {
    case .start: Task { await writes.start(task) }
    case .edit: writes.openEdit(task)
    case .schedule: writes.requestSchedule(task)
    case .cancel: writes.requestCancel(task)
    case .cancelTask: writes.requestCancel(task, spelledOut: true)
    case .delete: writes.requestDelete(task)
    case .respond, .viewSession: Task { await writes.openConversation(task) }
    case .retry: writes.requestRestart(task, kind: .retry)
    case .requeue: writes.requestRestart(task, kind: .requeue)
    case .followUp: writes.requestFollowUp(task)
    case .stopWaiting: writes.requestStopWaiting(task)
    case .merge: writes.requestMerge(task)
    case .complete: writes.requestComplete(task)
    case .deliverPr: writes.requestDeliver(task)
    case .removeWorktree: writes.requestRemoveWorktree(task)
    case .archive, .unarchive, .defer, .undefer, .unqueueMerge, .retryCleanup:
        Task { await writes.act(task, action) }
    case .openPr:
        if let url = task.pullRequestURL.flatMap(URL.init(string:)) { openURL?(url) }
    }
}
