import Foundation
@testable import HelmCore
import Testing

struct DeliveryTests {
    private func git(_ args: [String], in root: URL) async throws {
        let result = try await ProcessRunner.run(executableURL: URL(fileURLWithPath: "/usr/bin/git"),
            arguments: args, currentDirectoryURL: root)
        try #require(result.exitCode == 0)
    }

    @Test func tenItemsAreDurableOrderedAndExclusive() async throws {
        let db = try HelmDatabase(path: ":memory:")
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let project = Project(name: "Studio", goal: "Different goal", workspaceRoot: root)
        let agent = AgentProfile(projectID: project.id, name: "Builder", role: .coder, goal: "Build", backend: .codexCLI)
        try await db.insertProject(project)
        try await db.insertAgent(agent)
        let items = (1...10).map { "Item \($0)" }
        for _ in 0..<2 {
            await #expect(throws: ControlPlaneError.self) {
                try await db.enqueueDelivery(projectID: project.id, agentID: agent.id, items: items)
            }
            try #require(try await db.listTasks(projectID: project.id).isEmpty)
            try await git(["init", "-q"], in: root)
        }
        try await git(["-c", "user.email=test@example.org", "-c", "user.name=Test", "commit",
                       "--no-gpg-sign", "--allow-empty", "-qm", "Initial"], in: root)
        try await db.enqueueDelivery(projectID: project.id, agentID: agent.id, items: items, check: .swift)
        let tasks = try await db.listTasks(projectID: project.id)
        #expect(tasks.count == 10)
        #expect(tasks.allSatisfy { $0.deliveryCheck == .swift })
        await #expect(throws: ControlPlaneError.self) {
            try await db.insertTask(DelegatedTask(projectID: project.id, assignedAgentID: agent.id,
                title: "Competing work", instructions: "Chat", taskKind: .chat))
        }
        #expect(tasks.filter { $0.status == .queued }.count == 1)
        #expect(tasks.filter { $0.status == .blocked }.count == 9)
        for i in 1..<10 {
            let prior = try #require(tasks.first { $0.title == items[i-1] })
            #expect(tasks.first { $0.title == items[i] }?.waitingOn == [prior.id])
        }
        await #expect(throws: ControlPlaneError.self) {
            try await db.enqueueDelivery(projectID: project.id, agentID: agent.id, items: items)
        }
        #expect(try await db.listTasks(projectID: project.id).count == 10)
        let first = try #require(tasks.first { $0.status == .queued })
        let gate = HumanDecisionGate(database: db)
        let alert = try await gate.triggerHold(alert: ExceptionAlert(projectID: project.id, taskID: first.id,
            agentID: agent.id, kind: .humanDecision, title: "Held", summary: "Review", dedupKey: "test"))
        _ = try await gate.resolve(exceptionID: alert.id, resolution: .abort)
        #expect(try await db.listTasks(projectID: project.id).allSatisfy { $0.status == .cancelled })
        try await db.enqueueDelivery(projectID: project.id, agentID: agent.id, items: ["Restart"])
    }

    @Test func reviewRequiresEvidence() {
        #expect(DeliveryReview.parse("Done") == nil)
        let fenced = """
        ```json
        {"passed":true,"tests":"22 passed","evidence":"Verified behavior"}
        ```
        """
        #expect(DeliveryReview.parse(fenced)?.passed == true)
        #expect(DeliveryReview.parse(#"{"passed":true,"tests":"  ","evidence":"checked"}"#) == nil)
        #expect(DeliveryReview.parse(#"{"passed":false,"tests":"failed","evidence":"broken build"}"#)?.passed == false)
        #expect(DeliveryReview.parse(#"{"passed":true,"tests":"22 passed","evidence":"All call sites updated"}"#)?.passed == true)
    }
}
