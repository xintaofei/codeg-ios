import Foundation
import Testing
@testable import Codeg

/// Plan §C.3.1 / §6.1: the engine's snake_case wire, read with the snake
/// decoder — the agents' own spellings in env, headers and `extra` must come
/// through untouched — and the ops written exactly as `model.rs`'s serde reads
/// them.
@Suite struct McpEngineWireTests {
    private static func encode(_ value: some Encodable) throws -> String {
        try JSONValue.decodeRaw(from: CodegJSON.encoder.encode(value)).canonicalString
    }

    @Test func inventoryKeepsTheAgentsOwnSpellings() throws {
        let inventory = try McpFixtures.decodedInventory()
        #expect(inventory.agents.map(\.agent.rawValue)
            == ["claude_code", "codex", "gemini", "code_buddy", "kiro", "open_code", "hermes", "future_agent"])
        #expect(inventory.reservedKeys == ["codeg-mcp"])
        let claude = inventory.agents[0]
        guard case .stdio(let command, let args, let env)? = claude.entries[0].definition else {
            Issue.record("not stdio"); return
        }
        #expect(command == "npx" && args == ["-y", "gh-mcp"])
        #expect(env.keys.sorted() == ["GITHUB_PERSONAL_ACCESS_TOKEN", "LOG_LEVEL"])
        #expect(claude.entries[0].extra.keys.sorted() == ["alwaysAllow", "timeout_ms"])
        #expect(claude.canDisable && claude.codegMcp)
        #expect(claude.config.related.first?.role == "plugin_gate")
        guard case .http(_, let headers)? = inventory.agents[1].entries[1].definition else {
            Issue.record("not http"); return
        }
        #expect(headers.keys.sorted() == ["Accept", "X-Api-Key"])
        // basis: hash, "missing", or null (unreadable).
        #expect(inventory.agents[4].config.basis == nil)
        #expect(inventory.agents[4].config.reason == McpIssue(code: "invalid_json", detail: "line 3"))
        #expect(inventory.agents[6].config.basis == "missing")
        #expect(inventory.agents[6].config.commentsLostOnWrite)
        #expect(inventory.agents[5].sessionCapabilities == McpSessionCapabilities(http: false, sse: false,
                                                                                  recordedAt: "2026-11-29T05:26:21Z"))
        #expect(!inventory.agents[7].agent.isKnown)
    }

    @Test func aDefinitionInAnUnknownShapeIsUndescribedNotFatal() throws {
        let json = #"""
        {"agents":[{"agent":"codex","installed":null,
          "config":{"path":"/p","format":"toml","status":"ok","basis":"b","symlink":false,"comments_lost_on_write":false,"related":[]},
          "writable":true,"transports":["stdio"],"delivery":"agent_file","can_disable":false,"codeg_mcp":true,
          "session_capabilities":null,
          "entries":[{"key":"w","definition":{"type":"websocket","url":"wss://x"},"extra":{},"enabled":true,
                      "fingerprint":"f","read_only":false,"reserved":false,"legacy":false,"problems":[]}]}],
         "reserved_keys":[],"key_pattern":""}
        """#
        let inventory = try CodegJSON.decoder.decode(McpInventory.self, from: Data(json.utf8))
        #expect(inventory.agents[0].installed == nil)
        #expect(inventory.agents[0].entries[0].definition == nil)
        #expect(McpModel(inventory).servers[0].undescribed.count == 1)
    }

    @Test func opsEncodeAsTheEngineReadsThem() throws {
        let set = McpOp(agent: .codex, key: "github",
                        action: .set(.stdio(command: "npx", args: ["-y", "x"], env: ["GITHUB_TOKEN": "t"])))
        #expect(try Self.encode(set)
            == #"{"action":"set","agent":"codex","definition":{"args":["-y","x"],"command":"npx","env":{"GITHUB_TOKEN":"t"},"type":"stdio"},"key":"github"}"#)
        #expect(try Self.encode(McpOp(agent: .codex, key: "github", action: .remove))
            == #"{"action":"remove","agent":"codex","key":"github"}"#)
        #expect(try Self.encode(McpOp(agent: .claudeCode, key: "github", action: .setEnabled(false)))
            == #"{"action":"set_enabled","agent":"claude_code","enabled":false,"key":"github"}"#)
        #expect(try Self.encode(McpOp(agent: .gemini, key: "old", action: .rename(newKey: "new")))
            == #"{"action":"rename","agent":"gemini","key":"old","new_key":"new"}"#)
        // Empty args / env / headers are left off, as the server writes them.
        #expect(try Self.encode(McpDefinition.http(url: "https://h", headers: [:])) == #"{"type":"http","url":"https://h"}"#)
        #expect(try Self.encode(McpDefinition.stdio(command: "c", args: [], env: [:])) == #"{"command":"c","type":"stdio"}"#)
    }

    @Test func applyBodyCarriesBasisByAgentWireId() throws {
        let body = McpApplyBody(basis: ["deepseek": "h1", "minimax_code": "missing"],
                                ops: [McpOp(agent: .deepSeek, key: "k", action: .remove)], preflight: true)
        #expect(try Self.encode(body)
            == #"{"basis":{"deepseek":"h1","minimax_code":"missing"},"ops":[{"action":"remove","agent":"deepseek","key":"k"}],"preflight":true}"#)
    }

    @Test func resultsDecodeEveryOutcome() throws {
        let ready = try McpFixtures.result(McpFixtures.preflightReady)
        #expect(McpHeadline(ready) == .ready && !ready.isSaved)
        #expect(ready.agents[0].writes == [McpFileWrite(path: "/h/.codex/config.toml", role: "servers", creates: false)])
        let applied = try McpFixtures.result(McpFixtures.applied)
        #expect(applied.isSaved && McpHeadline(applied) == .saved)
        #expect(applied.agents[0].backupPaths == ["/h/.codeg/mcp-backups/config.toml.1"])
        let changed = try McpFixtures.result(McpFixtures.changedElsewhere)
        #expect(McpHeadline(changed) == .changedElsewhere && !changed.isSaved)
        #expect(McpHeadline(try McpFixtures.result(McpFixtures.busy)) == .busy)
        let invalid = try McpFixtures.result(McpFixtures.invalidBasisRequired)
        #expect(McpHeadline(invalid) == .invalid)
        #expect(invalid.agents[0].issues == [McpOpIssue(code: "basis_required", opIndex: 0, key: "github")])
    }

    /// §6.1: the write is all-or-nothing in its checks only; a part-way
    /// failure can leave a file changed, and the result says where the copy
    /// from before is.
    @Test func writeFailedShowsWhatWasLeftAndTheBackups() throws {
        let result = try McpFixtures.result(McpFixtures.writeFailed)
        #expect(McpHeadline(result) == .writeFailed && !result.isSaved)
        #expect(result.agents.map(\.status) == ["restored", "restore_skipped", "restore_failed"])
        #expect(result.agents.map(\.changedFile) == [false, true, true])
        #expect(result.agents[1].backupPaths == ["/h/.codeg/mcp-backups/config.toml.7"])
        #expect(result.agents[2].backupPaths == ["/h/.codeg/mcp-backups/settings.json.3"])
        #expect(result.agents[2].warnings == [McpOpIssue(code: "yaml_comments_lost")])
        // Each has its own words — never the "unknown" fallback.
        for status in result.agents.map(\.status) {
            #expect(McpText.status(status) != McpText.status("not-a-status"))
        }
        #expect(McpText.issue(result.agents[1].issues[0], .op).contains("/h/.codex/config.toml"))
    }

    @Test func anUnknownOutcomeIsNeverSuccess() throws {
        let result = try McpFixtures.result(#"{"outcome":"partially_applied","ok":true,"agents":[]}"#)
        #expect(McpHeadline(result) == .unknown)
        #expect(!result.isSaved)
        #expect(McpHeadline(try McpFixtures.result(#"{"outcome":"applied","ok":false,"agents":[]}"#)) == .unknown)
    }

    @Test func snippetsDecode() throws {
        let servers = try McpFixtures.snippet(McpFixtures.snippetServers)
        #expect(servers.format == "json_servers")
        #expect(servers.servers.map(\.key) == ["fs", nil, "bad"])
        #expect(servers.servers[0].extra.keys.sorted() == ["alwaysAllow"])
        guard case .stdio(_, _, let env)? = servers.servers[0].definition else { Issue.record("not stdio"); return }
        #expect(env == ["ROOT_DIR": "/tmp"])
        #expect(servers.servers[2].definition == nil)
        let toml = try McpFixtures.snippet(McpFixtures.snippetToml)
        #expect(McpJSONDraft.reading(toml) == .definition(.stdio(command: "uvx", args: ["srv"], env: [:]), problems: []))
        let unknown = try McpFixtures.snippet(McpFixtures.snippetUnknown)
        #expect(McpJSONDraft.reading(unknown) == .problems([McpIssue(code: "snippet_unrecognized")]))
        #expect(McpJSONDraft.reading(servers) == .several)
        #expect(try Self.encode(McpParseSnippetBody(text: "{}")) == #"{"text":"{}"}"#)
    }

    @Test func everyServerAgentIdHasAName() {
        for id in McpAppType.known {
            let app = McpAppType(rawValue: id)
            #expect(app.displayName != id || id == "pi")
            #expect(app.agentType != nil)
        }
    }

    /// Review #3: `headers` given as a list is read as no headers, with
    /// `invalid_headers` — the reading carries the problem so the editor
    /// stops before preflight, and a pasted entry like it starts unticked.
    @Test func aDefinitionReadWithProblemsSaysSo() throws {
        let snippet = try McpFixtures.snippet(#"""
        {"format":"json_server","servers":[{"key":null,"definition":{"type":"http","url":"https://h"},
          "extra":{},"problems":[{"code":"invalid_headers","field":"headers"}]}],"problems":[]}
        """#)
        #expect(McpJSONDraft.reading(snippet)
            == .definition(.http(url: "https://h", headers: [:]), problems: [McpIssue(code: "invalid_headers", field: "headers")]))
        #expect(McpPaste.choices(snippet) == [McpPasteChoice(name: "", chosen: false)])
    }

    /// Review #4: an issue's detail never shows a parser's source excerpt or
    /// a credential; the message, position and paths stay.
    @Test func detailsAreScrubbed() {
        let toml = """
        TOML parse error at line 3, column 9
          |
        3 | token = "ghp_abcdef"
          |         ^
        invalid string in /h/.codex/config.toml
        """
        #expect(McpText.safeDetail(toml) == "TOML parse error at line 3, column 9\ninvalid string in /h/.codex/config.toml")
        #expect(McpText.safeDetail("request failed: Authorization: Bearer abc.def") == "request failed: Authorization: ••••••••")
        #expect(McpText.safeDetail("sent Bearer abc to the gateway") == "sent Bearer •••••••• to the gateway")
        #expect(McpText.safeDetail("api_key = \"s3cret\" rejected") == "api_key = •••••••• rejected")
        #expect(McpText.safeDetail("value sk-live-123 refused") == "value •••••••• refused")
        #expect(McpText.safeDetail("EACCES: /h/.gemini/settings.json") == "EACCES: /h/.gemini/settings.json")
        #expect(McpText.safeDetail("  |\n  ^^^ ") == nil)
    }

    /// "Use it as read" covers only the exact input and reading shown.
    @Test func acceptanceIsBoundToWhatWasShown() {
        let def = McpDefinition.http(url: "https://h", headers: [:])
        let issues = [McpIssue(code: "invalid_headers", field: "headers")]
        let accepted = McpJSONDraft.Acceptance(text: "{a}", definition: def, issues: issues)
        #expect(accepted.covers(text: "{a}", definition: def, issues: issues))
        #expect(!accepted.covers(text: "{a} ", definition: def, issues: issues))
        #expect(!accepted.covers(text: "{a}", definition: .http(url: "https://other", headers: [:]), issues: issues))
        #expect(!accepted.covers(text: "{a}", definition: def, issues: issues + [McpIssue(code: "invalid_env")]))
    }

    /// A value the server echoes from the file (an unsupported type) is never
    /// shown: it could be anything, a URL with credentials included.
    @Test func echoedValuesStayOut() {
        let leaky = McpIssue(code: "unsupported_type", field: "type", detail: "https://user:pa55@host/x")
        #expect(!McpText.issue(leaky, .entry).contains("pa55"))
        #expect(McpText.issue(McpIssue(code: "unsupported_type", detail: "websocket"), .entry).contains("websocket"))
        #expect(McpText.issue(McpIssue(code: "unsupported_transport", detail: "https://u:p@h"), .entry).contains("?"))
        #expect(!McpText.issue(McpIssue(code: "transport_unsupported", detail: "x=secret"), .op).contains("secret"))
        #expect(McpText.shownDetail(code: "unsupported_type", leaky.detail) == nil)
        #expect(McpText.shownDetail(code: "rejected_by_agent", "streamable") == nil)
        #expect(McpText.shownDetail(code: "invalid_toml", "TOML parse error at line 1, column 2\n1 | token = \"x\"\n  | ^")
            == "line 1, column 2")
    }

    /// Round 2 #3: messages are fixed per code; values echoed from the file
    /// appear only from allowlists, and details only as line / column / paths.
    @Test func fixedMessagesAndStructuredDetails() {
        let url = "https://user:pa55@host/x"
        for issue in [McpIssue(code: "duplicate_key", detail: url),
                      McpIssue(code: "duplicate_key", field: "env.\(url)"),
                      McpIssue(code: "container_invalid", detail: url),
                      McpIssue(code: "key_exists", detail: url),
                      McpIssue(code: "fields_dropped", detail: "args, \(url)"),
                      McpIssue(code: "invalid_enabled_flag", field: url),
                      McpIssue(code: "unsupported_type", detail: "ghp1x")] {
            for context in [McpText.Context.file, .related, .entry, .op] {
                let text = McpText.issue(issue, context)
                #expect(!text.contains("pa55") && !text.contains("ghp1x"), "\(issue.code): \(text)")
            }
        }
        #expect(McpText.issue(McpIssue(code: "container_invalid", detail: "mcpServers"), .file).contains("mcpServers"))
        #expect(McpText.issue(McpIssue(code: "unsupported_type", detail: "streamableHttp"), .entry).contains("streamableHttp"))
        let parser = "TOML parse error at line 2, column 1\n2 | [mcp_servers.\"https://u:p@h\"]\nduplicate key `https://u:p@h` in /h/.codex/config.toml"
        let shown = McpText.shownDetail(code: "invalid_toml", parser)
        #expect(shown?.contains("/h/.codex/config.toml") == true)
        #expect(shown?.contains("u:p") == false)
        #expect(shown?.contains("2") == true)
        #expect(McpText.shownDetail(code: "invalid_json", "expected value") == nil)
    }
}
