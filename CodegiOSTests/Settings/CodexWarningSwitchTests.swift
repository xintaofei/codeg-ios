import Foundation
import Testing
@testable import Codeg

/// Plan §B4: Codex's "suppress under-development warning" switch is the
/// root `suppress_unstable_features_warning` — on writes `= true`, off
/// deletes the line, nothing else in the file moves — offered from codeg 0.49.
@Suite struct CodexWarningSwitchTests {
    private let key = AgentTOML.codexSuppressUnstableFeaturesWarningKey

    @Test func readsTheRootKeyOnly() {
        #expect(AgentTOML.extractCodexToml("suppress_unstable_features_warning = true\n").suppressUnstableFeaturesWarning)
        #expect(AgentTOML.extractCodexToml("\"suppress_unstable_features_warning\" = true # quiet\n").suppressUnstableFeaturesWarning)
        #expect(!AgentTOML.extractCodexToml("suppress_unstable_features_warning = false\n").suppressUnstableFeaturesWarning)
        #expect(!AgentTOML.extractCodexToml("[profiles.x]\nsuppress_unstable_features_warning = true\n").suppressUnstableFeaturesWarning)
        #expect(!AgentTOML.extractCodexToml("").suppressUnstableFeaturesWarning)
    }

    @Test func onInsertsAtTheEndOfTheRootTable() {
        let text = "model = \"gpt-5\"\n\n[features]\nskills = true\n"
        #expect(AgentTOML.setRootBoolOrRemove(text, key, true)
            == "model = \"gpt-5\"\nsuppress_unstable_features_warning = true\n\n[features]\nskills = true\n")
        #expect(AgentTOML.setRootBoolOrRemove("", key, true) == "suppress_unstable_features_warning = true\n")
    }

    @Test func offDeletesTheLineAndNothingElse() {
        let text = "model = \"gpt-5\"  # mine\nsuppress_unstable_features_warning = true\n\n[features]\nskills = true\n"
        #expect(AgentTOML.setRootBoolOrRemove(text, key, nil)
            == "model = \"gpt-5\"  # mine\n\n[features]\nskills = true\n")
    }

    @Test func offLeavesASectionKeyAlone() {
        let text = "model = \"m\"\n[profiles.x]\nsuppress_unstable_features_warning = true\n"
        #expect(AgentTOML.setRootBoolOrRemove(text, key, nil) == text)
    }

    @Test func keepsCRLF() {
        let text = "model = \"m\"\r\n[features]\r\nskills = true\r\n"
        let on = AgentTOML.setRootBoolOrRemove(text, key, true)
        #expect(on == "model = \"m\"\r\nsuppress_unstable_features_warning = true\r\n[features]\r\nskills = true\r\n")
        #expect(AgentTOML.setRootBoolOrRemove(on, key, nil) == text)
    }

    @Test func rewritesAnExistingFalse() {
        #expect(AgentTOML.setRootBoolOrRemove("suppress_unstable_features_warning = false\n", key, true)
            == "suppress_unstable_features_warning = true\n")
    }

    @Test func structuredPatchKeepsTheKey() {
        var draft = AgentDraft()
        draft.codexConfigTomlText = AgentTOML.setRootBoolOrRemove("model = \"gpt-5\"\n", key, true)
        draft.model = "gpt-5.5"
        draft.reapply(.codex)
        #expect(AgentTOML.extractCodexToml(draft.codexConfigTomlText).suppressUnstableFeaturesWarning)
    }

    @MainActor @Test func offeredFromCodeg049() async {
        for (version, expected) in [("0.48.1", CapabilityState.unsupported), ("0.49.0", .supported)] {
            let caps = ServerCapabilities(fetcher: { _ in version })
            caps.setIdentity(ServerIdentity(profileID: UUID(), baseURL: URL(string: "http://h")!, token: "t"))
            await caps.fetchTask?.value
            #expect(caps.state(.codexSuppressWarningSwitch) == expected)
        }
    }

    // MARK: Review #6

    /// A header with a comment still ends the root table: the key never
    /// lands inside `[profiles.local]`.
    @Test func aCommentedHeaderEndsTheRootTable() {
        let text = "model = \"m\"\n[profiles.local] # Local overrides\nmodel_reasoning_effort = \"low\"\n"
        #expect(AgentTOML.setRootBoolOrRemove(text, key, true)
            == "model = \"m\"\nsuppress_unstable_features_warning = true\n[profiles.local] # Local overrides\nmodel_reasoning_effort = \"low\"\n")
        #expect(AgentTOML.tableHeader("[profiles.local] # Local overrides") == "profiles.local")
        #expect(AgentTOML.tableHeader("[[array.of]]") == "array.of")
        #expect(AgentTOML.tableHeader("model = \"[x]\"") == nil)
        #expect(!AgentTOML.extractCodexToml("[profiles.local] # c\nsuppress_unstable_features_warning = true\n")
            .suppressUnstableFeaturesWarning)
    }

    /// The root cause of the rebuilt file: a profile's model keys were read
    /// as the root's, so the structured patch wrote the profile's value at
    /// the root.
    @Test func modelKeysAreReadFromTheRootTableOnly() {
        let text = """
        model = "gpt-5"
        model_reasoning_effort = "high"

        [profiles.fast] # quick
        model = "gpt-5-mini"
        model_reasoning_effort = "low"
        model_provider = "other"
        """
        let values = AgentTOML.extractCodexToml(text)
        #expect(values.model == "gpt-5")
        #expect(values.modelReasoningEffort == .high)
        #expect(values.modelProvider == "")
        var draft = AgentDraft()
        draft.codexConfigTomlText = text
        draft.model = "gpt-5"
        draft.codexReasoningEffort = .high
        draft.reapply(.codex)
        #expect(draft.codexConfigTomlText.contains("model_reasoning_effort = \"high\""))
        #expect(draft.codexConfigTomlText.contains("model_reasoning_effort = \"low\""))
        #expect(draft.codexConfigTomlText.contains("model = \"gpt-5-mini\""))
    }

    /// Only the switch changed: one config write — that root line patched
    /// over the config.toml the server has NOW — and no env write.
    @MainActor @Test func aWarningOnlySavePatchesTheLatestFile() async throws {
        let opened = "model = \"gpt-5\"\n"
        let row = try AgentFixtures.agent(.codex, providerId: 7, protocol: "openai_responses", model: "gpt-5",
                                          codexConfigToml: opened)
        let backend = RecordingBackend(agents: [row])
        let model = AgentsSettingsModel(backend: backend)
        await model.load()
        let start = AgentDraft(agent: row)
        var draft = start
        draft.codexSuppressWarningEdit = true
        // The desktop edits config.toml meanwhile (and with a commented profile).
        let desktop = "model = \"gpt-5.5\"\r\n[profiles.local] # mine\r\nmodel_reasoning_effort = \"low\"\r\n"
        await backend.set(agents: [try AgentFixtures.agent(.codex, providerId: 7, protocol: "openai_responses",
                                                           model: "gpt-5", codexConfigToml: desktop)])
        #expect(await model.saveAgentConfig(.codex, draft: draft, openedDraft: start) == .saved)
        #expect(await backend.envWrites.isEmpty)
        let writes = await backend.configWrites
        #expect(writes.count == 1)
        #expect(writes.first?.codexConfigToml
            == "model = \"gpt-5.5\"\r\nsuppress_unstable_features_warning = true\r\n[profiles.local] # mine\r\nmodel_reasoning_effort = \"low\"\r\n")
        #expect(writes.first?.codexAuthJson == nil && writes.first?.configJson == nil)
    }

    /// With other edits too, the full save carries the switch as that one line.
    @MainActor @Test func aFullSaveCarriesTheSwitch() async throws {
        let row = try AgentFixtures.agent(.codex, codexConfigToml: "model = \"gpt-5\"\n")
        let backend = RecordingBackend(agents: [row])
        let model = AgentsSettingsModel(backend: backend)
        await model.load()
        let start = AgentDraft(agent: row)
        var draft = start
        draft.codexSuppressWarningEdit = true
        draft.codexSkills = true
        draft.reapply(.codex)
        #expect(await model.saveAgentConfig(.codex, draft: draft, openedDraft: start) == .saved)
        let toml = await backend.configWrites.first?.codexConfigToml ?? ""
        #expect(AgentTOML.extractCodexToml(toml).suppressUnstableFeaturesWarning)
        #expect(await backend.envWrites.count == 1)
    }

    // MARK: Round 2 #4

    /// A quoted header part may hold brackets: it still ends the root table.
    @Test func quotedHeadersAreHeaders() {
        #expect(AgentTOML.tableHeader(#"[profiles."work[1]"]"#) == #"profiles."work[1]""#)
        #expect(AgentTOML.tableHeader(#"[ profiles . 'a#b' ] # note"#) == "profiles.'a#b'")
        #expect(AgentTOML.tableHeader(#"[[ servers ]]"#) == "servers")
        #expect(AgentTOML.tableHeader(#"[profiles."open]"#) == nil)
        #expect(AgentTOML.tableHeader("[a] extra") == nil)
        let text = "model = \"m\"\n[profiles.\"work[1]\"]\nmodel_reasoning_effort = \"low\"\n"
        #expect(AgentTOML.setRootBoolOrRemove(text, key, true)
            == "model = \"m\"\nsuppress_unstable_features_warning = true\n[profiles.\"work[1]\"]\nmodel_reasoning_effort = \"low\"\n")
        #expect(AgentTOML.extractCodexToml(text).modelReasoningEffort != .low)
    }

    /// A `base_url` line inside a provider's multi-line `name` is the name's
    /// text: a structured save neither deletes it nor cuts the string open.
    @Test func multilineValuesAreNeverCutOpen() {
        let text = """
        model = "gpt-5"
        model_provider = "other"

        [model_providers.other]
        name = \"\"\"
        e.g.
        base_url = "https://example"
        \"\"\"
        """
        for url in ["", "https://real.example/v1"] {
            var draft = AgentDraft()
            draft.codexConfigTomlText = text
            draft.model = "gpt-5"
            draft.apiBaseUrl = url
            draft.reapply(.codex)
            let out = draft.codexConfigTomlText
            #expect(out.contains("e.g.\nbase_url = \"https://example\"\n\"\"\""), "\(out)")
            #expect(out.components(separatedBy: "\"\"\"").count == 3)
            #expect(AgentTOML.extractCodexToml(out).providerBaseUrls["other"] == (url.isEmpty ? nil : url))
        }
        // A value written as a multi-line string is replaced whole.
        let multi = AgentTOML.setRootString("model = \"\"\"\nold\n\"\"\"\nx = 1\n", "model", "new")
        #expect(multi == "model = \"new\"\nx = 1")
    }

    // MARK: Round 3 #4 / #5

    @Test func headerKeysAreDecoded() {
        #expect(AgentTOML.tableHeaderParts(#"[a."b.c"]"#)?.keys == ["a", "b.c"])
        #expect(AgentTOML.tableHeaderParts("[ a . b ]")?.keys == ["a", "b"])
        #expect(AgentTOML.tableHeaderParts(#"[profiles."work[1]"] # x"#)?.keys == ["profiles", "work[1]"])
        let array = AgentTOML.tableHeaderParts("[[arrays]]")
        #expect(array?.keys == ["arrays"] && array?.isArray == true)
        #expect(AgentTOML.tableHeaderParts(#"[a."b\"c"]"#)?.keys == ["a", "b\"c"])
        #expect(AgentTOML.tableHeaderParts("[a.'x\\y']")?.keys == ["a", "x\\y"])
        #expect(AgentTOML.tableHeaderParts("[a b]") == nil)
        #expect(AgentTOML.tableHeaderParts("[a.]") == nil)
    }

    @Test func everyStringFormDecodes() {
        #expect(AgentTOML.decodeTomlString(#""a\tb\u00e9" # c"#) == "a\tbé")
        #expect(AgentTOML.decodeTomlString(#"'C:\path'"#) == #"C:\path"#)
        #expect(AgentTOML.decodeTomlString("\"\"\"\nhttps://gw\\\n    .example/v1\"\"\"") == "https://gw.example/v1")
        #expect(AgentTOML.decodeTomlString("'''\nraw\\n'''") == "raw\\n")
        #expect(AgentTOML.decodeTomlString("\"\"\"a\"\"\"\"\"") == "a\"\"")
        #expect(AgentTOML.decodeTomlString("\"open") == nil)
    }

    /// A multi-line `base_url` reads as its value, and a save that doesn't
    /// edit it (here, only the reasoning effort) leaves it exactly as written.
    @Test func aMultilineBaseUrlIsReadAndKept() {
        let text = """
        model = "gpt-5"
        model_provider = "mine"

        [model_providers.mine]
        base_url = \"\"\"
        https://gw.example/v1\"\"\"
        """
        let values = AgentTOML.extractCodex(authJsonText: "", configTomlText: text)
        #expect(values.apiBaseUrl == "https://gw.example/v1")
        #expect(AgentTOML.extractCodexToml(text).providerBaseUrls["mine"] == "https://gw.example/v1")
        var draft = AgentDraft()
        draft.codexConfigTomlText = text
        draft.model = "gpt-5"
        draft.apiBaseUrl = values.apiBaseUrl
        draft.codexReasoningEffort = .high
        draft.reapply(.codex)
        #expect(draft.codexConfigTomlText.contains("base_url = \"\"\"\nhttps://gw.example/v1\"\"\""))
        draft.apiBaseUrl = "https://other.example/v1"
        draft.reapply(.codex)
        #expect(draft.codexConfigTomlText.contains("base_url = \"https://other.example/v1\""))
        #expect(!draft.codexConfigTomlText.contains("\"\"\""))
    }

    /// `[model_providers."mine"] # local` is the table for `mine`: updated in
    /// place, never a second `[model_providers.mine]`.
    @Test func aQuotedProviderTableIsUpdatedInPlace() {
        let text = """
        model = "gpt-5"
        model_provider = "mine"

        [model_providers."mine"] # local
        base_url = "https://old.example/v1"
        """
        #expect(AgentTOML.extractCodexToml(text).providerBaseUrls["mine"] == "https://old.example/v1")
        var draft = AgentDraft()
        draft.codexConfigTomlText = text
        draft.model = "gpt-5"
        draft.apiBaseUrl = "https://new.example/v1"
        draft.codexSupportsWebsockets = true
        draft.reapply(.codex)
        let out = draft.codexConfigTomlText
        #expect(out.components(separatedBy: "[model_providers").count == 2, "\(out)")
        #expect(out.contains("[model_providers.\"mine\"] # local\nbase_url = \"https://new.example/v1\""))
        #expect(out.contains("supports_websockets = true"))
        // A new table for a name that isn't bare-safe is quoted.
        var other = AgentDraft()
        other.codexConfigTomlText = "model_provider = \"my gw\"\n"
        other.apiBaseUrl = "https://x.example"
        other.reapply(.codex)
        #expect(other.codexConfigTomlText.contains("[model_providers.\"my gw\"]"))
    }

    // MARK: Round 4

    /// A new root key after a multi-line value goes after its closing line.
    @Test func insertsAfterAWholeMultilineValue() {
        let text = "model = \"\"\"\ngpt-5\"\"\"\n"
        let out = AgentTOML.setRootString(text, "model_reasoning_effort", "high")
        #expect(out == "model = \"\"\"\ngpt-5\"\"\"\nmodel_reasoning_effort = \"high\"")
        #expect(AgentTOML.extractCodexToml(out).model == "gpt-5")
    }

    /// An edit to canonically equivalent text is an edit: composed → decomposed
    /// `café` is written, not skipped as "unchanged".
    @Test func unchangedMeansSameBytes() {
        let composed = "https://gw.example/caf\u{E9}"
        let decomposed = "https://gw.example/cafe\u{301}"
        let text = "model_provider = \"mine\"\n\n[model_providers.mine]\nbase_url = \"\(composed)\"\n"
        var draft = AgentDraft()
        draft.codexConfigTomlText = text
        draft.apiBaseUrl = decomposed
        draft.reapply(.codex)
        #expect(draft.codexConfigTomlText.utf8.contains(0xCC))   // U+0301 written
        #expect(!draft.codexConfigTomlText.contains("caf\u{E9}") || !"caf\u{E9}".utf8.elementsEqual("cafe\u{301}".utf8))
        let root = AgentTOML.setRootString("model = \"caf\u{E9}\"\n", "model", "cafe\u{301}")
        #expect(root.utf8.elementsEqual("model = \"cafe\u{301}\"".utf8))
    }

    /// Every spelling of a key reads and writes the same, and no table is
    /// redeclared: dotted `features.skills` / `features."skills"` at the root,
    /// a root `model_providers.x.base_url`.
    @Test func dottedKeysAreTheSameKeys() {
        for spelling in ["features.skills = true", "features.\"skills\" = true", "features . 'skills' = true"] {
            let text = "model = \"m\"\n\(spelling)\n"
            #expect(AgentTOML.extractCodexToml(text).featureSkills, "\(spelling)")
            // Off deletes that line; no [features] appears.
            let off = AgentTOML.upsertSectionBool(text, section: "features", key: "skills", value: nil)
            #expect(off == "model = \"m\"", "\(off)")
        }
        // Another feature defined by a dotted key: the new one goes next to it.
        let dotted = "model = \"m\"\nfeatures.responses_websockets_v2 = true\n\n[profiles.x]\nmodel = \"p\"\n"
        let on = AgentTOML.upsertSectionBool(dotted, section: "features", key: "skills", value: true)
        #expect(on == "model = \"m\"\nfeatures.responses_websockets_v2 = true\nfeatures.skills = true\n\n[profiles.x]\nmodel = \"p\"")
        #expect(!on.contains("[features]"))
        // A [features] table gets it inside; no table at all → one is created.
        #expect(AgentTOML.upsertSectionBool("[features]\nother = 1\n", section: "features", key: "skills", value: true)
            == "[features]\nother = 1\nskills = true")
        #expect(AgentTOML.upsertSectionBool("model = \"m\"\n", section: "features", key: "skills", value: true)
            == "model = \"m\"\n\n[features]\nskills = true")
    }

    @Test func dottedProviderFieldsAreUpdatedInPlace() {
        let text = """
        model = "gpt-5"
        model_provider = "mine"
        model_providers.mine.base_url = "https://old.example/v1"
        model_providers.mine.name = "Mine"
        """
        let read = AgentTOML.extractCodexToml(text)
        #expect(read.providerBaseUrls["mine"] == "https://old.example/v1")
        var draft = AgentDraft()
        draft.codexConfigTomlText = text
        draft.model = "gpt-5"
        draft.apiBaseUrl = "https://new.example/v1"
        draft.codexSupportsWebsockets = true
        draft.reapply(.codex)
        let out = draft.codexConfigTomlText
        #expect(!out.contains("[model_providers"), "\(out)")
        #expect(out.contains("model_providers.mine.base_url = \"https://new.example/v1\""))
        #expect(out.contains("model_providers.mine.supports_websockets = true"))
        #expect(AgentTOML.extractCodexToml(out).providerSupportsWebsockets["mine"] == true)
        // Inside a [model_providers] table, as dotted subkeys.
        let nested = "model_provider = \"mine\"\n\n[model_providers]\nmine.base_url = \"https://a\"\n"
        var other = AgentDraft()
        other.codexConfigTomlText = nested
        other.apiBaseUrl = "https://a"
        other.codexSupportsWebsockets = true
        other.reapply(.codex)
        #expect(other.codexConfigTomlText.contains("mine.base_url = \"https://a\"\nmine.supports_websockets = true"))
        #expect(!other.codexConfigTomlText.contains("[model_providers.mine]"))
    }

    // MARK: Round 5

    /// A value spanning lines — an array, nested, with strings and comments
    /// holding brackets — is one value: a new key goes after its closing
    /// line, and none of its lines is read as a header.
    @Test func multilineArraysAreWholeValues() {
        let text = """
        model = "gpt-5"
        model_provider = "mine"
        model_providers.mine.base_url = "https://gw.example/v1"
        model_providers.mine.auth.args = [
          "a]",
          [ "x" ],  # a comment with ] and [
          { k = "}" },
        ]
        """
        var draft = AgentDraft()
        draft.codexConfigTomlText = text
        draft.model = "gpt-5"
        draft.apiBaseUrl = "https://gw.example/v1"
        draft.codexSupportsWebsockets = true
        draft.reapply(.codex)
        let out = draft.codexConfigTomlText
        #expect(out.contains("  { k = \"}\" },\n]\nmodel_providers.mine.supports_websockets = true\n"), "\(out)")
        #expect(!out.contains("[model_providers"))
        // Replacing an array-valued key takes the whole array.
        let replaced = AgentTOML.setRootString("model = [\n  \"a\",\n]\nx = 1\n", "model", "gpt-5")
        #expect(replaced == "model = \"gpt-5\"\nx = 1")
        #expect(AgentTOML.linesInsideValues(["a = [", "  [ \"x\" ],", "]", "[t]"]) == [false, true, true, false])
    }

    /// A provider defined only by a child table gets its own header — never
    /// a line inside the child.
    @Test func aChildTableDoesntHostTheParentsKeys() {
        let text = "model_provider = \"mine\"\n\n[model_providers.mine.http_headers]\nX-Org = \"o\"\n"
        var draft = AgentDraft()
        draft.codexConfigTomlText = text
        draft.apiBaseUrl = "https://gw.example/v1"
        draft.reapply(.codex)
        let out = draft.codexConfigTomlText
        #expect(out.contains("[model_providers.mine.http_headers]\nX-Org = \"o\"\n\n[model_providers.mine]\nbase_url = \"https://gw.example/v1\""), "\(out)")
        #expect(AgentTOML.extractCodexToml(out).providerBaseUrls["mine"] == "https://gw.example/v1")
    }

    /// Decoded key paths compare by bytes: a composed `café` key is not the
    /// decomposed one.
    @Test func keyPathsCompareBytes() {
        let lines = ["model_providers.\"caf\u{E9}\".base_url = \"https://a\""]
        #expect(AgentTOML.assignmentIndex(lines, ["model_providers", "caf\u{E9}", "base_url"]) == 0)
        #expect(AgentTOML.assignmentIndex(lines, ["model_providers", "cafe\u{301}", "base_url"]) == nil)
    }

    // MARK: Round 6

    /// A value that never closes: the structure below can't be told from the
    /// value, so no structured write touches the text (nothing below is
    /// dropped) until it's fixed.
    @MainActor @Test func anUnterminatedValueLocksStructuredWrites() async throws {
        let text = "model = [\n\n[mcp_servers.fs]\ncommand = \"npx\"\n"
        #expect(!AgentTOML.isWellFormed(text))
        #expect(AgentTOML.isWellFormed("model = [\n  \"a\",\n]\n"))
        #expect(!AgentTOML.isWellFormed("x = \"\"\"\nopen\n"))
        #expect(AgentTOML.setRootString(text, "model", "gpt-5") == text)
        #expect(AgentTOML.setRootBoolOrRemove(text, key, true) == text)
        #expect(AgentTOML.upsertSectionBool(text, section: "features", key: "skills", value: true) == text)
        var draft = AgentDraft()
        draft.codexConfigTomlText = text
        draft.model = "gpt-5"
        draft.reapply(.codex)
        #expect(draft.codexConfigTomlText == text)
        // The switch's save refuses rather than write over it.
        let row = try AgentFixtures.agent(.codex, codexConfigToml: text)
        let backend = RecordingBackend(agents: [row])
        let model = AgentsSettingsModel(backend: backend)
        await model.load()
        let start = AgentDraft(agent: row)
        var flipped = start
        flipped.codexSuppressWarningEdit = true
        #expect(await model.saveAgentConfig(.codex, draft: flipped, openedDraft: start) == .failed(AgentsSettingsModel.malformedCodexToml))
        var full = start
        full.codexSuppressWarningEdit = true
        full.codexSkills = true
        #expect(await model.saveAgentConfig(.codex, draft: full, openedDraft: start) == .failed(AgentsSettingsModel.malformedCodexToml))
        #expect(await backend.configWrites.isEmpty)
        #expect(await backend.envWrites.isEmpty)
    }

    /// A leading BOM is not part of the first key: a multi-line string that
    /// opens on the first line still hides a standalone `[features]` in it,
    /// and the BOM is written back.
    @Test func aLeadingBOMIsSkippedAndKept() {
        let text = "\u{FEFF}developer_instructions = \"\"\"\n[features]\nbe brief\n\"\"\"\nmodel = \"m\"\n"
        let on = AgentTOML.setRootBoolOrRemove(text, key, true)
        #expect(on == "\u{FEFF}developer_instructions = \"\"\"\n[features]\nbe brief\n\"\"\"\nmodel = \"m\"\nsuppress_unstable_features_warning = true\n")
        #expect(AgentTOML.extractCodexToml(on).suppressUnstableFeaturesWarning)
        #expect(AgentTOML.extractCodexToml("\u{FEFF}model = \"m\"\n").model == "m")
        var draft = AgentDraft()
        draft.codexConfigTomlText = "\u{FEFF}model = \"m\"\n"
        draft.model = "n"
        draft.reapply(.codex)
        #expect(draft.codexConfigTomlText.hasPrefix("\u{FEFF}model = \"n\""))
    }

    /// A `[header]` or the key itself inside a multi-line string is string
    /// content, not TOML structure.
    @Test func multilineStringsAreNotStructure() {
        let text = "instructions = \"\"\"\n[not.a.table]\nsuppress_unstable_features_warning = true\n\"\"\"\nmodel = \"m\"\n[features]\nskills = true\n"
        #expect(!AgentTOML.extractCodexToml(text).suppressUnstableFeaturesWarning)
        let on = AgentTOML.setRootBoolOrRemove(text, key, true)
        #expect(on == "instructions = \"\"\"\n[not.a.table]\nsuppress_unstable_features_warning = true\n\"\"\"\nmodel = \"m\"\nsuppress_unstable_features_warning = true\n[features]\nskills = true\n")
        // Off removes the real line only, never the string's.
        #expect(AgentTOML.setRootBoolOrRemove(on, key, nil) == text)
        #expect(AgentTOML.linesInsideMultilineString(["a = '''", "x", "y'''", "b = 1"]) == [false, true, true, false])
    }

    /// Neither save adds `disable_response_storage` or changes a value the
    /// user wrote (codex dropped the key; the desktop no longer forces it).
    @MainActor @Test func savesLeaveDisableResponseStorageAlone() async throws {
        for opened in ["model = \"gpt-5\"\n", "model = \"gpt-5\"\ndisable_response_storage = false\n"] {
            let row = try AgentFixtures.agent(.codex, codexConfigToml: opened)
            let backend = RecordingBackend(agents: [row])
            let model = AgentsSettingsModel(backend: backend)
            await model.load()
            let start = AgentDraft(agent: row)
            #expect(start.codexConfigTomlText == opened)
            var warningOnly = start
            warningOnly.codexSuppressWarningEdit = true
            #expect(await model.saveAgentConfig(.codex, draft: warningOnly, openedDraft: start) == .saved)
            var full = start
            full.codexSuppressWarningEdit = true
            full.codexSkills = true
            full.reapply(.codex)
            #expect(await model.saveAgentConfig(.codex, draft: full, openedDraft: start) == .saved)
            let writes = await backend.configWrites.compactMap(\.codexConfigToml)
            #expect(writes.count == 2)
            // The warning-only save: that one line added at the end of the root table.
            #expect(writes.first == opened + "suppress_unstable_features_warning = true\n")
            for toml in writes {
                #expect(toml.contains("disable_response_storage") == opened.contains("disable_response_storage"))
                #expect(!toml.contains("disable_response_storage = true"))
            }
        }
    }
}
