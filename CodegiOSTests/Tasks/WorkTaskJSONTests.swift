import Foundation
import Testing
@testable import Codeg

/// The board's wire (appendix E §E.1, §E.7.1 items 1, 2 and 4; plan §3.4,
/// §6.1): both shapes decode, an unknown status stays raw, `config` comes
/// back byte for byte, the `task://changed` payloads parse, and every request
/// is camelCase at the top with a snake_case draft and the version-gated
/// fields only where given. Names follow the Android `WorkTaskJsonTest`.
@Suite struct WorkTaskJSONTests {
    @Test func taskV046DecodesWithNewerFieldsAbsent() throws {
        let t = try WorkTaskFixtures.v046
        #expect(t.id == 7)
        #expect(t.folderId == 3)
        #expect(t.status == .todo)
        #expect(t.sortOrder == 2)
        #expect(t.agentType == "codex")
        #expect(t.configAgentType == nil)
        #expect(t.backgroundWait == nil)
        #expect(t.conversationSelection == nil)
        #expect(t.completionKind == nil)
        #expect(t.displayText == "Retry the upload")
        #expect(t.updatedAt != nil)
    }

    @Test func taskV0501FullDecodesEveryNestedSnakeCaseObject() throws {
        let t = try WorkTaskFixtures.full
        #expect(t.status == .running)
        #expect(t.runSeq == 3)
        #expect(t.worktreeFolderId == 17)
        #expect(t.conversationId == 881)
        #expect(t.completionKind == "merged")
        #expect(t.preflight?["run_id"]?.stringValue == "r1")
        #expect(t.mergeQueuedAt == BoardTest.date("2026-11-29T03:00:00Z"))
        #expect(t.sourceLabel == "owner/repo#12")
        #expect(t.writebackDrafts == ["12": "Fixed in …"])
        #expect(t.latestProgress == "Running unit tests")
        #expect(t.backgroundWait?.tasks == ["pnpm dev (port 3000)"])
        let selection = try #require(t.conversationSelection)
        #expect(selection.conversationId == 881)
        #expect(selection.folderId == 17)
        #expect(selection.configValues == ["model": "opus", "reasoning_effort": "high"])
        #expect(selection.replacesConversation == false)
    }

    /// The raw decoder keeps every key; the converting one would have read
    /// `reasoning_effort` inside a struct as `reasoningEffort`.
    @Test func configRoundTripsByteForByteWithUnknownKeysAndSnakeCaseKept() throws {
        let t = try WorkTaskFixtures.full
        let expected = try JSONValue.decodeRaw(from: Data(WorkTaskFixtures.configV0501.utf8)).canonicalString
        #expect(JSONValue.object(t.config).canonicalString == expected)
        #expect(t.config["config_values"]?["reasoning_effort"]?.stringValue == "high")
        #expect(t.config["deliverable"]?.stringValue == "report")
        #expect(t.config["agent_config_frozen"] == .bool(true))
        // And a title-only edit sends that config back as it came.
        var editable = t
        editable.status = .failed
        let body = try TaskDraft.forEdit(editable).with(title: "Renamed").updateBody(fresh: editable, selectionFlags: true)
        #expect(JSONValue.object(body.draft.config).canonicalString == expected)
    }

    @Test func taskUnknownStatusIsKeptRawFiledUnderDoneOfferingOnlyTheSessionAndDelete() throws {
        let t = try WorkTaskFixtures.decode(WorkTaskFixtures.taskUnknownStatus)
        #expect(t.status == .unknown("paused"))
        #expect(t.status.wire == "paused")
        #expect(t.column == .done)
        let set = taskActions(t)
        #expect(set.primary == nil)
        #expect(set.secondaries == [.viewSession])
        #expect(set.menu == [.delete])
    }

    @Test func eventsMixedEveryKnownKindAndAnUnknownOneDecode() throws {
        let kinds = ["created", "status_changed", "config_effective", "init_command", "agent_progress", "agent_verdict",
                     "merge_attempt", "merge_queued", "deliver_attempt", "delivered_pr", "merge_conflict",
                     "preflight_result", "cleanup_failed", "resume_fallback", "context_compact", "background_wait",
                     "background_wait_end", "user_action", "diff_stat", "forge_writeback", "forge_writeback_failed"]
        var rows = kinds.enumerated().map { i, kind in
            #"{"id":\#(i + 1),"task_id":42,"kind":"\#(kind)","actor":"engine","payload":null,"created_at":"2026-11-29T03:00:00Z"}"#
        }
        rows.append(#"{"id":99,"task_id":42,"kind":"brand_new","actor":"engine","payload":{"x":1},"created_at":"2026-11-29T03:00:00Z"}"#)
        rows.append(#"{"id":100,"task_id":42,"kind":"status_changed","actor":"engine","payload":{"from":"running","to":"review"},"created_at":"2026-11-29T03:00:00Z"}"#)
        rows.append(#"{"id":101,"task_id":42,"kind":"merge_conflict","actor":"engine","payload":{"files":["a.ts","b.ts"]},"created_at":"2026-11-29T03:00:00Z"}"#)
        rows.append(#"{"id":102,"task_id":42,"kind":"background_wait_end","actor":"engine","payload":{"waited_secs":125,"outcome":"stopped","leftover":["pnpm dev"]},"created_at":"2026-11-29T03:00:00Z"}"#)
        let events = try CodegJSON.rawDecoder.decode([WorkTaskEvent].self, from: Data("[\(rows.joined(separator: ","))]".utf8))
        #expect(events.count == kinds.count + 4)
        for kind in kinds { #expect(eventKindLabel(kind) != nil, "\(kind)") }
        #expect(eventKindLabel("brand_new") == nil)
        let byID = Dictionary(uniqueKeysWithValues: events.map { ($0.id, $0) })
        #expect(statusChangedTo(byID[100]!) == .review)
        #expect(timelineDetail(byID[101]!) == "a.ts, b.ts")
        #expect(timelineDetail(byID[102]!) == "stopped · 2m 5s · pnpm dev")
        #expect(timelineDetail(byID[99]!) == nil)
        // Each status change heads the entries after it.
        let groups = timelineGroups(events)
        #expect(groups.first?.header == nil)
        #expect(groups.first?.entries.map(\.kind) == ["created"])
        #expect(groups.dropFirst().allSatisfy { $0.header?.kind == "status_changed" })
    }

    @Test func taskChangedFramesParseAndAnUnknownKindIsARefresh() throws {
        func parse(_ json: String) throws -> WorkTaskChange {
            WorkTaskChange(payload: try JSONValue.decodeRaw(from: Data(json.utf8)))
        }
        #expect(try parse(#"{"kind":"upsert","id":3}"#) == .upsert(id: 3))
        #expect(try parse(#"{"kind":"deleted","id":3}"#) == .deleted(id: 3))
        #expect(try parse(#"{"kind":"settings","folder_id":7}"#) == .settings(folderID: 7))
        #expect(try parse(#"{"kind":"refresh"}"#) == .refresh)
        #expect(try parse(#"{"kind":"reshuffle"}"#) == .other(kind: "reshuffle"))
        #expect(try parse(#"{"kind":"upsert"}"#) == .other(kind: "upsert"))
        #expect(WorkTaskChange(payload: .string("x")) == .other(kind: nil))
        // The socket hands the channel frame over as is.
        let frame = EventStream.parseFrame(Data(#"{"channel":"task://changed","payload":{"kind":"upsert","id":3}}"#.utf8))
        guard case .channel(let name, let payload)? = frame else {
            Issue.record("not a channel frame: \(String(describing: frame))")
            return
        }
        #expect(name == ServerChannel.taskChanged)
        #expect(WorkTaskChange(payload: payload) == .upsert(id: 3))
    }

    private func text(_ data: Data) -> String { String(decoding: data, as: UTF8.self) }

    @Test func requestsAreCamelCaseAtTheTopAndTheDraftSnakeCase() {
        #expect(text(WorkTaskRequests.list(folderID: nil)) == "{}")
        #expect(text(WorkTaskRequests.list(folderID: 3)) == #"{"folderId":3}"#)
        #expect(text(WorkTaskRequests.events(taskID: 42)) == #"{"limit":500,"taskId":42}"#)
        #expect(text(WorkTaskRequests.diff(id: 42, file: "src/a.ts")) == #"{"file":"src/a.ts","id":42}"#)
        #expect(text(WorkTaskRequests.diff(id: 42, file: nil)) == #"{"id":42}"#)
        let draft = WorkTaskDraftBody(folderID: 3, title: "T", config: ["display_text": .string("D")])
        #expect(text(WorkTaskRequests.create(draft)) == #"{"draft":{"config":{"display_text":"D"},"folder_id":3,"title":"T"}}"#)
        #expect(text(WorkTaskRequests.delete(id: 42, deleteWorktree: false)) == #"{"deleteWorktree":false,"id":42}"#)
        #expect(text(WorkTaskRequests.reorder(folderID: 3, orderedIDs: [2, 1, 3])) == #"{"folderId":3,"orderedIds":[2,1,3]}"#)
    }

    @Test func updateSendsTheSelectionFlagsOnlyWhereGiven() {
        let draft = WorkTaskDraftBody(folderID: 3, title: "T", config: [:])
        #expect(text(WorkTaskRequests.update(WorkTaskUpdateBody(id: 42, draft: draft, selectionUntouched: true, selectionReset: false)))
                == #"{"draft":{"config":{},"folder_id":3,"title":"T"},"id":42,"selectionReset":false,"selectionUntouched":true}"#)
        #expect(!text(WorkTaskRequests.update(WorkTaskUpdateBody(id: 42, draft: draft))).contains("selection"))
    }

    @Test func cancelSendsExpectRunSeqOnlyWhenGiven() {
        #expect(text(WorkTaskRequests.cancel(WorkTaskCancelBody(id: 42, reason: "why", deleteWorktree: false, expectRunSeq: 3)))
                == #"{"deleteWorktree":false,"expectRunSeq":3,"id":42,"reason":"why"}"#)
        #expect(text(WorkTaskRequests.cancel(WorkTaskCancelBody(id: 42, reason: nil, deleteWorktree: true, expectRunSeq: nil)))
                == #"{"deleteWorktree":true,"id":42}"#)
    }

    @Test func scheduleSendsAnUTCInstantOrAnExplicitNullToClear() {
        #expect(text(WorkTaskRequests.schedule(id: 42, at: BoardTest.date("2026-12-01T17:00:00+08:00")))
                == #"{"id":42,"scheduledAt":"2026-12-01T09:00:00Z"}"#)
        #expect(text(WorkTaskRequests.schedule(id: 42, at: nil)) == #"{"id":42,"scheduledAt":null}"#)
    }
}
