import Foundation

/// One timeline entry's detail line, as the desktop writes it
/// (`timelineDetail`). Nil when there is none.
func timelineDetail(_ event: WorkTaskEvent) -> String? {
    guard let p = event.payload, p.isObject else { return nil }
    func str(_ key: String) -> String? { p[key]?.stringValue }
    func join(_ separator: String, _ parts: String?...) -> String? {
        let kept = parts.compactMap { $0 }.filter { !$0.isEmpty }
        return kept.isEmpty ? nil : kept.joined(separator: separator)
    }
    func strings(_ key: String) -> [String] { (p[key]?.arrayValue ?? []).compactMap(\.stringValue) }
    func list(_ key: String) -> String? {
        let all = strings(key)
        return all.isEmpty ? nil : all.joined(separator: ", ")
    }
    switch event.kind {
    case "init_command": return join(" · ", str("command"), p["exit_code"]?.intValue.map { "exit \($0)" })
    case "config_effective": return join(" · ", str("agent"), str("model"))
    case "agent_progress": return str("message")
    case "agent_verdict": return join(" · ", str("verdict"), str("summary"))
    case "merge_attempt": return str("strategy")
    case "deliver_attempt": return str("remote_branch")
    case "delivered_pr": return str("pr_url")
    case "merge_conflict": return list("files")
    case "preflight_result": return join(" · ", str("command"), str("status"))
    case "cleanup_failed": return str("error")
    case "context_compact":
        func pct(_ key: String) -> String? { p[key]?.doubleValue.map { String(format: "%.1f%%", locale: Locale(identifier: "en_US_POSIX"), $0) } }
        let before = pct("before_percent"), after = pct("after_percent")
        let span: String? = if let before, let after { "\(before) → \(after)" } else { before ?? str("reason") }
        return join(" · ", str("status"), span, str("detail"), str("error"))
    case "background_wait": return list("tasks") ?? str("reason")
    case "background_wait_end":
        let waited = p["waited_secs"]?.intValue.map { $0 >= 60 ? "\($0 / 60)m \($0 % 60)s" : "\($0)s" }
        return join(" · ", str("outcome"), waited, list("leftover"))
    case "user_action": return join(": ", str("action"), str("feedback"))
    case "diff_stat":
        guard let files = p["files_changed"]?.intValue else { return nil }
        return "\(files) files · +\(p["additions"]?.intValue ?? 0) -\(p["deletions"]?.intValue ?? 0)"
    case "forge_writeback": return str("url")
    case "forge_writeback_failed": return str("error")
    default: return nil
    }
}

/// A `status_changed` entry's target status, for its group header.
func statusChangedTo(_ event: WorkTaskEvent) -> WorkTaskStatus? {
    event.payload?["to"]?.stringValue.map(WorkTaskStatus.init(wire:))
}

/// The timeline in groups: each `status_changed` heads the entries after it
/// (the desktop's grouping).
struct TimelineGroup: Equatable, Identifiable {
    let header: WorkTaskEvent?
    let entries: [WorkTaskEvent]
    var id: Int { header?.id ?? entries.first?.id ?? -1 }
}

func timelineGroups(_ events: [WorkTaskEvent]) -> [TimelineGroup] {
    var out: [TimelineGroup] = []
    var header: WorkTaskEvent?
    var entries: [WorkTaskEvent] = []
    for event in events {
        if event.kind == "status_changed" {
            if header != nil || !entries.isEmpty { out.append(TimelineGroup(header: header, entries: entries)) }
            header = event
            entries = []
        } else {
            entries.append(event)
        }
    }
    if header != nil || !entries.isEmpty { out.append(TimelineGroup(header: header, entries: entries)) }
    return out
}
