import Foundation
import Testing
@testable import Codeg

/// "Waiting for you" (desktop `blocking-prompts.ts` + `refreshAttention`):
/// which prompt a mark shows, and the registry a session screen keeps for
/// the list rows beside it — per server, per screen, taken back when the
/// screen lets the connection go (plan U11: no snapshot polling).
@MainActor
@Suite struct AttentionRegistryTests {
    private let server = URL(string: "http://10.0.0.2:3080")!
    private let other = URL(string: "http://10.0.0.9:3080")!

    @Test func theHardestBlockShows() {
        #expect(AwaitingKind.of(permission: true, questions: 2, planApproval: true) == .permission)
        #expect(AwaitingKind.of(permission: false, questions: 1, planApproval: true) == .question)
        #expect(AwaitingKind.of(permission: false, questions: nil, planApproval: true) == .plan)
        #expect(AwaitingKind.of(permission: false, questions: nil, planApproval: false) == nil)
    }

    /// A question set with no questions renders no card, so it asks nothing.
    @Test func anEmptyQuestionSetWaitsOnNobody() {
        #expect(AwaitingKind.of(permission: false, questions: 0, planApproval: false) == nil)
        #expect(AwaitingKind.of(permission: false, questions: 0, planApproval: true) == .plan)
    }

    @Test func eachKindHasItsOwnWords() {
        #expect(Set(AwaitingKind.allCases.map(\.label)).count == AwaitingKind.allCases.count)
    }

    /// The screen's state machine as the registry sees it: a request arrives,
    /// is answered, another arrives, the screen goes.
    @Test func aScreensEntryFollowsItsPrompts() {
        let registry = AttentionRegistry()
        let screen = UUID()
        registry.set(.permission, owner: screen, baseURL: server, token: "t", conversationID: 7)
        #expect(registry.kind(baseURL: server, token: "t", conversationID: 7) == .permission)
        registry.set(nil, owner: screen, baseURL: server, token: "t", conversationID: 7)
        #expect(registry.kind(baseURL: server, token: "t", conversationID: 7) == nil)
        #expect(registry.entries.isEmpty)
        registry.set(.question, owner: screen, baseURL: server, token: "t", conversationID: 7)
        registry.clear(owner: screen)
        #expect(registry.kind(baseURL: server, token: "t", conversationID: 7) == nil)
        #expect(registry.entries.isEmpty)
    }

    @Test func theSameIdOnAnotherServerIsNotMarked() {
        let registry = AttentionRegistry()
        registry.set(.plan, owner: UUID(), baseURL: server, token: "t", conversationID: 7)
        #expect(registry.kind(baseURL: other, token: "t", conversationID: 7) == nil)
        // Nor under another token for the same address.
        #expect(registry.kind(baseURL: server, token: "t2", conversationID: 7) == nil)
    }

    /// A draft linked to its conversation (or a screen re-pointed) moves its
    /// entry; nothing is left under the old id.
    @Test func aRepointedScreenTakesItsOldEntryBack() {
        let registry = AttentionRegistry()
        let screen = UUID()
        registry.set(.permission, owner: screen, baseURL: server, token: "t", conversationID: 7)
        registry.set(.permission, owner: screen, baseURL: server, token: "t", conversationID: 8)
        #expect(registry.kind(baseURL: server, token: "t", conversationID: 7) == nil)
        #expect(registry.kind(baseURL: server, token: "t", conversationID: 8) == .permission)
        // No conversation at all (a draft before its first send): nothing.
        registry.set(.permission, owner: screen, baseURL: server, token: "t", conversationID: nil)
        #expect(registry.entries.isEmpty)
    }

    /// Two screens on one conversation each keep their own word: one going
    /// doesn't clear the other's.
    @Test func twoScreensKeepTheirOwnWord() {
        let registry = AttentionRegistry()
        let a = UUID(), b = UUID()
        registry.set(.plan, owner: a, baseURL: server, token: "t", conversationID: 7)
        registry.set(.permission, owner: b, baseURL: server, token: "t", conversationID: 7)
        #expect(registry.kind(baseURL: server, token: "t", conversationID: 7) == .permission)
        registry.clear(owner: b)
        #expect(registry.kind(baseURL: server, token: "t", conversationID: 7) == .plan)
    }
}
