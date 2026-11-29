import Foundation
import Testing
@testable import Codeg

/// The socket carries the attach protocol and the legacy global firehose
/// (`web/ws.rs`: `{channel, payload}`, `WebEvent`). Firehose frames parse as
/// `.channel`, but only the event hub's stream passes them on.
@Suite struct EventStreamFrameTests {
    private static let base = URL(string: "http://10.0.0.2:3080")!

    private func frames(_ texts: [String], deliversChannels: Bool) async -> [EventStream.Frame] {
        let stream = EventStream(baseURL: Self.base, token: "t", deliversChannels: deliversChannels)
        for text in texts { stream.ingest(Data(text.utf8)) }
        stream.close()
        var out: [EventStream.Frame] = []
        for await frame in stream.frames { out.append(frame) }
        return out
    }

    @Test func parsesAFirehoseFrameWithItsPayloadKeysVerbatim() {
        let frame = EventStream.parseFrame(Data(#"{"channel":"task://changed","payload":{"kind":"upsert","id":3,"folder_id":7}}"#.utf8))
        guard case .channel(let name, let payload) = frame else {
            Issue.record("expected a channel frame, got \(String(describing: frame))")
            return
        }
        #expect(name == "task://changed")
        #expect(payload["kind"]?.stringValue == "upsert")
        #expect(payload["id"] == .number(3))
        #expect(payload["folder_id"] == .number(7))
        #expect(payload["folderId"] == nil)
    }

    @Test func aNullPayloadIsNull() {
        guard case .channel(_, let payload) = EventStream.parseFrame(Data(#"{"channel":"mcp://changed","payload":null}"#.utf8)) else {
            Issue.record("expected a channel frame")
            return
        }
        #expect(payload == .null)
    }

    @Test func readyAndAttachFramesKeepTheirOwnCases() {
        if case .ready = EventStream.parseFrame(Data(#"{"channel":"__ready__","payload":null}"#.utf8)) {} else {
            Issue.record("__ready__")
        }
        if case .pong = EventStream.parseFrame(Data(#"{"type":"pong"}"#.utf8)) {} else { Issue.record("pong") }
        if case .detached(let reason) = EventStream.parseFrame(Data(#"{"type":"detached","subscription_id":"s","reason":"connection_gone"}"#.utf8)) {
            #expect(reason == "connection_gone")
        } else { Issue.record("detached") }
        #expect(EventStream.parseFrame(Data(#"{"type":"mystery"}"#.utf8)) == nil)
        #expect(EventStream.parseFrame(Data("not json".utf8)) == nil)
        #expect(EventStream.parseFrame(Data(#"{"neither":1}"#.utf8)) == nil)
    }

    @Test func aSessionStreamNeverSeesTheFirehose() async {
        let got = await frames([
            #"{"channel":"__ready__","payload":null}"#,
            #"{"channel":"mcp://changed","payload":{}}"#,
            #"{"channel":"conversation://changed","payload":{"id":1}}"#,
            #"{"type":"pong"}"#,
        ], deliversChannels: false)
        #expect(got.count == 2)
        if case .ready = got.first {} else { Issue.record("ready first") }
        if case .pong = got.last {} else { Issue.record("pong last") }
        let anyChannel = got.contains { frame in
            if case .channel = frame { return true }
            return false
        }
        #expect(!anyChannel)
    }

    @Test func theHubStreamPassesTheFirehoseOn() async {
        let got = await frames([
            #"{"channel":"__ready__","payload":null}"#,
            #"{"channel":"skills://changed","payload":{"agent":"codex"}}"#,
        ], deliversChannels: true)
        #expect(got.count == 2)
        if case .channel(let name, _) = got.last { #expect(name == "skills://changed") } else {
            Issue.record("channel frame")
        }
    }
}
