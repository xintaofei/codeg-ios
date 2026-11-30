import Foundation

/// The V2 provider page's rules apart from any view (the desktop's
/// `model-provider-dialog.tsx` / `model-provider-settings.tsx`): templates,
/// model fetching, the list's format filter, and the local checks made before
/// a write the server would refuse.
extension String {
    /// Byte for byte, unlike `==` (which treats canonically equivalent text —
    /// a composed and a decomposed "é" — as equal): what decides whether a
    /// value the server stores changed, and so whether a write goes out.
    func sameBytes(_ other: String) -> Bool { utf8.elementsEqual(other.utf8) }
}

extension Array where Element == String {
    func sameBytes(_ other: [String]) -> Bool {
        count == other.count && zip(self, other).allSatisfy { $0.sameBytes($1) }
    }
}

extension ProviderEndpoint {
    func sameBytes(_ other: ProviderEndpoint) -> Bool {
        self.protocol == other.protocol && baseUrl.sameBytes(other.baseUrl)
    }
}

enum ProviderEditing {
    // MARK: Templates

    /// The name after picking `next`: it follows the template until the user
    /// typed their own — blank, or still the previous template's label.
    static func nameAfterPreset(current: String, previous: ProviderPreset?, next: ProviderPreset) -> String {
        let trimmed = current.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.isEmpty || current == previous?.label { return next.label }
        return current
    }

    /// `presetId` for an update: nil when unchanged, `""` to clear one.
    static func presetChange(existing: String?, chosen: String?) -> String? {
        let before = existing.flatMap { $0.isEmpty ? nil : $0 }
        if let before, let chosen, before.sameBytes(chosen) { return nil }
        if before == nil, chosen == nil { return nil }
        return chosen ?? ""
    }

    // MARK: Fetching models

    /// The endpoint models are listed through: the first with a URL.
    static func listingEndpoint(_ endpoints: [ProviderEndpoint]) -> ProviderEndpoint? {
        endpoints.first { !$0.baseUrl.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty && $0.protocol.isKnown }
    }

    /// A base URL as compared with a saved one, worked on the text itself
    /// (no decoding: `%2F` stays `%2F`): trimmed; the scheme and host with
    /// their ASCII letters lower-cased and nothing else touched; the path's
    /// literal trailing slashes dropped; the path and query otherwise exactly
    /// as written. Split the way Codeg's URL parser (WHATWG) splits an
    /// http(s) URL: the host ends at the first `/`, `\`, `?` or `#` — a
    /// backslash is a path separator there, never part of the host.
    static func normalizedUrl(_ url: String) -> String {
        let text = url.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let schemeEnd = text.range(of: "://"),
              text[..<schemeEnd.lowerBound].range(of: #"^[A-Za-z][A-Za-z0-9+.-]*$"#, options: .regularExpression) != nil
        else { return trimTrailingSlashes(text) }
        let scheme = asciiLowercased(text[..<schemeEnd.lowerBound])
        let special = ["http", "https", "ws", "wss", "ftp", "file"].contains(scheme)
        let afterScheme = text[schemeEnd.upperBound...]
        let authorityEnd = afterScheme.firstIndex(where: { $0 == "/" || $0 == "?" || $0 == "#" || (special && $0 == "\\") })
            ?? afterScheme.endIndex
        let authority = afterScheme[..<authorityEnd]
        // Credentials before the host keep their case; the host's ASCII doesn't.
        let host: String
        if let at = authority.lastIndex(of: "@") {
            host = String(authority[...at]) + asciiLowercased(authority[authority.index(after: at)...])
        } else {
            host = asciiLowercased(authority)
        }
        let rest = afterScheme[authorityEnd...]
        let pathEnd = rest.firstIndex(where: { $0 == "?" || $0 == "#" }) ?? rest.endIndex
        return scheme + "://" + host + trimTrailingSlashes(String(rest[..<pathEnd])) + rest[pathEnd...]
    }

    /// Only A–Z folded: no Unicode case mapping, no normalization.
    private static func asciiLowercased<S: StringProtocol>(_ text: S) -> String {
        String(String.UnicodeScalarView(text.unicodeScalars.map { scalar in
            (65...90).contains(scalar.value) ? Unicode.Scalar(scalar.value + 32)! : scalar
        }))
    }

    private static func trimTrailingSlashes(_ text: String) -> String {
        var out = text
        while out.hasSuffix("/") { out.removeLast() }
        return out
    }

    /// Byte for byte — Swift's `==` treats canonically equivalent text
    /// (composed and decomposed `café`) as equal; Codeg encodes them apart.
    private static func sameBytes(_ a: String, _ b: String) -> Bool {
        a.utf8.elementsEqual(b.utf8)
    }

    /// `url` is one of `savedUrls`, as `normalizedUrl` compares them.
    static func isSavedUrl(_ url: String, _ savedUrls: [String]) -> Bool {
        let trimmed = url.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return false }
        // An unchanged saved URL always matches, however it is written.
        if savedUrls.contains(where: { sameBytes($0.trimmingCharacters(in: .whitespacesAndNewlines), trimmed) }) { return true }
        let target = normalizedUrl(trimmed)
        return savedUrls.contains { sameBytes(normalizedUrl($0), target) }
    }

    /// The URLs a provider row is saved with (its endpoints; a V1 row's URL).
    static func savedUrls(_ provider: ModelProviderInfo) -> [String] {
        provider.schema == .v2 ? provider.endpoints.map(\.baseUrl) : [provider.legacyApiUrl ?? provider.apiUrl]
    }

    /// Whose key lists the models at `url`:
    /// - a key typed here, sent inline;
    /// - else, on an edit, the provider's SAVED key (`kind: provider`) — but
    ///   only when `url` is one of the provider's saved endpoint URLs. The
    ///   server sends the stored key to whatever URL it's given, so a
    ///   template or address changed in the form (another vendor) must never
    ///   get it: then the key has to be typed.
    /// Nil when there's no key to use.
    static func keySource(editing providerId: Int?, savedUrls: [String], url: String,
                          typedKey: String) -> ListProviderModelsBody.KeySource? {
        let key = typedKey.trimmingCharacters(in: .whitespacesAndNewlines)
        if !key.isEmpty { return .inline(apiKey: key) }
        guard let providerId, isSavedUrl(url, savedUrls) else { return nil }
        return .provider(id: providerId, apiKey: nil)
    }

    static func modelsBody(endpoint: ProviderEndpoint, keySource: ListProviderModelsBody.KeySource) -> ListProviderModelsBody {
        ListProviderModelsBody(params: .init(
            protocol: endpoint.protocol.modelsProtocol,
            baseUrl: endpoint.baseUrl.trimmingCharacters(in: .whitespacesAndNewlines),
            keySource: keySource))
    }

    /// The models to save, in the user's order, each with the name and
    /// context window known for it (the server's list, or a fetch).
    static func entries(_ modelIds: [String], known: [ProviderModelEntry]) -> [ProviderModelEntry] {
        var byId: [String: ProviderModelEntry] = [:]
        for entry in known where byId[entry.id] == nil || byId[entry.id]?.name == nil {
            byId[entry.id] = entry
        }
        var seen = Set<String>()
        return modelIds.compactMap { raw in
            let id = raw.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !id.isEmpty, seen.insert(id).inserted else { return nil }
            return byId[id] ?? ProviderModelEntry(id: id)
        }
    }

    static func entry(_ model: ProviderModelList.Model) -> ProviderModelEntry {
        ProviderModelEntry(id: model.id, name: model.displayName, contextWindow: model.contextWindow)
    }

    // MARK: Local checks

    /// The bound agents an endpoint edit would leave with no format they can
    /// use on this provider — a warning before the server's
    /// `PROVIDER_ENDPOINT_IN_USE`. Moving an agent to another format it
    /// speaks is fine (the server migrates the binding), so only "none left"
    /// counts; an agent this build doesn't know isn't judged.
    static func agentsLosingAllFormats(_ boundAgents: [ProviderBoundAgent], endpoints: [ProviderEndpoint]) -> [AgentType] {
        let served = Set(endpoints.map(\.protocol))
        var seen = Set<AgentType>()
        return boundAgents.compactMap { bound in
            let speaks = ProviderBinding.protocols(bound.agentType)
            guard !speaks.isEmpty, !speaks.contains(where: served.contains),
                  seen.insert(bound.agentType).inserted else { return nil }
            return bound.agentType
        }
    }

    /// The agents that keep `provider` from being deleted, as the server's
    /// `PROVIDER_IN_USE` would name them (a V2 list's `bound_agents`).
    static func deleteBlockers(_ provider: ModelProviderInfo) -> [AgentType] {
        var seen = Set<AgentType>()
        return provider.boundAgents.map(\.agentType).filter { seen.insert($0).inserted }
    }

    /// The "In use by" names, joined the way the server joins them.
    static func names(_ agents: [AgentType]) -> String {
        agents.map(\.displayName).joined(separator: ", ")
    }

    // MARK: The list

    /// The providers serving `proto` (all of them for nil).
    static func filter(_ providers: [ModelProviderInfo], by proto: ProviderProtocol?) -> [ModelProviderInfo] {
        guard let proto else { return providers }
        return providers.filter { provider in provider.endpoints.contains { $0.protocol == proto } }
    }
}
