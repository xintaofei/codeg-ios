import Foundation
import Observation

// MARK: - Version

/// A server version, read leniently: an optional leading `v`, then the leading
/// `major.minor.patch`; whatever follows (`-dev`, `+build`, ` (abc)`) is
/// ignored, so `0.50.1-dev` counts as 0.50.1.
struct SemVer: Comparable, Hashable, Sendable, CustomStringConvertible {
    let major: Int
    let minor: Int
    let patch: Int

    init(_ major: Int, _ minor: Int, _ patch: Int) {
        self.major = major
        self.minor = minor
        self.patch = patch
    }

    /// Nil unless the text starts with three dot-separated numbers.
    init?(lenient text: String) {
        var rest = Substring(text.trimmingCharacters(in: .whitespacesAndNewlines))
        if rest.first == "v" || rest.first == "V" { rest = rest.dropFirst() }
        var parts: [Int] = []
        for index in 0..<3 {
            let digits = rest.prefix(while: \.isASCIIDigitCharacter)
            guard !digits.isEmpty, digits.count <= 9, let value = Int(digits) else { return nil }
            parts.append(value)
            rest = rest.dropFirst(digits.count)
            if index < 2 {
                guard rest.first == "." else { return nil }
                rest = rest.dropFirst()
            }
        }
        self.init(parts[0], parts[1], parts[2])
    }

    static func < (lhs: SemVer, rhs: SemVer) -> Bool {
        (lhs.major, lhs.minor, lhs.patch) < (rhs.major, rhs.minor, rhs.patch)
    }

    var description: String { "\(major).\(minor).\(patch)" }
}

private extension Character {
    var isASCIIDigitCharacter: Bool { isASCII && isNumber }
}

// MARK: - Identity

/// Which server a capability reading belongs to: the profile AND the endpoint
/// AND the token. Editing a profile's address or token is a different server
/// as far as versions go, so nothing is ever looked up by profile id alone.
struct ServerIdentity: Hashable, Sendable, CustomStringConvertible {
    let profileID: UUID
    let baseURL: URL
    let token: String

    /// Never prints the token.
    var description: String { "\(profileID.uuidString)@\(baseURL.absoluteString)" }
}

/// The identity a gated write was decided under, captured before the user's
/// confirmation / the request. `ServerCapabilities.verify(_:)` refuses it once
/// the selected server, its address, or its token has changed since.
struct CapabilitySnapshot: Equatable, Sendable {
    let identity: ServerIdentity
    /// `ServerCapabilities.identityEpoch` at capture time.
    let epoch: Int
}

// MARK: - Features

/// Tri-state answer for a version-gated feature (plan §2.2 rule 3).
enum CapabilityState: Equatable, Sendable {
    case supported
    case unsupported
    /// The server's version isn't known yet (loading, `/health` failed, or the
    /// connection just changed). Reads go ahead; version-gated writes pause —
    /// they are never guessed as either "new" or "old".
    case unknown
}

/// The version-gated server features (plan §2.1). Rows decided by the shape of
/// a response (skills `owner`, reasoning ranges), by the live connection
/// (`rewind_supported`), or sent unconditionally (the binding triple,
/// `conversationId`) aren't here — they need no version.
enum ServerFeature: String, CaseIterable, Sendable {
    /// Model providers in the V2 shape (`endpoints`). Reads sniff the shape per
    /// element; this is the write-side fallback when no list was read.
    case modelProvidersV2
    /// `experts_list_all_install_statuses` / `experts_apply_links`.
    case expertsInstallStatuses
    /// The MCP engine: `mcp_inventory` / `mcp_apply` / `mcp_parse_snippet`.
    case mcpEngine
    /// Skills `create: true` and the two-step `preflight` / `ack` delete. Only
    /// ever by version: an older server ignores both fields, so a probe would
    /// overwrite (create) or really delete (preflight).
    case skillsCreateAndTwoStepDelete
    /// Codex's "suppress under-development warning" switch.
    case codexSuppressWarningSwitch
    /// The Antigravity panel, sign-in and switches.
    case antigravityPanel
    /// Antigravity bound to a model provider, with per-model reasoning levels
    /// (also needs the V2 provider shape).
    case antigravityProviderBinding
    /// DeepSeek provider routes (also needs deepseek-acp ≥ 0.10.0 — checked by
    /// the caller against the agent's version).
    case deepseekProviderRoutes
    /// Ask conversations (`create_ask_conversation` …).
    case askConversations
    /// The task board.
    case workTasks
    /// Task edits carrying `selectionUntouched` / the selection flags.
    case workTaskSelection
    /// `expectRunSeq` on cancel / merge / deliver-PR.
    case workTaskExpectRunSeq
    /// Requeue choosing "continue the session" vs a new one.
    case workTaskContinueSession
    /// Each conversation keeps its own mode / model / options on the server
    /// and gets them back on connect (`acp_connect.conversationId`). Not a
    /// write gate — `conversationId` always goes out — but what decides
    /// whether a pick in an existing conversation also becomes the agent's
    /// default for new ones (an older server has no per-conversation memory,
    /// so the local default is the only one).
    case perConversationSelection

    /// The first server version with the feature.
    var minimumVersion: SemVer {
        switch self {
        case .modelProvidersV2: SemVer(0, 50, 1)
        case .expertsInstallStatuses: SemVer(0, 44, 0)
        case .mcpEngine: SemVer(0, 46, 0)
        case .skillsCreateAndTwoStepDelete: SemVer(0, 46, 0)
        case .codexSuppressWarningSwitch: SemVer(0, 49, 0)
        case .antigravityPanel: SemVer(0, 50, 0)
        case .antigravityProviderBinding: SemVer(0, 50, 1)
        case .deepseekProviderRoutes: SemVer(0, 47, 0)
        case .askConversations: SemVer(0, 49, 0)
        case .workTasks: SemVer(0, 46, 0)
        case .workTaskSelection: SemVer(0, 48, 0)
        case .workTaskExpectRunSeq: SemVer(0, 50, 0)
        case .workTaskContinueSession: SemVer(0, 50, 1)
        case .perConversationSelection: SemVer(0, 48, 0)
        }
    }

    /// Routes whose codeg 501 (`APIError.isNotImplemented`) switches the
    /// feature off for the current connection (`markUnsupported(route:)`).
    var routes: [String] {
        switch self {
        case .mcpEngine: ["mcp_inventory", "mcp_apply", "mcp_parse_snippet"]
        case .askConversations: ["create_ask_conversation", "list_ask_conversations", "detach_ask_conversation"]
        default: []
        }
    }
}

/// Why a gated write didn't go out.
enum CapabilityGateError: LocalizedError, Equatable {
    /// The version isn't known (yet); the write waits rather than guessing.
    case versionUnknown
    /// The server is too old for this (or below the app's minimum).
    case unsupported(ServerFeature)
    /// The selected server, its address or its token changed after the write
    /// was decided — the user must start over against the new server.
    case identityChanged

    var errorDescription: String? {
        switch self {
        case .versionUnknown:
            String(localized: "Checking the server version…")
        case .unsupported:
            String(localized: "This needs a newer server. Upgrade the server to use it.")
        case .identityChanged:
            String(localized: "The server connection changed. Try again.")
        }
    }
}

// MARK: - Capabilities

/// What the selected server can do, from the version its `/health` reports
/// (plan §3.1). One instance per app, following the selected server:
///
/// - A reading belongs to a `ServerIdentity` (profile + URL + token). When the
///   identity changes, every answer turns `.unknown` at once — nothing carries
///   over while the new `/health` is in flight — and `identityEpoch` bumps, so
///   open confirmations can close themselves (`closesOnServerIdentityChange`).
///   A `/health` answer for an identity that is no longer current is dropped.
/// - Re-read on server select (an identity change), on the event socket's
///   reconnect, and on returning to the foreground. A version change clears
///   the 501 marks.
/// - Below `minimumVersion` every feature is `.unsupported`, and the shell
///   shows the upgrade banner (`ServerVersionNotice`).
@MainActor
@Observable
final class ServerCapabilities {
    /// Oldest server the app supports (plan §2.1).
    static let minimumVersion = SemVer(0, 46, 0)

    enum VersionStatus: Equatable {
        /// No server selected (or its token can't be read).
        case noServer
        /// `/health` is in flight with nothing known for this identity yet.
        case checking
        case known(SemVer, reported: String)
        /// `/health` failed, or answered with a version that doesn't parse.
        case failed(reason: String)
    }

    /// Reads the reported version for an identity (`/health`'s `version`).
    typealias VersionFetcher = @Sendable (ServerIdentity) async throws -> String

    private(set) var identity: ServerIdentity?
    private(set) var status: VersionStatus = .noServer
    /// Bumps on every identity change.
    private(set) var identityEpoch = 0
    /// Routes the current server answered with codeg's own 501.
    private(set) var unsupportedRoutes: Set<String> = []
    /// The connection may have changed under the same identity (the event
    /// socket dropped or reconnected, the app came back to the foreground —
    /// the server may have been restarted as another version at the same
    /// address): until a `/health` read since then confirms the version,
    /// every gated feature reads `.unknown` and `gate()` throws. The last
    /// reported version stays readable for display.
    private(set) var awaitingRecheck = false
    /// Why the re-check failed, while `awaitingRecheck` (writes stay off).
    private(set) var recheckFailure: String?
    /// The model-provider wire shape this server was seen to speak — by a
    /// listed provider, an accepted write, or the 422 refusing the other
    /// shape. Outranks the version when there's no provider to tell it by
    /// (an empty list says nothing and leaves it). Forgotten when the
    /// identity or the version changes.
    private(set) var providerSchema: ProviderSchema?

    @ObservationIgnored private let fetcher: VersionFetcher
    @ObservationIgnored private var generation = 0
    /// The fetch in flight (internal for tests: awaiting it lets its result land).
    @ObservationIgnored private(set) var fetchTask: Task<Void, Never>?

    init(fetcher: VersionFetcher? = nil) {
        self.fetcher = fetcher ?? { identity in
            let client = CodegClient(baseURL: identity.baseURL, token: identity.token)
            return try await withNetworkRetry { try await client.health() }.version
        }
    }

    // MARK: Reading

    var version: SemVer? {
        if case .known(let version, _) = status { return version }
        return nil
    }

    /// The version text exactly as `/health` reported it.
    var reportedVersion: String? {
        if case .known(_, let reported) = status { return reported }
        return nil
    }

    /// The version is known and older than the app supports.
    var isBelowMinimum: Bool {
        guard let version else { return false }
        return version < Self.minimumVersion
    }

    /// Why the version isn't known — or, after a re-check failed, can't be
    /// trusted for writes.
    var failureReason: String? {
        if case .failed(let reason) = status { return reason }
        return awaitingRecheck ? recheckFailure : nil
    }

    /// A `/health` read is (or should be) under way before gated writes can
    /// go out again.
    var isChecking: Bool {
        status == .checking || (awaitingRecheck && recheckFailure == nil)
    }

    /// Whether the server is at least `version`. `.unknown` while the version
    /// is; below the app's minimum, `.unsupported` whatever is asked — nothing
    /// is offered on such a server.
    func atLeast(_ version: SemVer) -> CapabilityState {
        guard let current = self.version, !awaitingRecheck else { return .unknown }
        if current < Self.minimumVersion { return .unsupported }
        return current >= version ? .supported : .unsupported
    }

    /// `atLeast` for a version written out (`"0.46.0"`); an unparseable
    /// argument is a programming error and reads `.unsupported`.
    func atLeast(_ version: String) -> CapabilityState {
        guard let parsed = SemVer(lenient: version) else {
            assertionFailure("Unparseable version gate \(version)")
            return .unsupported
        }
        return atLeast(parsed)
    }

    func state(_ feature: ServerFeature) -> CapabilityState {
        // Codeg's own 501 on one of the feature's routes is definitive,
        // whatever /health says — or while it says nothing.
        if feature.routes.contains(where: unsupportedRoutes.contains) { return .unsupported }
        return atLeast(feature.minimumVersion)
    }

    func isSupported(_ feature: ServerFeature) -> Bool { state(feature) == .supported }

    /// For DISPLAY only: whether the version last known for the current
    /// identity has `feature`. Unlike `state`, it stays true while a re-check
    /// is in flight (every socket reconnect starts one), so a panel being
    /// edited isn't torn down and rebuilt each time; writes still go through
    /// `gate` / `verify(_:for:endpoint:)`, which wait for the re-check.
    func shows(_ feature: ServerFeature) -> Bool {
        if feature.routes.contains(where: unsupportedRoutes.contains) { return false }
        guard let version, version >= Self.minimumVersion else { return false }
        return version >= feature.minimumVersion
    }

    func isUnsupported(route: String) -> Bool { unsupportedRoutes.contains(route) }

    // MARK: Gated writes

    /// The current identity, for a write to carry until it is sent.
    func snapshot() -> CapabilitySnapshot? {
        identity.map { CapabilitySnapshot(identity: $0, epoch: identityEpoch) }
    }

    func isCurrent(_ snapshot: CapabilitySnapshot) -> Bool {
        snapshot.epoch == identityEpoch && snapshot.identity == identity
    }

    /// Throws `.identityChanged` unless `snapshot` is still the current
    /// connection. Call right before sending a gated write.
    func verify(_ snapshot: CapabilitySnapshot) throws {
        guard isCurrent(snapshot) else { throw CapabilityGateError.identityChanged }
    }

    /// Decide a gated write: the snapshot to carry when `feature` is supported,
    /// else why not.
    func gate(_ feature: ServerFeature) throws -> CapabilitySnapshot {
        switch state(feature) {
        case .unknown: throw CapabilityGateError.versionUnknown
        case .unsupported: throw CapabilityGateError.unsupported(feature)
        case .supported:
            guard let snapshot = snapshot() else { throw CapabilityGateError.versionUnknown }
            return snapshot
        }
    }

    // MARK: 501 marks

    /// Record that `route` doesn't exist on the current server — but only when
    /// `error` is codeg's own 501 (`APIError.isNotImplemented`), and only when
    /// the request went out under the current identity. Returns whether it was
    /// recorded. Lasts for this identity in this process, until the version
    /// changes.
    @discardableResult
    func markUnsupported(route: String, after error: Error, sentUnder snapshot: CapabilitySnapshot?) -> Bool {
        guard let api = error as? APIError, api.isNotImplemented else { return false }
        if let snapshot, !isCurrent(snapshot) { return false }
        guard identity != nil else { return false }
        unsupportedRoutes.insert(route)
        return true
    }

    // MARK: Following the selected server

    /// Point at a (possibly different) server. A change empties everything at
    /// once and re-reads `/health`; the same identity again is a no-op.
    func setIdentity(_ next: ServerIdentity?) {
        guard next != identity else { return }
        identity = next
        identityEpoch += 1
        unsupportedRoutes = []
        awaitingRecheck = false
        recheckFailure = nil
        providerSchema = nil
        fetchTask?.cancel()
        fetchTask = nil
        generation += 1
        guard next != nil else {
            status = .noServer
            return
        }
        status = .checking
        fetch()
    }

    /// Re-read `/health` for the current identity (retry, foreground, socket
    /// reconnect or drop). Until the answer lands, gated writes are off
    /// (`awaitingRecheck`): the same address may now be another version — a
    /// rolled-back server would take `preflight` as a real delete. The known
    /// version stays readable for display. Every call issues a fresh read and
    /// supersedes any in flight (only the latest read's answer is accepted):
    /// an answer to a read sent before the change may be the old server's.
    func refresh() {
        guard identity != nil else { return }
        if case .known = status { awaitingRecheck = true }
        recheckFailure = nil
        if case .failed = status { status = .checking }
        fetch()
    }

    /// The event socket to the selected server dropped: the server may come
    /// back as another version. Re-read `/health` now — superseding any read
    /// in flight, the initial one included — so writes stay off until an
    /// answer sent after the drop confirms the version, and come back with
    /// it even if the socket stays down.
    func connectionLost(identity lost: ServerIdentity) {
        // A socket to a server already left says nothing about this one.
        guard lost == identity else { return }
        refresh()
    }

    /// Which reading a request went out under: the identity snapshot and
    /// the version known then. Evidence a response brings (the provider
    /// shape) counts only while both are still current.
    struct ReadingTicket: Equatable, Sendable {
        let snapshot: CapabilitySnapshot
        let version: SemVer?
    }

    /// The current reading, for a request to carry.
    func ticket() -> ReadingTicket? {
        snapshot().map { ReadingTicket(snapshot: $0, version: version) }
    }

    /// A write decided on a screen loaded under `ticket` may go out now:
    /// the selected server is still that identity at that version, the
    /// screen's own client (`endpoint`, when known) talks to it, and every
    /// one of `features` is supported (an unknown version — a re-check in
    /// flight — throws `.versionUnknown`, as `gate` does). Call right before
    /// sending.
    func verify(_ ticket: ReadingTicket, for features: [ServerFeature], endpoint: ServerEndpoint?) throws {
        try verify(ticket.snapshot)
        guard ticket.version == version else { throw CapabilityGateError.identityChanged }
        if let endpoint, endpoint != ServerEndpoint(ticket.snapshot.identity) {
            throw CapabilityGateError.identityChanged
        }
        for feature in features { _ = try gate(feature) }
    }

    /// Record the provider shape the server was seen to speak — by a response
    /// to a request sent under `ticket`. Dropped when the identity or the
    /// version has changed since: it describes another server (or another
    /// version of this one), and a late answer must not teach the current one.
    func learnProviderSchema(_ schema: ProviderSchema, under ticket: ReadingTicket?) {
        guard let ticket, isCurrent(ticket.snapshot), ticket.version == version else { return }
        providerSchema = schema
    }

    private func fetch() {
        guard let identity else { return }
        generation += 1
        let ticket = generation
        let epoch = identityEpoch
        let fetcher = self.fetcher
        fetchTask?.cancel()
        fetchTask = Task { [weak self] in
            let outcome: Result<String, Error>
            do { outcome = .success(try await fetcher(identity)) }
            catch { outcome = .failure(error) }
            guard let self else { return }
            self.apply(outcome, ticket: ticket, epoch: epoch, identity: identity)
        }
    }

    private func apply(_ outcome: Result<String, Error>, ticket: Int, epoch: Int, identity fetched: ServerIdentity) {
        // A late answer for a superseded fetch, or for a server we've left.
        guard ticket == generation, epoch == identityEpoch, fetched == identity else { return }
        fetchTask = nil
        switch outcome {
        case .success(let reported):
            guard let parsed = SemVer(lenient: reported) else {
                status = .failed(reason: String(localized: "The server reported a version Codeg can't read: “\(reported)”."))
                return
            }
            if version != parsed {
                unsupportedRoutes = []
                providerSchema = nil
            }
            status = .known(parsed, reported: reported)
            awaitingRecheck = false
            recheckFailure = nil
        case .failure(let error):
            if error is CancellationError { return }
            let reason = (error as? LocalizedError)?.errorDescription ?? error.localizedDescription
            // A re-read that fails keeps the version already known for display,
            // but writes stay off until one succeeds: whatever answers at this
            // address now may not be the server that version came from.
            if version != nil {
                awaitingRecheck = true
                recheckFailure = reason
                return
            }
            status = .failed(reason: reason)
        }
    }
}
