import Foundation
import Testing
@testable import Codeg

/// `codeg://task/<id>` opens the to-do (appendix E §E.3.2).
@MainActor
@Suite struct TaskDeepLinkTests {
    private func model(compact: Bool) -> AppModel {
        let defaults = UserDefaults(suiteName: "TaskDeepLinkTests-\(UUID().uuidString)")!
        let model = AppModel(serverStore: ServerStore(defaults: defaults))
        model.isCompact = compact
        return model
    }

    @Test func deepLinkCodegTaskIdOpensTheToDo() throws {
        #expect(Route.from(url: try #require(URL(string: "codeg://task/42"))) == .workTask(42))
        #expect(Route.from(url: try #require(URL(string: "codeg://task/abc"))) == nil)

        let phone = model(compact: true)
        phone.handle(url: try #require(URL(string: "codeg://task/42")))
        #expect(phone.selectedTab == .activity)
        #expect(phone.paths[.activity] == [.workTask(42)])

        let pad = model(compact: false)
        pad.handle(url: try #require(URL(string: "codeg://task/42")))
        #expect(pad.sidebarSection == .tasks)
        #expect(pad.contentPath == [.workTask(42)])
    }

    @Test func aToDosConversationCarriesTheToDoThatDrivesIt() {
        let pad = model(compact: false)
        pad.open(.taskConversation(conversationID: 881, taskID: 42))
        #expect(pad.selectedConversationID == 881)
        #expect(pad.conversationDriver?.taskID == 42)
        pad.open(.conversation(9))
        #expect(pad.conversationDriver == nil)
    }
}
