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
        valueText(lines, at: index).flatMap(decodeTomlString)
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

    /// Read by full decoded key path (table + dotted key), so every way
    /// TOML can spell a key reads the same: `skills = true` under
    /// `[features]`, `features.skills = true` or `features."skills" = true`
    /// at the root, `[model_providers."mine"]` + `base_url`, a root
    /// `model_providers.mine.base_url`. Root keys are read from the root
    /// only — `[profiles.x]`'s `model_reasoning_effort` is that profile's.
    static func extractCodexToml(_ configTomlText: String) -> CodexTomlValues {
        var v = CodexTomlValues()
        var providerNames = Set<String>()
        let allLines = lines(splitBOM(configTomlText).body)
        for (index, scope) in scopes(allLines).enumerated() {
            if let header = scope.header, !scope.isArrayHeader, header.count >= 2, header[0] == "model_providers" {
                providerNames.insert(header[1])
            }
            guard let path = scope.fullPath else { continue }
            func string() -> String? { stringValue(allLines, at: index)?.trimmingCharacters(in: .whitespaces) }
            switch path {
            case [codexSuppressUnstableFeaturesWarningKey]:
                if let on = boolValue(allLines, at: index) { v.suppressUnstableFeaturesWarning = on }
            case ["model"]:
                if let s = string() { v.model = s }
            case ["model_provider"]:
                if let s = string() { v.modelProvider = s }
            case ["model_reasoning_effort"]:
                if let s = string() { v.modelReasoningEffort = CodexReasoningEffort(rawValue: s.lowercased()) ?? .fallback }
            case ["service_tier"]:
                if let s = string() { v.serviceTierFast = s.lowercased() == "fast" }
            case ["features", "responses_websockets_v2"]:
                if let on = boolValue(allLines, at: index) { v.featureResponsesWebsocketsV2 = on }
            case ["features", "skills"]:
                if let on = boolValue(allLines, at: index) { v.featureSkills = on }
            default:
                guard path.count >= 3, path[0] == "model_providers" else { break }
                let provider = path[1]
                providerNames.insert(provider)
                if path.count == 3, path[2] == "base_url", let s = string(), !s.isEmpty { v.providerBaseUrls[provider] = s }
                if path.count == 3, path[2] == "supports_websockets", let on = boolValue(allLines, at: index) {
                    v.providerSupportsWebsockets[provider] = on
                }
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
        scopes(lines).firstIndex { $0.header != nil } ?? lines.count
    }

    private static func rootAssignmentIndex(_ lines: [String], _ key: String) -> Int {
        assignmentIndex(lines, [key]) ?? -1
    }

    /// The lines an assignment at `index` occupies: itself through the line
    /// its value closes on — a multi-line string, or an array / inline table
    /// running over several lines (nested, with strings and comments inside)
    /// — so a value is replaced or removed whole, and nothing is ever
    /// inserted inside one.
    private static func assignmentSpan(_ lines: [String], _ index: Int) -> ClosedRange<Int> {
        guard let assignment = assignmentKeyPath(lines[index]) else { return index...index }
        return index...valueEndLine(lines, from: index, at: assignment.valueStart)
    }

    /// The last line of the value starting at `start` on line `index`.
    static func valueEndLine(_ lines: [String], from index: Int, at start: String.Index) -> Int {
        valueCloseLine(lines, from: index, at: start) ?? lines.count - 1
    }

    /// The line the value closes on, or nil when it never does (an
    /// unterminated `[`, `{` or string runs to the end of the text).
    static func valueCloseLine(_ lines: [String], from index: Int, at start: String.Index) -> Int? {
        var depth = 0
        var open: [Character]? = nil
        var line = index
        while line < lines.count {
            let chars = line == index ? Array(lines[line][start...]) : Array(lines[line])
            var i = 0
            func starts(_ delimiter: [Character], at k: Int) -> Bool {
                k + delimiter.count <= chars.count && Array(chars[k..<k + delimiter.count]) == delimiter
            }
            scan: while i < chars.count {
                if let delimiter = open {
                    if delimiter[0] == "\"", chars[i] == "\\" { i += 2; continue }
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
                switch ch {
                case "#":
                    break scan
                case "\"", "'":
                    if starts([ch, ch, ch], at: i) {
                        open = [ch, ch, ch]
                        i += 3
                        continue
                    }
                    i += 1
                    while i < chars.count, chars[i] != ch { i += (ch == "\"" && chars[i] == "\\") ? 2 : 1 }
                    i += 1
                case "[", "{":
                    depth += 1
                    i += 1
                case "]", "}":
                    depth = max(0, depth - 1)
                    i += 1
                default:
                    i += 1
                }
            }
            if open == nil && depth == 0 { return line }
            line += 1
        }
        return nil
    }

    // MARK: - Well-formedness and BOM

    /// The text's every value closes (no `model = [` left open to the end).
    /// When one doesn't, the structure can't be told apart from the value —
    /// replacing it would take everything below — so the structured fields
    /// lock and no structured write touches the text until it's fixed in
    /// the raw editor (like Claude's invalid-JSON lock).
    static func isWellFormed(_ text: String) -> Bool {
        let ls = lines(splitBOM(text).body)
        var i = 0
        while i < ls.count {
            if tableHeaderParts(ls[i]) == nil, let assignment = assignmentKeyPath(ls[i]) {
                guard let end = valueCloseLine(ls, from: i, at: assignment.valueStart) else { return false }
                i = end + 1
            } else {
                i += 1
            }
        }
        return true
    }

    /// A leading UTF-8 byte-order mark, apart: scanned without it (or the
    /// first line never reads as a key or a header), written back with it.
    static func splitBOM(_ text: String) -> (bom: String, body: String) {
        text.hasPrefix("\u{FEFF}") ? ("\u{FEFF}", String(text.dropFirst())) : ("", text)
    }

    /// Run a structured write on the text without its BOM, putting the BOM
    /// back; a text that isn't well formed is returned untouched.
    private static func structuredWrite(_ text: String, _ write: (String) -> String) -> String {
        let (bom, body) = splitBOM(text)
        guard isWellFormed(body) else { return text }
        return bom + write(body)
    }

    /// For each line, whether it lies inside a value that started on an
    /// earlier line (a multi-line string, array or inline table): such a
    /// line is value content — never a header, never an assignment.
    static func linesInsideValues(_ lines: [String]) -> [Bool] {
        var inside = Array(repeating: false, count: lines.count)
        var i = 0
        while i < lines.count {
            if tableHeaderParts(lines[i]) == nil, let assignment = assignmentKeyPath(lines[i]) {
                let end = valueEndLine(lines, from: i, at: assignment.valueStart)
                if end > i { for j in (i + 1)...end { inside[j] = true } }
                i = end + 1
            } else {
                i += 1
            }
        }
        return inside
    }

    /// Decoded key paths compared byte for byte (`café` composed and
    /// decomposed are different keys to codex).
    static func samePath(_ a: [String]?, _ b: [String]) -> Bool {
        guard let a else { return false }
        return a.count == b.count && zip(a, b).allSatisfy { $0.utf8.elementsEqual($1.utf8) }
    }

    /// Replace (or, with nil, delete) the whole assignment at `index`.
    private static func replaceAssignment(_ lines: inout [String], at index: Int, with line: String?) {
        let span = assignmentSpan(lines, index)
        lines.replaceSubrange(span, with: line.map { [$0] } ?? [])
    }

    /// Where a new root key goes. After an assignment means after ALL of
    /// it — a multi-line value's closing line — never inside the string.
    private static func preferredRootInsertion(_ lines: [String], _ key: String) -> Int {
        if key == "model" {
            let p = rootAssignmentIndex(lines, "model_provider")
            return p >= 0 ? p : 0
        }
        if key == "model_reasoning_effort" {
            let m = rootAssignmentIndex(lines, "model")
            return m >= 0 ? assignmentSpan(lines, m).upperBound + 1 : 0
        }
        var insertAt = rootEndIndex(lines)
        while insertAt > 0 && lines[insertAt - 1].trimmingCharacters(in: .whitespaces).isEmpty { insertAt -= 1 }
        return insertAt
    }

    static func setRootString(_ tomlText: String, _ key: String, _ value: String) -> String {
        structuredWrite(tomlText) { setRootStringBody($0, key, value) }
    }

    private static func setRootStringBody(_ tomlText: String, _ key: String, _ value: String) -> String {
        var ls = lines(tomlText)
        let idx = rootAssignmentIndex(ls, key)
        let next = value.trimmingCharacters(in: .whitespaces)
        if next.isEmpty {
            if idx >= 0 { replaceAssignment(&ls, at: idx, with: nil) }
            return join(ls)
        }
        // Unchanged (byte for byte — canonically equivalent text is not the
        // same value to codex): left exactly as written.
        if idx >= 0, let current = stringValue(ls, at: idx)?.trimmingCharacters(in: .whitespaces),
           current.utf8.elementsEqual(next.utf8) { return join(ls) }
        setValue(&ls, path: [key], value: jsonQuote(value), newTableAtRootEnd: true)
        return join(ls)
    }

    /// Set a root-table boolean, or — with nil — DELETE its line (plan §B4: an
    /// opt-in flag whose upstream default is false is removed, not written
    /// `= false`). Touches that one assignment only: every other line, the
    /// blank ones and the line endings (CRLF stays CRLF) are kept as written,
    /// and nothing is trimmed (the desktop's `updateTomlRootBooleanKey`). A
    /// new line goes at the end of the root table, before the first
    /// `[section]`.
    static func setRootBoolOrRemove(_ tomlText: String, _ key: String, _ value: Bool?) -> String {
        structuredWrite(tomlText) { setRootBoolOrRemoveBody($0, key, value) }
    }

    private static func setRootBoolOrRemoveBody(_ tomlText: String, _ key: String, _ value: Bool?) -> String {
        let eol = tomlText.contains("\r\n") ? "\r\n" : "\n"
        var ls = tomlText.replacingOccurrences(of: "\r\n", with: "\n").components(separatedBy: "\n")
        let index = assignmentIndex(ls, [key])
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
        structuredWrite(tomlText) { setRootBoolBody($0, key, value) }
    }

    private static func setRootBoolBody(_ tomlText: String, _ key: String, _ value: Bool) -> String {
        var ls = lines(tomlText)
        let idx = rootAssignmentIndex(ls, key)
        let lineText = "\(key) = \(value ? "true" : "false")"
        if idx >= 0 { replaceAssignment(&ls, at: idx, with: lineText) } else { ls.insert(lineText, at: 0) }
        return join(ls)
    }

    // MARK: - Key paths (scope-aware)

    /// An assignment's key as TOML reads it — dotted, each part bare,
    /// `"basic"` (escapes) or `'literal'`, whitespace around the dots — with
    /// the key as written and where its value starts. Nil for any other line.
    static func assignmentKeyPath(_ rawLine: String) -> (keys: [String], written: String, valueStart: String.Index)? {
        let line = rawLine
        var i = line.startIndex
        func skipSpace() { while i < line.endIndex, line[i] == " " || line[i] == "\t" { i = line.index(after: i) } }
        skipSpace()
        let keyStart = i
        guard i < line.endIndex, line[i] != "#", line[i] != "[" else { return nil }
        var keys: [String] = []
        while true {
            skipSpace()
            guard i < line.endIndex else { return nil }
            let ch = line[i]
            if ch == "\"" || ch == "'" {
                var j = line.index(after: i)
                var closed = false
                while j < line.endIndex {
                    if ch == "\"", line[j] == "\\" {
                        j = line.index(after: j)
                        if j < line.endIndex { j = line.index(after: j) }
                        continue
                    }
                    if line[j] == ch { closed = true; break }
                    j = line.index(after: j)
                }
                guard closed, let key = decodeTomlString(String(line[i...j])) else { return nil }
                keys.append(key)
                i = line.index(after: j)
            } else {
                let start = i
                while i < line.endIndex, line[i].isASCII, line[i].isLetter || line[i].isNumber || line[i] == "_" || line[i] == "-" {
                    i = line.index(after: i)
                }
                guard start < i else { return nil }
                keys.append(String(line[start..<i]))
            }
            skipSpace()
            guard i < line.endIndex else { return nil }
            if line[i] == "." { i = line.index(after: i); continue }
            if line[i] == "=" { break }
            return nil
        }
        let written = line[keyStart..<i].trimmingCharacters(in: .whitespaces)
        return (keys, written, line.index(after: i))
    }

    /// Each line's place in the document: the table it sits in (nil inside an
    /// `[[array]]` element — never addressed here), its own key path if it is
    /// an assignment, its header if it is one. Lines inside a multi-line
    /// string are neither.
    struct LineScope {
        var table: [String]?
        var key: [String]?
        var written: String?
        var header: [String]?
        var isArrayHeader = false

        var fullPath: [String]? {
            guard let table, let key else { return nil }
            return table + key
        }
    }

    static func scopes(_ lines: [String]) -> [LineScope] {
        let inString = linesInsideValues(lines)
        var table: [String]? = []
        return lines.indices.map { i in
            if inString[i] { return LineScope(table: nil) }
            if let parts = tableHeaderParts(lines[i]) {
                table = parts.isArray ? nil : parts.keys
                return LineScope(table: nil, header: parts.keys, isArrayHeader: parts.isArray)
            }
            guard let assignment = assignmentKeyPath(lines[i]) else { return LineScope(table: table) }
            return LineScope(table: table, key: assignment.keys, written: assignment.written)
        }
    }

    /// The first assignment whose full decoded path — its table plus its own
    /// dotted key — is `path`: `features.skills = …` at the root,
    /// `skills = …` under `[features]` and `"skills" = …` there all are
    /// `["features", "skills"]`.
    static func assignmentIndex(_ lines: [String], _ path: [String]) -> Int? {
        scopes(lines).firstIndex { samePath($0.fullPath, path) }
    }

    /// The value text of the assignment at `index` (all of it, a multi-line
    /// value included), as written.
    private static func valueText(_ lines: [String], at index: Int) -> String? {
        guard let assignment = assignmentKeyPath(lines[index]) else { return nil }
        var text = String(lines[index][assignment.valueStart...])
        let span = assignmentSpan(lines, index)
        if span.upperBound > index { text += "\n" + lines[(index + 1)...span.upperBound].joined(separator: "\n") }
        return text
    }

    private static func boolValue(_ lines: [String], at index: Int) -> Bool? {
        guard let text = valueText(lines, at: index)?.trimmingCharacters(in: .whitespaces) else { return nil }
        if matches("^(true|false)(?:\\s*#.*)?$", text) { return text.hasPrefix("true") }
        return nil
    }

    /// Set (or, with nil, delete) the value at `path`, wherever and however
    /// the document defines it:
    /// - an assignment with that full path is updated in place, its key kept
    ///   as written (`features."skills"`, a root `model_providers.x.base_url`);
    /// - else the line goes into the table's `[header]` section, if it has
    ///   one; else next to the dotted keys that define the table (after the
    ///   last of them, its key written relative to that line's table);
    /// - and only when the table isn't defined in any form is a `[table]`
    ///   created — at the end of the root table, or at the end of the
    ///   document. A table defined by dotted keys gets no header: TOML (and
    ///   the server) refuse that as a redeclaration.
    /// `value` is TOML value text. An unchanged value is left as written.
    static func setValue(_ lines: inout [String], path: [String], value: String?, newTableAtRootEnd: Bool) {
        let scope = scopes(lines)
        if let index = scope.firstIndex(where: { samePath($0.fullPath, path) }) {
            guard let value else {
                replaceAssignment(&lines, at: index, with: nil)
                return
            }
            if let current = valueText(lines, at: index)?.trimmingCharacters(in: .whitespaces),
               current.utf8.elementsEqual(value.utf8) { return }
            replaceAssignment(&lines, at: index, with: "\(scope[index].written ?? tomlKeyPath(path)) = \(value)")
            return
        }
        guard let value, let last = path.last else { return }
        if path.count == 1 {
            lines.insert("\(tomlKey(last)) = \(value)", at: max(0, preferredRootInsertion(lines, last)))
            return
        }
        let table = Array(path.dropLast())
        if let header = scope.firstIndex(where: { !$0.isArrayHeader && samePath($0.header, table) }) {
            var end = lines.count
            for i in (header + 1)..<lines.count where scope[i].header != nil { end = i; break }
            var insertAt = end
            while insertAt > header + 1 && lines[insertAt - 1].trimmingCharacters(in: .whitespaces).isEmpty { insertAt -= 1 }
            lines.insert("\(tomlKey(last)) = \(value)", at: insertAt)
            return
        }
        if let dotted = scope.lastIndex(where: { s in
            guard let full = s.fullPath, let own = s.table else { return false }
            return full.count > table.count && samePath(Array(full.prefix(table.count)), table) && own.count <= table.count
        }), let own = scope[dotted].table {
            let relative = Array(path.dropFirst(own.count))
            lines.insert("\(tomlKeyPath(relative)) = \(value)", at: assignmentSpan(lines, dotted).upperBound + 1)
            return
        }
        let section = ["[\(tomlKeyPath(table))]", "\(tomlKey(last)) = \(value)"]
        if newTableAtRootEnd {
            let insertAt = rootEndIndex(lines)
            let prefix = (insertAt > 0 && !lines[insertAt - 1].trimmingCharacters(in: .whitespaces).isEmpty) ? [""] : []
            let suffix = (insertAt < lines.count && !lines[insertAt].trimmingCharacters(in: .whitespaces).isEmpty) ? [""] : []
            lines.insert(contentsOf: prefix + section + suffix, at: insertAt)
        } else {
            while let tail = lines.last, tail.trimmingCharacters(in: .whitespaces).isEmpty { lines.removeLast() }
            lines.append(contentsOf: (lines.isEmpty ? [] : [""]) + section)
        }
    }

    static func tomlKeyPath(_ path: [String]) -> String { path.map(tomlKey).joined(separator: ".") }

    // MARK: - TOML section writers

    /// `upsertTomlSectionBooleanKey` (value==nil deletes the key, pruning a
    /// `[section]` header left empty). By full key path: `features.skills` at
    /// the root and `skills` under `[features]` are the same key.
    static func upsertSectionBool(_ tomlText: String, section name: String, key: String, value: Bool?) -> String {
        structuredWrite(tomlText) { upsertSectionBoolBody($0, section: name, key: key, value: value) }
    }

    private static func upsertSectionBoolBody(_ tomlText: String, section name: String, key: String, value: Bool?) -> String {
        var ls = lines(tomlText)
        setValue(&ls, path: [name, key], value: value.map { $0 ? "true" : "false" }, newTableAtRootEnd: true)
        guard value == nil else { return join(ls) }
        let scope = scopes(ls)
        guard let header = scope.firstIndex(where: { !$0.isArrayHeader && samePath($0.header, [name]) }) else { return join(ls) }
        var end = ls.count
        for i in (header + 1)..<ls.count where scope[i].header != nil { end = i; break }
        let hasEntries = ls[(header + 1)..<end].contains { raw in
            let l = raw.trimmingCharacters(in: .whitespaces)
            return !l.isEmpty && !l.hasPrefix("#")
        }
        guard !hasEntries else { return join(ls) }
        var before = Array(ls[0..<header])
        var after = Array(ls[end...])
        while let last = before.last, last.trimmingCharacters(in: .whitespaces).isEmpty { before.removeLast() }
        while let first = after.first, first.trimmingCharacters(in: .whitespaces).isEmpty { after.removeFirst() }
        return join((!before.isEmpty && !after.isEmpty) ? before + [""] + after : before + after)
    }

    private static func patchProviderBaseUrl(_ tomlText: String, provider: String, apiBaseUrl: String) -> String {
        let provider = provider.trimmingCharacters(in: .whitespaces)
        guard !provider.isEmpty else { return tomlText.trimmingCharacters(in: .whitespacesAndNewlines) }
        let next = apiBaseUrl.trimmingCharacters(in: .whitespaces)
        var ls = lines(tomlText)
        let path = ["model_providers", provider, "base_url"]
        if next.isEmpty {
            setValue(&ls, path: path, value: nil, newTableAtRootEnd: false)
            return join(ls)
        }
        // Unchanged, byte for byte: left exactly as written (a multi-line value too).
        if let index = assignmentIndex(ls, path), let current = stringValue(ls, at: index)?.trimmingCharacters(in: .whitespaces),
           current.utf8.elementsEqual(next.utf8) { return join(ls) }
        setValue(&ls, path: path, value: jsonQuote(next), newTableAtRootEnd: false)
        return join(ls)
    }

    /// One provider field (TOML value text), wherever the provider's table is
    /// defined.
    private static func patchProviderField(_ tomlText: String, provider: String, key: String, value: String) -> String {
        let provider = provider.trimmingCharacters(in: .whitespaces)
        guard !provider.isEmpty else { return tomlText.trimmingCharacters(in: .whitespacesAndNewlines) }
        var ls = lines(tomlText)
        setValue(&ls, path: ["model_providers", provider, key], value: value, newTableAtRootEnd: false)
        return join(ls)
    }

    private static func ensureProviderDefaults(_ tomlText: String, provider: String) -> String {
        guard provider.trimmingCharacters(in: .whitespaces) == codexDefaultModelProvider else { return tomlText }
        var next = tomlText
        let current = extractCodexToml(next)
        let codegBaseUrl = current.providerBaseUrls[codexDefaultModelProvider] ?? ""
        // Only (re)write base_url when non-empty — an empty value means the user
        // cleared it, so leave it deleted rather than re-adding `base_url = ""`.
        if !codegBaseUrl.isEmpty {
            next = patchProviderBaseUrl(next, provider: codexDefaultModelProvider, apiBaseUrl: codegBaseUrl)
        }
        next = patchProviderField(next, provider: codexDefaultModelProvider, key: "name", value: "\"codeg\"")
        next = patchProviderField(next, provider: codexDefaultModelProvider, key: "wire_api", value: "\"responses\"")
        next = patchProviderField(next, provider: codexDefaultModelProvider, key: "requires_openai_auth", value: "true")
        return next
    }

    // MARK: - patchCodexConfigTomlText (api_key mode; no model_provider link)

    /// Not for a text that isn't well formed: returned untouched.
    static func patchCodex(_ tomlText: String, _ d: AgentDraft) -> String {
        structuredWrite(tomlText) { patchCodexBody($0, d) }
    }

    private static func patchCodexBody(_ tomlText: String, _ d: AgentDraft) -> String {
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
                                      value: d.codexSupportsWebsockets ? "true" : "false")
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
