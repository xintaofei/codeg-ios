import Foundation

// The board's P4 wire types: what a delivery commits, a project's forge
// repository, its issues and pull requests, and a to-do made from one. All
// snake_case on the wire (none of these structs renames), decoded with the
// raw decoder.

/// One file the task's worktree holds uncommitted (`WorkTaskUncommittedFile`):
/// what a delivery commits first. `status` is one letter (`A`, `M`, `D`, `R`).
struct WorkTaskUncommittedFile: Decodable, Hashable, Sendable, Identifiable {
    var file: String
    var status: String
    var id: String { file }

    init(file: String, status: String = "M") {
        self.file = file
        self.status = status
    }

    enum CodingKeys: String, CodingKey { case file, status }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        file = try c.decode(String.self, forKey: .file)
        status = try c.decodeIfPresent(String.self, forKey: .status) ?? ""
    }
}

/// A project folder's forge repository as `folder_forge_remote` derives it
/// from its `origin` (`commands/forge.rs` `ForgeRemote`). `supported` is
/// false for a host codeg doesn't know as a forge.
struct ForgeRemote: Decodable, Hashable, Sendable {
    var serverHost: String
    var ownerRepo: String
    var remoteURL: String
    var webOrigin: String?
    /// `github` / `gitlab` / `gitea` / `cnb`.
    var provider: String
    var supported: Bool

    init(serverHost: String, ownerRepo: String, remoteURL: String = "", webOrigin: String? = nil,
         provider: String = "github", supported: Bool = true) {
        self.serverHost = serverHost
        self.ownerRepo = ownerRepo
        self.remoteURL = remoteURL
        self.webOrigin = webOrigin
        self.provider = provider
        self.supported = supported
    }

    enum CodingKeys: String, CodingKey {
        case serverHost = "server_host"
        case ownerRepo = "owner_repo"
        case remoteURL = "remote_url"
        case webOrigin = "web_origin"
        case provider, supported
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        serverHost = try c.decodeIfPresent(String.self, forKey: .serverHost) ?? ""
        ownerRepo = try c.decodeIfPresent(String.self, forKey: .ownerRepo) ?? ""
        remoteURL = try c.decodeIfPresent(String.self, forKey: .remoteURL) ?? ""
        webOrigin = try c.decodeIfPresent(String.self, forKey: .webOrigin)
        provider = try c.decodeIfPresent(String.self, forKey: .provider) ?? ""
        supported = try c.decodeIfPresent(Bool.self, forKey: .supported) ?? false
    }

    /// Where a push lands, as the server builds it: the account's web root
    /// (scheme, host, port, mount path) and the repository —
    /// `{web_origin}/{owner_repo}` (`forge/deliver.rs` `push_work_branch`).
    var destinationURL: String {
        var origin = webOrigin?.trimmingCharacters(in: .whitespaces) ?? ""
        if origin.isEmpty { origin = "https://\(serverHost)" }
        while origin.hasSuffix("/") { origin.removeLast() }
        return "\(origin)/\(ownerRepo)"
    }

    /// The same destination a push would go to — the whole resolved address:
    /// two instances with the same host and repository slug but another
    /// port or mount path (an account re-pointed meanwhile) are not the same.
    func sameDestination(as other: ForgeRemote?) -> Bool {
        guard let other else { return false }
        return Self.normalized(destinationURL) == Self.normalized(other.destinationURL)
            && serverHost == other.serverHost && provider == other.provider && supported == other.supported
    }

    /// Scheme and host compare without case (URLs do); the port, mount path
    /// and repository as written.
    private static func normalized(_ url: String) -> String {
        guard var parts = URLComponents(string: url) else { return url }
        parts.scheme = parts.scheme?.lowercased()
        parts.host = parts.host?.lowercased()
        return parts.string ?? url
    }
}

/// One label of a forge item.
struct ForgeLabel: Decodable, Hashable, Sendable {
    var name: String
    var color: String?
}

/// One row of a project's forge list (`ForgeIssueRow`): an issue, or a pull
/// request (`isPR`).
struct ForgeIssueRow: Decodable, Hashable, Sendable, Identifiable {
    var number: Int
    var title: String
    /// Capped body from the list payload — the trigger snapshot's source.
    var body: String?
    var state: String
    var draft: Bool
    var labels: [ForgeLabel]
    var author: String?
    var updatedAt: String?
    var htmlURL: String
    var isPR: Bool
    var comments: Int
    var id: Int { number }

    init(number: Int, title: String = "", body: String? = nil, state: String = "open", draft: Bool = false,
         labels: [ForgeLabel] = [], author: String? = nil, updatedAt: String? = nil, htmlURL: String = "",
         isPR: Bool = false, comments: Int = 0) {
        self.number = number
        self.title = title
        self.body = body
        self.state = state
        self.draft = draft
        self.labels = labels
        self.author = author
        self.updatedAt = updatedAt
        self.htmlURL = htmlURL
        self.isPR = isPR
        self.comments = comments
    }

    enum CodingKeys: String, CodingKey {
        case number, title, body, state, draft, labels, author, comments
        case updatedAt = "updated_at"
        case htmlURL = "html_url"
        case isPR = "is_pr"
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        number = try c.decode(Int.self, forKey: .number)
        title = try c.decodeIfPresent(String.self, forKey: .title) ?? ""
        body = try c.decodeIfPresent(String.self, forKey: .body)
        state = try c.decodeIfPresent(String.self, forKey: .state) ?? ""
        draft = try c.decodeIfPresent(Bool.self, forKey: .draft) ?? false
        labels = (try? c.decodeIfPresent([ForgeLabel].self, forKey: .labels)) ?? []
        author = try c.decodeIfPresent(String.self, forKey: .author)
        updatedAt = try c.decodeIfPresent(String.self, forKey: .updatedAt)
        htmlURL = try c.decodeIfPresent(String.self, forKey: .htmlURL) ?? ""
        isPR = try c.decodeIfPresent(Bool.self, forKey: .isPR) ?? false
        comments = try c.decodeIfPresent(Int.self, forKey: .comments) ?? 0
    }
}

/// One page of it (`ForgeIssueList`).
struct ForgeIssueList: Decodable, Hashable, Sendable {
    var rows: [ForgeIssueRow]
    var page: Int
    var hasNext: Bool
    var incomplete: Bool

    init(rows: [ForgeIssueRow], page: Int = 1, hasNext: Bool = false, incomplete: Bool = false) {
        self.rows = rows
        self.page = page
        self.hasNext = hasNext
        self.incomplete = incomplete
    }

    enum CodingKeys: String, CodingKey {
        case rows, page, incomplete
        case hasNext = "has_next"
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        rows = try c.decodeIfPresent([ForgeIssueRow].self, forKey: .rows) ?? []
        page = try c.decodeIfPresent(Int.self, forKey: .page) ?? 1
        hasNext = try c.decodeIfPresent(Bool.self, forKey: .hasNext) ?? false
        incomplete = try c.decodeIfPresent(Bool.self, forKey: .incomplete) ?? false
    }
}

/// `work_task_create_from_forge`'s answer (tagged by `outcome`): the new task,
/// the live one already handling the item, or a repository mismatch.
enum ForgeCreateResult: Equatable, Sendable {
    case created(WorkTask)
    case duplicate(existing: WorkTask)
    case folderMismatch(folderRemote: ForgeRemote?)

    static func decode(_ data: Data) throws -> ForgeCreateResult {
        let object = try CodegJSON.rawDecoder.decode([String: JSONValue].self, from: data)
        func task(_ key: String) throws -> WorkTask {
            guard let value = object[key] else { throw APIError.decoding("work_task_create_from_forge: no \(key)") }
            return try WorkTask.decode(try JSONEncoder().encode(value))
        }
        switch object["outcome"]?.stringValue {
        case "created": return .created(try task("task"))
        case "duplicate": return .duplicate(existing: try task("existing"))
        case "folder_mismatch":
            guard let remote = object["folder_remote"], remote != .null else { return .folderMismatch(folderRemote: nil) }
            return .folderMismatch(folderRemote: try CodegJSON.rawDecoder.decode(ForgeRemote.self, from: try JSONEncoder().encode(remote)))
        case let other:
            throw APIError.decoding("work_task_create_from_forge: unknown outcome \(other ?? "nil")")
        }
    }
}

extension JSONValue {
    /// The object's members, or nil.
    var objectValue: [String: JSONValue]? {
        if case .object(let o) = self { return o }
        return nil
    }
}
