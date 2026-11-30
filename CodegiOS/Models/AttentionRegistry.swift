import Foundation
import Observation

/// What a live connection is parked on until the user answers (desktop
/// `blocking-prompts.ts`): the three prompts that resolve WITHOUT a new turn —
/// a permission request, a codeg-mcp `ask_user_question`, a plan approval.
/// Ordered "hardest block first", which is the one a single mark shows.
enum AwaitingKind: Int, Comparable, Sendable, CaseIterable {
    case permission
    case question
    case plan

    static func < (lhs: Self, rhs: Self) -> Bool { lhs.rawValue < rhs.rawValue }

    /// The one kind to show for a connection's prompts, or nil when it waits
    /// on nobody. A question set with no questions renders no card, so it
    /// asks nothing.
    static func of(permission: Bool, questions: Int?, planApproval: Bool) -> AwaitingKind? {
        if permission { return .permission }
        if let questions, questions > 0 { return .question }
        if planApproval { return .plan }
        return nil
    }

    /// Desktop `statusAwaiting`.
    var label: String {
        switch self {
        case .permission: String(localized: "Needs your permission")
        case .question: String(localized: "Needs your answer")
        case .plan: String(localized: "Needs your approval")
        }
    }
}

/// Which conversations a session screen of this app is connected to and
/// sees waiting on the user — so a list row beside it (iPad) can say so too.
///
/// Plan U11: there is no list-level "waiting" state on the server, and the
/// app does not poll snapshots for it, so only a conversation a live screen
/// holds the connection of is ever marked. A screen writes its own entry as
/// its prompts change and takes it back when it lets the connection go
/// (teardown); entries are per server, so the same conversation id on
/// another server is never marked.
@MainActor
@Observable
final class AttentionRegistry {
    static let shared = AttentionRegistry()

    struct Key: Hashable, Sendable {
        let baseURL: URL
        let token: String
        let conversationID: Int
    }

    /// Per conversation, what each screen holding it reports. Two screens on
    /// one conversation (rare) each keep their own word; the strongest shows.
    private(set) var entries: [Key: [UUID: AwaitingKind]] = [:]

    /// Report `owner`'s state: `kind` for its conversation, or nothing. Any
    /// entry the owner left under another conversation (a draft that got
    /// linked) is taken back first.
    func set(_ kind: AwaitingKind?, owner: UUID, baseURL: URL, token: String, conversationID: Int?) {
        let key = conversationID.map { Key(baseURL: baseURL, token: token, conversationID: $0) }
        for existing in entries.keys where existing != key && entries[existing]?[owner] != nil {
            remove(owner: owner, from: existing)
        }
        guard let key else { return }
        if let kind {
            if entries[key]?[owner] != kind { entries[key, default: [:]][owner] = kind }
        } else if entries[key]?[owner] != nil {
            remove(owner: owner, from: key)
        }
    }

    /// Take back everything `owner` reported.
    func clear(owner: UUID) {
        for key in entries.keys where entries[key]?[owner] != nil {
            remove(owner: owner, from: key)
        }
    }

    /// What conversation `id` on that server is waiting on, if a live screen says so.
    func kind(baseURL: URL, token: String, conversationID id: Int) -> AwaitingKind? {
        entries[Key(baseURL: baseURL, token: token, conversationID: id)]?.values.min()
    }

    private func remove(owner: UUID, from key: Key) {
        entries[key]?[owner] = nil
        if entries[key]?.isEmpty == true { entries[key] = nil }
    }
}
