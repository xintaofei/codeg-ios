import Foundation

/*
 * The P3 requests' pure rules, ported from the desktop
 * (`task-restart-guard.ts`, `task-follow-up.ts`, `task-acceptance.ts`) as the
 * Android port has them (`TaskRequests.kt`), so the dialogs and their tests
 * share one source.
 */

/// Which restart a dialog asks for: a failed task's retry, or a canceled task's requeue.
enum RestartKind: Hashable, Sendable { case retry, requeue }

/// What a follow-up means (`FollowUpIntent`, `models/work_task.rs`). Only
/// `verify` is a complete instruction without any text.
enum FollowUpIntent: String, CaseIterable, Hashable, Sendable {
    case revise, `continue`, question, verify

    var wire: String { rawValue }
    var allowsEmpty: Bool { self == .verify }

    /// Whether `text` is enough to send with this intent (`canSubmitFollowUp`).
    func accepts(_ text: String) -> Bool {
        !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty || allowsEmpty
    }
}

/// The OTHER task that already holds this work item; both nil when the
/// detail was reworded.
struct DuplicateSource: Equatable, Sendable {
    let id: Int?
    let title: String?
}

/// The texts of a server refusal worth matching (detail, then message).
private func refusalTexts(_ error: Error) -> [String] {
    guard let api = error as? APIError, api.serverStatus != nil else { return [] }
    return [api.serverDetail, api.serverMessage].compactMap { $0 }
}

/// The resurrection guard's refusal of a retry or requeue
/// (`duplicate_active_source_error`): a validation error with no code of its
/// own, matched on its marker. The marker is the contract; a detail that no
/// longer parses still offers the override, nameless.
func duplicateActiveSource(_ error: Error) -> DuplicateSource? {
    let marker = "duplicate_active_source:"
    guard let text = refusalTexts(error).first(where: { $0.contains(marker) }) else { return nil }
    // Greedy title (an issue title may itself hold `)`), anchored on the fixed suffix.
    let pattern = #"duplicate_active_source: task #(\d+) \(([\s\S]*)\) is already active"#
    guard let regex = try? NSRegularExpression(pattern: pattern),
          let match = regex.firstMatch(in: text, range: NSRange(text.startIndex..., in: text)),
          let idRange = Range(match.range(at: 1), in: text),
          let titleRange = Range(match.range(at: 2), in: text)
    else { return DuplicateSource(id: nil, title: nil) }
    let title = text[titleRange].trimmingCharacters(in: .whitespacesAndNewlines)
    return DuplicateSource(id: Int(text[idRange]), title: title.isEmpty ? nil : title)
}

/// The run is no longer held for background work (`engine.rs`): the stop
/// already happened.
func isNotWaitingForBackgroundWork(_ error: Error) -> Bool {
    refusalTexts(error).contains { $0.contains("this task is not waiting for background work") }
}

/// Another task of the same project is landing right now: a merge of `task`
/// joins the queue.
func isAnotherTaskMerging(_ tasks: [WorkTask], _ task: WorkTask) -> Bool {
    tasks.contains { $0.id != task.id && $0.folderId == task.folderId && $0.status == .merging }
}

/// `delete_worktree_default` of a folder's effective settings; true when
/// absent (the server's default) or unreadable, as the desktop does.
func deleteWorktreeDefault(_ settings: [String: JSONValue]?) -> Bool {
    settings?["delete_worktree_default"]?.boolValue ?? true
}

/// What a card's swipes reveal (appendix E §E.2.2): `trailing` (swipe left)
/// the primary, `leading` (swipe right) archive or "handle later". Only
/// revealed, never run by the swipe itself: the user taps the button, and one
/// that asks still asks first.
struct SwipeActions: Equatable, Sendable {
    let leading: TaskAction?
    let trailing: TaskAction?
}

func taskSwipeActions(_ set: TaskActionSet) -> SwipeActions {
    let aside = [TaskAction.archive, .defer].first { set.secondaries.contains($0) }
    return SwipeActions(leading: aside, trailing: set.primary)
}

/// The to-dos "start all" claims: unplanned ones (the server's bulk claim
/// leaves a planned one to its time).
func startAllTargets(_ todoColumn: [WorkTask]) -> [WorkTask] {
    todoColumn.filter { $0.status == .todo && $0.scheduledAt == nil && $0.archivedAt == nil }
}

/// The rows "archive all" takes: finished ones not archived yet — never one
/// put aside to come back to.
func archiveAllTargets(_ doneColumn: [WorkTask]) -> [WorkTask] {
    doneColumn.filter { ($0.status == .done || $0.status == .canceled) && $0.archivedAt == nil && !$0.isDeferred }
}

/// The project a conversation in `folderID` files a to-do under: the folder
/// itself, or a worktree's parent — only a live project folder (never a chat
/// or assistant folder).
func projectFolderFor(_ folderID: Int?, folders: [FolderDetail]) -> Int? {
    guard var folder = folders.first(where: { $0.id == folderID }) else { return nil }
    if let parent = folder.parentId {
        guard let up = folders.first(where: { $0.id == parent }) else { return nil }
        folder = up
    }
    return projectFolders(folders).contains { $0.id == folder.id } ? folder.id : nil
}
