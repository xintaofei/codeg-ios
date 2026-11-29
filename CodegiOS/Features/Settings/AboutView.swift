import SwiftUI
import Observation

/// The connected server's reported version, for Settings/About. A view of
/// `ServerCapabilities`, which owns the `/health` reading for the selected
/// server's identity (re-read on server change, socket reconnect and
/// foreground), so this page and every version gate agree.
@MainActor
struct ServerVersionModel {
    enum State: Equatable {
        case idle
        case loading
        case loaded(String)
        case unavailable
    }

    let capabilities: ServerCapabilities?

    var state: State {
        guard let capabilities else { return .unavailable }
        switch capabilities.status {
        case .noServer, .failed: return .unavailable
        case .checking: return .loading
        case .known(_, let reported): return .loaded(reported)
        }
    }
}

/// About / version detail, pushed from the Settings identity card. Holds the app
/// description plus a labelled list of versions: the app's own (from the bundle)
/// and the connected server's (fetched via `health`).
struct AboutView: View {
    let versionModel: ServerVersionModel
    let serverName: String?

    private var appVersion: String {
        Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "—"
    }
    private var build: String {
        Bundle.main.object(forInfoDictionaryKey: "CFBundleVersion") as? String ?? "—"
    }

    var body: some View {
        ZStack {
            CodegBackground()
            ScrollView {
                VStack(spacing: 14) {
                    headerCard
                    descriptionCard
                    versionCard
                    if let capabilities = versionModel.capabilities {
                        ServerVersionNotice(capabilities: capabilities, scope: .upgradeAndFailure)
                    }
                }
                .padding(.horizontal, Theme.Layout.screenHMargin)
                .padding(.top, 2)
                .padding(.bottom, 24)
            }
            .scrollContentBackground(.hidden)
        }
        .navigationTitle("About")
        .navigationBarTitleDisplayMode(.inline)
    }

    // MARK: - Cards

    private var headerCard: some View {
        GlassCard {
            HStack(spacing: 14) {
                Image(systemName: "chevron.left.forwardslash.chevron.right")
                    .font(.system(size: 26, weight: .semibold))
                    .foregroundStyle(Theme.accent)
                    .frame(width: 60, height: 60)
                    .background(
                        Theme.accentDim,
                        in: RoundedRectangle(cornerRadius: Theme.Radius.md, style: .continuous)
                    )
                VStack(alignment: .leading, spacing: 4) {
                    Text("Codeg")
                        .font(.title2.weight(.bold))
                        .foregroundStyle(Theme.textPrimary)
                    Text("codeg agent client for iOS")
                        .font(.subheadline)
                        .foregroundStyle(Theme.textSecondary)
                }
                Spacer(minLength: 0)
            }
        }
    }

    private var descriptionCard: some View {
        GlassCard {
            VStack(alignment: .leading, spacing: 8) {
                Text("About")
                    .font(.headline)
                    .foregroundStyle(Theme.textPrimary)
                Text("Browse and drive your codeg servers' agent sessions from iOS — watch tasks live, reply while the agent streams, and start new work in any folder.")
                    .font(.subheadline)
                    .foregroundStyle(Theme.textSecondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
            .frame(maxWidth: .infinity, alignment: .leading)
        }
    }

    private var versionCard: some View {
        GlassCard {
            VStack(spacing: 0) {
                infoRow(label: "App Version") {
                    Text("\(appVersion) (\(build))")
                        .font(.mono(13))
                        .foregroundStyle(Theme.textPrimary)
                }
                rowDivider
                infoRow(label: "Server") {
                    Text(serverName ?? "—")
                        .font(.subheadline)
                        .foregroundStyle(Theme.textPrimary)
                        .lineLimit(1)
                        .truncationMode(.middle)
                }
                rowDivider
                infoRow(label: "Server Version") {
                    serverVersionValue
                }
            }
        }
    }

    @ViewBuilder
    private var serverVersionValue: some View {
        switch versionModel.state {
        case .idle, .loading:
            HStack(spacing: 6) {
                ProgressView().controlSize(.small).tint(Theme.textSecondary)
                Text("Checking…")
                    .font(.subheadline)
                    .foregroundStyle(Theme.textSecondary)
            }
        case .loaded(let version):
            Text("v\(version)")
                .font(.mono(13))
                .foregroundStyle(Theme.textPrimary)
        case .unavailable:
            Text("Unavailable")
                .font(.subheadline)
                .foregroundStyle(Theme.textSecondary)
        }
    }

    // MARK: - Pieces

    private func infoRow(label: String, @ViewBuilder value: () -> some View) -> some View {
        HStack {
            Text(label)
                .font(.subheadline)
                .foregroundStyle(Theme.textSecondary)
            Spacer(minLength: 12)
            value()
        }
        .padding(.vertical, 9)
    }

    private var rowDivider: some View {
        Divider().overlay(Theme.hairline)
    }
}
