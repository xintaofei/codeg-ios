import Testing
@testable import Codeg

/// Mirrors the routing table in the web's `src/lib/acp-error-presentation.ts`.
struct AcpErrorRouteTests {
    @Test func failedTurnVerdictsFailTheTurn() {
        for code in AcpErrorRoute.failedTurnVerdicts.subtracting(AcpErrorRoute.agentWordsVerdicts) {
            #expect(AcpErrorRoute.route(code: code, message: "m") == .failsTurn(message: "m"))
        }
    }

    @Test func codeLessErrorIsTheAgentsRejectionWithoutThePrefix() {
        #expect(AcpErrorRoute.route(code: nil, message: "ACP protocol error: Model refused")
                == .failsTurn(message: "Model refused", fromAgent: true))
        #expect(AcpErrorRoute.route(code: "", message: "plain") == .failsTurn(message: "plain", fromAgent: true))
    }

    @Test func turnContinuingCodesAreNotices() {
        for code in ["image_dropped", "set_mode_failed", "set_config_option_failed",
                     "goal_control_failed", "session_load_fallback",
                     "grok_model_switch_incompatible_agent", "turn_failed_refusal",
                     "turn_failed_max_tokens", "process_exited", "something_new"] {
            #expect(AcpErrorRoute.route(code: code, message: "m") == .notice(message: "m"))
        }
    }

    @Test func failedCompactionIsAlreadyOnItsCard() {
        #expect(AcpErrorRoute.route(code: "compaction_failed", message: "m") == .silent)
    }
}

/// A Codex hook that blocked the turn (`turn_failed_empty_hook`, codeg ≥ 0.46):
/// the turn failed, and the message is the hook's own reason — the agent's
/// words, which a later codeg verdict doesn't replace. The `fromAgent` here is
/// what the routing fix gives: dropping only the verdict-set entry would still
/// fail the turn, so these assert the agent's words too.
@MainActor
struct HookBlockedTurnTests {
    static let words = "UserPromptSubmit hook blocked the prompt: blocked by probe policy"

    @Test func aHookVerdictFailsTheTurnInTheAgentsWords() {
        #expect(AcpErrorRoute.route(code: "turn_failed_empty_hook", message: Self.words)
                == .failsTurn(message: Self.words, fromAgent: true))
    }

    @Test func aLaterVerdictDoesNotReplaceTheHooksReason() {
        let live = LiveTurn()
        guard case .failsTurn(let text, let fromAgent) = AcpErrorRoute.route(code: "turn_failed_empty_hook", message: Self.words) else {
            Issue.record("not a failed turn"); return
        }
        #expect(live.recordFailure(text, details: nil, fromAgent: fromAgent))
        guard case .failsTurn(let later, let laterFromAgent) = AcpErrorRoute.route(code: "turn_failed_empty", message: "The agent ended the turn without a reply.") else {
            Issue.record("not a failed turn"); return
        }
        #expect(!live.recordFailure(later, details: nil, fromAgent: laterFromAgent))
        #expect(live.errorMessage == Self.words)
        #expect(live.errorFromAgent)
    }
}
