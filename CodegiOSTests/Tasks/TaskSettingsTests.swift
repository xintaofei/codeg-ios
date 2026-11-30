import Foundation
import Testing
@testable import Codeg

/// P4 folder task settings (sync plan §3.6, §6.1 "P4 文件夹设置"): the row is
/// round-tripped as raw JSON and only the keys the user changed are replaced
/// — a `preflight_command` the desktop changed after the phone opened the
/// sheet, and keys this build doesn't know, are saved as the server has them
/// at save time. Names follow the Android `TaskSettingsTest` (and the review
/// rounds' settings items).
@MainActor
@Suite struct TaskSettingsTests {
    private static func obj(_ text: String) -> [String: JSONValue] {
        JSONValue.parse(text)?.objectValue ?? [:]
    }

    /// The folder's own row as the desktop left it (a key from a newer build included).
    static let own = obj(#"""
    {"default_agent_type":"claude_code","mode_id":"plan","config_values":{"model":"opus"},"label_snapshot":{"agent_label":"Claude Code"},
     "auto_process":false,"max_concurrent":2,"merge_strategy":"squash","auto_merge":false,"delete_worktree_default":true,
     "worktree_root":null,"preflight_command_id":null,"preflight_command":"pnpm test","init_command":"pnpm install",
     "auto_compact_percent":0,"compact_command":null,"stage_prompts":{"all":"Follow AGENTS.md"},"future_key":{"x":1}}
    """#)
    static let global = obj(#"{"default_agent_type":null,"max_concurrent":4,"merge_strategy":"merge","delete_worktree_default":false}"#)

    private static func withPreflight(_ row: [String: JSONValue], _ command: String) -> [String: JSONValue] {
        var r = row
        r["preflight_command"] = .string(command)
        return r
    }

    private static func set(_ save: TaskSettingsDraft.Save) -> [String: JSONValue] {
        if case .set(let row) = save { return row }
        Issue.record("expected a set, got \(save)")
        return [:]
    }

    @Test func changingOnlyTheAgentKeepsTheDesktopsNewPreflightCommandAndEveryUnknownKey() throws {
        let draft = TaskSettingsDraft(folderID: 3, own: Self.own, global: Self.global).with(agent: "codex")
        let fresh = Self.withPreflight(Self.own, "pnpm test:ci")
        let saved = Self.set(try draft.save(freshOwn: fresh, freshGlobal: Self.global, freshProjectDefault: nil))
        #expect(saved["preflight_command"] == .string("pnpm test:ci"))
        #expect(saved["future_key"] == Self.own["future_key"])
        #expect(saved["stage_prompts"] == Self.own["stage_prompts"])
        #expect(saved["default_agent_type"] == .string("codex"))
        // Another agent: the old one's mode and options go.
        #expect(saved["mode_id"] == .null)
        #expect(saved["config_values"] == .object([:]))
        #expect(saved["label_snapshot"] == .object(["agent_label": .string("Codex CLI")]))
        // Every other key exactly as the fresh row has it.
        for key in Set(fresh.keys).subtracting(["default_agent_type", "mode_id", "config_values", "label_snapshot"]) {
            #expect(saved[key] == fresh[key], "\(key)")
        }
        // On the wire: the whole row under `settings`.
        let body = String(decoding: WorkTaskRequests.settingsSet(folderID: 3, settings: saved), as: UTF8.self)
        #expect(body.hasPrefix(#"{"folderId":3,"settings":{"#))
    }

    @Test func aKeyTheUserChangedThatTheDesktopChangedTooStopsTheSave() throws {
        let draft = TaskSettingsDraft(folderID: 3, own: Self.own, global: Self.global).with(text: "pnpm lint", for: .preflightCommand)
        do {
            _ = try draft.save(freshOwn: Self.withPreflight(Self.own, "pnpm test:ci"), freshGlobal: Self.global, freshProjectDefault: nil)
            Issue.record("expected a conflict")
        } catch let error as TaskChangedElsewhere {
            #expect(error.fields.contains(.editedFields))
        }
        // Unchanged elsewhere: it is written, and the legacy id goes with it.
        let saved = Self.set(try draft.save(freshOwn: Self.own, freshGlobal: Self.global, freshProjectDefault: nil))
        #expect(saved["preflight_command"] == .string("pnpm lint"))
        #expect(saved["preflight_command_id"] == .null)
    }

    @Test func followingTheGlobalDefaultsSwitchingToCustomCopiesTheGlobalRowSwitchingBackDropsTheOwnRow() throws {
        let following = TaskSettingsDraft(folderID: 3, own: nil, global: Self.global)
        #expect(try following.save(freshOwn: nil, freshGlobal: Self.global, freshProjectDefault: nil) == .nothing)
        #expect(following.value(.maxConcurrent) == .number(4))
        let copied = Self.set(try following.with(custom: true).with(int: 1, for: .maxConcurrent)
            .save(freshOwn: nil, freshGlobal: Self.global, freshProjectDefault: nil))
        #expect(copied["merge_strategy"] == .string("merge"))
        #expect(copied["max_concurrent"] == .number(1))
        #expect(try TaskSettingsDraft(folderID: 3, own: Self.own, global: Self.global).with(custom: false)
            .save(freshOwn: Self.own, freshGlobal: Self.global, freshProjectDefault: nil) == .followGlobal)
        // The desktop gave the folder its own row meanwhile: a "custom" save from the global copy would replace it.
        #expect(throws: TaskChangedElsewhere.self) {
            try following.with(custom: true).save(freshOwn: Self.own, freshGlobal: Self.global, freshProjectDefault: nil)
        }
        #expect(try TaskSettingsDraft(folderID: 3, own: Self.own, global: Self.global)
            .save(freshOwn: Self.own, freshGlobal: Self.global, freshProjectDefault: nil) == .nothing)
    }

    @Test func stagePromptsAreTrimmedAndABlankOneIsDropped() throws {
        let d = TaskSettingsDraft(folderID: 3, own: Self.own, global: Self.global)
            .with(stage: "merge", prompt: "  English commits ").with(stage: "all", prompt: " ")
        let saved = Self.set(try d.save(freshOwn: Self.own, freshGlobal: Self.global, freshProjectDefault: nil))
        #expect(saved["stage_prompts"] == .object(["merge": .string("English commits")]))
    }

    @Test func theSheetReReadsTheRowAtSaveAndSendsItWholeWithOnlyTheEditedKeyReplaced() async throws {
        let caps = await BoardTest.capabilities("0.50.1")
        let server = WorkTaskServer()
        await server.set(settingsGlobal: Self.global, own: [Self.own, Self.withPreflight(Self.own, "pnpm test:ci")])
        var saved = 0
        let editor = TaskSettingsEditor(capabilities: caps, backendFor: { _ in server }, onSaved: { saved += 1 })
        await editor.open(folderID: 3)
        #expect(editor.state?.draft?.string(.preflightCommand) == "pnpm test")
        #expect(editor.edit { $0.with(agent: "codex") })
        await editor.save()
        let body = try #require(await server.sentTo("work_task_settings_set").first)
        let object = try #require(JSONValue.parse(body)?.objectValue)
        #expect(object["folderId"] == .number(3))
        let settings = try #require(object["settings"]?.objectValue)
        #expect(settings["preflight_command"] == .string("pnpm test:ci"))
        #expect(settings["future_key"] == Self.own["future_key"])
        #expect(settings["default_agent_type"] == .string("codex"))
        #expect(editor.state == nil)
        #expect(saved == 1)
    }

    // MARK: Review rounds

    @Test func anEditedStageIsTheOnlyOneWrittenAStageTheDesktopChangedStaysOnASaveAndOnAReload() throws {
        let own = Self.obj(#"{"default_agent_type":"claude_code","mode_id":"plan","config_values":{"model":"opus"},"stage_prompts":{"all":"Follow AGENTS.md","merge":"English"}}"#)
        let global = Self.obj(#"{"max_concurrent":4}"#)
        let draft = TaskSettingsDraft(folderID: 3, own: own, global: global).with(stage: "work", prompt: "Read the tests first")
        var desktop = own
        desktop["stage_prompts"] = .object(["all": .string("Desktop rules"), "merge": .string("English")])
        let saved = Self.set(try draft.save(freshOwn: desktop, freshGlobal: global, freshProjectDefault: nil))
        #expect(saved["stage_prompts"] == .object(["all": .string("Desktop rules"), "merge": .string("English"), "work": .string("Read the tests first")]))
        // A reload carries the one stage over onto the fresh row.
        let reloaded = draft.carried(onto: TaskSettingsDraft(folderID: 3, own: desktop, global: global))
        #expect(reloaded.stagePrompt("all") == "Desktop rules")
        #expect(reloaded.stagePrompt("work") == "Read the tests first")
        // Changing a stage the desktop changed too stops the save.
        #expect(throws: TaskChangedElsewhere.self) {
            try TaskSettingsDraft(folderID: 3, own: own, global: global).with(stage: "all", prompt: "Mine")
                .save(freshOwn: desktop, freshGlobal: global, freshProjectDefault: nil)
        }
    }

    @Test func theProjectsDefaultAgentWhenItIsTheSameAgentKeepsItsModeAndOptionsAnotherAgentClearsThemVisibly() throws {
        let same = TaskSettingsDraft(folderID: 3, own: Self.own, global: Self.global, folderDefaultAgent: "claude_code").with(agent: nil)
        #expect(!same.resetsAgentOptions)
        let kept = Self.set(try same.save(freshOwn: Self.own, freshGlobal: Self.global, freshProjectDefault: "claude_code"))
        #expect(kept["default_agent_type"] == .null)
        #expect(kept["mode_id"] == .string("plan"))
        #expect(kept["config_values"] == Self.own["config_values"])
        let other = TaskSettingsDraft(folderID: 3, own: Self.own, global: Self.global, folderDefaultAgent: "codex").with(agent: nil)
        #expect(other.resetsAgentOptions && other.hasAgentOptions)
        #expect(Self.set(try other.save(freshOwn: Self.own, freshGlobal: Self.global, freshProjectDefault: "codex"))["config_values"] == .object([:]))
        #expect(!TaskSettingsDraft(folderID: 3, own: Self.own, global: Self.global).with(agent: "claude_code").resetsAgentOptions)
    }

    @Test func aDefaultAgentPickIsConfirmedAgainWhenTheProjectsDefaultOrTheStoredOptionsChanged() throws {
        let own = Self.obj(#"{"default_agent_type":"claude_code","mode_id":"plan","config_values":{"model":"opus"}}"#)
        let pick = TaskSettingsDraft(folderID: 3, own: own, global: [:], folderDefaultAgent: "claude_code").with(agent: nil)
        #expect(!pick.resetsAgentOptions)
        // The project's default is another agent now: the same pick would run it with Claude's options.
        #expect(throws: TaskChangedElsewhere.self) {
            try pick.save(freshOwn: own, freshGlobal: [:], freshProjectDefault: "codex")
        }
        // The options the sheet said it would clear changed meanwhile.
        let change = TaskSettingsDraft(folderID: 3, own: own, global: [:], folderDefaultAgent: "claude_code").with(agent: "codex")
        var desktop = own
        desktop["config_values"] = .object(["model": .string("sonnet")])
        #expect(throws: TaskChangedElsewhere.self) {
            try change.save(freshOwn: desktop, freshGlobal: [:], freshProjectDefault: "claude_code")
        }
        if case .set = try change.save(freshOwn: own, freshGlobal: [:], freshProjectDefault: "claude_code") {} else {
            Issue.record("expected a set")
        }
    }

    /// Round 3: the agents themselves, not only whether they differ — a
    /// project default that went from Codex to Gemini under a "project's
    /// default" pick still clears the options, but now for Gemini.
    @Test func aDefaultAgentPickComparesTheEffectiveAgentsNotOnlyWhetherOptionsAreCleared() throws {
        let own = Self.obj(#"{"default_agent_type":"claude_code","mode_id":"plan","config_values":{"model":"opus"}}"#)
        let pick = TaskSettingsDraft(folderID: 3, own: own, global: [:], folderDefaultAgent: "codex").with(agent: nil)
        #expect(pick.resetsAgentOptions)
        #expect(throws: TaskChangedElsewhere.self) {
            try pick.save(freshOwn: own, freshGlobal: [:], freshProjectDefault: "gemini")
        }
        #expect(Self.set(try pick.save(freshOwn: own, freshGlobal: [:], freshProjectDefault: "codex"))["config_values"] == .object([:]))
    }
}
