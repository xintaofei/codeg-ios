import Foundation
import Testing
@testable import Codeg

/// Experts moved to the bulk status snapshot and `experts_apply_links` (the
/// per-expert routes are gone since codeg 0.46).
@Suite struct ExpertsWireTests {
    @Test func nameTakenReadsWhenPresentAndDefaultsFalse() throws {
        let json = #"""
        [{"metadata":{"id":"brainstorm","category":"discovery","sort_order":1,"display_name":{"en":"Brainstorm"},"description":{}},
          "installed_centrally":true,"user_modified":false,"central_path":"/s","name_taken":true},
         {"metadata":{"id":"plan","category":"planning","sort_order":2,"display_name":{},"description":{}},
          "installed_centrally":true,"user_modified":false,"central_path":"/p"}]
        """#
        let list = try CodegJSON.decoder.decode([ExpertListItem].self, from: Data(json.utf8))
        #expect(list.map(\.nameTaken) == [true, false])
    }

    @Test func statusSnapshotKeepsCustomAgentsAndUnknownStates() throws {
        let json = #"""
        [{"expertId":"brainstorm","agentType":"claude_code","state":"linked_to_codeg","linkPath":"/a","expectedTargetPath":"/t","copyMode":false},
         {"expertId":"brainstorm","agentType":"custom:foo","state":"not_linked","linkPath":"/b","expectedTargetPath":"/t","copyMode":false},
         {"expertId":"brainstorm","agentType":"codex","state":"quarantined","linkPath":"/c","expectedTargetPath":"/t","copyMode":true},
         {"expertId":"plan","agentType":"codex","state":"broken","linkPath":"/d","expectedTargetPath":"/t","copyMode":false}]
        """#
        let all = try CodegJSON.decoder.decode([ExpertInstallStatus].self, from: Data(json.utf8))
        let mine = ExpertDetailModel.statuses(all, for: "brainstorm")
        #expect(mine.count == 3)
        #expect(mine[.claudeCode]?.state.isLinked == true)
        #expect(mine[.other(wire: "custom:foo")]?.state == .notLinked)
        #expect(mine[.codex]?.state == .unknown("quarantined"))
        #expect(mine[.codex]?.state.blocksEnabling == true)
        #expect(mine[.codex]?.state.isLinked == false)
    }

    @Test func applyLinksBodyIsExactlyTheOps() throws {
        let body = ExpertApplyLinksBody(ops: [ExpertLinkOp(expertId: "x", agentType: .claudeCode, enable: true)])
        let text = try JSONValue.decodeRaw(from: CodegJSON.encoder.encode(body)).canonicalString
        #expect(text == #"{"ops":[{"agentType":"claude_code","enable":true,"expertId":"x"}]}"#)
    }

    @Test func applyLinksResultsMapToErrors() throws {
        let json = #"""
        [{"expertId":"x","agentType":"claude_code","ok":true,
          "status":{"expertId":"x","agentType":"claude_code","state":"linked_to_codeg","linkPath":"/a","expectedTargetPath":"/t","copyMode":false}},
         {"expertId":"x","agentType":"codex","ok":false,"error":"shared folder","code":"acknowledgement_required"},
         {"expertId":"x","agentType":"gemini","ok":false,"error":"Another write holds the lock","code":"lock_busy"},
         {"expertId":"x","agentType":"cline","ok":false,"error":"could not link: denied"},
         {"expertId":"x","agentType":"grok","ok":false,"error":"boom","code":"io_error"}]
        """#
        let results = try CodegJSON.decoder.decode([ExpertLinkOpResult].self, from: Data(json.utf8))
        #expect(results[0].status?.state == .linkedToCodeg)
        #expect(results.map(ExpertOpError.from) == [
            nil, .acknowledgementRequired, .busy, .raw("could not link: denied"), .raw("boom"),
        ])
    }
}
