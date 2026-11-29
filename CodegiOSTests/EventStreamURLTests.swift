import Foundation
import Testing
@testable import Codeg

/// `EventStream.websocketURL(from:)` is shared by the event stream and
/// `TerminalSocket`; it must resolve `ws/events` relative to the configured
/// server URL, the same way REST calls append `api/...`.
struct EventStreamURLTests {
    private func ws(_ base: String) -> String {
        EventStream.websocketURL(from: URL(string: base)!).absoluteString
    }

    @Test func rootServerURLs() {
        #expect(ws("http://host:3080") == "ws://host:3080/ws/events")
        #expect(ws("http://host:3080/") == "ws://host:3080/ws/events")
        #expect(ws("https://example.com") == "wss://example.com/ws/events")
    }

    @Test func pathPrefixedServerURLsKeepTheirBasePath() {
        #expect(ws("https://example.com/codeg") == "wss://example.com/codeg/ws/events")
        #expect(ws("https://example.com/codeg/") == "wss://example.com/codeg/ws/events")
        #expect(ws("http://10.0.0.2:8080/a/b") == "ws://10.0.0.2:8080/a/b/ws/events")
    }

    @Test func queryAndFragmentAreDropped() {
        #expect(ws("https://example.com/codeg?x=1") == "wss://example.com/codeg/ws/events")
        #expect(ws("https://example.com/codeg#frag") == "wss://example.com/codeg/ws/events")
    }

    @Test func upperCaseHTTPSStillUpgradesToTLS() {
        #expect(EventStream.websocketURL(from: URL(string: "HTTPS://example.com/codeg")!).scheme == "wss")
    }

    @Test func matchesProfileNormalization() throws {
        let profile = ServerProfile(name: "p", urlString: "https://example.com/codeg/")
        let base = try #require(profile.baseURL)
        #expect(EventStream.websocketURL(from: base).absoluteString == "wss://example.com/codeg/ws/events")
    }
}
