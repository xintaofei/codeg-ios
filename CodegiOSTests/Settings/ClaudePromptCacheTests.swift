import Foundation
import Testing
@testable import Codeg

/// Plan §B3: the Claude cache-mode switches are top-level settings.json keys
/// — on is exactly "1h", off deletes the key, an unparseable config locks
/// them, and a merge save sends a removed key as null so the server deletes it.
@MainActor
@Suite struct ClaudePromptCacheTests {
    private let main = ClaudePromptCache.mainKey
    private let sub = ClaudePromptCache.subagentKey

    @Test func onlyExactlyOneHourIsOn() {
        #expect(ClaudePromptCache.isOneHour(#"{"promptCacheTtl":"1h"}"#, key: main) == true)
        #expect(ClaudePromptCache.isOneHour(#"{"promptCacheTtl":"5m"}"#, key: main) == false)
        #expect(ClaudePromptCache.isOneHour(#"{"promptCacheTtl":" 1h"}"#, key: main) == false)
        #expect(ClaudePromptCache.isOneHour(#"{"promptCacheTtl":1}"#, key: main) == false)
        #expect(ClaudePromptCache.isOneHour("", key: main) == false)
    }

    @Test func invalidConfigLocksTheSwitches() {
        #expect(ClaudePromptCache.isOneHour("{oops", key: main) == nil)
        #expect(ClaudePromptCache.set("{oops", key: main, on: true) == nil)
        #expect(ClaudePromptCache.set("[1]", key: sub, on: false) == nil)
    }

    @Test func onWritesOneHourOffRemovesTheKey() throws {
        let start = #"{"env":{"A":"1"},"promptCacheTtl":"5m","theme":"dark"}"#
        let on = try #require(ClaudePromptCache.set(start, key: main, on: true))
        let onObject = JSONConfig.parse(on).config
        #expect(onObject["promptCacheTtl"] as? String == "1h")
        #expect(onObject["theme"] as? String == "dark")
        #expect((onObject["env"] as? [String: Any])?["A"] as? String == "1")
        let off = try #require(ClaudePromptCache.set(on, key: main, on: false))
        let offObject = JSONConfig.parse(off).config
        #expect(offObject["promptCacheTtl"] == nil)
        #expect(offObject["theme"] as? String == "dark")
    }

    @Test func reapplyKeepsBothKeys() throws {
        var draft = AgentDraft()
        let withMain = try #require(ClaudePromptCache.set("{}", key: main, on: true))
        draft.configText = try #require(ClaudePromptCache.set(withMain, key: sub, on: true))
        draft.claudeMainModel = "claude-x"
        draft.reapply(.claudeCode)
        #expect(ClaudePromptCache.isOneHour(draft.configText, key: main) == true)
        #expect(ClaudePromptCache.isOneHour(draft.configText, key: sub) == true)
    }

    /// Claude saves by merge: turning a switch off must reach the server as an
    /// explicit null, or the key would stay on disk.
    @Test func turningOffSendsNullOnSave() async throws {
        let row = try AgentFixtures.agent(.claudeCode, configJson: #"{"promptCacheTtl":"1h","theme":"dark"}"#)
        let backend = RecordingBackend(agents: [row])
        let model = AgentsSettingsModel(backend: backend)
        await model.load()
        var draft = AgentDraft(agent: row)
        draft.configText = try #require(ClaudePromptCache.set(draft.configText, key: main, on: false))
        draft.reapply(.claudeCode)
        #expect(await model.saveAgentConfig(.claudeCode, draft: draft) == .saved)
        let sent = try #require(await backend.configWrites.first?.configJson)
        let object = JSONConfig.parse(sent).config
        #expect(object["promptCacheTtl"] is NSNull)
        #expect(object["theme"] as? String == "dark")
    }
}
