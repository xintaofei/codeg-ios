import Foundation
import Testing
@testable import Codeg

/// The server's error envelope (`app_error.rs` `AppCommandError`) and what the
/// client makes of it: the raw-key parse, the 409 split, 501 handling, and the
/// central wording in `ServerErrorText`.
@Suite struct ServerErrorEnvelopeTests {
    private func error(_ status: Int, _ json: String) -> APIError {
        APIError.from(status: status, body: Data(json.utf8))
    }

    // MARK: - Parsing

    @Test func readsEveryEnvelopeFieldByItsRawKey() {
        let body = #"""
        {"code":"already_exists","message":"a skill named 'foo' already exists at /home/u/.claude/skills/foo",
         "detail":"extra","i18n_key":"errors.idTaken",
         "i18n_params":{"code":"id_taken","detail":"/home/u/.claude/skills/foo","snake_key":"kept"}}
        """#
        let parsed = ServerError.parse(Data(body.utf8))
        #expect(parsed?.code == "already_exists")
        #expect(parsed?.detail == "extra")
        #expect(parsed?.i18nKey == "errors.idTaken")
        #expect(parsed?.reason == "id_taken")
        #expect(parsed?.reasonDetail == "/home/u/.claude/skills/foo")
        // Keys inside `i18n_params` are the server's, unconverted.
        #expect(parsed?.i18nParams?["snake_key"] == "kept")
        #expect(parsed?.i18nParams?["snakeKey"] == nil)
    }

    @Test func carriesTheEnvelopeOntoTheServerError() {
        let api = error(500, #"{"code":"database_error","message":"Database operation failed","detail":"validation error: task is not canceled"}"#)
        #expect(api.serverStatus == 500)
        #expect(api.serverCode == "database_error")
        #expect(api.serverMessage == "Database operation failed")
        #expect(api.serverDetail == "validation error: task is not canceled")
        #expect(api.reason == nil)
        // Shown like the desktop: the detail, without DbError's English prefix.
        #expect(api.errorDescription?.hasPrefix("task is not canceled") == true)
    }

    @Test func stringifiesNonStringParamsAndSurvivesNonObjectBodies() {
        let parsed = ServerError.parse(Data(#"{"code":"x","i18n_params":{"n":3,"b":true}}"#.utf8))
        #expect(parsed?.i18nParams?["n"] == "3")
        #expect(parsed?.i18nParams?["b"] == "true")
        #expect(ServerError.parse(Data("<html>Bad Gateway</html>".utf8)) == nil)
        #expect(ServerError.parse(Data()) == nil)
        let bare = error(502, "<html>Bad Gateway</html>")
        #expect(bare.serverCode == nil)
        #expect(bare.serverMessage?.isEmpty == false)
    }

    // MARK: - 401 / 409

    @Test func splitsTheConflicts() {
        if case .turnInProgress = error(409, #"{"code":"turn_in_progress","message":"busy"}"#) {} else {
            Issue.record("turn_in_progress should map to .turnInProgress")
        }
        // A bare 409 (no envelope) still reads as a running turn.
        if case .turnInProgress = error(409, "") {} else { Issue.record("bare 409") }
        // `already_exists` keeps the server's own words and reason.
        let taken = error(409, #"{"code":"already_exists","message":"taken","i18n_params":{"code":"id_taken","detail":"/s/foo"}}"#)
        #expect(taken.serverStatus == 409)
        #expect(taken.reason == "id_taken")
        if case .unauthorized = error(401, #"{"code":"x"}"#) {} else { Issue.record("401") }
    }

    // MARK: - 501

    @Test func notImplementedNeedsBoth501AndTheRouterCode() {
        let codeg = error(501, #"{"code":"not_implemented","message":"API endpoint 'api/mcp_inventory' is not available in web mode"}"#)
        #expect(codeg.isNotImplemented)
        // A proxy's bare 501: an ordinary failure, never a downgrade.
        #expect(!error(501, "Not Implemented").isNotImplemented)
        #expect(!error(501, #"{"code":"io_error","message":"x"}"#).isNotImplemented)
        // The code under any other status isn't the router's verdict.
        #expect(!error(500, #"{"code":"not_implemented","message":"x"}"#).isNotImplemented)
        #expect(!error(404, #"{"code":"not_implemented","message":"x"}"#).isNotImplemented)
    }

    @Test func a501IsNeverRetried() async {
        #expect(!error(501, #"{"code":"not_implemented","message":"x"}"#).isTransient)
        #expect(!error(501, "").isTransient)
        #expect(error(500, "").isTransient)
        #expect(error(503, "").isTransient)

        let calls = Counter()
        do {
            _ = try await withNetworkRetry(attempts: 3) { () async throws -> Int in
                await calls.bump()
                throw APIError.from(status: 501, body: Data(#"{"code":"not_implemented","message":"x"}"#.utf8))
            }
            Issue.record("expected the 501 to propagate")
        } catch {}
        #expect(await calls.value == 1)
    }

    // MARK: - Wording

    @Test func providerSentinelsReadAsTheirMeaning() {
        let inUse = error(400, #"{"code":"invalid_input","message":"PROVIDER_IN_USE:Claude Code, Codex"}"#)
        let inUseText = ServerErrorText.localized(inUse)
        #expect(inUseText?.contains("Claude Code, Codex") == true)
        #expect(inUseText?.contains("PROVIDER_IN_USE") == false)

        let endpoint = error(400, #"{"code":"invalid_input","message":"PROVIDER_ENDPOINT_IN_USE:Google Antigravity"}"#)
        let endpointText = ServerErrorText.localized(endpoint)
        #expect(endpointText?.contains("Google Antigravity") == true)
        #expect(endpointText != inUseText)
        #expect(endpoint.errorDescription == endpointText)
    }

    @Test func skillReasonsReadAsTheirMeaning() {
        let taken = error(409, #"{"code":"already_exists","message":"x","i18n_params":{"code":"id_taken","detail":"/home/u/.claude/skills/foo"}}"#)
        #expect(ServerErrorText.localized(taken)?.contains("foo") == true)
        #expect(ServerErrorText.localized(taken)?.contains("/home/u") == false)

        let ack = error(400, #"{"code":"invalid_input","message":"x","i18n_params":{"code":"acknowledgement_required"}}"#)
        #expect(ServerErrorText.localized(ack) != nil)
        let changed = error(400, #"{"code":"invalid_input","message":"x","i18n_params":{"code":"effects_changed"}}"#)
        #expect(ServerErrorText.localized(changed) != nil)
        #expect(ServerErrorText.localized(changed) != ServerErrorText.localized(ack))
    }

    @Test func recognizesADeletedWorkTask() {
        let gone = error(500, #"{"code":"database_error","message":"Database operation failed","detail":"not found: work task 12"}"#)
        #expect(ServerErrorText.isWorkTaskNotFound(gone))
        #expect(ServerErrorText.localized(gone) != nil)
        let other = error(500, #"{"code":"database_error","message":"Database operation failed","detail":"validation error: task is not in review"}"#)
        #expect(!ServerErrorText.isWorkTaskNotFound(other))
        #expect(ServerErrorText.localized(other) == nil)
    }

    @Test func leavesUnknownFailuresToTheServerText() {
        #expect(ServerErrorText.localized(error(400, #"{"code":"invalid_input","message":"bad"}"#)) == nil)
        #expect(ServerErrorText.localized(APIError.transport("x")) == nil)
        #expect(ServerErrorText.displayDetail("  conflict: taken ") == "taken")
        #expect(ServerErrorText.displayDetail("   ") == nil)
        #expect(ServerErrorText.displayDetail("plain") == "plain")
    }
}

private actor Counter {
    private(set) var value = 0
    func bump() { value += 1 }
}
