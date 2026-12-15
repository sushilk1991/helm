import Foundation
@testable import HelmCore
import Testing

struct TaskRetryTests {
    @Test @MainActor func retryPreservesIdentityDependenciesAndOtherDecisions() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let db = try HelmDatabase(path: ":memory:")
        let plane = HelmControlPlane(database: db)
        let project = try await plane.createProject(name: "Test", goal: "Run", workspaceRoot: root)
        let agent = try await plane.addAgent(projectID: project.id, name: "Probe", role: .coder, goal: "Run", backend: .mock)
        let first = DelegatedTask(projectID: project.id, assignedAgentID: agent.id, title: "First",
                                  instructions: "step one", status: .needsHuman)
        let next = DelegatedTask(projectID: project.id, assignedAgentID: agent.id, title: "Next",
                                 instructions: "step two", status: .blocked, waitingOn: [first.id])
        let unrelated = DelegatedTask(projectID: project.id, assignedAgentID: agent.id, title: "Other",
                                      instructions: "leave alone", status: .needsHuman, taskKind: .chat)
        for task in [first, next, unrelated] { try await db.insertTask(task) }
        await #expect(throws: ControlPlaneError.self) {
            try await plane.retryTask(projectID: project.id, taskID: next.id, machineID: nil)
        }
        let alert = try await db.triggerDurableHold(alert: ExceptionAlert(projectID: project.id, taskID: first.id,
            agentID: agent.id, kind: .providerFailure, title: "Failed", suggestedOptions: ["retry", "abort"], dedupKey: "one"))
        _ = try await plane.rerouteTaskToMachine(projectID: project.id, taskID: first.id, targetMachineID: nil)
        await plane.activeRunTasks[project.id]?.value
        #expect(try await db.fetchException(id: alert.id)?.status == .resolved)
        #expect(try await db.listTasks(projectID: project.id).count == 3)
        #expect(try await db.fetchTask(id: unrelated.id)?.status == .needsHuman)
        #expect(try await db.fetchTask(id: first.id)?.status == .done)
        #expect(try await db.fetchTask(id: next.id)?.waitingOn == [first.id])
        #expect(try await db.fetchTask(id: next.id)?.status == .done)
        await #expect(throws: ControlPlaneError.self) {
            try await plane.retryTask(projectID: project.id, taskID: first.id, machineID: nil)
        }
    }

    @Test func requestedIsolationNeverFallsBackToMainCheckout() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let id = UUID()
        await #expect(throws: ControlPlaneError.self) {
            try await WorktreeManager.prepareWorkspace(workspaceRoot: root, agentName: "Writer", taskID: id, isolate: true)
        }
        try FileManager.default.createDirectory(at: root.appendingPathComponent(".git"), withIntermediateDirectories: true)
        await #expect(throws: ControlPlaneError.self) {
            try await WorktreeManager.prepareWorkspace(workspaceRoot: root, agentName: "Writer", taskID: id, isolate: true)
        }
    }
}
