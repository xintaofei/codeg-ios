import Foundation
import Testing
@testable import Codeg

/// codeg 0.46's skill fields: `owner` decides what this app may edit and
/// delete; the delete answers with a plan; `create` / `preflight` / `ack` go
/// out only when set.
@Suite struct AgentSkillWireTests {
    private func item(_ fields: String) throws -> AgentSkillItem {
        try CodegJSON.decoder.decode(AgentSkillItem.self, from: Data(#"""
        {"id":"s","name":"S","scope":"global","layout":"skill_directory","path":"/p/s","description":null,\#(fields)}
        """#.utf8))
    }

    @Test func anOldItemFallsBackToReadOnly() throws {
        let writable = try item(#""read_only":false"#)
        #expect(writable.owner == nil && writable.isEditable && writable.isDeletable)
        let builtIn = try item(#""read_only":true"#)
        #expect(!builtIn.isEditable && !builtIn.isDeletable)
    }

    @Test func ownerDecidesEditAndDelete() throws {
        func rules(_ owner: String, readOnly: Bool = false, scope: String = "global", plugin: String = "null") throws -> (Bool, Bool) {
            let i = try CodegJSON.decoder.decode(AgentSkillItem.self, from: Data(#"""
            {"id":"s","name":"S","scope":"\#(scope)","layout":"skill_directory","path":"/p","read_only":\#(readOnly),
             "link_target":null,"owner":"\#(owner)","pack":"experts","codeg_copy":false,"plugin":\#(plugin)}
            """#.utf8))
            return (i.isEditable, i.isDeletable)
        }
        #expect(try rules("agent") == (true, true))
        #expect(try rules("agent", readOnly: true) == (false, false))
        #expect(try rules("linked_elsewhere") == (true, true))
        // Codeg's store owns these: never edited here, the link removed only
        // at project scope. The server doesn't set read_only on them.
        #expect(try rules("custom") == (false, false))
        #expect(try rules("pack") == (false, false))
        #expect(try rules("harness", scope: "project") == (false, true))
        #expect(try rules("harness", plugin: #""superpowers""#) == (false, false))
        #expect(try rules("broken") == (false, false))
        #expect(try rules("from_the_future") == (false, false))
    }

    @Test func newFieldsDecode() throws {
        let i = try item(#""read_only":false,"link_target":"/store/s","owner":"pack","pack":"science","codeg_copy":true,"plugin":null"#)
        #expect(i.linkTarget == "/store/s")
        #expect(i.pack == "science")
        #expect(i.codegCopy)
    }

    @Test func deletePlanDecodes() throws {
        let shared = try CodegJSON.decoder.decode(SkillDeletePlan.self, from: Data(#"""
        {"deleted":false,"path":"/home/u/.agents/skills/s","kind":"folder","shared_with":["codex","custom:foo"],"ack":"a1"}
        """#.utf8))
        #expect(shared.sharedWith == [.codex, .other(wire: "custom:foo")])
        #expect(shared.ack == "a1")
        #expect(!shared.isLink)
        let alone = try CodegJSON.decoder.decode(SkillDeletePlan.self, from: Data(#"""
        {"deleted":true,"path":"/l","kind":"broken_link","shared_with":[]}
        """#.utf8))
        #expect(alone.isLink && alone.ack == nil && alone.deleted)
        #expect(!alone.describesSameDelete(as: shared))
        #expect(shared.describesSameDelete(as: shared))
    }

    @Test func gatedFieldsAreOmittedUnlessSet() throws {
        func json(_ body: some Encodable) throws -> String {
            try JSONValue.decodeRaw(from: CodegJSON.encoder.encode(body)).canonicalString
        }
        let edit = AgentSkillSaveBody(agentType: .claudeCode, scope: .global, skillId: "s", content: "c")
        #expect(try json(edit) == #"{"agentType":"claude_code","content":"c","scope":"global","skillId":"s"}"#)
        var create = edit
        create.create = true
        #expect(try json(create) == #"{"agentType":"claude_code","content":"c","create":true,"scope":"global","skillId":"s"}"#)
        let preflight = AgentSkillDeleteBody(agentType: .codex, scope: .global, skillId: "s", preflight: true)
        #expect(try json(preflight) == #"{"agentType":"codex","preflight":true,"scope":"global","skillId":"s"}"#)
        let confirm = AgentSkillDeleteBody(agentType: .codex, scope: .global, skillId: "s", preflight: false, ack: "a1")
        #expect(try json(confirm) == #"{"ack":"a1","agentType":"codex","preflight":false,"scope":"global","skillId":"s"}"#)
    }

    @Test func idTakenReadsAsTheTakenName() {
        let error = APIError.from(status: 409, body: Data(#"""
        {"code":"already_exists","message":"a skill named 'foo' already exists","i18n_key":"errors.idTaken",
         "i18n_params":{"code":"id_taken","detail":"/home/u/.claude/skills/foo"}}
        """#.utf8))
        #expect(error.reason == ServerErrorText.Reason.idTaken)
        // Locale-independent (the simulator may run in Chinese): names the taken id, never the path.
        let text = ServerErrorText.localized(error)
        #expect(text?.contains("“foo”") == true)
        #expect(text?.contains("/home/u") == false)
    }
}
