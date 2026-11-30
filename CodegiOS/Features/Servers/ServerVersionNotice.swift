import SwiftUI

/// The server-version strip (plan §2.1 / §2.2 rule 3):
/// - below the app's minimum — a standing "upgrade the server" notice, on every
///   scope;
/// - `/health` failed — "can't confirm the server version", the reason, what
///   brings it back, and a Retry that only re-reads `/health`;
/// - still checking — a quiet "checking" line (only where gated writes wait).
/// Draws nothing otherwise.
struct ServerVersionNotice: View {
    enum Scope {
        /// Only the below-minimum notice (the Chats list).
        case upgradeOnly
        /// Also the failure notice (Settings, home of the gated screens).
        case upgradeAndFailure
        /// Also "checking…" (a screen whose writes wait on the version).
        case all
    }

    let capabilities: ServerCapabilities
    var scope: Scope = .upgradeOnly
    /// What Retry does; re-reads `/health` when not given. A screen holding
    /// work bound to the version (an open editor) passes its own, which also
    /// moves that work onto the version confirmed.
    var retry: (() -> Void)?

    var body: some View {
        if capabilities.isBelowMinimum {
            strip(icon: "exclamationmark.triangle.fill", tint: Theme.warning) {
                Text("This server runs version \(capabilities.reportedVersion ?? ""), below the minimum Codeg mobile requires (\(ServerCapabilities.minimumVersion.description)). Upgrade the server.")
                    .font(.caption)
                    .foregroundStyle(Theme.textPrimary)
                    .fixedSize(horizontal: false, vertical: true)
            }
        } else if scope != .upgradeOnly, let reason = capabilities.failureReason {
            strip(icon: "questionmark.circle.fill", tint: Theme.danger) {
                VStack(alignment: .leading, spacing: 4) {
                    Text("Can't confirm the server version")
                        .font(.caption.weight(.semibold))
                        .foregroundStyle(Theme.textPrimary)
                    Text(verbatim: reason)
                        .font(.caption)
                        .foregroundStyle(Theme.textSecondary)
                        .lineLimit(3)
                    Text("Features that depend on the server version stay off until /api/health answers. If the server is behind a reverse proxy, make sure it passes /api/health through.")
                        .font(.caption)
                        .foregroundStyle(Theme.textSecondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
                Button("Retry") { runRetry() }
                    .font(.caption.weight(.semibold))
                    .buttonStyle(.plain)
                    .foregroundStyle(Theme.accent)
            }
        } else if scope == .all, capabilities.isChecking {
            HStack(spacing: 8) {
                ProgressView().controlSize(.small).tint(Theme.textSecondary)
                Text("Checking the server version…")
                    .font(.caption)
                    .foregroundStyle(Theme.textSecondary)
                Spacer(minLength: 0)
                // A read that hangs (or a socket that won't come back) must
                // not be a dead end: Retry re-reads /health only.
                Button("Retry") { runRetry() }
                    .font(.caption.weight(.semibold))
                    .buttonStyle(.plain)
                    .foregroundStyle(Theme.accent)
            }
            .padding(.horizontal, 4)
        }
    }

    private func runRetry() {
        if let retry { retry() } else { capabilities.refresh() }
    }

    private func strip(icon: String, tint: Color, @ViewBuilder content: () -> some View) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: 10) {
            Image(systemName: icon)
                .font(.caption)
                .foregroundStyle(tint)
            HStack(alignment: .firstTextBaseline, spacing: 10) {
                content()
            }
            .frame(maxWidth: .infinity, alignment: .leading)
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 11)
        .codegGlassEffect(
            tint: tint.opacity(0.16),
            in: RoundedRectangle(cornerRadius: Theme.Radius.md, style: .continuous)
        )
        .hairlineBorder(Theme.Radius.md, color: tint.opacity(0.35))
    }
}

// MARK: - Closing stale confirmations

extension View {
    /// Close a confirmation (dialog, sheet) the moment the selected server's
    /// identity changes — it was decided against the old server (plan §3.1).
    func closesOnServerIdentityChange(_ isPresented: Binding<Bool>) -> some View {
        modifier(ServerIdentityChangeCloser { isPresented.wrappedValue = false })
    }

    /// The same for an item-driven presentation.
    func closesOnServerIdentityChange<Item>(_ item: Binding<Item?>) -> some View {
        modifier(ServerIdentityChangeCloser { item.wrappedValue = nil })
    }
}

private struct ServerIdentityChangeCloser: ViewModifier {
    let close: () -> Void
    @Environment(ServerCapabilities.self) private var capabilities: ServerCapabilities?

    func body(content: Content) -> some View {
        content.onChange(of: capabilities?.identityEpoch) { _, _ in close() }
    }
}
