import Foundation
import Observation

/// Antigravity's browser-free sign-in and sign-out (codeg ≥ 0.50.0,
/// `acp/antigravity_login.rs`), for the panel.
///
/// `start` spawns `agy acp --login` on the server and returns the Google
/// consent link; the user opens it anywhere, approves, and pastes back the
/// authorization code (or the address the browser lands on); `finish` hands
/// it to the waiting CLI. The server keeps one pending sign-in at a time and
/// ends it after `expiresInSecs` (300 s).
///
/// Each attempt belongs to the server it started on: it is started under a
/// gated snapshot of the selected server (and only through a backend that
/// talks to it); an answer that lands after the attempt was abandoned — the
/// method changed, the panel went away, the server identity changed — is
/// dropped, and a link that arrives that late is cancelled on the server
/// rather than left waiting. The pasted code is never logged.
@MainActor
@Observable
final class AntigravityLoginModel {
    /// A sign-in that produced a link and is waiting for the code.
    struct Pending: Equatable {
        let start: AntigravityLoginStart
        /// When the server stops waiting.
        let expiresAt: Date
        /// The server it was started on.
        let snapshot: CapabilitySnapshot?
    }

    private(set) var pending: Pending?
    /// The code / landing address being typed.
    var redirect = ""
    private(set) var outcome: AntigravityLoginOutcome?
    /// A start / finish is in flight.
    private(set) var busy = false
    /// A code is with the server: the link's deadline no longer applies —
    /// the server took the attempt and exchanges the code to its verdict.
    private(set) var finishing = false
    /// Why the last start didn't produce a link.
    private(set) var startError: String?

    private(set) var signingOut = false
    /// How the last sign-out went (nil = none yet / dismissed).
    private(set) var signOutResult: Result<Void, SignOutError>?
    struct SignOutError: Error, Equatable { let message: String }

    @ObservationIgnored private let backend: AntigravityLoginBackend?
    @ObservationIgnored var capabilities: ServerCapabilities?
    @ObservationIgnored private let now: () -> Date
    /// Bumps whenever the current attempt is given up, so an answer to an
    /// older one is recognized as late.
    @ObservationIgnored private var attempt = 0

    init(backend: AntigravityLoginBackend?, capabilities: ServerCapabilities?, now: @escaping () -> Date = Date.init) {
        self.backend = backend
        self.capabilities = capabilities
        self.now = now
    }

    /// Seconds left on the pending link (0 once expired).
    func secondsLeft(at date: Date? = nil) -> Int {
        guard let pending else { return 0 }
        return max(0, Int((pending.expiresAt.timeIntervalSince(date ?? now())).rounded(.up)))
    }

    /// The selected server's gated snapshot for a sign-in call — nil (with
    /// the reason) when the version isn't confirmed, the server is too old,
    /// or this backend talks to another server.
    private func gate() -> Result<CapabilitySnapshot?, Error> {
        guard let capabilities else { return .success(nil) }
        do {
            let snapshot = try capabilities.gate(.antigravityPanel)
            if let endpoint = backend?.serverEndpoint, endpoint != ServerEndpoint(snapshot.identity) {
                throw CapabilityGateError.identityChanged
            }
            return .success(snapshot)
        } catch {
            return .failure(error)
        }
    }

    private func stillCurrent(_ snapshot: CapabilitySnapshot?) -> Bool {
        guard let snapshot, let capabilities else { return true }
        return capabilities.isCurrent(snapshot)
    }

    // MARK: Sign-in

    /// Ask the server for a consent link for `method` (only `oauth-personal`
    /// has one). Replaces any link already shown.
    func start(method: AntigravityAuthMethod) async {
        guard let backend, !busy, method.supportsHeadlessSignIn else { return }
        let snapshot: CapabilitySnapshot?
        switch gate() {
        case .success(let s): snapshot = s
        case .failure(let error):
            startError = error.localizedDescription
            return
        }
        // A link already on screen is given up first (the server would kill
        // its CLI anyway when the new one starts).
        abandon()
        attempt += 1
        let mine = attempt
        busy = true
        startError = nil
        outcome = nil
        redirect = ""
        defer { if attempt == mine { busy = false } }
        do {
            let started = try await backend.antigravityLoginStart(methodId: method.rawValue)
            guard attempt == mine, stillCurrent(snapshot) else {
                // Given up while the CLI was starting: end the child now
                // instead of leaving it waiting on stdin.
                try? await backend.antigravityLoginCancel(handle: started.handle)
                return
            }
            pending = Pending(start: started, expiresAt: now().addingTimeInterval(TimeInterval(max(started.expiresInSecs, 0))),
                              snapshot: snapshot)
        } catch {
            guard attempt == mine, stillCurrent(snapshot) else { return }
            startError = error.localizedDescription
        }
    }

    /// Hand the pasted code to the waiting CLI. A verdict that isn't
    /// `retryable` spends the link (the CLI consumed the code and exited); a
    /// call that failed outright keeps it — nothing is known, and a retry
    /// either works or the server says in words that nothing is waiting.
    func finish() async {
        guard let backend, let pending, !busy else { return }
        let code = redirect.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !code.isEmpty else { return }
        guard stillCurrent(pending.snapshot) else {
            abandon()
            return
        }
        let mine = attempt
        busy = true
        finishing = true
        defer {
            if attempt == mine {
                busy = false
                finishing = false
            }
        }
        do {
            let result = try await backend.antigravityLoginFinish(handle: pending.start.handle, redirect: code)
            guard attempt == mine, stillCurrent(pending.snapshot) else { return }
            outcome = result
            if !result.retryable {
                self.pending = nil
                redirect = ""
            }
        } catch {
            guard attempt == mine, stillCurrent(pending.snapshot) else { return }
            outcome = AntigravityLoginOutcome(signedIn: false, message: error.localizedDescription, retryable: true)
        }
    }

    /// The user gave up: tell the server, clear the form.
    func cancel() async {
        guard let handle = pending?.start.handle else { return }
        attempt += 1
        finishing = false
        pending = nil
        redirect = ""
        outcome = nil
        busy = false
        try? await backend?.antigravityLoginCancel(handle: handle)
    }

    /// Give up the current attempt without waiting — the method changed, the
    /// panel is going away, or the server identity changed: a pending link
    /// is cancelled on the server it came from (best effort; it expires on
    /// its own anyway), and any answer still in flight will be dropped.
    func abandon() {
        attempt += 1
        busy = false
        finishing = false
        redirect = ""
        outcome = nil
        guard let handle = pending?.start.handle else { return }
        pending = nil
        if let backend {
            Task { try? await backend.antigravityLoginCancel(handle: handle) }
        }
    }

    /// The link ran out while waiting for a code: back to the start (the
    /// server has ended it). Not while a code is being exchanged — one sent
    /// in time gets its verdict, however long the exchange takes.
    @discardableResult
    func expireIfNeeded() -> Bool {
        guard let pending, !finishing, now() >= pending.expiresAt else { return false }
        abandon()
        startError = String(localized: "The sign-in link expired. Get a new link.")
        return true
    }

    func dismissOutcome() { outcome = nil }

    // MARK: Sign-out

    /// Discard the account Antigravity is signed in as. The server ends the
    /// running Antigravity sessions first (the confirmation says so).
    func signOut() async {
        guard let backend, !signingOut else { return }
        let snapshot: CapabilitySnapshot?
        switch gate() {
        case .success(let s): snapshot = s
        case .failure(let error):
            signOutResult = .failure(SignOutError(message: error.localizedDescription))
            return
        }
        signingOut = true
        signOutResult = nil
        defer { signingOut = false }
        do {
            try await backend.antigravitySignOut()
            guard stillCurrent(snapshot) else { return }
            signOutResult = .success(())
        } catch {
            guard stillCurrent(snapshot) else { return }
            signOutResult = .failure(SignOutError(message: error.localizedDescription))
        }
    }

    func dismissSignOutResult() { signOutResult = nil }
}
