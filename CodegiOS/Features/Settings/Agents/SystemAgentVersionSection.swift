import SwiftUI
import UIKit

/// The version card of an agent codeg launches but never installs
/// (`distribution_type: "system"` — Antigravity's `agy`, Kiro CLI, …). It
/// says whether the CLI was found ON THE SERVER — where to get it when not —
/// and, when the vendor's updater can, upgrades it in place
/// (`acp_update_system_agent`) with the updater's log streamed live. The run
/// lives in `AgentsSettingsModel`, so it survives this view being rebuilt.
struct SystemAgentVersionSection: View {
    let model: AgentsSettingsModel
    let agent: AcpAgentInfo
    let status: SystemAgentStatus
    let isInstalling: Bool

    @Environment(ServerCapabilities.self) private var capabilities: ServerCapabilities?
    @Environment(\.openURL) private var openURL

    private var divider: some View { Divider().overlay(Theme.hairline) }

    /// The run on show: only one for the selected server.
    private var progress: SystemUpdateProgress? {
        guard let progress = model.systemUpdates[agent.agentType] else { return nil }
        if let snapshot = progress.snapshot, let capabilities, !capabilities.isCurrent(snapshot) { return nil }
        return progress
    }

    var body: some View {
        EditorSection(title: "Version") {
            switch status {
            case .installed(let version, let upgradable):
                statusRow(symbol: "checkmark.circle.fill", tint: Theme.accent) {
                    Text(version.map { String(localized: "Installed on the server (\($0))") }
                         ?? String(localized: "Installed on the server (version not detected)"))
                    Text(upgradable ? "Official install; Upgrade runs its own updater."
                                    : "Managed by its own installer; Codeg launches it as-is.")
                        .font(.caption).foregroundStyle(Theme.textTertiary)
                }
                if upgradable {
                    divider
                    HStack {
                        Button {
                            Task { await model.runSystemUpdate(agent.agentType) }
                        } label: {
                            HStack(spacing: 6) {
                                if progress?.isRunning == true { ProgressView().controlSize(.small) }
                                Text("Upgrade").fontWeight(.semibold)
                            }
                            .padding(.horizontal, 18).padding(.vertical, 5)
                        }
                        .codegGlassButtonStyle(prominent: true).tint(Theme.accent)
                        .disabled(isInstalling)
                        Spacer(minLength: 0)
                    }
                    .padding(.horizontal, 16).padding(.vertical, 12)
                }
            case .missing(let url):
                statusRow(symbol: "xmark.circle.fill", tint: Theme.danger) {
                    Text("Not found on the server. Install it there with the official installer, then refresh.")
                    Text("It has to be installed on the machine codeg runs on, not on this phone.")
                        .font(.caption).foregroundStyle(Theme.textTertiary)
                }
                if let url {
                    divider
                    HStack(spacing: 10) {
                        Text(verbatim: url).font(.mono(12)).foregroundStyle(Theme.textSecondary)
                            .lineLimit(2).truncationMode(.middle).textSelection(.enabled)
                        Spacer(minLength: 0)
                        Button { UIPasteboard.general.string = url } label: { Image(systemName: "doc.on.doc") }
                            .accessibilityLabel("Copy Link").tint(Theme.accent)
                        if let link = URL(string: url), ["http", "https"].contains(link.scheme?.lowercased() ?? "") {
                            Button { openURL(link) } label: { Image(systemName: "safari") }
                                .accessibilityLabel("Install guide").tint(Theme.accent)
                        }
                    }
                    .padding(.horizontal, 16).padding(.vertical, 12)
                }
            }
            if let progress {
                divider
                progressView(progress)
            }
        }
    }

    private func statusRow<C: View>(symbol: String, tint: Color, @ViewBuilder content: () -> C) -> some View {
        HStack(alignment: .top, spacing: 9) {
            Image(systemName: symbol).font(.system(size: 14, weight: .semibold)).foregroundStyle(tint).padding(.top, 1)
            VStack(alignment: .leading, spacing: 3) { content() }
                .font(.subheadline).foregroundStyle(Theme.textSecondary)
                .fixedSize(horizontal: false, vertical: true)
                .frame(maxWidth: .infinity, alignment: .leading)
        }
        .padding(.horizontal, 16).padding(.vertical, 12)
    }

    @ViewBuilder
    private func progressView(_ progress: SystemUpdateProgress) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            switch progress.state {
            case .running:
                HStack(spacing: 8) {
                    ProgressView().controlSize(.small)
                    Text("Upgrading on the server…").font(.caption.weight(.medium)).foregroundStyle(Theme.textSecondary)
                }
            case .succeeded(let version, let previous):
                Text(Self.successText(name: agent.name, version: version, previous: previous))
                    .font(.caption.weight(.medium)).foregroundStyle(Theme.accent)
            case .failed(let message):
                Text("Upgrade failed: \(message)").font(.caption.weight(.medium)).foregroundStyle(Theme.danger)
                    .fixedSize(horizontal: false, vertical: true)
            }
            if !progress.lines.isEmpty {
                ScrollView {
                    Text(verbatim: progress.lines.suffix(40).joined(separator: "\n"))
                        .font(.mono(11)).foregroundStyle(Theme.textTertiary)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .textSelection(.enabled)
                }
                .frame(maxHeight: 140)
                .defaultScrollAnchor(.bottom)
                .padding(8)
                .background(Theme.bgElevated, in: RoundedRectangle(cornerRadius: Theme.Radius.sm))
            }
            if !progress.isRunning {
                Button("Dismiss") { model.dismissSystemUpdate(agent.agentType) }
                    .font(.caption.weight(.semibold)).tint(Theme.accent)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(.horizontal, 16).padding(.vertical, 12)
    }

    /// The updater succeeds whether or not a newer build existed, so the
    /// versions before and after decide what to say.
    static func successText(name: String, version: String?, previous: String?) -> String {
        if let version, version == previous {
            return String(localized: "\(name) is already up to date (\(version))")
        }
        if let version { return String(localized: "\(name) upgraded to \(version).") }
        return String(localized: "\(name) upgraded. The new version will show once it's detected.")
    }
}
