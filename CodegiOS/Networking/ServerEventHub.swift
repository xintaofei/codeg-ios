import Foundation
import Observation

/// Global firehose channels screens subscribe to (`event_bridge.rs` /
/// `mcp_engine/model.rs` / `skills/model.rs`).
enum ServerChannel {
    static let mcpChanged = "mcp://changed"
    static let skillsChanged = "skills://changed"
    static let taskChanged = "task://changed"
    /// An install / update's progress, by `task_id` (`AgentInstallEvent`).
    static let agentInstall = "app://agent-install"
}

/// What a hub subscriber receives.
enum ServerHubEvent: Equatable, Sendable {
    /// The socket (re)connected. Anything may have changed while it was down
    /// (no firehose replay exists), so subscribers refetch.
    case refresh
    /// A frame on one of the subscribed channels.
    case message(channel: String, payload: JSONValue)
}

/// The selected server's global event socket (plan §3.3): `/ws/events`
/// without any attach, listening to the legacy firehose `{channel, payload}`
/// frames every socket gets (`web/ws.rs`). One per app, following the selected
/// server: RootView keeps `maintain(_:)` running while the app is in the
/// foreground with a server selected, and cancels it in the background or on a
/// server change.
///
/// Screens subscribe by channel with `events(_:)` from a `.task` — so they
/// hear events only while visible — and pair it with `fallbackPoll` for the
/// time the socket is down.
@MainActor
@Observable
final class ServerEventHub {
    enum ConnectionState: Equatable {
        case idle
        case connecting
        case connected
        /// Down; the next attempt is `retryIn` seconds out.
        case waiting(retryIn: TimeInterval)
    }

    /// Reconnect delays after consecutive failures; the last one repeats.
    nonisolated static let backoff: [TimeInterval] = [1, 2, 5, 10, 30]
    /// A connection that stayed up at least this long after `__ready__` was
    /// healthy: the next attempt starts over at the first delay. One that
    /// dropped sooner counts as a failure, so a flapping socket backs off
    /// instead of reconnecting every second — each drop and reconnect
    /// re-reads `/health`, and a re-read superseded every second would never
    /// answer, leaving gated writes off for good.
    nonisolated static let stableAfter: TimeInterval = 10

    /// Reconnect timing (scaled down in tests).
    struct Timing: Sendable {
        var backoff: [TimeInterval]
        var stableAfter: TimeInterval
        static let standard = Timing(backoff: ServerEventHub.backoff, stableAfter: ServerEventHub.stableAfter)
    }

    /// The delay before the next attempt after `failures` failures in a row (≥ 1).
    nonisolated static func backoffDelay(afterFailures failures: Int) -> TimeInterval {
        backoffDelay(afterFailures: failures, in: backoff)
    }

    nonisolated static func backoffDelay(afterFailures failures: Int, in delays: [TimeInterval]) -> TimeInterval {
        delays[min(max(failures, 1), delays.count) - 1]
    }

    /// Consecutive failures after a socket ended: reset by a connection that
    /// stayed up `stableAfter` past `__ready__`, else one more.
    nonisolated static func failures(after previous: Int, upFor: TimeInterval?, stableAfter: TimeInterval) -> Int {
        if let upFor, upFor >= stableAfter { return 1 }
        return previous + 1
    }

    /// Opens the event socket: its frames, and how to close it.
    typealias Connector = @MainActor (ServerIdentity) -> (frames: AsyncStream<EventStream.Frame>, close: @Sendable () -> Void)

    @ObservationIgnored private let timing: Timing
    @ObservationIgnored private let connector: Connector

    init(timing: Timing = .standard, connector: Connector? = nil) {
        self.timing = timing
        self.connector = connector ?? { identity in
            let stream = EventStream(baseURL: identity.baseURL, token: identity.token, deliversChannels: true)
            stream.start()
            return (stream.frames, { stream.close() })
        }
    }

    private(set) var state: ConnectionState = .idle
    var isConnected: Bool { state == .connected }

    /// Called on every successful connect after the first of a `maintain` run
    /// (a reconnect) — the app re-reads the server version then.
    @ObservationIgnored var onReconnect: (@MainActor () -> Void)?
    /// Called when a connected socket to the given server drops (not when a
    /// connect attempt fails).
    @ObservationIgnored var onDisconnect: (@MainActor (ServerIdentity) -> Void)?

    private struct Subscriber {
        let channels: Set<String>
        let continuation: AsyncStream<ServerHubEvent>.Continuation
    }

    @ObservationIgnored private var subscribers: [UUID: Subscriber] = [:]

    /// Live subscriptions (internal for tests).
    var subscriberCount: Int { subscribers.count }

    // MARK: Subscribing

    /// Events on `channels`, plus every `.refresh`, until the consuming task
    /// ends. Bursts beyond a small buffer keep only the newest — a refetch
    /// covers whatever an older one said. A subscriber that reads every frame
    /// (an install's streamed log) asks for a deeper `buffer`.
    func events(_ channels: Set<String>, buffer: Int = 8) -> AsyncStream<ServerHubEvent> {
        let id = UUID()
        let (stream, continuation) = AsyncStream<ServerHubEvent>.makeStream(bufferingPolicy: .bufferingNewest(max(buffer, 1)))
        subscribers[id] = Subscriber(channels: channels, continuation: continuation)
        continuation.onTermination = { [weak self] _ in
            Task { @MainActor in self?.subscribers[id] = nil }
        }
        return stream
    }

    /// Hand an event to its subscribers (internal for tests).
    func dispatch(_ event: ServerHubEvent) {
        for subscriber in subscribers.values {
            switch event {
            case .refresh:
                subscriber.continuation.yield(event)
            case .message(let channel, _):
                if subscriber.channels.contains(channel) { subscriber.continuation.yield(event) }
            }
        }
    }

    // MARK: The socket

    /// Keep a socket open to `identity` until the calling task is cancelled,
    /// reconnecting after 1, 2, 5, 10, then every 30 s. Each successful connect
    /// (the server's `__ready__`) broadcasts `.refresh`.
    func maintain(_ identity: ServerIdentity) async {
        var failures = 0
        var connects = 0
        defer { state = .idle }
        while !Task.isCancelled {
            state = .connecting
            let socket = connector(identity)
            var readyAt: ContinuousClock.Instant?
            for await frame in socket.frames {
                switch frame {
                case .ready:
                    readyAt = .now
                    connects += 1
                    state = .connected
                    if connects > 1 { onReconnect?() }
                    dispatch(.refresh)
                case .channel(let name, let payload):
                    dispatch(.message(channel: name, payload: payload))
                case .snapshot, .replay, .event, .detached, .pong, .closed:
                    // Attach-protocol frames: this socket attaches to nothing.
                    break
                }
            }
            socket.close()
            // A socket that got as far as `__ready__` went down: the server may
            // come back as another version, so gated writes wait for a re-read
            // (`onDisconnect` starts one). Told for every such socket, by
            // whether it got ready rather than by the shared `state`.
            if readyAt != nil { onDisconnect?(identity) }
            if Task.isCancelled { break }
            let upFor = readyAt.map { seconds(ContinuousClock.now - $0) }
            failures = Self.failures(after: failures, upFor: upFor, stableAfter: timing.stableAfter)
            let delay = Self.backoffDelay(afterFailures: failures, in: timing.backoff)
            state = .waiting(retryIn: delay)
            try? await Task.sleep(for: .seconds(delay))
        }
    }

    // MARK: Polling fallback

    /// Run `refetch` every `interval` while the socket is down — plus, when
    /// `connectedInterval` is given, every `connectedInterval` while it is up
    /// (the board's insurance poll). Runs until the calling task is cancelled,
    /// so a screen's `.task` polls only while it is visible.
    func fallbackPoll(
        every interval: Duration = .seconds(30),
        whileConnectedEvery connectedInterval: Duration? = nil,
        _ refetch: @MainActor () async -> Void
    ) async {
        while !Task.isCancelled {
            let wait = isConnected ? (connectedInterval ?? interval) : interval
            try? await Task.sleep(for: wait)
            if Task.isCancelled { return }
            if !isConnected || connectedInterval != nil { await refetch() }
        }
    }
}

private func seconds(_ duration: Duration) -> TimeInterval {
    let (whole, attos) = duration.components
    return TimeInterval(whole) + TimeInterval(attos) / 1e18
}
