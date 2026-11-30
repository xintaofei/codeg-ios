import Foundation

// The Antigravity and DeepSeek panels' own routes (codeg ≥ 0.50.0 / 0.47.0),
// and the vendor-updater upgrade of a `system` agent.

// MARK: - Antigravity browser-free sign-in (`acp/antigravity_login.rs`)

/// `acp_antigravity_login_start`'s answer: the consent link for the user to
/// open anywhere, and the handle `finish` / `cancel` name the attempt by.
/// camelCase on the wire — decoded with `CodegJSON.rawDecoder`.
struct AntigravityLoginStart: Decodable, Equatable, Sendable {
    let handle: String
    let authUrl: String
    /// Where the browser lands after consent (the page that shows the code).
    let redirectUri: String
    let methodId: String
    /// How long the CLI waits for the code (the server ends it then).
    let expiresInSecs: Int

    private enum CodingKeys: String, CodingKey { case handle, authUrl, redirectUri, methodId, expiresInSecs }

    init(handle: String, authUrl: String, redirectUri: String, methodId: String, expiresInSecs: Int) {
        self.handle = handle
        self.authUrl = authUrl
        self.redirectUri = redirectUri
        self.methodId = methodId
        self.expiresInSecs = expiresInSecs
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        handle = try c.decode(String.self, forKey: .handle)
        authUrl = try c.decode(String.self, forKey: .authUrl)
        redirectUri = try c.decodeIfPresent(String.self, forKey: .redirectUri) ?? ""
        methodId = try c.decodeIfPresent(String.self, forKey: .methodId) ?? ""
        expiresInSecs = try c.decodeIfPresent(Int.self, forKey: .expiresInSecs) ?? 300
    }
}

/// `acp_antigravity_login_finish`'s verdict. `retryable` = the same link can
/// take another paste (codeg refused it before the CLI saw it); otherwise the
/// link is spent, signed in or not.
struct AntigravityLoginOutcome: Decodable, Equatable, Sendable {
    let signedIn: Bool
    /// The CLI's own words (already redacted server-side) when it refused.
    let message: String?
    let retryable: Bool

    private enum CodingKeys: String, CodingKey { case signedIn, message, retryable }

    init(signedIn: Bool, message: String?, retryable: Bool) {
        self.signedIn = signedIn
        self.message = message
        self.retryable = retryable
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        signedIn = try c.decodeIfPresent(Bool.self, forKey: .signedIn) ?? false
        message = try c.decodeIfPresent(String.self, forKey: .message)
        retryable = try c.decodeIfPresent(Bool.self, forKey: .retryable) ?? false
    }
}

struct AntigravityLoginStartBody: Encodable, Sendable, Equatable {
    let methodId: String
}

/// The pasted code (or landing address) is a credential: never printed.
struct AntigravityLoginFinishBody: Encodable, Sendable, Equatable, CustomStringConvertible, CustomDebugStringConvertible {
    let handle: String
    let redirect: String

    var description: String { "AntigravityLoginFinishBody(handle: \(handle), redirect: <redacted>)" }
    var debugDescription: String { description }
}

struct AntigravityLoginCancelBody: Encodable, Sendable, Equatable {
    let handle: String
}

/// The sign-in calls, through the panel's server. `CodegClient` in the app; a
/// recorder in tests.
protocol AntigravityLoginBackend: Sendable {
    /// The server this backend talks to (nil = unknown, e.g. a test double).
    var serverEndpoint: ServerEndpoint? { get }
    func antigravityLoginStart(methodId: String) async throws -> AntigravityLoginStart
    func antigravityLoginFinish(handle: String, redirect: String) async throws -> AntigravityLoginOutcome
    func antigravityLoginCancel(handle: String) async throws
    func antigravitySignOut() async throws
}

extension CodegClient: AntigravityLoginBackend {
    /// For the sign-in and sign-out calls, which block on the CLI: `start`
    /// spawns `agy acp --login` and waits for its link, `finish` waits up to
    /// 180 s for the code exchange, sign-out ends the running sessions first
    /// (the desktop allows ≥ 180 s / ≥ 240 s). 250 s without a byte, 300 s in
    /// all — the link's own lifetime.
    static let loginSession: URLSession = {
        let cfg = URLSessionConfiguration.default
        cfg.timeoutIntervalForRequest = 250
        cfg.timeoutIntervalForResource = 300
        cfg.waitsForConnectivity = true
        return URLSession(configuration: cfg)
    }()

    func antigravityLoginStart(methodId: String) async throws -> AntigravityLoginStart {
        let data = try await send("acp_antigravity_login_start", body: AntigravityLoginStartBody(methodId: methodId),
                                  session: Self.loginSession)
        return try Self.decodeRaw(AntigravityLoginStart.self, data)
    }

    func antigravityLoginFinish(handle: String, redirect: String) async throws -> AntigravityLoginOutcome {
        let data = try await send("acp_antigravity_login_finish",
                                  body: AntigravityLoginFinishBody(handle: handle, redirect: redirect),
                                  session: Self.loginSession)
        return try Self.decodeRaw(AntigravityLoginOutcome.self, data)
    }

    func antigravityLoginCancel(handle: String) async throws {
        _ = try await send("acp_antigravity_login_cancel", body: AntigravityLoginCancelBody(handle: handle))
    }

    func antigravitySignOut() async throws {
        _ = try await send("acp_antigravity_sign_out", body: EmptyBody(), session: Self.loginSession)
    }

    static func decodeRaw<T: Decodable>(_ type: T.Type, _ data: Data) throws -> T {
        do { return try CodegJSON.rawDecoder.decode(T.self, from: data) }
        catch { throw APIError.decoding(String(describing: error)) }
    }
}

// MARK: - DeepSeek provider routes (codeg ≥ 0.47.0)

protocol DeepSeekRoutesBackend: Sendable {
    var serverEndpoint: ServerEndpoint? { get }
    func loadDeepSeekProviderRoutes() async throws -> DeepSeekProviderRoutes
    /// nil (or empty) clears the routes.
    func updateDeepSeekProviderRoutes(_ routes: [DeepSeekProviderRoute]?) async throws
    /// The deepseek-acp release the server has now (installed, else pinned),
    /// read fresh for a write.
    func deepSeekAgentVersion() async throws -> String?
}

extension CodegClient: DeepSeekRoutesBackend {
    func loadDeepSeekProviderRoutes() async throws -> DeepSeekProviderRoutes {
        try Self.decodeRaw(DeepSeekProviderRoutes.self, try await send("acp_load_deepseek_provider_routes", body: EmptyBody()))
    }

    func updateDeepSeekProviderRoutes(_ routes: [DeepSeekProviderRoute]?) async throws {
        _ = try await send("acp_update_deepseek_provider_routes", body: UpdateDeepSeekProviderRoutesBody(routes: routes))
    }

    func deepSeekAgentVersion() async throws -> String? {
        try await listAgents().first { $0.agentType == .deepSeek }.flatMap(DeepSeekConfig.agentVersion)
    }
}

// MARK: - System agents (`distribution_type: "system"`)

struct UpdateSystemAgentBody: Encodable, Sendable, Equatable {
    let agentType: AgentType
    let taskId: String
}

extension CodegClient {
    /// For `acp_update_system_agent`, which answers only once the vendor's
    /// updater exits (the server allows it 15 minutes) and streams nothing on
    /// the HTTP response meanwhile — progress goes out on the event socket.
    /// Outlast the server's limit, so the answer is the server's own.
    static let systemUpdateSession: URLSession = {
        let cfg = URLSessionConfiguration.default
        cfg.timeoutIntervalForRequest = 16 * 60
        cfg.timeoutIntervalForResource = 16 * 60
        cfg.waitsForConnectivity = true
        return URLSession(configuration: cfg)
    }()

    /// Run a system agent's own updater (`agy update`, `kiro-cli update …`).
    /// The new version, or nil when it couldn't be read.
    func updateSystemAgent(agentType: AgentType, taskId: String) async throws -> String? {
        let data = try await send("acp_update_system_agent", body: UpdateSystemAgentBody(agentType: agentType, taskId: taskId),
                                  session: Self.systemUpdateSession)
        if Self.isJSONNull(data) { return nil }
        return try Self.decodeRaw(String.self, data)
    }
}
