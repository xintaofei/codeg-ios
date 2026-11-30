import Foundation

// The MCP page's rules apart from any view — a port of the desktop's
// `src/lib/mcp/{model,keys,targets,ops,results,paste,secrets,editor}.ts`
// (codeg 0.50.1). Nothing is merged: a key held by three agents is three
// entries; the server row groups them and, where their definitions differ
// (by fingerprint), keeps each definition apart ("Definition A: Claude
// Code, Gemini — Definition B: Codex") so each is edited for its own agents.

// MARK: - Keys

enum McpKeyProblem: Equatable, Sendable { case empty, reserved, invalid }

/// What a NEW server name may be (the inventory's `key_pattern` and
/// `reserved_keys`; the defaults are what the server sends). Names already in
/// a file stay as they are, and stay editable.
struct McpKeyRules: Sendable {
    static let defaultPattern = "^[A-Za-z0-9_-]{1,64}$"
    static let defaultReserved = ["codeg-mcp"]

    let pattern: NSRegularExpression?
    let reserved: [String]

    init(_ inventory: McpInventory?) {
        let fallback = try? NSRegularExpression(pattern: Self.defaultPattern)
        if let raw = inventory?.keyPattern, !raw.isEmpty {
            // One this engine can't compile: the server still checks.
            pattern = (try? NSRegularExpression(pattern: raw)) ?? fallback
        } else {
            pattern = fallback
        }
        let listed = inventory?.reservedKeys ?? []
        reserved = listed.isEmpty ? Self.defaultReserved : listed
    }

    func problem(_ key: String) -> McpKeyProblem? {
        if key.isEmpty { return .empty }
        if reserved.contains(key) { return .reserved }
        guard let pattern else { return nil }
        let range = NSRange(key.startIndex..., in: key)
        return pattern.firstMatch(in: key, range: range) == nil ? .invalid : nil
    }
}

// MARK: - Agents

/// Why Codeg won't change an agent's file.
enum McpAgentBlock: Hashable, Sendable {
    /// An agent this build doesn't know.
    case unknownAgent
    /// Unreadable, read-only (and why), or an agent Codeg only lists.
    case file(status: String, reason: McpIssue?)
    /// A second file that must change with it can't be read or edited.
    case related(path: String, reason: McpIssue)

    /// Worth a "problem" mark — not the ordinary "Codeg only lists this agent".
    var isProblem: Bool {
        switch self {
        case .unknownAgent: false
        case .related: true
        case .file(_, let reason): reason.map { $0.code != "managed_by_agent" } ?? false
        }
    }
}

struct McpAgentInfo: Hashable, Sendable {
    let inventory: McpAgentInventory
    var id: String { inventory.agent.rawValue }
    var agent: McpAppType { inventory.agent }
    var known: Bool { inventory.agent.isKnown }
    var installed: Bool? { inventory.installed }
    var transports: Set<String> { Set(inventory.transports) }
    /// Why `set`, `remove`, `rename` are refused.
    let editBlock: McpAgentBlock?
    /// Why `set_enabled` is refused. Off-by-removal is an edit (`editBlock`).
    let toggleBlock: McpAgentBlock?
    var unreadable: Bool { inventory.config.status == "unreadable" }

    init(_ inventory: McpAgentInventory) {
        self.inventory = inventory
        let unknown: McpAgentBlock? = inventory.agent.isKnown ? nil : .unknownAgent
        let file: McpAgentBlock? = inventory.writable
            ? nil : .file(status: inventory.config.status, reason: inventory.config.reason)
        let related: McpAgentBlock? = inventory.config.related.first { $0.reason != nil }
            .flatMap { gate in gate.reason.map { .related(path: gate.path, reason: $0) } }
        editBlock = unknown ?? file ?? related
        toggleBlock = unknown ?? file
    }

    /// Folded under "Show all agents": not installed and nothing to show.
    var isFolded: Bool {
        installed == false && inventory.entries.isEmpty && !(editBlock?.isProblem ?? false)
    }
}

// MARK: - Servers

struct McpHolder: Hashable, Sendable {
    let info: McpAgentInfo
    let entry: McpEntry
    /// Index into the server's `groups`; nil for an entry Codeg can't describe.
    let group: Int?
}

struct McpDefinitionGroup: Hashable, Sendable {
    let letter: String
    let fingerprint: String
    let definition: McpDefinition
    let holders: [McpHolder]
}

struct McpServer: Hashable, Sendable, Identifiable {
    let key: String
    /// Every agent's entry with this key, in inventory order.
    let holders: [McpHolder]
    /// The distinct definitions, most widely held first.
    let groups: [McpDefinitionGroup]
    let undescribed: [McpHolder]
    /// Every transport its definitions use, stdio → http → sse.
    let transports: [String]
    let reserved: Bool
    let hasProblems: Bool

    var id: String { key }

    /// The agents among the holders, each once, in order (YAML can hold one
    /// name twice: `1` and `"1"`).
    var holderAgentIds: [String] {
        var seen = Set<String>()
        return holders.map(\.info.id).filter { seen.insert($0).inserted }
    }
}

/// An issue worth a mark: sitting where an older agent kept servers isn't one.
func mcpIsNotableProblem(_ issue: McpIssue) -> Bool { issue.code != "legacy_location" }

private func letterOf(_ index: Int) -> String {
    let letters = Array("ABCDEFGHIJKLMNOPQRSTUVWXYZ")
    if index < letters.count { return String(letters[index]) }
    return String(letters[index / letters.count - 1]) + String(letters[index % letters.count])
}

let mcpTransportOrder = ["stdio", "http", "sse"]

/// The inventory arranged by server and by agent (`buildModel`).
struct McpModel: Sendable {
    let inventory: McpInventory
    let rules: McpKeyRules
    let agents: [McpAgentInfo]
    /// Every key, by name (case and accents aside; a fixed order for keys
    /// that differ only in case).
    let servers: [McpServer]

    init(_ inventory: McpInventory) {
        self.inventory = inventory
        rules = McpKeyRules(inventory)
        agents = inventory.agents.map(McpAgentInfo.init)
        var order: [String] = []
        var held: [String: [(McpAgentInfo, McpEntry)]] = [:]
        for info in agents {
            for entry in info.inventory.entries {
                if held[entry.key] == nil { order.append(entry.key) }
                held[entry.key, default: []].append((info, entry))
            }
        }
        let rules = self.rules
        servers = order.map { Self.server($0, held[$0] ?? [], rules) }.sorted { a, b in
            let c = a.key.compare(b.key, options: [.caseInsensitive, .diacriticInsensitive, .numeric])
            return c == .orderedSame ? a.key < b.key : c == .orderedAscending
        }
    }

    func server(_ key: String) -> McpServer? { servers.first { $0.key == key } }
    func agent(_ id: String) -> McpAgentInfo? { agents.first { $0.id == id } }

    private static func server(_ key: String, _ held: [(McpAgentInfo, McpEntry)], _ rules: McpKeyRules) -> McpServer {
        var fingerprints: [String] = []
        var byFingerprint: [String: (definition: McpDefinition, count: Int, first: Int)] = [:]
        for (index, (_, entry)) in held.enumerated() {
            guard let definition = entry.definition, let fp = entry.fingerprint else { continue }
            if let group = byFingerprint[fp] {
                byFingerprint[fp] = (group.definition, group.count + 1, group.first)
            } else {
                fingerprints.append(fp)
                byFingerprint[fp] = (definition, 1, index)
            }
        }
        let ordered = fingerprints.sorted { a, b in
            let ga = byFingerprint[a]!, gb = byFingerprint[b]!
            return ga.count != gb.count ? ga.count > gb.count : ga.first < gb.first
        }
        let groupOf = Dictionary(uniqueKeysWithValues: ordered.enumerated().map { ($1, $0) })
        let holders = held.map { info, entry in
            McpHolder(info: info, entry: entry,
                      group: entry.definition != nil ? entry.fingerprint.flatMap { groupOf[$0] } : nil)
        }
        let groups = ordered.enumerated().map { index, fp in
            McpDefinitionGroup(letter: letterOf(index), fingerprint: fp, definition: byFingerprint[fp]!.definition,
                               holders: holders.filter { $0.group == index })
        }
        let used = Set(groups.map(\.definition.transport))
        return McpServer(
            key: key,
            holders: holders,
            groups: groups,
            undescribed: holders.filter { $0.group == nil },
            transports: mcpTransportOrder.filter(used.contains),
            reserved: rules.reserved.contains(key) || holders.contains { $0.entry.reserved },
            hasProblems: holders.contains { holder in
                holder.entry.problems.contains(where: mcpIsNotableProblem) || (holder.info.editBlock?.isProblem ?? false)
            }
        )
    }
}

// MARK: - One agent, one server

enum McpReadOnlyReason: Hashable, Sendable {
    case agent(McpAgentBlock)
    case reserved
    /// A key twice in the file: the entry's name (field nil) or one inside it.
    case duplicate(field: String?)
    /// Read-only for a reason this build doesn't know.
    case entry
}

enum McpAddBlock: Hashable, Sendable {
    case agent(McpAgentBlock)
    /// No definition uses a transport the agent can hold.
    case transport([String])
    case key(McpKeyProblem)
    /// No agent has a definition Codeg could copy.
    case noDefinition
}

enum McpAgentServerState: Hashable, Sendable {
    case unreadable(McpAgentInfo)
    case present(McpAgentInfo, holder: McpHolder, readOnly: McpReadOnlyReason?)
    case absent(McpAgentInfo, choices: [Int], block: McpAddBlock?)
}

enum McpSwitchAction: Hashable, Sendable {
    case enable
    case disable
    /// No off flag: off removes the entry, once confirmed.
    case removeToDisable
    /// Write one of these definitions (group indexes).
    case add(choices: [Int])
}

struct McpSwitch: Hashable, Sendable {
    let checked: Bool
    /// Nil: the switch can't be flipped.
    let action: McpSwitchAction?
}

enum McpRules {
    /// Why an entry takes no op at all. A `settings.json` Codeg can't edit
    /// stops edits, not the switch.
    static func readOnlyReason(_ info: McpAgentInfo, _ entry: McpEntry) -> McpReadOnlyReason? {
        if let block = info.toggleBlock { return .agent(block) }
        if entry.reserved { return .reserved }
        if let duplicate = entry.problems.first(where: { $0.code == "duplicate_key" }) {
            return .duplicate(field: duplicate.field)
        }
        if entry.readOnly { return .entry }
        return nil
    }

    static func state(_ server: McpServer, _ info: McpAgentInfo, _ rules: McpKeyRules) -> McpAgentServerState {
        if let holder = server.holders.first(where: { $0.info.id == info.id }) {
            return .present(info, holder: holder, readOnly: readOnlyReason(info, holder.entry))
        }
        if info.unreadable { return .unreadable(info) }
        let choices = server.groups.indices.filter { info.transports.contains(server.groups[$0].definition.transport) }
        var block: McpAddBlock?
        if let edit = info.editBlock { block = .agent(edit) }
        else if server.groups.isEmpty { block = .noDefinition }
        else if choices.isEmpty { block = .transport(server.transports) }
        else if let problem = rules.problem(server.key) { block = .key(problem) }
        return .absent(info, choices: choices, block: block)
    }

    static func switchOf(_ state: McpAgentServerState) -> McpSwitch {
        switch state {
        case .unreadable:
            return McpSwitch(checked: false, action: nil)
        case .absent(_, let choices, let block):
            return McpSwitch(checked: false, action: block == nil ? .add(choices: choices) : nil)
        case .present(let info, let holder, let readOnly):
            if readOnly != nil { return McpSwitch(checked: holder.entry.enabled, action: nil) }
            if holder.entry.enabled {
                if info.inventory.canDisable {
                    return McpSwitch(checked: true, action: info.toggleBlock == nil ? .disable : nil)
                }
                return McpSwitch(checked: true, action: info.editBlock == nil ? .removeToDisable : nil)
            }
            return McpSwitch(checked: false,
                             action: info.inventory.canDisable && info.toggleBlock == nil ? .enable : nil)
        }
    }

    /// The agent's sessions leave this entry out although it's on: Codeg
    /// hands a `codeg_session` agent its servers at session start, minus
    /// remote ones its last session didn't declare. No session yet ≠ skipped.
    static func isSkippedInSessions(_ info: McpAgentInfo, _ entry: McpEntry) -> Bool {
        guard info.inventory.delivery == "codeg_session", let caps = info.inventory.sessionCapabilities else { return false }
        switch entry.definition {
        case .http: return !caps.http
        case .sse: return !caps.sse
        default: return false
        }
    }

    /// The agents a server can be removed from or renamed in.
    static func editableHolders(_ model: McpModel, key: String) -> [McpAppType] {
        guard let server = model.server(key) else { return [] }
        var seen = Set<String>()
        return server.holders.compactMap { holder in
            guard holder.info.known, holder.info.editBlock == nil,
                  case .present(_, _, nil) = state(server, holder.info, model.rules),
                  seen.insert(holder.info.id).inserted else { return nil }
            return holder.info.agent
        }
    }
}

// MARK: - Targets

enum McpTargetBlock: Hashable, Sendable {
    case agent(McpAgentBlock)
    case transport(String)
    case key(McpKeyProblem)
    /// The agent has an entry of this name that takes no edits.
    case entry(McpReadOnlyReason)
}

extension McpRules {
    /// Why `info` can't be written `key` over `transport` (`setTargetBlock`).
    /// `newKey` applies the rule for new names to an agent without the key.
    static func setTargetBlock(_ info: McpAgentInfo, transport: String, key: String?,
                               rules: McpKeyRules, newKey: Bool = false) -> McpTargetBlock? {
        if let block = info.editBlock { return .agent(block) }
        if !info.transports.contains(transport) { return .transport(transport) }
        guard let key, !key.isEmpty else { return nil }
        let held = info.inventory.entries.filter { $0.key == key }
        for entry in held {
            if let reason = readOnlyReason(info, entry) { return .entry(reason) }
        }
        if held.isEmpty, newKey, let problem = rules.problem(key) { return .key(problem) }
        return nil
    }

    /// A NEW server goes by default to the installed agents that can hold its
    /// transport — never to every agent (a server and its secrets go only
    /// where asked).
    static func defaultCreateTargets(_ model: McpModel, transport: String) -> [McpAppType] {
        model.agents.compactMap { info in
            info.known && info.installed == true
                && setTargetBlock(info, transport: transport, key: nil, rules: model.rules) == nil ? info.agent : nil
        }
    }
}

// MARK: - Ops

enum McpOps {
    /// The agents `ops` names, in first-appearance order (the engine's).
    static func agents(_ ops: [McpOp]) -> [McpAppType] {
        var seen = Set<McpAppType>()
        return ops.map(\.agent).filter { seen.insert($0).inserted }
    }

    /// Each agent's `config.basis` from the inventory; an unreadable file
    /// has none, and the engine says so for it.
    static func basis(_ inventory: McpInventory, _ agents: [McpAppType]) -> [String: String] {
        var basis: [String: String] = [:]
        for agent in agents {
            if let b = inventory.agents.first(where: { $0.agent == agent })?.config.basis { basis[agent.rawValue] = b }
        }
        return basis
    }

    /// The basis a preflight found — the files as the user was shown them.
    static func basis(from result: McpApplyResult) -> [String: String] {
        var basis: [String: String] = [:]
        for agent in result.agents where agent.agent.isKnown {
            if let b = agent.basis { basis[agent.agent.rawValue] = b }
        }
        return basis
    }

    static func set(_ key: String, _ definition: McpDefinition, _ agents: [McpAppType]) -> [McpOp] {
        agents.map { McpOp(agent: $0, key: key, action: .set(definition)) }
    }

    static func remove(_ key: String, _ agents: [McpAppType]) -> [McpOp] {
        agents.map { McpOp(agent: $0, key: key, action: .remove) }
    }

    static func rename(_ key: String, to newKey: String, _ agents: [McpAppType]) -> [McpOp] {
        agents.map { McpOp(agent: $0, key: key, action: .rename(newKey: newKey)) }
    }

    static func enable(_ key: String, _ agent: McpAppType, _ enabled: Bool) -> McpOp {
        McpOp(agent: agent, key: key, action: .setEnabled(enabled))
    }
}

/// What a dialog would send: its ops and the basis each named agent was
/// read with.
struct McpPlan: Hashable, Sendable {
    let ops: [McpOp]
    let basis: [String: String]

    init(ops: [McpOp], inventory: McpInventory) {
        self.ops = ops
        basis = McpOps.basis(inventory, McpOps.agents(ops))
    }

    init(ops: [McpOp], basis: [String: String]) {
        self.ops = ops
        self.basis = basis
    }
}

// MARK: - Results

enum McpHeadline: Equatable, Sendable {
    case ready, blocked, saved, changedElsewhere, busy, invalid, writeFailed
    /// An outcome this build doesn't know — never read as success.
    case unknown

    init(_ result: McpApplyResult) {
        switch result.outcome {
        case "preflight": self = result.ok ? .ready : .blocked
        case "applied": self = result.ok ? .saved : .unknown
        case "changed_elsewhere": self = .changedElsewhere
        case "busy": self = .busy
        case "invalid": self = .invalid
        case "write_failed": self = .writeFailed
        default: self = .unknown
        }
    }
}

extension McpAgentResult {
    /// This agent's part went well.
    var isFine: Bool { ["ready", "unchanged", "written"].contains(status) }
    /// The file was written and is not as it was before — kept (`written`)
    /// or left after a failed undo (`restore_skipped` / `restore_failed`).
    var changedFile: Bool { ["written", "restore_skipped", "restore_failed"].contains(status) }
}

// MARK: - Secrets

/// Which values are secrets, and how they are shown masked (`secrets.ts`).
/// The engine returns env and headers in clear text (they are in clear in
/// the agents' files), so hiding them in a read-only view is the page's job
/// (plan U6) — the editor shows them as they are.
enum McpSecrets {
    static let mask = "••••••••"

    static func isSecretName(_ name: String) -> Bool {
        name.range(of: "key|token|secret|passw(or)?d|credential|auth|cookie",
                   options: [.regularExpression, .caseInsensitive]) != nil
    }

    static func looksLikeToken(_ value: String) -> Bool {
        value.trimmingCharacters(in: .whitespaces)
            .range(of: "^(?:gh[pousr]_|github_pat_|glpat-|sk-|xox[abprs]-|AKIA[0-9A-Z]{12,})", options: .regularExpression) != nil
    }

    static func isSecretEntry(_ name: String, _ value: String) -> Bool {
        isSecretName(name) || looksLikeToken(value)
    }

    /// The secret part of `args[index]` as an offset where it starts (the
    /// rest of the argument is secret), or nil.
    static func secretArgStart(_ args: [String], _ index: Int) -> Int? {
        guard args.indices.contains(index), !args[index].isEmpty else { return nil }
        let arg = args[index]
        if index > 0 {
            let previous = args[index - 1]
            if previous.range(of: #"^--?[\w.-]+$"#, options: .regularExpression) != nil,
               isSecretName(previous.replacingOccurrences(of: #"^--?"#, with: "", options: .regularExpression)) {
                return 0
            }
        }
        if let re = try? NSRegularExpression(pattern: #"^(--?)?([\w.-]+)(=|:\s*)(.*)$"#, options: [.dotMatchesLineSeparators]),
           let m = re.firstMatch(in: arg, range: NSRange(arg.startIndex..., in: arg)),
           let name = Range(m.range(at: 2), in: arg), let value = Range(m.range(at: 4), in: arg),
           isSecretName(String(arg[name])), !arg[value].isEmpty {
            return arg.distance(from: arg.startIndex, to: value.lowerBound)
        }
        if let bearer = arg.range(of: #"^(bearer|basic|token)\s+"#, options: [.regularExpression, .caseInsensitive]),
           bearer.upperBound < arg.endIndex {
            return arg.distance(from: arg.startIndex, to: bearer.upperBound)
        }
        return looksLikeToken(arg) ? 0 : nil
    }

    static func maskArg(_ args: [String], _ index: Int) -> String {
        let arg = args[index]
        guard let start = secretArgStart(args, index) else { return arg }
        return String(arg.prefix(start)) + mask
    }

    /// A URL with a password before the host, or a secret-named / token-
    /// looking query value, masked; otherwise as written.
    static func maskUrl(_ url: String) -> String {
        guard let components = URLComponents(string: url), components.scheme != nil else {
            return looksLikeToken(url) ? mask : url
        }
        var out = url
        if components.password != nil, let re = try? NSRegularExpression(pattern: #"^([a-z][\w+.-]*://[^:/@]*:)[^@/]*@"#, options: .caseInsensitive) {
            out = re.stringByReplacingMatches(in: out, range: NSRange(out.startIndex..., in: out), withTemplate: "$1\(mask)@")
        }
        guard let q = out.firstIndex(of: "?") else { return out }
        let afterQ = out.index(after: q)
        let end = out[afterQ...].firstIndex(of: "#") ?? out.endIndex
        let pairs = out[afterQ..<end].split(separator: "&", omittingEmptySubsequences: false).map { pair -> String in
            guard let eq = pair.firstIndex(of: "=") else { return String(pair) }
            let name = String(pair[..<eq])
            let value = String(pair[pair.index(after: eq)...])
            let decodedName = name.replacingOccurrences(of: "+", with: " ").removingPercentEncoding ?? name
            let decodedValue = value.replacingOccurrences(of: "+", with: " ").removingPercentEncoding ?? value
            return !decodedValue.isEmpty && isSecretEntry(decodedName, decodedValue) ? "\(name)=\(mask)" : String(pair)
        }
        return String(out[..<afterQ]) + pairs.joined(separator: "&") + String(out[end...])
    }

    static func hasSecrets(_ definition: McpDefinition) -> Bool {
        switch definition {
        case .stdio(_, let args, let env):
            return env.contains { isSecretEntry($0.key, $0.value) } || args.indices.contains { secretArgStart(args, $0) != nil }
        case .http(let url, let headers), .sse(let url, let headers):
            return headers.contains { isSecretEntry($0.key, $0.value) } || maskUrl(url) != url
        }
    }
}

// MARK: - Paste

/// A pasted server's place in the paste sheet: the name it is added under
/// (the pasted key, or what the user typed) and whether it is ticked.
struct McpPasteChoice: Hashable, Sendable {
    var name: String
    var chosen: Bool
}

enum McpPasteIssue: Hashable, Sendable {
    case key(McpKeyProblem)
    case repeated
}

enum McpPaste {
    static func choices(_ snippet: McpSnippet) -> [McpPasteChoice] {
        // An entry the engine read with problems (headers that weren't a
        // map, an args list with non-text) starts unticked: what would be
        // written isn't quite what was pasted.
        snippet.servers.map { McpPasteChoice(name: $0.key ?? "", chosen: $0.definition != nil && $0.problems.isEmpty) }
    }

    static func issue(_ snippet: McpSnippet, _ choices: [McpPasteChoice], _ index: Int, _ rules: McpKeyRules) -> McpPasteIssue? {
        guard choices.indices.contains(index), choices[index].chosen, snippet.servers[index].definition != nil else { return nil }
        let name = choices[index].name.trimmingCharacters(in: .whitespaces)
        if let problem = rules.problem(name) { return .key(problem) }
        let repeated = choices.indices.contains { other in
            other != index && choices[other].chosen && snippet.servers[other].definition != nil
                && choices[other].name.trimmingCharacters(in: .whitespaces) == name
        }
        return repeated ? .repeated : nil
    }

    /// The installed agents Codeg can write.
    static func defaultTargets(_ model: McpModel) -> [McpAppType] {
        model.agents.compactMap { $0.known && $0.installed == true && $0.editBlock == nil ? $0.agent : nil }
    }

    /// Where one pasted server goes, and where not and why.
    static func targets(_ snippet: McpSnippet, _ index: Int, name: String, _ targets: [McpAppType],
                        _ model: McpModel) -> (agents: [McpAppType], skipped: [(McpAppType, McpTargetBlock)]) {
        guard let definition = snippet.servers[index].definition else { return ([], []) }
        var agents: [McpAppType] = []
        var skipped: [(McpAppType, McpTargetBlock)] = []
        let trimmed = name.trimmingCharacters(in: .whitespaces)
        for agent in targets {
            let block: McpTargetBlock? = model.agent(agent.rawValue).map {
                McpRules.setTargetBlock($0, transport: definition.transport, key: trimmed.isEmpty ? nil : trimmed, rules: model.rules)
            } ?? .agent(.unknownAgent)
            if let block { skipped.append((agent, block)) } else { agents.append(agent) }
        }
        return (agents, skipped)
    }

    static func ready(_ snippet: McpSnippet, _ choices: [McpPasteChoice], _ targets: [McpAppType], _ model: McpModel) -> Bool {
        var any = false
        for index in snippet.servers.indices where choices.indices.contains(index) && choices[index].chosen
            && snippet.servers[index].definition != nil {
            if issue(snippet, choices, index, model.rules) != nil { return false }
            if Self.targets(snippet, index, name: choices[index].name, targets, model).agents.isEmpty { return false }
            any = true
        }
        return any
    }

    static func ops(_ snippet: McpSnippet, _ choices: [McpPasteChoice], _ targets: [McpAppType], _ model: McpModel) -> [McpOp] {
        snippet.servers.indices.flatMap { index -> [McpOp] in
            guard choices.indices.contains(index), choices[index].chosen,
                  let definition = snippet.servers[index].definition,
                  issue(snippet, choices, index, model.rules) == nil else { return [] }
            let agents = Self.targets(snippet, index, name: choices[index].name, targets, model).agents
            return McpOps.set(choices[index].name.trimmingCharacters(in: .whitespaces), definition, agents)
        }
    }
}

// MARK: - The editor

/// What an editor opened on, for an existing definition: the agents that held
/// it and its fingerprint — what "changed elsewhere" is measured against.
struct McpEditorOrigin: Hashable, Sendable {
    let letter: String?
    let snapshot: [String: String]

    init(server: McpServer, group: McpDefinitionGroup) {
        letter = server.groups.count > 1 ? group.letter : nil
        var snapshot: [String: String] = [:]
        for holder in group.holders where holder.info.known {
            if let fp = holder.entry.fingerprint { snapshot[holder.info.id] = fp }
        }
        self.snapshot = snapshot
    }

    enum Drift: Equatable { case changed, removed }

    /// The definition being edited changed in one of its agents since the
    /// editor opened: another one is there now, or it's gone. Other entries
    /// of the same files aren't this editor's business.
    func drift(_ server: McpServer?) -> Drift? {
        var removed = false
        for (agent, fingerprint) in snapshot {
            guard let holder = server?.holders.first(where: { $0.info.id == agent }) else {
                removed = true
                continue
            }
            if holder.entry.fingerprint != fingerprint { return .changed }
        }
        return removed ? .removed : nil
    }
}

enum McpJSONDraft {
    /// The transport the editor's text names, read the way the engine
    /// would: `type`, else a command (stdio) or a URL (http). Nil while the
    /// text isn't a JSON object. Only for the "Apply to" list while typing —
    /// the definition saved is the one `mcp_parse_snippet` reads.
    static func transport(_ text: String) -> String? {
        guard case .object(let object)? = JSONValue.parse(text) else { return nil }
        if let type = object["type"]?.stringValue?.lowercased() {
            if type.filter({ $0.isLetter || $0.isNumber }) == "streamablehttp" { return "http" }
            return type
        }
        if object["command"] != nil { return "stdio" }
        if object["url"] != nil { return "http" }
        return nil
    }

    /// The one definition the parsed text holds, or why not.
    enum Reading: Equatable {
        /// With the problems the engine found reading it — e.g. `headers`
        /// given as a list, read as no headers (`invalid_headers`). A reading
        /// with problems is not what was typed: shown, and saved only once
        /// the user accepts it as read.
        case definition(McpDefinition, problems: [McpIssue])
        /// Not a server — the engine's problems say why.
        case problems([McpIssue])
        /// The text names several servers: use Paste for that.
        case several
    }

    /// A reading the user accepted "as read": only for exactly the input
    /// that was shown and exactly what the engine made of it.
    struct Acceptance: Equatable {
        let text: String
        let definition: McpDefinition
        let issues: [McpIssue]

        func covers(text: String, definition: McpDefinition, issues: [McpIssue]) -> Bool {
            self.text == text && self.definition == definition && self.issues == issues
        }
    }

    static func reading(_ snippet: McpSnippet) -> Reading {
        if snippet.servers.count > 1 { return .several }
        if let server = snippet.servers.first {
            if let definition = server.definition {
                return .definition(definition, problems: server.problems + snippet.problems)
            }
            return .problems(server.problems + snippet.problems)
        }
        return .problems(snippet.problems)
    }
}

// MARK: - Drift

/// Whether what a dialog writes over has changed since it opened. Every
/// (agent, key) an op touches — the rename target too — is compared in the
/// inventory the dialog opened on and the one on show now, ABSENT ones
/// included: a server added elsewhere under the name being created, a
/// definition replaced, an entry removed. The engine's basis only says a file
/// changed; this says the user's own target did.
enum McpDrift {
    /// How much of an entry counts. A `set` replaces only the definition
    /// (the engine keeps the entry's own fields), so a change there is what
    /// matters; a `remove` or `rename` takes the whole entry, so ANY change
    /// to it — a `tool_timeout_sec` edited on the desktop, the switch — does.
    ///
    /// `file`: the agent's whole config file (its basis), for a destructive
    /// op (a remove, a set over an entry that's there). A file can change in
    /// a way the inventory doesn't show — Codex's `[mcp.servers.fs]` added
    /// beside a listed `[mcp_servers.fs]` — and a remove over the new basis
    /// deletes both. Such a change (basis moved, no listed entry of the agent
    /// did) needs the user's say before the newer basis is used.
    enum Depth: Hashable, Sendable { case definition, entry, file }

    struct Target: Hashable, Sendable {
        let agent: McpAppType
        let key: String
        let depth: Depth
    }

    /// What a target holds, as compared: nil when the agent isn't listed or
    /// its file can't be read; `[]` when the key is absent.
    struct State: Hashable, Sendable { let value: [String]? }

    static func state(_ inventory: McpInventory, _ target: Target) -> State {
        guard let row = inventory.agents.first(where: { $0.agent == target.agent }),
              row.config.status != "unreadable" else { return State(value: nil) }
        if target.depth == .file { return State(value: [row.config.basis ?? ""]) }
        return State(value: row.entries.filter { $0.key == target.key }.map { entry in
            target.depth == .definition
                ? entry.fingerprint
                    ?? "undescribed:\(entry.problems.map(\.code))\(JSONValue.object(entry.extra).canonicalString)"
                : whole(entry)
        })
    }

    /// Every entry the inventory lists for `agent`, whole.
    private static func listed(_ inventory: McpInventory, _ agent: McpAppType) -> [String]? {
        inventory.agents.first(where: { $0.agent == agent }).map { $0.entries.map(whole) }
    }

    /// The whole entry, every field the inventory reports.
    private static func whole(_ entry: McpEntry) -> String {
        JSONValue.object([
            "definition": .string(entry.definition?.prettyJSON ?? ""),
            "extra": .object(entry.extra),
            "enabled": .bool(entry.enabled),
            "read_only": .bool(entry.readOnly),
            "reserved": .bool(entry.reserved),
            "legacy": .bool(entry.legacy),
            "problems": .array(entry.problems.map {
                .string("\($0.code)|\($0.field ?? "")|\($0.detail ?? "")")
            }),
        ]).canonicalString
    }

    static func targets(_ ops: [McpOp]) -> [Target] {
        var seen = Set<Target>()
        return ops.flatMap { op -> [Target] in
            switch op.action {
            case .set: [Target(agent: op.agent, key: op.key, depth: .definition),
                        Target(agent: op.agent, key: op.key, depth: .file)]
            case .remove: [Target(agent: op.agent, key: op.key, depth: .entry),
                           Target(agent: op.agent, key: op.key, depth: .file)]
            case .setEnabled: [Target(agent: op.agent, key: op.key, depth: .entry)]
            case .rename(let newKey): [Target(agent: op.agent, key: op.key, depth: .entry),
                                       Target(agent: op.agent, key: newKey, depth: .entry)]
            }
        }.filter { seen.insert($0).inserted }
    }

    /// The targets whose state now differs from `baseline`, with the state
    /// they have now (what "keep my version" accepts). A `file` target
    /// counts only when the inventory can't account for the move — the basis
    /// changed while every entry listed for the agent stayed as it was in
    /// `opened` — and, for a set, only over an entry that's there (a set that
    /// creates replaces nothing).
    static func changes(_ ops: [McpOp], baseline: (Target) -> State, opened: McpInventory?,
                        now: McpInventory) -> [Target: State] {
        var out: [Target: State] = [:]
        let setTargets = Set(ops.compactMap { op -> String? in
            if case .set = op.action { return "\(op.agent.rawValue)\u{1F}\(op.key)" }
            return nil
        })
        for target in targets(ops) {
            let current = state(now, target)
            guard baseline(target) != current else { continue }
            if target.depth == .file {
                if setTargets.contains("\(target.agent.rawValue)\u{1F}\(target.key)"),
                   state(now, Target(agent: target.agent, key: target.key, depth: .definition)).value?.isEmpty ?? true {
                    continue
                }
                if let opened, listed(opened, target.agent) != listed(now, target.agent) { continue }
            }
            out[target] = current
        }
        return out
    }

    /// The agents among `changes`, each once, in op order.
    static func agents(_ changes: [Target: State], ops: [McpOp]) -> [McpAppType] {
        var seen = Set<McpAppType>()
        return targets(ops).compactMap { target in
            changes[target] != nil && seen.insert(target.agent).inserted ? target.agent : nil
        }
    }

    static func changedAgents(_ ops: [McpOp], opened: McpInventory, now: McpInventory) -> [McpAppType] {
        agents(changes(ops, baseline: { state(opened, $0) }, opened: opened, now: now), ops: ops)
    }
}
