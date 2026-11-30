import Foundation
import Testing
@testable import Codeg

/// The `system` agents' version card and upgrade (plan §B7): agy found or not
/// on the server, the vendor updater run through `acp_update_system_agent`,
/// its log streamed on `app://agent-install` by task id.
@MainActor
@Suite struct SystemAgentUpdateTests {
    private func agent(_ type: AgentType = .antigravity, dist: String? = "system", installed: String? = nil,
                       installUrl: String? = "https://antigravity.google/download", selfUpdate: Bool? = true) throws -> AcpAgentInfo {
        var row: [String: Any] = [
            "agent_type": type.rawValue, "registry_id": type.rawValue, "name": "Antigravity", "description": "",
            "available": true, "enabled": true, "sort_order": 0, "env": [String: String](),
        ]
        if let dist { row["distribution_type"] = dist }
        if let installed { row["installed_version"] = installed }
        if let installUrl { row["install_url"] = installUrl }
        if let selfUpdate { row["supports_self_update"] = selfUpdate }
        return try CodegJSON.decoder.decode(AcpAgentInfo.self, from: JSONSerialization.data(withJSONObject: row))
    }

    private func preflight(_ status: String) throws -> PreflightResult {
        try CodegJSON.decoder.decode(PreflightResult.self, from: Data(#"""
        {"agent_type":"antigravity","agent_name":"Antigravity","passed":false,
         "checks":[{"check_id":"system_cli","label":"agy","status":"\#(status)","message":"m","fixes":[]}]}
        """#.utf8))
    }

    @Test func decodesTheInstallUrlAndSelfUpdateFlag() throws {
        let row = try agent()
        #expect(row.installUrl == "https://antigravity.google/download")
        #expect(row.supportsSelfUpdate == true)
        let older = try agent(dist: "binary", installUrl: nil, selfUpdate: nil)
        #expect(older.installUrl == nil && older.supportsSelfUpdate == nil)
    }

    @Test func thePreflightDecidesWhetherItIsInstalled() throws {
        #expect(AgentVersion.systemCliFound(try preflight("pass")) == true)
        #expect(AgentVersion.systemCliFound(try preflight("fail")) == false)
        #expect(AgentVersion.systemCliFound(nil) == nil)
        // Found by the preflight even with no version printed.
        #expect(AgentVersion.systemStatus(try agent(), systemCliFound: true) == .installed(version: nil, upgradable: true))
        // Missing by the preflight even with a stale version kept.
        #expect(AgentVersion.systemStatus(try agent(installed: "1.5.20"), systemCliFound: false)
            == .missing(installUrl: "https://antigravity.google/download"))
        // No preflight yet: a known version is the evidence.
        #expect(AgentVersion.systemStatus(try agent(installed: "1.5.20"), systemCliFound: nil)
            == .installed(version: "1.5.20", upgradable: true))
        #expect(AgentVersion.systemStatus(try agent(), systemCliFound: nil) == .missing(installUrl: "https://antigravity.google/download"))
    }

    @Test func offersNoUpgradeWithoutTheVendorsUpdater() throws {
        #expect(AgentVersion.systemStatus(try agent(installed: "2.0", selfUpdate: false), systemCliFound: true)
            == .installed(version: "2.0", upgradable: false))
        #expect(AgentVersion.systemStatus(try agent(installed: "2.0", selfUpdate: nil), systemCliFound: true)
            == .installed(version: "2.0", upgradable: false))
    }

    @Test func onlySystemAgentsGetThisCard() throws {
        #expect(AgentVersion.systemStatus(try agent(dist: "binary"), systemCliFound: true) == nil)
        #expect(AgentVersion.systemStatus(try agent(dist: nil), systemCliFound: true) == nil)
        // …and the managed-install row still skips them.
        #expect(AgentVersion.check(try agent()) == nil)
    }

    @Test func decodesTheInstallStreamFrames() {
        let frame = JSONValue.object(["task_id": .string("t1"), "kind": .string("log"), "payload": .string("a\nb")])
        #expect(AgentInstallEvent(frame) == AgentInstallEvent(taskId: "t1", kind: .log, payload: "a\nb"))
        #expect(AgentInstallEvent(.object(["task_id": .string("t1"), "kind": .string("paused")]))?.kind == .other("paused"))
        #expect(AgentInstallEvent(.object(["kind": .string("log")])) == nil)
        #expect(AgentInstallEvent(.string("x")) == nil)

        var progress = SystemUpdateProgress(taskId: "t1", snapshot: nil)
        progress.apply(AgentInstallEvent(taskId: "t1", kind: .log, payload: "$ agy update\nUpdating…"))
        progress.apply(AgentInstallEvent(taskId: "other", kind: .log, payload: "not mine"))
        progress.apply(AgentInstallEvent(taskId: "t1", kind: .completed, payload: "Antigravity 1.6.0"))
        #expect(progress.lines == ["$ agy update", "Updating…"])
        for i in 0..<300 { progress.apply(AgentInstallEvent(taskId: "t1", kind: .log, payload: "\(i)")) }
        #expect(progress.lines.count == SystemUpdateProgress.maxLines)
        #expect(progress.lines.last == "299")
    }

    @Test func encodesTheUpdateRequest() throws {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        #expect(String(decoding: try encoder.encode(UpdateSystemAgentBody(agentType: .antigravity, taskId: "t")), as: UTF8.self)
            == #"{"agentType":"antigravity","taskId":"t"}"#)
    }

    /// The run streams its own task's log, ends with the server's answer,
    /// and keeps that outcome on the page model until dismissed.
    @Test func streamsTheUpdatersLogAndKeepsTheOutcome() async throws {
        let row = try agent(installed: "1.5.20")
        let backend = RecordingBackend(agents: [row])
        let hub = ServerEventHub(connector: { _ in (AsyncStream { $0.finish() }, {}) })
        final class Box: @unchecked Sendable { var taskId: String?; var hub: ServerEventHub? }
        let box = Box()
        box.hub = hub
        let model = AgentsSettingsModel(backend: backend, systemUpdater: { type, taskId in
            #expect(type == .antigravity)
            box.taskId = taskId
            await MainActor.run {
                box.hub?.dispatch(.message(channel: "app://agent-install", payload: .object([
                    "task_id": .string(taskId), "kind": .string("log"), "payload": .string("$ agy update")])))
                box.hub?.dispatch(.message(channel: "app://agent-install", payload: .object([
                    "task_id": .string("someone-else"), "kind": .string("log"), "payload": .string("x")])))
            }
            for _ in 0..<5 { await Task.yield() }
            return "1.6.0"
        })
        model.events = hub
        await model.load()
        #expect(await model.runSystemUpdate(.antigravity))
        let progress = try #require(model.systemUpdates[.antigravity])
        #expect(progress.taskId == box.taskId)
        #expect(progress.lines == ["$ agy update"])
        #expect(progress.state == .succeeded(version: "1.6.0", previous: "1.5.20"))
        #expect(!model.installing.contains(.antigravity))
        model.dismissSystemUpdate(.antigravity)
        #expect(model.systemUpdates[.antigravity] == nil)
    }

    @Test func showsTheUpdatersFailure() async throws {
        let backend = RecordingBackend(agents: [try agent(installed: "1.5.20")])
        let model = AgentsSettingsModel(backend: backend, systemUpdater: { _, _ in
            throw APIError.server(status: 500, code: "task_execution_failed", message: "Antigravity update failed: offline")
        })
        await model.load()
        #expect(!(await model.runSystemUpdate(.antigravity)))
        guard case .failed(let message)? = model.systemUpdates[.antigravity]?.state else {
            Issue.record("no failure kept"); return
        }
        #expect(message.contains("offline"))
    }

    @Test func successSaysWhetherAnythingChanged() {
        let name = "Antigravity", version = "1.6"
        #expect(SystemAgentVersionSection.successText(name: name, version: version, previous: version)
            == String(localized: "\(name) is already up to date (\(version))"))
        let upgraded = SystemAgentVersionSection.successText(name: name, version: "1.7", previous: version)
        #expect(upgraded.contains("1.7"))
        #expect(upgraded != SystemAgentVersionSection.successText(name: name, version: "1.7", previous: "1.7"))
    }
}
