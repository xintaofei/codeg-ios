import Foundation

// Codex's config lives in `~/.codex/config.toml` (structured toggles) +
// `~/.codex/auth.json` (the API key). This is a line-based TOML editor ported 1:1
// from the web `acp-agent-settings.tsx` (parseToml*, updateTomlRoot*, section
// helpers, patchCodexConfigTomlText, patchCodexAuthJsonText). Faithful enough to
// preserve unknown keys/sections; anything exotic is preserved verbatim and
// editable via the native-config (raw TOML) editor.

enum AgentTOML {

    // MARK: - Line split / join (JS `split(/\r?\n/)` / `join("\n")`)

    private static func lines(_ text: String) -> [String] {
        text.replacingOccurrences(of: "\r\n", with: "\n").components(separatedBy: "\n")
    }
    private static func join(_ lines: [String]) -> String {
        lines.joined(separator: "\n").trimmingCharacters(in: .whitespacesAndNewlines)
    }

    // MARK: - Tiny regex helpers

    private static func capture(_ pattern: String, _ s: String) -> String? {
        guard let re = try? NSRegularExpression(pattern: pattern) else { return nil }
        let range = NSRange(s.startIndex..., in: s)
        guard let m = re.firstMatch(in: s, range: range), m.numberOfRanges > 1,
              let r = Range(m.range(at: 1), in: s) else { return nil }
        return String(s[r])
    }
    private static func matches(_ pattern: String, _ s: String) -> Bool {
        guard let re = try? NSRegularExpression(pattern: pattern) else { return false }
        return re.firstMatch(in: s, range: NSRange(s.startIndex..., in: s)) != nil
    }

    /// The table a header line opens — `[a.b]` or `[[a.b]]`, a trailing
    /// `# comment` allowed (`[profiles.local] # Local overrides`) — or nil
    /// for any other line. Every "where does this table end" check goes
    /// through this, so a commented header still ends the root table.
    ///
    /// Read as TOML reads it: dotted keys whose parts may be quoted — and a
    /// quoted part may hold brackets, dots, `#` (`[profiles."work[1]"]`) —
    /// the whitespace around the dots dropped, the quotes kept as written.
    static func tableHeader(_ rawLine: String) -> String? {
        tableHeaderParts(rawLine)?.raw
    }

    /// A table header line, read as TOML reads it: its decoded key segments
    /// (bare, `"basic"` with escapes, `'literal'`; whitespace around the dots
    /// dropped), whether it is an `[[array]]`, and the segments as written.
    /// A trailing `# comment` is allowed. Nil for any other line.
    static func tableHeaderParts(_ rawLine: String) -> (keys: [String], raw: String, isArray: Bool)? {
        let chars = Array(rawLine.trimmingCharacters(in: .whitespaces))
        guard chars.first == "[" else { return nil }
        let isArray = chars.count > 1 && chars[1] == "["
        var i = isArray ? 2 : 1
        var keys: [String] = []
        var raw = ""
        func skipSpace() { while i < chars.count, chars[i] == " " || chars[i] == "\t" { i += 1 } }
        while true {
            skipSpace()
            guard i < chars.count else { return nil }
            let ch = chars[i]
            if ch == "\"" || ch == "'" {
                // A quoted segment: to its closing quote (escapes in "basic").
                var j = i + 1
                var closed = false
                while j < chars.count {
                    if ch == "\"" && chars[j] == "\\" { j += 2; continue }
                    if chars[j] == ch { closed = true; break }
                    j += 1
                }
                guard closed, j < chars.count else { return nil }
                let written = String(chars[i...j])
                guard let key = decodeTomlString(written) else { return nil }
                keys.append(key)
                raw += written
                i = j + 1
            } else {
                var key = ""
                while i < chars.count, chars[i].isASCII, chars[i].isLetter || chars[i].isNumber || chars[i] == "_" || chars[i] == "-" {
                    key.append(chars[i]); i += 1
                }
                guard !key.isEmpty else { return nil }
                keys.append(key)
                raw += key
            }
            skipSpace()
            guard i < chars.count else { return nil }
            if chars[i] == "." { raw += "."; i += 1; continue }
            if chars[i] == "]" { break }
            return nil
        }
        i += 1
        if isArray {
            guard i < chars.count, chars[i] == "]" else { return nil }
            i += 1
        }
        skipSpace()
        guard i == chars.count || chars[i] == "#" else { return nil }
        return (keys, raw, isArray)
    }

    /// A key segment as a header writes it: bare when it can be, else quoted.
    static func tomlKey(_ key: String) -> String {
        key.range(of: "^[A-Za-z0-9_-]+$", options: .regularExpression) != nil ? key : jsonQuote(key)
    }

    /// A TOML string value, decoded: `"basic"` (escapes), `'literal'`,
    /// `"""multi-line basic"""` (escapes, a line-ending backslash, the newline
    /// right after the opening delimiter dropped) and `'''multi-line
    /// literal'''`. `text` starts at the value and may run over several lines
    /// (joined with "\n"); what follows the closing delimiter is ignored. Nil
    /// when it isn't a complete string.
    static func decodeTomlString(_ text: String) -> String? {
        let chars = Array(text.drop(while: { $0 == " " || $0 == "\t" }))
        guard let first = chars.first, first == "\"" || first == "'" else { return nil }
        let multi = chars.count >= 3 && chars[1] == first && chars[2] == first
        let basic = first == "\""
        var i = multi ? 3 : 1
        if multi {
            if i < chars.count, chars[i] == "\n" { i += 1 }
            else if i + 1 < chars.count, chars[i] == "\r", chars[i + 1] == "\n" { i += 2 }
        }
        var out = ""
        while i < chars.count {
            let ch = chars[i]
            if ch == first {
                if !multi { return out }
                var run = 0
                while i + run < chars.count, chars[i + run] == first { run += 1 }
                if run >= 3 {
                    // Up to two quotes may sit just inside the closing delimiter.
                    out += String(repeating: first, count: min(run - 3, 2))
                    return out
                }
                out += String(repeating: first, count: run)
                i += run
                continue
            }
            if !multi, ch == "\n" { return nil }
            if basic, ch == "\\" {
                guard i + 1 < chars.count else { return nil }
                let next = chars[i + 1]
                switch next {
                case "b": out.append("\u{08}"); i += 2
                case "t": out.append("\t"); i += 2
                case "n": out.append("\n"); i += 2
                case "f": out.append("\u{0C}"); i += 2
                case "r": out.append("\r"); i += 2
                case "e": out.append("\u{1B}"); i += 2
                case "\"": out.append("\""); i += 2
                case "\\": out.append("\\"); i += 2
                case "u", "U":
                    let count = next == "u" ? 4 : 8
                    guard i + 2 + count <= chars.count,
                          let code = UInt32(String(chars[(i + 2)..<(i + 2 + count)]), radix: 16),
                          let scalar = Unicode.Scalar(code) else { return nil }
                    out.unicodeScalars.append(scalar)
                    i += 2 + count
                default:
                    // A line-ending backslash (multi-line basic only): drop it,
                    // the newline and the whitespace up to the next character.
                    guard multi else { return nil }
                    var j = i + 1
                    while j < chars.count, chars[j] == " " || chars[j] == "\t" { j += 1 }
                    guard j < chars.count, chars[j] == "\n" || chars[j] == "\r" else { return nil }
                    while j < chars.count, chars[j].isWhitespace { j += 1 }
                    i = j
                }
                continue
            }
            out.append(ch)
            i += 1
        }
        return nil
    }

    /// The decoded string value of the assignment at `index` — the whole
    /// value, when it runs over several lines.
    static func stringValue(_ lines: [String], at index: Int) -> String? {
        guard let eq = lines[index].firstIndex(of: "=") else { return nil }
        var text = String(lines[index][lines[index].index(after: eq)...])
        let span = assignmentSpan(lines, index)
        if span.upperBound > index { text += "\n" + lines[(index + 1)...span.upperBound].joined(separator: "\n") }
        return decodeTomlString(text)
    }

    /// For each line, whether it starts inside a multi-line string (`"""…"""`
    /// or `'''…'''`) — the desktop's `tomlLinesInsideMultilineString`. Such a
    /// line is string content: never a table header, never an assignment.
    static func linesInsideMultilineString(_ lines: [String]) -> [Bool] {
        var inside: [Bool] = []
        var open: [Character]? = nil
        for line in lines {
            inside.append(open != nil)
            let chars = Array(line)
            var i = 0
            func starts(_ delimiter: [Character], at index: Int) -> Bool {
                index + delimiter.count <= chars.count && Array(chars[index..<index + delimiter.count]) == delimiter
            }
            while i < chars.count {
                if let delimiter = open {
                    // A backslash escapes the next character in a basic string only.
                    if delimiter.first == "\"", chars[i] == "\\" { i += 2; continue }
                    if starts(delimiter, at: i) {
                        var end = i + 3
                        var extra = 0
                        while extra < 2, end < chars.count, chars[end] == delimiter[0] { end += 1; extra += 1 }
                        i = end
                        open = nil
                        continue
                    }
                    i += 1
                    continue
                }
                let ch = chars[i]
                if ch == "#" { break }
                if starts(Array("\"\"\""), at: i) || starts(Array("'''"), at: i) {
                    open = Array(String(repeating: ch, count: 3))
                    i += 3
                    continue
                }
                if ch == "\"" {
                    i += 1
                    while i < chars.count, chars[i] != "\"" { i += chars[i] == "\\" ? 2 : 1 }
                    i += 1
                    continue
                }
                if ch == "'" {
                    i += 1
                    while i < chars.count, chars[i] != "'" { i += 1 }
                    i += 1
                    continue
                }
                i += 1
            }
        }
        return inside
    }

    /// Minimal JSON string quoting for TOML values (matches `JSON.stringify(str)`).
    static func jsonQuote(_ s: String) -> String {
        var out = "\""
        for scalar in s.unicodeScalars {
            switch scalar {
            case "\"": out += "\\\""
            case "\\": out += "\\\\"
            case "\n": out += "\\n"
            case "\r": out += "\\r"
            case "\t": out += "\\t"
            default:
                if scalar.value < 0x20 { out += String(format: "\\u%04x", scalar.value) }
                else { out.unicodeScalars.append(scalar) }
            }
        }
        return out + "\""
    }

    // MARK: - TOML scalar parsing

    private static func parseAssignmentKey(_ rawLine: String) -> String? {
        let line = rawLine.trimmingCharacters(in: .whitespaces)
        if line.isEmpty || line.hasPrefix("#") { return nil }
        guard let eq = line.firstIndex(of: "="), eq != line.startIndex else { return nil }
        let key = line[line.startIndex..<eq].trimmingCharacters(in: .whitespaces)
        guard !key.isEmpty, matches("^[A-Za-z0-9_.-]+$", key) else { return nil }
        return key
    }

    private static func parseStringLiteral(_ raw: String) -> String? {
        decodeTomlString(raw)
    }

    private static func parseStringAssignment(_ rawLine: String) -> (key: String, value: String)? {
        guard let key = parseAssignmentKey(rawLine) else { return nil }
        let line = rawLine.trimmingCharacters(in: .whitespaces)
        guard let eq = line.firstIndex(of: "=") else { return nil }
        let valueText = String(line[line.index(after: eq)...])
        guard let value = parseStringLiteral(valueText) else { return nil }
        return (key, value.trimmingCharacters(in: .whitespaces))
    }

    private static func parseBooleanAssignment(_ rawLine: String) -> (key: String, value: Bool)? {
        guard let key = parseAssignmentKey(rawLine) else { return nil }
        let line = rawLine.trimmingCharacters(in: .whitespaces)
        guard let eq = line.firstIndex(of: "=") else { return nil }
        let valueText = line[line.index(after: eq)...].trimmingCharacters(in: .whitespaces)
        // /^(true|false)(?:\s+#.*)?$/
        if matches("^(true|false)(?:\\s+#.*)?$", valueText) {
            return (key, valueText.hasPrefix("true"))
        }
        return nil
    }

    // MARK: - Extract (read)

    struct CodexTomlValues {
        var model = ""
        var modelProvider = ""
        var modelReasoningEffort: CodexReasoningEffort = .fallback
        var providerNames: [String] = []
        var providerBaseUrls: [String: String] = [:]
        var providerSupportsWebsockets: [String: Bool] = [:]
        var featureResponsesWebsocketsV2 = false
        var featureSkills = false
        var serviceTierFast = false
        /// Root `suppress_unstable_features_warning = true` (codex-cli
        /// 0.170+): hides the "Under-development features enabled" notice.
        var suppressUnstableFeaturesWarning = false
    }

    static let codexSuppressUnstableFeaturesWarningKey = "suppress_unstable_features_warning"

    static func extractCodexToml(_ configTomlText: String) -> CodexTomlValues {
        var v = CodexTomlValues()
        var providerNames = Set<String>()
        var currentProviderSection: String? = nil
        var inFeaturesSection = false
        var inRootTable = true

        let allLines = lines(configTomlText)
        let inString = linesInsideMultilineString(allLines)
        for (lineIndex, rawLine) in allLines.enumerated() {
            if inString[lineIndex] { continue }
            let line = rawLine.trimmingCharacters(in: .whitespaces)
            if line.isEmpty || line.hasPrefix("#") { continue }
            let headerParts = tableHeaderParts(line)
            let header = headerParts?.raw
            if header != nil { inRootTable = false }
            // Root table only: the same key under `[profiles.<name>]` is that
            // profile's alone, and the writer edits the root spelling.
            if inRootTable, let on = namedBoolean(rawLine, key: codexSuppressUnstableFeaturesWarningKey) {
                v.suppressUnstableFeaturesWarning = on
                continue
            }

            if let keys = headerParts?.keys, headerParts?.isArray == false, keys.count == 2, keys[0] == "model_providers" {
                let section = keys[1]
                currentProviderSection = section
                inFeaturesSection = false
                if !section.trimmingCharacters(in: .whitespaces).isEmpty { providerNames.insert(section.trimmingCharacters(in: .whitespaces)) }
                continue
            }
            if headerParts?.keys == ["features"], headerParts?.isArray == false {
                inFeaturesSection = true; currentProviderSection = nil; continue
            }
            if header != nil {
                currentProviderSection = nil; inFeaturesSection = false; continue
            }

            // Decoded whole, a multi-line value included.
            let assignment = parseAssignmentKey(rawLine).flatMap { key in
                stringValue(allLines, at: lineIndex).map { (key: key, value: $0.trimmingCharacters(in: .whitespaces)) }
            }
            // Root table only: the same keys under `[profiles.<name>]` are that
            // profile's, and the writer edits the root spelling — a profile's
            // `model_reasoning_effort` must not replace the root one.
            if let a = assignment, inRootTable {
                if a.key == "model" { v.model = a.value; continue }
                if a.key == "model_provider" { v.modelProvider = a.value; continue }
                if a.key == "model_reasoning_effort" {
                    v.modelReasoningEffort = CodexReasoningEffort(rawValue: a.value.lowercased()) ?? .fallback
                    continue
                }
                if a.key == "service_tier" {
                    v.serviceTierFast = a.value.lowercased() == "fast"; continue
                }
            }

            if let b = parseBooleanAssignment(rawLine) {
                if let section = currentProviderSection, b.key == "supports_websockets" {
                    v.providerSupportsWebsockets[section] = b.value
                    providerNames.insert(section.trimmingCharacters(in: .whitespaces)); continue
                }
                if inFeaturesSection && b.key == "responses_websockets_v2" { v.featureResponsesWebsocketsV2 = b.value; continue }
                if inFeaturesSection && b.key == "skills" { v.featureSkills = b.value; continue }
                if let p = capture("^model_providers\\.([A-Za-z0-9_-]+)\\.supports_websockets$", b.key) {
                    providerNames.insert(p.trimmingCharacters(in: .whitespaces))
                    v.providerSupportsWebsockets[p] = b.value; continue
                }
                if b.key == "features.responses_websockets_v2" { v.featureResponsesWebsocketsV2 = b.value; continue }
                if b.key == "features.skills" { v.featureSkills = b.value; continue }
            }

            guard let a = assignment else { continue }

            if let rawKey = parseAssignmentKey(rawLine),
               let p = capture("^model_providers\\.([A-Za-z0-9_-]+)\\.", rawKey) {
                providerNames.insert(p.trimmingCharacters(in: .whitespaces))
            }
            if let section = currentProviderSection, a.key == "base_url", !a.value.isEmpty {
                v.providerBaseUrls[section] = a.value
                providerNames.insert(section.trimmingCharacters(in: .whitespaces)); continue
            }
            if let p = capture("^model_providers\\.([A-Za-z0-9_-]+)\\.base_url$", a.key), !a.value.isEmpty {
                v.providerBaseUrls[p] = a.value
                providerNames.insert(p.trimmingCharacters(in: .whitespaces))
            }
        }

        if !v.modelProvider.trimmingCharacters(in: .whitespaces).isEmpty {
            providerNames.insert(v.modelProvider.trimmingCharacters(in: .whitespaces))
        }
        providerNames.insert(codexDefaultModelProvider)
        for name in v.providerBaseUrls.keys where !name.trimmingCharacters(in: .whitespaces).isEmpty {
            providerNames.insert(name.trimmingCharacters(in: .whitespaces))
        }
        v.providerNames = Array(providerNames)
        return v
    }

    struct CodexValues {
        var apiBaseUrl = ""
        var apiKey: String? = ""
        var model = ""
        var modelProvider = ""
        var reasoningEffort: CodexReasoningEffort = .fallback
        var supportsWebsockets = false
        var skills = false
        var serviceTierFast = false
    }

    static func extractCodex(authJsonText: String, configTomlText: String) -> CodexValues {
        let auth = parseAuthObject(authJsonText)
        let toml = extractCodexToml(configTomlText)
        let hasExplicit = !toml.modelProvider.trimmingCharacters(in: .whitespaces).isEmpty
        let active = hasExplicit ? toml.modelProvider.trimmingCharacters(in: .whitespaces) : codexDefaultModelProvider
        let baseUrl = hasExplicit
            ? (toml.providerBaseUrls[active] ?? "")
            : (toml.providerBaseUrls[codexDefaultModelProvider] ?? toml.providerBaseUrls["openai"] ?? "")
        let websockets = toml.providerSupportsWebsockets[active]
            ?? (active == codexDefaultModelProvider ? toml.featureResponsesWebsocketsV2 : false)
        var v = CodexValues()
        v.apiBaseUrl = baseUrl
        if auth.error == nil, let obj = auth.object {
            v.apiKey = JSONConfig.pickFirstString(obj, ["OPENAI_API_KEY", "OPENAI_API_TOKEN", "API_KEY"]) ?? ""
        } else {
            v.apiKey = nil
        }
        v.model = toml.model
        v.modelProvider = active
        v.reasoningEffort = toml.modelReasoningEffort
        v.supportsWebsockets = websockets
        v.skills = toml.featureSkills
        v.serviceTierFast = toml.serviceTierFast
        return v
    }

    // MARK: - auth.json

    private static func parseAuthObject(_ text: String) -> (object: [String: Any]?, error: String?) {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.isEmpty { return ([:], nil) }
        guard let data = trimmed.data(using: .utf8) else { return (nil, "auth.json format error") }
        do {
            let obj = try JSONSerialization.jsonObject(with: data)
            guard let dict = obj as? [String: Any] else { return (nil, "auth.json must be a JSON object") }
            return (dict, nil)
        } catch {
            return (nil, "auth.json format error: \(error.localizedDescription)")
        }
    }

    static func inferCodexAuthMode(_ authJsonText: String) -> CodexAuthMode {
        let parsed = parseAuthObject(authJsonText)
        if let obj = parsed.object {
            let authMode = obj["auth_mode"] as? String
            if authMode == "chatgpt" || !obj.keys.contains("OPENAI_API_KEY") || obj["OPENAI_API_KEY"] is NSNull {
                return .chatgptSubscription
            }
        }
        return .apiKey
    }

    /// Set/clear the OPENAI_API_KEY in auth.json (api_key mode only; never touches
    /// `auth_mode`/`tokens`, so a chatgpt-subscription agent is left intact).
    static func patchCodexAuth(_ authJsonText: String, apiKey: String) -> String {
        let parsed = parseAuthObject(authJsonText)
        var obj = (parsed.error == nil ? parsed.object : [:]) ?? [:]
        let key = apiKey.trimmingCharacters(in: .whitespaces)
        if !key.isEmpty {
            obj["OPENAI_API_KEY"] = key
            obj.removeValue(forKey: "API_KEY")
        } else {
            obj.removeValue(forKey: "OPENAI_API_KEY")
            obj.removeValue(forKey: "OPENAI_API_TOKEN")
            obj.removeValue(forKey: "API_KEY")
        }
        return JSONConfig.serialize(obj)
    }

    // MARK: - TOML root writers

    private static func rootEndIndex(_ lines: [String]) -> Int {
        let inString = linesInsideMultilineString(lines)
        for (i, l) in lines.enumerated() where !inString[i] {
            if tableHeader(l) != nil { return i }
        }
        return lines.count
    }

    private static func rootAssignmentIndex(_ lines: [String], _ key: String) -> Int {
        let end = rootEndIndex(lines)
        let inString = linesInsideMultilineString(lines)
        for i in 0..<end where !inString[i] && parseAssignmentKey(lines[i]) == key { return i }
        return -1
    }

    /// The lines an assignment at `index` occupies: itself, plus the lines of
    /// a multi-line string value it opens, through the closing one — so a
    /// value is replaced or removed whole, never leaving half a string.
    private static func assignmentSpan(_ lines: [String], _ index: Int) -> ClosedRange<Int> {
        let inString = linesInsideMultilineString(lines)
        var end = index
        while end + 1 < lines.count, inString[end + 1] { end += 1 }
        return index...end
    }

    /// Replace (or, with nil, delete) the whole assignment at `index`.
    private static func replaceAssignment(_ lines: inout [String], at index: Int, with line: String?) {
        let span = assignmentSpan(lines, index)
        lines.replaceSubrange(span, with: line.map { [$0] } ?? [])
    }

    private static func preferredRootInsertion(_ lines: [String], _ key: String) -> Int {
        if key == "model" {
            let p = rootAssignmentIndex(lines, "model_provider")
            return p >= 0 ? p : 0
        }
        if key == "model_reasoning_effort" {
            let m = rootAssignmentIndex(lines, "model")
            return m >= 0 ? m + 1 : 0
        }
        var insertAt = rootEndIndex(lines)
        while insertAt > 0 && lines[insertAt - 1].trimmingCharacters(in: .whitespaces).isEmpty { insertAt -= 1 }
        return insertAt
    }

    static func setRootString(_ tomlText: String, _ key: String, _ value: String) -> String {
        var ls = lines(tomlText)
        let idx = rootAssignmentIndex(ls, key)
        let next = value.trimmingCharacters(in: .whitespaces)
        if next.isEmpty {
            if idx >= 0 { replaceAssignment(&ls, at: idx, with: nil) }
            return join(ls)
        }
        // Unchanged: left exactly as written.
        if idx >= 0, stringValue(ls, at: idx)?.trimmingCharacters(in: .whitespaces) == next { return join(ls) }
        let lineText = "\(key) = \(jsonQuote(value))"
        if idx >= 0 { replaceAssignment(&ls, at: idx, with: lineText) }
        else { ls.insert(lineText, at: max(0, preferredRootInsertion(ls, key))) }
        return join(ls)
    }

    /// The value of a `key = true|false` line, the key bare or quoted (the
    /// desktop's `parseTomlNamedBooleanAssignment`); nil for anything else.
    static func namedBoolean(_ rawLine: String, key: String) -> Bool? {
        let line = rawLine.trimmingCharacters(in: .whitespaces)
        guard let re = try? NSRegularExpression(
            pattern: #"^("[^"]*"|'[^']*'|[A-Za-z0-9_-]+)\s*=\s*(true|false)\s*(?:#.*)?$"#,
            options: [.dotMatchesLineSeparators]),
              let m = re.firstMatch(in: line, range: NSRange(line.startIndex..., in: line)),
              let nameRange = Range(m.range(at: 1), in: line),
              let valueRange = Range(m.range(at: 2), in: line) else { return nil }
        var name = String(line[nameRange])
        if name.hasPrefix("\"") || name.hasPrefix("'") { name = String(name.dropFirst().dropLast()) }
        return name == key ? line[valueRange] == "true" : nil
    }

    /// Set a root-table boolean, or — with nil — DELETE its line (plan §B4: an
    /// opt-in flag whose upstream default is false is removed, not written
    /// `= false`). Touches that one line only: every other line, the blank
    /// ones and the line endings (CRLF stays CRLF) are kept as written, and
    /// nothing is trimmed (the desktop's `updateTomlRootBooleanKey`). A new
    /// line goes at the end of the root table, before the first `[section]`.
    static func setRootBoolOrRemove(_ tomlText: String, _ key: String, _ value: Bool?) -> String {
        let eol = tomlText.contains("\r\n") ? "\r\n" : "\n"
        var ls = tomlText.replacingOccurrences(of: "\r\n", with: "\n").components(separatedBy: "\n")
        let end = rootEndIndex(ls)
        let inString = linesInsideMultilineString(ls)
        let index = (0..<end).first { !inString[$0] && namedBoolean(ls[$0], key: key) != nil }
        guard let value else {
            if let index { replaceAssignment(&ls, at: index, with: nil) }
            return ls.joined(separator: eol)
        }
        let lineText = "\(key) = \(value ? "true" : "false")"
        if let index {
            replaceAssignment(&ls, at: index, with: lineText)
        } else if tomlText.isEmpty {
            return lineText + "\n"
        } else {
            ls.insert(lineText, at: max(0, preferredRootInsertion(ls, key)))
        }
        return ls.joined(separator: eol)
    }

    static func setRootBool(_ tomlText: String, _ key: String, _ value: Bool) -> String {
        var ls = lines(tomlText)
        let idx = rootAssignmentIndex(ls, key)
        let lineText = "\(key) = \(value ? "true" : "false")"
        if idx >= 0 { replaceAssignment(&ls, at: idx, with: lineText) } else { ls.insert(lineText, at: 0) }
        return join(ls)
    }

    // MARK: - TOML section writers

    private static func sectionRange(_ lines: [String], _ name: String) -> (start: Int, end: Int)? {
        var start = -1, end = lines.count
        let inString = linesInsideMultilineString(lines)
        for (i, l) in lines.enumerated() where !inString[i] {
            let t = l.trimmingCharacters(in: .whitespaces)
            if start < 0 {
                if let parts = tableHeaderParts(t), !parts.isArray, parts.keys == [name] { start = i }
                continue
            }
            if tableHeader(t) != nil { end = i; break }
        }
        return start < 0 ? nil : (start, end)
    }

    /// `upsertTomlSectionBooleanKey` (value==nil deletes the key, pruning the
    /// section if it becomes empty).
    static func upsertSectionBool(_ tomlText: String, section name: String, key: String, value: Bool?) -> String {
        var ls = lines(tomlText)
        if let sec = sectionRange(ls, name) {
            var assignIdx = -1
            let inString = linesInsideMultilineString(ls)
            for i in (sec.start + 1)..<sec.end where !inString[i] && parseAssignmentKey(ls[i]) == key { assignIdx = i; break }
            if value == nil {
                if assignIdx >= 0 { replaceAssignment(&ls, at: assignIdx, with: nil) }
                if let refreshed = sectionRange(ls, name) {
                    let hasEntries = ls[(refreshed.start + 1)..<refreshed.end].contains { raw in
                        let l = raw.trimmingCharacters(in: .whitespaces)
                        return !l.isEmpty && !l.hasPrefix("#")
                    }
                    if !hasEntries {
                        var before = Array(ls[0..<refreshed.start])
                        var after = Array(ls[refreshed.end...])
                        while let last = before.last, last.trimmingCharacters(in: .whitespaces).isEmpty { before.removeLast() }
                        while let first = after.first, first.trimmingCharacters(in: .whitespaces).isEmpty { after.removeFirst() }
                        let merged = (!before.isEmpty && !after.isEmpty) ? before + [""] + after : before + after
                        return join(merged)
                    }
                }
                return join(ls)
            }
            let lineText = "\(key) = \(value! ? "true" : "false")"
            if assignIdx >= 0 { replaceAssignment(&ls, at: assignIdx, with: lineText) }
            else {
                var insertAt = sec.end
                var i = sec.end - 1
                while i > sec.start { if !ls[i].trimmingCharacters(in: .whitespaces).isEmpty { insertAt = i + 1; break }; i -= 1 }
                ls.insert(lineText, at: insertAt)
            }
            return join(ls)
        }
        guard let value else { return tomlText.trimmingCharacters(in: .whitespacesAndNewlines) }
        let lineText = "\(key) = \(value ? "true" : "false")"
        let insertAt = rootEndIndex(ls)
        let prefixBlank = (insertAt > 0 && !ls[insertAt - 1].trimmingCharacters(in: .whitespaces).isEmpty) ? [""] : []
        let suffixBlank = (insertAt < ls.count && !ls[insertAt].trimmingCharacters(in: .whitespaces).isEmpty) ? [""] : []
        ls.insert(contentsOf: prefixBlank + ["[\(name)]", lineText] + suffixBlank, at: insertAt)
        return join(ls)
    }

    private static func providerSectionRange(_ lines: [String], _ provider: String) -> (start: Int, end: Int)? {
        let wanted = ["model_providers", provider]
        var start = -1, end = lines.count
        let inString = linesInsideMultilineString(lines)
        for (i, l) in lines.enumerated() where !inString[i] {
            let t = l.trimmingCharacters(in: .whitespaces)
            // Matched by decoded segments: `[model_providers."mine"] # local`
            // is the table for `mine`.
            if start < 0 {
                if let parts = tableHeaderParts(t), !parts.isArray, parts.keys == wanted { start = i }
                continue
            }
            if tableHeader(t) != nil { end = i; break }
        }
        return start < 0 ? nil : (start, end)
    }

    private static func patchProviderBaseUrl(_ tomlText: String, provider: String, apiBaseUrl: String) -> String {
        let provider = provider.trimmingCharacters(in: .whitespaces)
        guard !provider.isEmpty else { return tomlText.trimmingCharacters(in: .whitespacesAndNewlines) }
        let next = apiBaseUrl.trimmingCharacters(in: .whitespaces)
        var ls = lines(tomlText)
        if let sec = providerSectionRange(ls, provider) {
            var baseIdx = -1
            let inString = linesInsideMultilineString(ls)
            for i in (sec.start + 1)..<sec.end where !inString[i] {
                if parseAssignmentKey(ls[i]) == "base_url" { baseIdx = i; break }
            }
            if next.isEmpty {
                if baseIdx >= 0 { replaceAssignment(&ls, at: baseIdx, with: nil) }
                return join(ls)
            }
            // Unchanged: left exactly as written (a multi-line value too).
            if baseIdx >= 0, stringValue(ls, at: baseIdx)?.trimmingCharacters(in: .whitespaces) == next { return join(ls) }
            let lineText = "base_url = \(jsonQuote(next))"
            if baseIdx >= 0 { replaceAssignment(&ls, at: baseIdx, with: lineText) } else { ls.insert(lineText, at: sec.end) }
            return join(ls)
        }
        if next.isEmpty { return tomlText.trimmingCharacters(in: .whitespacesAndNewlines) }
        let appended = tomlText.trimmingCharacters(in: CharacterSet.whitespacesAndNewlines.subtracting(CharacterSet(charactersIn: " ")))
            .trimmingTrailingNewlines()
        let sectionText = "[model_providers.\(tomlKey(provider))]\nbase_url = \(jsonQuote(next))"
        if appended.isEmpty { return sectionText }
        return "\(appended)\n\n\(sectionText)".trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private static func patchProviderField(_ tomlText: String, provider: String, key: String, lineText: String) -> String {
        let provider = provider.trimmingCharacters(in: .whitespaces)
        guard !provider.isEmpty else { return tomlText.trimmingCharacters(in: .whitespacesAndNewlines) }
        var ls = lines(tomlText)
        if let sec = providerSectionRange(ls, provider) {
            var fieldIdx = -1
            let inString = linesInsideMultilineString(ls)
            for i in (sec.start + 1)..<sec.end where !inString[i] && parseAssignmentKey(ls[i]) == key { fieldIdx = i; break }
            if fieldIdx >= 0 { replaceAssignment(&ls, at: fieldIdx, with: lineText) }
            else {
                var insertAt = sec.end
                while insertAt > sec.start + 1 && ls[insertAt - 1].trimmingCharacters(in: .whitespaces).isEmpty { insertAt -= 1 }
                ls.insert(lineText, at: insertAt)
            }
            return join(ls)
        }
        let appended = tomlText.trimmingTrailingNewlines()
        let sectionText = "[model_providers.\(tomlKey(provider))]\n\(lineText)"
        if appended.isEmpty { return sectionText }
        return "\(appended)\n\n\(sectionText)".trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private static func ensureProviderDefaults(_ tomlText: String, provider: String) -> String {
        guard provider.trimmingCharacters(in: .whitespaces) == codexDefaultModelProvider else { return tomlText }
        var next = tomlText
        let current = extractCodexToml(next)
        let codegBaseUrl = current.providerBaseUrls[codexDefaultModelProvider] ?? ""
        // Only (re)write base_url when non-empty — an empty value means the user
        // cleared it, so leave it deleted rather than re-adding `base_url = ""`.
        if !codegBaseUrl.isEmpty {
            next = patchProviderField(next, provider: codexDefaultModelProvider, key: "base_url", lineText: "base_url = \(jsonQuote(codegBaseUrl))")
        }
        next = patchProviderField(next, provider: codexDefaultModelProvider, key: "name", lineText: "name = \"codeg\"")
        next = patchProviderField(next, provider: codexDefaultModelProvider, key: "wire_api", lineText: "wire_api = \"responses\"")
        next = patchProviderField(next, provider: codexDefaultModelProvider, key: "requires_openai_auth", lineText: "requires_openai_auth = true")
        return next
    }

    // MARK: - patchCodexConfigTomlText (api_key mode; no model_provider link)

    static func patchCodex(_ tomlText: String, _ d: AgentDraft) -> String {
        var next = tomlText

        next = setRootString(next, "model", d.model)
        next = setRootString(next, "model_reasoning_effort", d.codexReasoningEffort.rawValue)

        // apiBaseUrl → active provider's base_url (default "codeg" when none set).
        do {
            let toml = extractCodexToml(next)
            let provider = !toml.modelProvider.trimmingCharacters(in: .whitespaces).isEmpty
                ? toml.modelProvider.trimmingCharacters(in: .whitespaces) : codexDefaultModelProvider
            if toml.modelProvider.trimmingCharacters(in: .whitespaces).isEmpty && !d.apiBaseUrl.trimmingCharacters(in: .whitespaces).isEmpty {
                next = setRootString(next, "model_provider", provider)
            }
            next = patchProviderBaseUrl(next, provider: provider, apiBaseUrl: d.apiBaseUrl)
            next = ensureProviderDefaults(next, provider: provider)
        }

        // supports_websockets → active provider (default "codeg" when none set).
        do {
            let toml = extractCodexToml(next)
            let provider = !toml.modelProvider.trimmingCharacters(in: .whitespaces).isEmpty
                ? toml.modelProvider.trimmingCharacters(in: .whitespaces) : codexDefaultModelProvider
            if toml.modelProvider.trimmingCharacters(in: .whitespaces).isEmpty {
                next = setRootString(next, "model_provider", provider)
            }
            next = patchProviderField(next, provider: provider, key: "supports_websockets",
                                      lineText: "supports_websockets = \(d.codexSupportsWebsockets ? "true" : "false")")
            next = ensureProviderDefaults(next, provider: provider)
        }

        // Re-normalize root model / reasoning effort, derive the feature flag.
        let normalized = extractCodexToml(next)
        if !normalized.model.trimmingCharacters(in: .whitespaces).isEmpty {
            next = setRootString(next, "model", normalized.model)
        }
        next = setRootString(next, "model_reasoning_effort", normalized.modelReasoningEffort.rawValue)
        let active = !normalized.modelProvider.trimmingCharacters(in: .whitespaces).isEmpty
            ? normalized.modelProvider.trimmingCharacters(in: .whitespaces) : codexDefaultModelProvider
        let featureOn = normalized.providerSupportsWebsockets[active] ?? false
        next = upsertSectionBool(next, section: "features", key: "responses_websockets_v2", value: featureOn ? true : nil)
        next = upsertSectionBool(next, section: "features", key: "skills", value: d.codexSkills ? true : nil)
        next = setRootString(next, "service_tier", d.codexServiceTierFast ? "fast" : "")
        // `disable_response_storage` is left as the user has it (absent or
        // whatever they wrote): codex dropped the key in 0.30 and reports it
        // as unrecognized; the desktop no longer forces it either.

        let trimmed = next.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty ? "" : trimmed + "\n"
    }
}

private extension String {
    func trimmingTrailingNewlines() -> String {
        var s = self
        while let last = s.last, last == "\n" || last == "\r" { s.removeLast() }
        return s
    }
}
