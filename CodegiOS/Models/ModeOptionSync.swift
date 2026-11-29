import Foundation

/// Keeps a session's two mode selectors in step (plan §B8): the legacy ACP
/// mode (`modes.current_mode_id`, set with `set_mode`) and a `mode`-category
/// select config option that lists the same ids. Antigravity 1.5.2 switches
/// mode through such an option but never sends `current_mode_update`, and
/// answers `set_mode` with `{}` without a new option list (#1309). The server's
/// `SessionState` keeps the snapshot consistent; these are the desktop's two
/// live rules (`modesFollowingModeOption` / `modeOptionsPointedAt` in
/// `acp-connections-context.tsx`) for what this client shows between
/// snapshots — an optimistic pick, a reconciled value, a revert.
///
/// Grok's effort also sits in the `mode` category, but its values aren't mode
/// ids, so neither rule touches it.
enum ModeOptionSync {
    static func isModeOption(_ option: SessionConfigOption) -> Bool {
        option.category == "mode" || option.id == "mode"
    }

    /// Rule 1: the mode the first mode option whose current value IS an
    /// available mode points at; nil when none does (or there are no modes).
    static func modeFollowingOptions(_ options: [SessionConfigOption], modes: [SessionModeInfo]) -> String? {
        guard !modes.isEmpty else { return nil }
        for option in options where isModeOption(option) {
            guard case .select(let value, _, _) = option.kind else { continue }
            if modes.contains(where: { $0.id == value }) { return value }
        }
        return nil
    }

    /// Rule 2: the ids of every mode select option that lists `modeId` among
    /// its values — the ones that should now show it.
    static func optionsListing(_ modeId: String, in options: [SessionConfigOption]) -> [String] {
        options.compactMap { option in
            guard isModeOption(option), case .select(_, let values, let groups) = option.kind else { return nil }
            let listed = values.contains { $0.value == modeId }
                || groups.contains { $0.options.contains { $0.value == modeId } }
            return listed ? option.id : nil
        }
    }
}
