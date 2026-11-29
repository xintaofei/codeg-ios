import Foundation
import Testing
@testable import Codeg

/// The page's rules (ports of the desktop's `lib/mcp/*.ts`): grouping by key
/// without merging, each agent's switch, where a definition can go, the
/// basis a write carries, the result headline, masking, and paste.
@Suite struct McpEngineModelTests {
    private let model = McpModel(try! McpFixtures.decodedInventory())

    @Test func groupsByKeyAndKeepsDefinitionsApart() throws {
        #expect(model.servers.map(\.key) == ["1", "codeg-mcp", "docs", "github", "remote"])
        let github = try #require(model.server("github"))
        #expect(github.holderAgentIds == ["claude_code", "codex", "gemini", "future_agent"])
        // Two definitions, each held by two agents; the first seen is A.
        #expect(github.groups.map(\.letter) == ["A", "B"])
        #expect(github.groups[0].holders.map(\.info.id) == ["claude_code", "gemini"])
        #expect(github.groups[1].holders.map(\.info.id) == ["codex", "future_agent"])
        #expect(github.transports == ["stdio"])
        #expect(model.server("codeg-mcp")?.reserved == true)
        #expect(model.server("docs")?.transports == ["http"])
    }

    @Test func mostWidelyHeldDefinitionComesFirst() {
        let a = McpDefinition.stdio(command: "a", args: [], env: [:])
        let b = McpDefinition.stdio(command: "b", args: [], env: [:])
        func agent(_ id: String, _ d: McpDefinition) -> McpAgentInventory {
            McpAgentInventory(agent: McpAppType(rawValue: id), config: McpConfigFile(path: "/\(id)"),
                              entries: [McpEntry(key: "k", definition: d)])
        }
        let model = McpModel(McpInventory(agents: [agent("codex", a), agent("gemini", b), agent("cline", b)]))
        #expect(model.server("k")?.groups.map(\.definition) == [b, a])
    }

    @Test func switches() throws {
        let github = try #require(model.server("github"))
        let docs = try #require(model.server("docs"))
        func action(_ server: McpServer, _ agent: String) -> McpSwitchAction? {
            McpRules.switchOf(McpRules.state(server, model.agent(agent)!, model.rules)).action
        }
        // Claude has an off flag.
        #expect(action(github, "claude_code") == .disable)
        // Codex has none: off removes the entry.
        #expect(action(github, "codex") == .removeToDisable)
        // CodeBuddy's settings.json is unreadable: switching yes, editing no.
        #expect(action(docs, "code_buddy") == .enable)
        // Gemini lacks docs: add, from the one definition it can hold.
        #expect(action(docs, "gemini") == .add(choices: [0]))
        // Kiro's file is unreadable; an unknown agent takes nothing.
        #expect(action(github, "kiro") == nil)
        #expect(action(github, "future_agent") == nil)
        // The reserved name and a duplicate key are read-only.
        #expect(action(try #require(model.server("codeg-mcp")), "claude_code") == nil)
        #expect(action(try #require(model.server("1")), "gemini") == nil)
        // Codex can't hold an http server it lacks? It can (stdio, http) — but
        // CodeBuddy can't add github (its related file blocks edits).
        #expect(action(github, "code_buddy") == nil)
        if case .absent(_, _, let block?) = McpRules.state(github, model.agent("code_buddy")!, model.rules) {
            #expect(block == .agent(.related(path: "/h/.codebuddy/settings.json",
                                             reason: McpIssue(code: "related_file_unreadable", field: "/h/.codebuddy/settings.json"))))
        } else {
            Issue.record("expected a blocked add")
        }
    }

    @Test func addIsBlockedByTransportAndByAKeyThatCantBeNew() throws {
        let remote = try #require(model.server("remote"))
        // Gemini can hold http — but Hermes (stdio, http) too; Codex holds http.
        if case .absent(_, let choices, let block) = McpRules.state(remote, model.agent("codex")!, model.rules) {
            #expect(choices == [0] && block == nil)
        }
        let one = try #require(model.server("1"))
        if case .absent(_, _, let block) = McpRules.state(one, model.agent("codex")!, model.rules) {
            #expect(block == nil)   // "1" matches the new-name rule
        }
        let inventory = McpInventory(agents: [
            McpAgentInventory(agent: .codex, config: McpConfigFile(path: "/c"), transports: ["stdio"],
                              entries: [McpEntry(key: "a.b", definition: .http(url: "https://h", headers: [:]))]),
            McpAgentInventory(agent: .gemini, config: McpConfigFile(path: "/g"), transports: ["stdio"]),
            McpAgentInventory(agent: .cline, config: McpConfigFile(path: "/l"), transports: ["http"]),
        ])
        let m = McpModel(inventory)
        let server = try #require(m.server("a.b"))
        if case .absent(_, _, let block) = McpRules.state(server, m.agent("gemini")!, m.rules) {
            #expect(block == .transport(["http"]))
        }
        if case .absent(_, _, let block) = McpRules.state(server, m.agent("cline")!, m.rules) {
            #expect(block == .key(.invalid))
        }
    }

    @Test func sessionsSkipUndeclaredRemoteServers() throws {
        let info = try #require(model.agent("open_code"))
        let entry = try #require(info.inventory.entries.first)
        #expect(McpRules.isSkippedInSessions(info, entry))
        let claude = try #require(model.agent("claude_code"))
        #expect(!McpRules.isSkippedInSessions(claude, claude.inventory.entries[0]))
    }

    @Test func foldsOnlyEmptyUninstalledAgents() {
        #expect(model.agent("hermes")?.isFolded == true)
        #expect(model.agent("kiro")?.isFolded == false)
    }

    @Test func targets() throws {
        let codex = try #require(model.agent("codex"))
        #expect(McpRules.setTargetBlock(codex, transport: "sse", key: "x", rules: model.rules) == .transport("sse"))
        #expect(McpRules.setTargetBlock(codex, transport: "stdio", key: "github", rules: model.rules) == nil)
        let gemini = try #require(model.agent("gemini"))
        #expect(McpRules.setTargetBlock(gemini, transport: "stdio", key: "1", rules: model.rules)
            == .entry(.duplicate(field: nil)))
        #expect(McpRules.setTargetBlock(codex, transport: "stdio", key: "codeg-mcp", rules: model.rules, newKey: true)
            == .key(.reserved))
        // A new server goes to installed agents that can hold it — not
        // CodeBuddy (blocked), Kiro (unreadable), Hermes (not installed) or
        // the unknown agent.
        #expect(McpRules.defaultCreateTargets(model, transport: "stdio").map(\.rawValue)
            == ["claude_code", "codex", "gemini", "open_code"])
        #expect(McpRules.defaultCreateTargets(model, transport: "sse").map(\.rawValue) == ["claude_code", "gemini"])
    }

    @Test func editableHoldersSkipReadOnlyAndUnknown() {
        #expect(McpRules.editableHolders(model, key: "github").map(\.rawValue) == ["claude_code", "codex", "gemini"])
        #expect(McpRules.editableHolders(model, key: "docs").map(\.rawValue) == ["codex"])
        #expect(McpRules.editableHolders(model, key: "codeg-mcp").isEmpty)
    }

    @Test func basisFromInventoryAndFromAPreflight() throws {
        let ops = McpOps.remove("github", [.codex, .claudeCode]) + [McpOps.enable("github", .codex, false)]
        #expect(McpOps.agents(ops) == [.codex, .claudeCode])
        let plan = McpPlan(ops: ops, inventory: model.inventory)
        #expect(plan.basis == ["codex": "b-codex", "claude_code": "b-claude"])
        // An unreadable file has no basis: left out, for the engine to say.
        #expect(McpOps.basis(model.inventory, [McpAppType(rawValue: "kiro")]).isEmpty)
        let found = McpOps.basis(from: try McpFixtures.result(McpFixtures.preflightReady))
        #expect(found == ["codex": "b-codex-2"])
    }

    @Test func keyRules() {
        let rules = model.rules
        #expect(rules.problem("") == .empty)
        #expect(rules.problem("codeg-mcp") == .reserved)
        #expect(rules.problem("has space") == .invalid)
        #expect(rules.problem(String(repeating: "a", count: 65)) == .invalid)
        #expect(rules.problem("ok_name-2") == nil)
        // A pattern the engine can't compile falls back to the default.
        let odd = McpKeyRules(McpInventory(agents: [], reservedKeys: [], keyPattern: "(["))
        #expect(odd.problem("a.b") == .invalid && odd.reserved == ["codeg-mcp"])
    }

    @Test func secretsAreMasked() {
        #expect(McpSecrets.isSecretEntry("GITHUB_PERSONAL_ACCESS_TOKEN", "x"))
        #expect(McpSecrets.isSecretEntry("Authorization", "Bearer y"))
        #expect(McpSecrets.isSecretEntry("PLAIN", "sk-live-1"))
        #expect(!McpSecrets.isSecretEntry("LOG_LEVEL", "info"))
        let args = ["--api-key", "abc", "--token=xyz", "Bearer zzz", "plain", "ghp_123"]
        #expect(args.indices.map { McpSecrets.maskArg(args, $0) }
            == ["--api-key", "••••••••", "--token=••••••••", "Bearer ••••••••", "plain", "••••••••"])
        #expect(McpSecrets.maskUrl("https://u:pw@r.example/mcp?token=abc&x=1") == "https://u:••••••••@r.example/mcp?token=••••••••&x=1")
        #expect(McpSecrets.maskUrl("https://docs.example/mcp") == "https://docs.example/mcp")
        #expect(McpSecrets.hasSecrets(.http(url: "https://h", headers: ["X-Api-Key": "k"])))
        #expect(!McpSecrets.hasSecrets(.stdio(command: "npx", args: ["-y", "x"], env: ["LOG": "1"])))
    }

    @Test func pasteChoicesIssuesAndOps() throws {
        let snippet = try McpFixtures.snippet(McpFixtures.snippetServers)
        var choices = McpPaste.choices(snippet)
        #expect(choices == [McpPasteChoice(name: "fs", chosen: true), McpPasteChoice(name: "", chosen: true),
                            McpPasteChoice(name: "bad", chosen: false)])
        #expect(McpPaste.issue(snippet, choices, 1, model.rules) == .key(.empty))
        choices[1].name = "fs"
        #expect(McpPaste.issue(snippet, choices, 1, model.rules) == .repeated)
        choices[1].name = "events"
        let targets: [McpAppType] = [.claudeCode, .codex]
        #expect(McpPaste.ready(snippet, choices, targets, model))
        let ops = McpPaste.ops(snippet, choices, targets, model)
        // Codex can't hold SSE: "events" goes to Claude only. Extra is never written.
        #expect(ops.map { "\($0.agent.rawValue):\($0.key)" } == ["claude_code:fs", "codex:fs", "claude_code:events"])
        let skipped = McpPaste.targets(snippet, 1, name: "events", targets, model).skipped
        #expect(skipped.map(\.0) == [.codex] && skipped.first?.1 == .transport("sse"))
        #expect(McpPaste.defaultTargets(model).map(\.rawValue) == ["claude_code", "codex", "gemini", "open_code"])
    }

    @Test func editorDrift() throws {
        let github = try #require(model.server("github"))
        let origin = McpEditorOrigin(server: github, group: github.groups[0])
        #expect(origin.letter == "A")
        #expect(origin.snapshot == ["claude_code": "fp-a", "gemini": "fp-a"])
        #expect(origin.drift(github) == nil)
        #expect(origin.drift(model.server("docs")) == .removed)
        let moved = McpModel(McpInventory(agents: [
            McpAgentInventory(agent: .claudeCode, config: McpConfigFile(path: "/c"),
                              entries: [McpEntry(key: "github", definition: .stdio(command: "other", args: [], env: [:]))]),
        ]))
        #expect(origin.drift(moved.server("github")) == .changed)
    }

    @Test func jsonDraftTransport() {
        #expect(McpJSONDraft.transport(#"{"command":"npx"}"#) == "stdio")
        #expect(McpJSONDraft.transport(#"{"url":"https://h"}"#) == "http")
        #expect(McpJSONDraft.transport(#"{"type":"streamable-http","url":"https://h"}"#) == "http")
        #expect(McpJSONDraft.transport(#"{"type":"sse","url":"https://h"}"#) == "sse")
        #expect(McpJSONDraft.transport("not json") == nil)
    }
}
