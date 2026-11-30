import Foundation

/// The MCP engine's codes, statuses and effects in the user's language —
/// with an answer for every value, a newer server's included (the desktop's
/// `use-mcp-labels.tsx`; wording from its `Harness.mcp` messages). `detail`
/// is never the message: it's shown beside it as technical detail.
enum McpText {
    /// Where an issue was reported: the same code reads differently for a
    /// whole file, an entry, an op or a warning.
    enum Context { case file, related, entry, snippet, op, warning }

    static func transport(_ value: String) -> String {
        switch value {
        case "stdio": "stdio"
        case "http": "HTTP"
        case "sse": "SSE"
        default: value
        }
    }

    static func transports(_ values: [String]) -> String {
        list(values.map(transport))
    }

    static func list(_ items: [String]) -> String {
        items.joined(separator: String(localized: "MCP list separator", defaultValue: ", "))
    }

    static func agent(_ id: McpAppType) -> String { id.displayName }

    static func issue(_ issue: McpIssue, _ context: Context) -> String {
        let field = issue.field ?? ""
        let detail = issue.detail ?? ""
        func or(_ s: String) -> String { s.isEmpty ? "?" : s }
        switch issue.code {
        case "duplicate_key":
            // `detail` names the repeated key and `field` a path inside an
            // entry — both as written in the file: shown only when they are
            // one of the engine's own structural names.
            if context == .file || context == .related {
                let key = allowed(detail, containerNames)
                // In a related file's reason, `field` is that file's path.
                if context == .related, field.hasPrefix("/") || field.hasPrefix("~") {
                    return key.map { String(localized: "\($0) appears twice in \(field), so Codeg cannot tell which one counts. Fix that file by hand.") }
                        ?? String(localized: "A name appears twice in \(field), so Codeg cannot tell which one counts. Fix that file by hand.")
                }
                return key.map { String(localized: "\($0) appears twice in this file, so Codeg cannot tell which one the agent uses. Fix the file by hand.") }
                    ?? String(localized: "A name appears twice in this file, so Codeg cannot tell which one the agent uses. Fix the file by hand.")
            }
            if field.isEmpty {
                return String(localized: "This name appears twice in the file. Codeg does not change it until the file is fixed by hand.")
            }
            return allowed(field, definitionFields).map {
                String(localized: "\($0) appears twice in this entry. Codeg does not change it until the file is fixed by hand.")
            } ?? String(localized: "A field appears twice in this entry. Codeg does not change it until the file is fixed by hand.")
        case "entry_not_found":
            return context == .warning
                ? String(localized: "It was not in this file; there was nothing to remove.")
                : String(localized: "The server is not in this file.")
        case "key_invalid":
            return field == "new_key"
                ? String(localized: "The new name has characters a server's name cannot use.")
                : String(localized: "This name has characters a new server's name cannot use.")
        case "key_reserved": return String(localized: "codeg-mcp is reserved for Codeg's built-in server.")
        case "unsupported_type":
            // The server echoes the type as written — it could be anything,
            // a URL with credentials included: named only when it is one of
            // the transport words agents use.
            guard let word = allowed(detail, typeWords) else { return String(localized: "Its type is not one Codeg knows.") }
            return String(localized: "Its type, \(word), is not one Codeg knows.")
        case "invalid_enabled_flag":
            guard let flag = allowed(field, enabledFlags) else {
                return String(localized: "Its on/off setting is not true or false; the agent treats it as on.")
            }
            return String(localized: "Its on/off setting, \(flag), is not true or false; the agent treats it as on.")
        case "unsupported_transport":
            return String(localized: "This agent cannot run \(knownTransport(detail)) servers, so it does not use this entry.")
        case "transport_unsupported": return String(localized: "This agent cannot hold \(knownTransport(detail)) servers.")
        case "container_invalid":
            guard let container = allowed(detail, containerNames) else {
                return String(localized: "Where this file keeps its servers is not a list of servers, so Codeg leaves the file alone.")
            }
            return String(localized: "\(container) in this file is not a list of servers, so Codeg leaves the file alone.")
        case "related_file_unreadable": return String(localized: "\(or(field)) has to change along with it, and it cannot be read or edited.")
        case "key_exists": return String(localized: "There is already a server with that name here.")
        case "lock_held": return String(localized: "A lock file from an unfinished save is in the way: \(or(detail)).")
        case "changed_after_write": return String(localized: "Something else changed \(or(field)) after Codeg wrote it, so it was left as it is now.")
        case "restore_failed": return String(localized: "Codeg could not put \(or(field)) back as it was.")
        case "fields_dropped":
            let names = (issue.detail ?? "").components(separatedBy: ",").map { $0.trimmingCharacters(in: .whitespaces) }
            guard !names.isEmpty, names.allSatisfy(definitionFields.contains) else {
                return String(localized: "Fields only the other kind of server uses were removed.")
            }
            return String(localized: "Fields only the other kind of server uses were removed: \(names.joined(separator: ", ")).")
        case "io_permission_denied": return String(localized: "Codeg is not allowed to read this file.")
        case "io_error": return String(localized: "The file could not be read.")
        case "not_utf8": return String(localized: "The file is not UTF-8 text.")
        case "invalid_json": return String(localized: "The file is not valid JSON.")
        case "invalid_toml": return String(localized: "The file is not valid TOML.")
        case "invalid_yaml": return String(localized: "The file is not valid YAML.")
        case "root_not_object": return String(localized: "The file does not hold an object at its top level.")
        case "managed_by_agent": return String(localized: "The agent manages this file itself; Codeg only lists its servers.")
        case "file_not_writable", "file_read_only": return String(localized: "The file is read-only.")
        case "entry_not_an_object": return String(localized: "The entry is not an object.")
        case "missing_command_or_url": return String(localized: "The entry has neither a command nor an address.")
        case "command_and_url": return String(localized: "The entry has both a command and an address.")
        case "invalid_command": return String(localized: "The command is missing, blank or not text.")
        case "invalid_url": return String(localized: "The address is missing or blank.")
        case "invalid_args": return String(localized: "Some arguments are not text; they are shown as text here.")
        case "invalid_env": return String(localized: "Some environment values are not text; they are shown as text here.")
        case "invalid_headers": return String(localized: "Some header values are not text; they are shown as text here.")
        case "rejected_by_agent": return String(localized: "The agent refuses an entry of this shape.")
        case "legacy_location": return String(localized: "It sits where an older version of the agent kept servers; editing moves it to the current place.")
        case "reserved_key": return String(localized: "codeg-mcp is the name of Codeg's built-in server. An entry with this name is listed but never sent to a session.")
        case "agent_read_only": return String(localized: "Codeg only lists this agent's servers; it does not change its file.")
        case "basis_required": return String(localized: "Codeg had not read this file before saving.")
        case "basis_mismatch": return String(localized: "The file changed after Codeg read it.")
        case "key_structural": return String(localized: "mcpServers cannot be a server's name in this file.")
        case "entry_not_editable": return String(localized: "The entry is not an object, so it cannot be switched on or off.")
        case "command_required": return String(localized: "The command is empty.")
        case "url_required": return String(localized: "The address is empty.")
        case "env_name_required": return String(localized: "An environment variable has no name.")
        case "header_name_required": return String(localized: "A header has no name.")
        case "disable_unsupported": return String(localized: "This agent has no setting to switch a server off.")
        case "edit_failed": return String(localized: "Codeg could not change the file in place.")
        case "lock_busy": return String(localized: "Another save held the lock on the agents' configuration for too long.")
        case "codex_lock_busy": return String(localized: "Another change to Codex's configuration was in progress.")
        case "codex_lock_held": return String(localized: "A lock file from an unfinished change to Codex's configuration is in the way.")
        case "codex_repair_needed": return String(localized: "An interrupted change to Codex's configuration has to be repaired first.")
        case "backup_failed": return String(localized: "Codeg could not keep a copy of the file before writing it, so it did not write it.")
        case "write_failed": return String(localized: "Writing the file failed.")
        case "outside_mcp_servers": return String(localized: "The change would have reached outside Codex's MCP servers, so it was refused.")
        case "yaml_comments_lost": return String(localized: "Saving removes the comments in this file.")
        case "snippet_empty": return String(localized: "There is nothing to read.")
        case "snippet_unrecognized": return String(localized: "Codeg found no MCP servers in this text.")
        case let code: return String(localized: "A problem this Codeg does not know: \(code).")
        }
    }

    static func issue(_ issue: McpOpIssue, _ context: Context) -> String { Self.issue(issue.asIssue, context) }

    static func block(_ block: McpAgentBlock) -> String {
        switch block {
        case .unknownAgent: String(localized: "This Codeg does not know this agent; update Codeg to manage it.")
        case .file(_, let reason?): issue(reason, .file)
        case .file: String(localized: "Codeg only lists this agent's servers; it does not change its file.")
        case .related(_, let reason): issue(reason, .related)
        }
    }

    static func status(_ status: String) -> String {
        switch status {
        case "ready": String(localized: "Will be written")
        case "unchanged": String(localized: "No change")
        case "written": String(localized: "Saved")
        case "invalid": String(localized: "Cannot be written")
        case "changed_elsewhere": String(localized: "Changed elsewhere")
        case "unreadable": String(localized: "Cannot be read")
        case "read_only": String(localized: "Read-only")
        case "not_written": String(localized: "Not written")
        case "write_failed": String(localized: "Writing failed")
        case "restored": String(localized: "Put back as it was")
        case "restore_skipped": String(localized: "Left as another program changed it")
        case "restore_failed": String(localized: "Could not be put back")
        default: String(localized: "Unknown result (\(status))")
        }
    }

    static func effect(_ effect: String) -> String {
        switch effect {
        case "created": String(localized: "Added")
        case "updated": String(localized: "Updated")
        case "removed": String(localized: "Removed")
        case "renamed": String(localized: "Renamed")
        case "enabled": String(localized: "Switched on")
        case "disabled": String(localized: "Switched off")
        case "unchanged": String(localized: "No change")
        default: effect
        }
    }

    static func headline(_ headline: McpHeadline, committed: Bool) -> String {
        switch headline {
        case .ready: String(localized: "This is what will be written. Nothing is saved until you confirm.")
        case .blocked: String(localized: "Some of this cannot be written, so none of it will be. Each agent says why.")
        case .saved: String(localized: "Saved.")
        case .changedElsewhere: String(localized: "A file changed after it was read. Check again to see what would be written now.")
        case .busy: committed
            ? String(localized: "Another save was in progress, so nothing was written. Try again.")
            : String(localized: "Another save is in progress. Check again in a moment.")
        case .invalid: String(localized: "Nothing was saved. Each agent says why.")
        case .writeFailed: String(localized: "The save failed part-way. Files already written were put back where they could be; each agent says what happened to it.")
        case .unknown: String(localized: "This Codeg cannot tell whether the save went through. Read the configuration again to see.")
        }
    }

    static func readOnly(_ reason: McpReadOnlyReason) -> String {
        switch reason {
        case .agent(let block): Self.block(block)
        case .reserved: String(localized: "the built-in server's name, listed only")
        case .duplicate(let field?): String(localized: "\(field) appears twice in this entry. Codeg does not change it until the file is fixed by hand.")
        case .duplicate: String(localized: "This name appears twice in the file. Codeg does not change it until the file is fixed by hand.")
        case .entry: String(localized: "read-only")
        }
    }

    static func addBlock(_ block: McpAddBlock) -> String {
        switch block {
        case .agent(let block): Self.block(block)
        case .transport(let transports): String(localized: "Cannot use \(Self.transports(transports)) servers")
        case .key: String(localized: "This name has characters a new entry cannot use, so it cannot be added here. Rename the server first.")
        case .noDefinition: String(localized: "No definition to copy")
        }
    }

    static func targetBlock(_ block: McpTargetBlock) -> String {
        switch block {
        case .agent(let block): Self.block(block)
        case .transport(let transport): String(localized: "Cannot use \(Self.transport(transport)) servers")
        case .key: String(localized: "Does not have it, and this name cannot be used for a new entry")
        case .entry: String(localized: "Has an entry with this name that Codeg does not change")
        }
    }

    static func keyProblem(_ problem: McpKeyProblem) -> String {
        switch problem {
        case .empty: String(localized: "Give the server a name.")
        case .reserved: String(localized: "codeg-mcp is the name of Codeg's built-in server. Choose another.")
        case .invalid: String(localized: "Use only letters, digits, - and _, up to 64 characters.")
        }
    }

    /// A known transport's name; "?" for anything else (never echoed).
    private static func knownTransport(_ value: String?) -> String {
        guard let value, mcpTransportOrder.contains(value) else { return "?" }
        return transport(value)
    }

    /// `value` when it is one of `names`, else nil — a value echoed from a
    /// file is only ever shown when it is one of the engine's own words.
    private static func allowed(_ value: String?, _ names: Set<String>) -> String? {
        guard let value, names.contains(value) else { return nil }
        return value
    }

    /// The transport spellings agents' files use.
    static let typeWords: Set<String> = [
        "stdio", "http", "sse", "streamable-http", "streamable_http", "streamableHttp", "streamablehttp",
        "remote", "local", "websocket", "ws",
    ]
    /// Where agents keep their servers (`container_invalid` / `duplicate_key`).
    static let containerNames: Set<String> = [
        "mcpServers", "servers", "mcp", "mcp.servers", "mcp_servers", "context_servers", "extensions", "mcp_server",
    ]
    /// A definition's own fields, across agents.
    static let definitionFields: Set<String> = [
        "type", "transport", "transportType", "command", "args", "env", "cwd", "url", "httpUrl", "serverUrl",
        "headers", "http_headers", "env_http_headers", "bearer_token_env_var", "timeout", "enabled", "disabled",
    ]
    static let enabledFlags: Set<String> = ["enabled", "disabled", "enable", "disable", "isActive", "active"]

    /// The codes whose `detail` is technical text worth showing (an OS or
    /// parser error, a lock path) — scrubbed by `safeDetail`. Every other
    /// code's detail is either already in its message or a value echoed from
    /// the file (a type, a name), and is never shown on its own.
    static let codesWithTechnicalDetail: Set<String> = [
        "io_permission_denied", "io_error", "not_utf8", "invalid_json", "invalid_toml", "invalid_yaml",
        "edit_failed", "write_failed", "backup_failed", "restore_failed", "lock_held",
        "codex_lock_busy", "codex_lock_held", "codex_repair_needed", "outside_mcp_servers",
    ]

    /// The detail to show under an issue — only for
    /// `codesWithTechnicalDetail`, and only its structure: the line and
    /// column it points at and the paths it names. Never the parser's or the
    /// OS's own text, which can quote the file (a duplicate key's message
    /// repeats the key, a URL with credentials included).
    static func shownDetail(code: String, _ detail: String?) -> String? {
        guard codesWithTechnicalDetail.contains(code), let detail else { return nil }
        var parts: [String] = []
        if let line = firstNumber(after: "line", in: detail) {
            if let column = firstNumber(after: "column", in: detail) {
                parts.append(String(localized: "line \(line), column \(column)"))
            } else {
                parts.append(String(localized: "line \(line)"))
            }
        }
        if let re = try? NSRegularExpression(pattern: #"(?:(?<=\s)|(?<=^)|(?<=[`'"(]))(~?/[^\s`'"(),;:]+)"#) {
            let range = NSRange(detail.startIndex..., in: detail)
            for match in re.matches(in: detail, range: range) {
                guard let r = Range(match.range(at: 1), in: detail) else { continue }
                let path = String(detail[r])
                if !parts.contains(path) { parts.append(path) }
            }
        }
        return parts.isEmpty ? nil : parts.joined(separator: " · ")
    }

    private static func firstNumber(after word: String, in text: String) -> Int? {
        guard let re = try? NSRegularExpression(pattern: "(?i)\\b\(word)\\s+(\\d+)"),
              let m = re.firstMatch(in: text, range: NSRange(text.startIndex..., in: text)),
              let r = Range(m.range(at: 1), in: text) else { return nil }
        return Int(text[r])
    }

    /// An issue's technical `detail`, fit to show: a parser's source
    /// excerpt (`3 | token = "…"` and the `^^^` under it) is dropped — it can
    /// quote a secret straight from the file — and what still looks like a
    /// credential is masked (a bearer / basic / token value, a known key
    /// prefix, a `secret_name = value` pair). Codes, messages, line and
    /// column, and paths stay. Nil when nothing is left.
    static func safeDetail(_ detail: String?) -> String? {
        guard let detail else { return nil }
        let kept = detail.components(separatedBy: .newlines).filter { line in
            let t = line.trimmingCharacters(in: .whitespaces)
            if t.isEmpty { return false }
            // A gutter (`|`, `3 |`) or caret line from a TOML / JSON / YAML parser.
            if t.range(of: #"^\d*\s*\|"#, options: .regularExpression) != nil { return false }
            if t.range(of: #"^[\^~\s]+$"#, options: .regularExpression) != nil { return false }
            return true
        }
        var text = kept.joined(separator: "\n")
        let rules: [(String, String)] = [
            (#"(?i)\b(bearer|basic|token)\s+[^\s"',;]+"#, "$1 \(McpSecrets.mask)"),
            (#"(?:gh[pousr]_|github_pat_|glpat-|sk-|xox[abprs]-|AKIA)[A-Za-z0-9_\-]+"#, McpSecrets.mask),
            (#"(?i)\b([\w.-]*(?:key|token|secret|passw(?:or)?d|credential|auth|cookie)[\w.-]*)(\s*[=:]\s*)("[^"]*"|'[^']*'|(?:(?i:bearer|basic|token)\s+)?[^\s,;]+)"#,
             "$1$2\(McpSecrets.mask)"),
        ]
        for (pattern, template) in rules {
            guard let re = try? NSRegularExpression(pattern: pattern) else { continue }
            text = re.stringByReplacingMatches(in: text, range: NSRange(text.startIndex..., in: text), withTemplate: template)
        }
        text = text.trimmingCharacters(in: .whitespacesAndNewlines)
        return text.isEmpty ? nil : text
    }

    /// A request that never reached the engine (a non-2xx answer).
    static func failure(_ error: Error) -> String {
        if let api = error as? APIError, api.isNotImplemented {
            return String(localized: "The server doesn't provide this endpoint. Upgrade the server to use it.")
        }
        return error.localizedDescription
    }
}
