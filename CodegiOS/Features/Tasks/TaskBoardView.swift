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
                model.writes.openNew(folderID: model.newTaskFolder)
            } label: {
                Image(systemName: "plus")
                    .font(.body.weight(.semibold))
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
        return ScrollView {
            LazyVStack(spacing: 8) {
                if rows.isEmpty {
                    Text(model.query.trimmingCharacters(in: .whitespaces).isEmpty ? column.emptyText : "No matches")
                        .font(.subheadline)
                        .foregroundStyle(Theme.textTertiary)
                        .frame(maxWidth: .infinity)
                        .padding(24)
                }
                ForEach(rows) { task in
                    let folderRows = reorder ? rows.filter { $0.folderId == task.folderId } : []
                    let index = folderRows.firstIndex { $0.id == task.id }
                    NavigationLink(value: Route.workTask(task.id)) {
                        TaskCardView(
                            task: task,
                            folderName: showFolder ? names[task.folderId] : nil,
                            mergeRank: ranks[task.id],
                            pending: pending.contains(task.id)
                        )
                    }
                    .buttonStyle(.plain)
                    .contextMenu {
                        TaskActionMenu(task: task, writes: model.writes, pending: pending.contains(task.id))
                        if reorder, let index {
                            Divider()
                            // The column as this menu shows it, not as it reads by the tap.
                            Button("Move up", systemImage: "arrow.up") { Task { await model.move(task, by: -1, shown: rows) } }
                                .disabled(index == 0 || pending.contains(task.id))
                            Button("Move down", systemImage: "arrow.down") { Task { await model.move(task, by: 1, shown: rows) } }
                                .disabled(index >= folderRows.count - 1 || pending.contains(task.id))
                        }
                    }
                }
            }
            .padding(.horizontal, sizeClass == .regular ? 0 : 16)
            .padding(.vertical, 8)
        }
        .refreshable { model.refresh() }
    }
}

/// The actions this build offers for `task`, in the state machine's order.
/// Writes are off while the version is unconfirmed or a write of this task is
/// out; opening the conversation never is.
struct TaskActionMenu: View {
    let task: WorkTask
    let writes: TaskWrites
    let pending: Bool

    var body: some View {
        let set = taskActions(task).limited(to: TaskActionSet.implemented)
        let canWrite = writes.writable == .supported && !pending
        ForEach(set.all, id: \.self) { action in
            Button(role: action == .delete ? .destructive : nil) {
                perform(action, writes: writes, task: task)
            } label: {
                Label(action.label, systemImage: action.systemImage)
            }
            .disabled(!(canWrite || action.isRead))
        }
    }
}

/// Run one action of `task`: a confirmation for the ones that ask, the editor
/// for an edit, the request itself for a start, the conversation for a read.
@MainActor
func perform(_ action: TaskAction, writes: TaskWrites, task: WorkTask) {
    switch action {
    case .start: Task { await writes.start(task) }
    case .edit: writes.openEdit(task)
    case .schedule: writes.requestSchedule(task)
    case .cancel: writes.requestCancel(task)
    case .cancelTask: writes.requestCancel(task, spelledOut: true)
    case .delete: writes.requestDelete(task)
    case .respond, .viewSession: Task { await writes.openConversation(task) }
    default: break
    }
}
