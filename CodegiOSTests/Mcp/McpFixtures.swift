import Foundation
@testable import Codeg

/// MCP engine responses as codeg 0.50.1 writes them (`mcp_engine/model.rs`,
/// all snake_case; `extra` / env / headers verbatim).
enum McpFixtures {
    static let inventory = #"""
    {"agents":[
      {"agent":"claude_code","installed":true,
       "config":{"path":"/h/.claude.json","format":"json","status":"ok","basis":"b-claude","symlink":false,
                 "comments_lost_on_write":false,
                 "related":[{"role":"plugin_gate","path":"/h/.claude/settings.json"}]},
       "writable":true,"transports":["stdio","http","sse"],"delivery":"agent_file","can_disable":true,"codeg_mcp":true,
       "session_capabilities":null,
       "entries":[
         {"key":"github","definition":{"type":"stdio","command":"npx","args":["-y","gh-mcp"],
                                       "env":{"GITHUB_PERSONAL_ACCESS_TOKEN":"ghp_secret","LOG_LEVEL":"info"}},
          "extra":{"alwaysAllow":["search"],"timeout_ms":3000},"enabled":true,"fingerprint":"fp-a",
          "read_only":false,"reserved":false,"legacy":false,"problems":[]},
         {"key":"codeg-mcp","definition":{"type":"stdio","command":"codeg-mcp"},"extra":{},"enabled":true,
          "fingerprint":"fp-r","read_only":true,"reserved":true,"legacy":false,"problems":[{"code":"reserved_key"}]}
       ]},
      {"agent":"codex","installed":true,
       "config":{"path":"/h/.codex/config.toml","format":"toml","status":"ok","basis":"b-codex","symlink":false,
                 "comments_lost_on_write":false,"related":[]},
       "writable":true,"transports":["stdio","http"],"delivery":"agent_file","can_disable":false,"codeg_mcp":true,
       "session_capabilities":null,
       "entries":[
         {"key":"github","definition":{"type":"stdio","command":"npx","args":["-y","gh-mcp@2"]},"extra":{},
          "enabled":true,"fingerprint":"fp-b","read_only":false,"reserved":false,"legacy":false,"problems":[]},
         {"key":"docs","definition":{"type":"http","url":"https://docs.example/mcp","headers":{"X-Api-Key":"k-1","Accept":"*/*"}},
          "extra":{},"enabled":true,"fingerprint":"fp-d","read_only":false,"reserved":false,"legacy":false,"problems":[]}
       ]},
      {"agent":"gemini","installed":true,
       "config":{"path":"/h/.gemini/settings.json","format":"json","status":"ok","basis":"b-gemini","symlink":false,
                 "comments_lost_on_write":false,"related":[]},
       "writable":true,"transports":["stdio","http","sse"],"delivery":"agent_file","can_disable":false,"codeg_mcp":true,
       "session_capabilities":null,
       "entries":[
         {"key":"github","definition":{"type":"stdio","command":"npx","args":["-y","gh-mcp"],
                                       "env":{"GITHUB_PERSONAL_ACCESS_TOKEN":"ghp_secret","LOG_LEVEL":"info"}},
          "extra":{},"enabled":true,"fingerprint":"fp-a","read_only":false,"reserved":false,"legacy":false,"problems":[]},
         {"key":"1","definition":{"type":"stdio","command":"one"},"extra":{},"enabled":true,"fingerprint":"fp-1",
          "read_only":true,"reserved":false,"legacy":false,"problems":[{"code":"duplicate_key"}]}
       ]},
      {"agent":"code_buddy","installed":true,
       "config":{"path":"/h/.codebuddy.json","format":"json","status":"ok","basis":"b-cb","symlink":false,
                 "comments_lost_on_write":false,
                 "related":[{"role":"plugin_gate","path":"/h/.codebuddy/settings.json",
                             "reason":{"code":"related_file_unreadable","field":"/h/.codebuddy/settings.json"}}]},
       "writable":true,"transports":["stdio","http","sse"],"delivery":"agent_file","can_disable":true,"codeg_mcp":false,
       "session_capabilities":null,
       "entries":[{"key":"docs","definition":{"type":"http","url":"https://docs.example/mcp","headers":{"X-Api-Key":"k-1","Accept":"*/*"}},
                   "extra":{},"enabled":false,"fingerprint":"fp-d","read_only":false,"reserved":false,"legacy":false,"problems":[]}]},
      {"agent":"kiro","installed":true,
       "config":{"path":"/h/.kiro/settings/mcp.json","format":"json","status":"unreadable",
                 "reason":{"code":"invalid_json","detail":"line 3"},"basis":null,"symlink":false,
                 "comments_lost_on_write":false,"related":[]},
       "writable":false,"transports":["stdio","http"],"delivery":"agent_file","can_disable":true,"codeg_mcp":true,
       "session_capabilities":null,"entries":[]},
      {"agent":"open_code","installed":true,
       "config":{"path":"/h/.config/opencode/opencode.json","format":"jsonc","status":"ok","basis":"b-oc","symlink":false,
                 "comments_lost_on_write":false,"related":[]},
       "writable":true,"transports":["stdio","http"],"delivery":"codeg_session","can_disable":true,"codeg_mcp":true,
       "session_capabilities":{"http":false,"sse":false,"recorded_at":"2026-11-29T05:26:21Z"},
       "entries":[{"key":"remote","definition":{"type":"http","url":"https://u:pw@r.example/mcp?token=abc&x=1"},
                   "extra":{},"enabled":true,"fingerprint":"fp-x","read_only":false,"reserved":false,"legacy":false,"problems":[]}]},
      {"agent":"hermes","installed":false,
       "config":{"path":"/h/.hermes/config.yaml","format":"yaml","status":"missing","basis":"missing","symlink":false,
                 "comments_lost_on_write":true,"related":[]},
       "writable":true,"transports":["stdio","http"],"delivery":"agent_file","can_disable":true,"codeg_mcp":true,
       "session_capabilities":null,"entries":[]},
      {"agent":"future_agent","installed":true,
       "config":{"path":"/h/.future.json","format":"json","status":"ok","basis":"b-f","symlink":false,
                 "comments_lost_on_write":false,"related":[]},
       "writable":true,"transports":["stdio"],"delivery":"agent_file","can_disable":true,"codeg_mcp":true,
       "session_capabilities":null,
       "entries":[{"key":"github","definition":{"type":"stdio","command":"npx","args":["-y","gh-mcp@2"]},"extra":{},
                   "enabled":true,"fingerprint":"fp-b","read_only":false,"reserved":false,"legacy":false,"problems":[]}]}
    ],
    "reserved_keys":["codeg-mcp"],"key_pattern":"^[A-Za-z0-9_-]{1,64}$"}
    """#

    static func decodedInventory() throws -> McpInventory {
        try CodegJSON.decoder.decode(McpInventory.self, from: Data(inventory.utf8))
    }

    static func result(_ json: String) throws -> McpApplyResult {
        try CodegJSON.decoder.decode(McpApplyResult.self, from: Data(json.utf8))
    }

    static let preflightReady = #"""
    {"outcome":"preflight","ok":true,"agents":[
      {"agent":"codex","path":"/h/.codex/config.toml","status":"ready","basis":"b-codex-2","issues":[],"warnings":[],
       "ops":[{"index":0,"key":"github","effect":"updated"}],
       "writes":[{"path":"/h/.codex/config.toml","role":"servers","creates":false}],"backup_paths":[]}]}
    """#

    static let applied = #"""
    {"outcome":"applied","ok":true,"agents":[
      {"agent":"codex","path":"/h/.codex/config.toml","status":"written","basis":"b-codex-3","issues":[],"warnings":[],
       "ops":[{"index":0,"key":"github","effect":"updated"}],
       "writes":[{"path":"/h/.codex/config.toml","role":"servers","creates":false}],
       "backup_paths":["/h/.codeg/mcp-backups/config.toml.1"]}]}
    """#

    static let changedElsewhere = #"""
    {"outcome":"changed_elsewhere","ok":false,"agents":[
      {"agent":"codex","path":"/h/.codex/config.toml","status":"changed_elsewhere","basis":"b-codex-9",
       "issues":[{"code":"basis_mismatch"}],"warnings":[],"ops":[],"writes":[],"backup_paths":[]}]}
    """#

    static let busy = #"""
    {"outcome":"busy","ok":false,"agents":[
      {"agent":"codex","path":"/h/.codex/config.toml","status":"not_written","basis":"b-codex",
       "issues":[{"code":"lock_busy"}],"warnings":[],"ops":[],"writes":[],"backup_paths":[]}]}
    """#

    static let invalidBasisRequired = #"""
    {"outcome":"invalid","ok":false,"agents":[
      {"agent":"codex","path":"/h/.codex/config.toml","status":"invalid","basis":null,
       "issues":[{"code":"basis_required","op_index":0,"key":"github"}],"warnings":[],"ops":[],"writes":[],"backup_paths":[]}]}
    """#

    /// A save that failed part-way: Claude was written and undone, Codex was
    /// written then changed by another program (left as it is), Gemini's
    /// undo failed; the YAML comment warning rides along.
    static let writeFailed = #"""
    {"outcome":"write_failed","ok":false,"agents":[
      {"agent":"claude_code","path":"/h/.claude.json","status":"restored","basis":"b-claude","issues":[],"warnings":[],
       "ops":[{"index":0,"key":"github","effect":"updated"}],"writes":[{"path":"/h/.claude.json","role":"servers","creates":false}],
       "backup_paths":["/h/.codeg/mcp-backups/.claude.json.1"]},
      {"agent":"codex","path":"/h/.codex/config.toml","status":"restore_skipped","basis":"b-codex-x",
       "issues":[{"code":"changed_after_write","field":"/h/.codex/config.toml"}],"warnings":[],
       "ops":[{"index":1,"key":"github","effect":"updated"}],"writes":[{"path":"/h/.codex/config.toml","role":"servers","creates":false}],
       "backup_paths":["/h/.codeg/mcp-backups/config.toml.7"]},
      {"agent":"gemini","path":"/h/.gemini/settings.json","status":"restore_failed","basis":null,
       "issues":[{"code":"restore_failed","field":"/h/.gemini/settings.json","detail":"EACCES"}],
       "warnings":[{"code":"yaml_comments_lost"}],
       "ops":[{"index":2,"key":"github","effect":"created"}],"writes":[{"path":"/h/.gemini/settings.json","role":"servers","creates":true}],
       "backup_paths":["/h/.codeg/mcp-backups/settings.json.3"]}]}
    """#

    static let snippetServers = #"""
    {"format":"json_servers","servers":[
      {"key":"fs","definition":{"type":"stdio","command":"npx","args":["-y","@m/fs"],"env":{"ROOT_DIR":"/tmp"}},
       "extra":{"alwaysAllow":["read"]},"problems":[]},
      {"key":null,"definition":{"type":"sse","url":"https://s.example/sse"},"extra":{},"problems":[]},
      {"key":"bad","definition":null,"extra":{},"problems":[{"code":"missing_command_or_url"}]}],"problems":[]}
    """#

    static let snippetToml = #"""
    {"format":"toml_server","servers":[{"key":null,"definition":{"type":"stdio","command":"uvx","args":["srv"]},
      "extra":{"startup_timeout_sec":5},"problems":[]}],"problems":[]}
    """#

    static let snippetUnknown = #"""
    {"format":"unknown","servers":[],"problems":[{"code":"snippet_unrecognized"}]}
    """#

    static func snippet(_ json: String) throws -> McpSnippet {
        try CodegJSON.decoder.decode(McpSnippet.self, from: Data(json.utf8))
    }
}
