import Foundation
import Testing
@testable import Codeg

@MainActor
@Suite struct ServerEventHubTests {
    @Test func backsOffOneTwoFiveTenThenThirty() {
        let delays = (1...7).map(ServerEventHub.backoffDelay(afterFailures:))
        #expect(delays == [1, 2, 5, 10, 30, 30, 30])
    }

    @Test func subscribersGetTheirChannelsAndEveryRefresh() async {
        let hub = ServerEventHub()
        let mcp = hub.events([ServerChannel.mcpChanged])
        let both = hub.events([ServerChannel.mcpChanged, ServerChannel.skillsChanged])
        #expect(hub.subscriberCount == 2)

        hub.dispatch(.message(channel: ServerChannel.skillsChanged, payload: .null))
        hub.dispatch(.message(channel: ServerChannel.mcpChanged, payload: .object([:])))
        hub.dispatch(.message(channel: "conversation://changed", payload: .null))
        hub.dispatch(.refresh)

        var mcpEvents = mcp.makeAsyncIterator()
        #expect(await mcpEvents.next() == .message(channel: ServerChannel.mcpChanged, payload: .object([:])))
        #expect(await mcpEvents.next() == .refresh)

        var bothEvents = both.makeAsyncIterator()
        #expect(await bothEvents.next() == .message(channel: ServerChannel.skillsChanged, payload: .null))
        #expect(await bothEvents.next() == .message(channel: ServerChannel.mcpChanged, payload: .object([:])))
        #expect(await bothEvents.next() == .refresh)
    }

    @Test func aSubscriptionEndsWithItsTask() async {
        let hub = ServerEventHub()
        let listener = Task { @MainActor in
            for await _ in hub.events([ServerChannel.skillsChanged]) {}
        }
        await until { hub.subscriberCount == 1 }
        listener.cancel()
        await until { hub.subscriberCount == 0 }
        #expect(hub.subscriberCount == 0)
    }

    /// Yield until `condition` holds (bounded, so a bug fails instead of hanging).
    private func until(_ condition: () -> Bool) async {
        var tries = 0
        while !condition(), tries < 1000 {
            tries += 1
            try? await Task.sleep(for: .milliseconds(2))
        }
    }
}
