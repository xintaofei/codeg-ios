import Foundation
import Testing
@testable import Codeg

/// A to-do from a project's forge issue or pull request
/// (`work_task_create_from_forge`): the list comes from the project's `origin`
/// as the server reads it; the create sends only the item's coordinates and
/// list snapshot. Names follow the Android `ForgeTaskCreatorTest`.
@MainActor
@Suite struct ForgeTaskCreatorTests {
    let server = WorkTaskServer()
    static let remote = ForgeRemote(serverHost: "github.com", ownerRepo: "o/r", remoteURL: "git@github.com:o/r.git",
                                    webOrigin: "https://github.com")
    static let issue = ForgeIssueRow(number: 12, title: "Login breaks", body: "Steps…", labels: [ForgeLabel(name: "bug", color: "#ff0000")],
                                     author: "ann", htmlURL: "https://github.com/o/r/issues/12", comments: 2)
    static let pr = ForgeIssueRow(number: 40, title: "Add retries", draft: true, author: "bo",
                                  htmlURL: "https://github.com/o/r/pull/40", isPR: true)

    private func creator() async -> ForgeTaskCreator {
        let caps = await BoardTest.capabilities("0.50.1")
        let server = self.server
        return ForgeTaskCreator(capabilities: caps, backendFor: { _ in server })
    }

    @Test func theWireShapesDecodeAsTheServerWritesThem() throws {
        let list = try CodegJSON.rawDecoder.decode(ForgeIssueList.self, from: Data(#"""
        {"rows":[{"number":12,"title":"Login breaks","body":"Steps…","state":"open","draft":false,"labels":[{"name":"bug","color":"#ff0000"}],"author":"ann","author_avatar":null,"updated_at":"2026-11-29T02:00:00Z","html_url":"https://github.com/o/r/issues/12","is_pr":false,"comments":2}],
         "page":1,"per_page":30,"total_count":1,"reachable_count":null,"has_next":false,"incomplete":false}
        """#.utf8))
        #expect(list.rows.first?.labels.first?.name == "bug")
        #expect(list.rows.first?.isPR == false)
        let remote = try CodegJSON.rawDecoder.decode(ForgeRemote.self, from: Data(
            #"{"server_host":"github.com","owner_repo":"o/r","remote_url":"x","web_origin":"https://github.com","provider":"github","supported":true}"#.utf8))
        #expect(remote.ownerRepo == "o/r" && remote.supported)
        let mismatch = try ForgeCreateResult.decode(Data(#"{"outcome":"folder_mismatch","folder_remote":null}"#.utf8))
        #expect(mismatch == .folderMismatch(folderRemote: nil))
        let created = try ForgeCreateResult.decode(Data(#"{"outcome":"created","task":{"id":51,"folder_id":3,"title":"Login breaks"}}"#.utf8))
        if case .created(let task) = created { #expect(task.id == 51) } else { Issue.record("expected created") }
    }

    @Test func anIssueBecomesAToDoFromItsCoordinatesAndListSnapshotWithTheScenarioAndTheCommentAnswer() async {
        let c = await creator()
        await server.set(remotes: [Self.remote])
        await server.set(forgeLists: [ForgeIssueList(rows: [Self.issue])])
        await server.set(forgeResults: [.created(WorkTask(id: 51, folderId: 3, title: "Login breaks"))])
        await c.open(folderID: 3)
        #expect(await server.sentTo("folder_forge_remote") == [#"{"folderId":3}"#])
        #expect(await server.sentTo("forge_list_issues") == [
            #"{"folderId":3,"query":{"assignedMe":false,"labels":[],"page":1,"perPage":30,"sort":"newest","state":"open","tab":"issues"}}"#,
        ])
        c.pick(Self.issue)
        await c.create()
        #expect(await server.sentTo("work_task_create_from_forge") == [
            #"{"draft":{"folder_id":3,"force":false,"scenario":"fix","snapshot":{"author":"ann","body":"Steps…","labels":["bug"],"title":"Login breaks"},"source":{"kind":"issue","number":12,"owner_repo":"o/r","provider":"github","server_host":"github.com"},"writeback":true}}"#,
        ])
        #expect(c.takeCreated() == 51)
        #expect(c.state == nil)
    }

    @Test func aPullRequestIsHandledByReviewAndADuplicateAnswerOffersCreateAnywayWithForce() async {
        let c = await creator()
        await server.set(remotes: [Self.remote])
        await server.set(forgeLists: [ForgeIssueList(rows: [Self.pr])])
        await server.set(forgeResults: [.duplicate(existing: WorkTask(id: 7, folderId: 3, title: "Add retries")),
                                        .created(WorkTask(id: 52, folderId: 3))])
        await c.open(folderID: 3)
        await c.selectTab(.prs)
        #expect(await server.sentTo("forge_list_issues").last?.contains(#""tab":"prs""#) == true)
        c.pick(Self.pr)
        #expect(c.state?.trigger?.scenario == "review_fix")
        c.editTrigger {
            $0.scenario = "review_only"
            $0.instruction = "  focus on retries "
            $0.writeback = false
            $0.agentType = "codex"
        }
        await c.create()
        #expect(c.state?.trigger?.duplicate?.id == 7)
        #expect(c.takeCreated() == nil)
        await c.create(force: true)
        let bodies = await server.sentTo("work_task_create_from_forge")
        #expect(bodies[0].contains(#""source":{"kind":"pr","number":40,"owner_repo":"o/r","provider":"github","server_host":"github.com"}"#))
        #expect(bodies[0].contains(#""agent_type":"codex""#))
        #expect(bodies[0].contains(#""instruction":"focus on retries""#))
        #expect(bodies[0].contains(#""scenario":"review_only""#))
        #expect(bodies[0].contains(#""writeback":false"#))
        #expect(bodies[0].contains(#""force":false"#))
        #expect(bodies[1].contains(#""force":true"#))
        #expect(c.takeCreated() == 52)
    }

    @Test func aProjectWhoseOriginIsNoForgeListsNothingAndAMismatchIsSaidNotCreated() async {
        let c = await creator()
        await server.set(remotes: [ForgeRemote(serverHost: "bitbucket.org", ownerRepo: "o/r", supported: false), Self.remote])
        await server.set(forgeLists: [ForgeIssueList(rows: [Self.issue])])
        await server.set(forgeResults: [.folderMismatch(folderRemote: ForgeRemote(serverHost: "github.com", ownerRepo: "o/other"))])
        await c.open(folderID: 3)
        #expect(await server.sentTo("forge_list_issues").isEmpty)
        await c.selectFolder(4)
        c.pick(Self.issue)
        await c.create()
        #expect(c.state?.trigger?.mismatch?.ownerRepo == "o/other")
        #expect(c.takeCreated() == nil)
        #expect(await server.sentTo("work_task_create_from_forge").first?.contains(#""folder_id":4"#) == true)
    }
}
