import Foundation
@testable import HelmAppCore
@testable import HelmBrowser
@testable import HelmCore
@testable import HelmIsolation
import Observation
import os
import Testing

@Suite("Workspace polling")
@MainActor
struct PollingTests {
    /// Reads every published collection the poll refreshes and reports whether any of them notified during `work`.
    private func notifies(_ store: HelmWorkspaceStore, during work: () async -> Void) async -> Bool {
        let fired = OSAllocatedUnfairLock(initialState: false)
        withObservationTracking {
            let cp = store.controlPlane
            _ = (cp.projects, cp.agentsByProject, cp.tasksByProject, cp.openExceptionsByProject)
            _ = (cp.chatMessagesByProject, cp.workFeedByProject, cp.routinesByProject)
            _ = (store.chatMessagesByProject, store.workFeedByProject, store.eventsByProject, store.routinesByProject)
            _ = (store.artifactsByProject, store.sharedStateByProject, store.privateMemoryByAgent)
        } onChange: {
            fired.withLock { $0 = true }
        }
        await work()
        return fired.withLock { $0 }
    }

    @Test("Refreshing unchanged data does not re-render, and a poll still picks up writes from another process")
    func pollOnlyPublishesChanges() async throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("HelmPolling_\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: dir) }
        let path = dir.appendingPathComponent("helm.sqlite").path
        let db = try HelmDatabase(path: path)
        let ocr = VisionOCRService()
        let router = ExecutionRouter()
        let browser = BrowseReadActTool(ocrService: ocr)
        let store = HelmWorkspaceStore(
            controlPlane: HelmControlPlane(database: db, sandboxExecutor: router, browserService: browser),
            ocrService: ocr,
            sandboxExecutor: router,
            browserService: browser,
            notificationCoordinator: NotificationCoordinator(
                arguments: ["--headless"],
                environment: ["HELM_DISABLE_NOTIFICATIONS": "1", "HELM_NO_ACTIVATE": "1"]
            )
        )
        // Boot reconciliation pauses running projects, so let it finish before seeding one.
        await store.reloadAll()

        let running = Project(name: "Running", goal: "g", workspaceRoot: dir, status: .running)
        let idle = Project(name: "Idle", goal: "g", workspaceRoot: dir)
        for project in [running, idle] {
            try await db.insertProject(project)
            try await db.insertAgent(AgentProfile(
                projectID: project.id, name: "Compass", role: .orchestrator, goal: "g",
                personality: .calmCommander, capabilities: [], backend: .mock
            ))
            try await db.appendEvent(RunEvent(projectID: project.id, kind: .heartbeatSteadyOK, summary: "ok"))
        }

        #expect(await store.pollRunningProjects())
        #expect(store.projects.count == 2)
        #expect(await notifies(store) { _ = await store.pollRunningProjects() } == false)
        #expect(await notifies(store) { await store.refreshProjectDetails(projectID: running.id) } == false)
        #expect(await notifies(store) { await store.reloadAll() } == false)

        let otherProcess = try HelmDatabase(path: path)
        try await otherProcess.insertChatMessage(ChatMessage(
            projectID: idle.id, channelKind: .crew, senderKind: .user, senderName: "You", content: "from helmctl"
        ))
        #expect(await notifies(store) { _ = await store.pollRunningProjects() })
        #expect(store.chatMessagesByProject[idle.id]?.map(\.content) == ["from helmctl"])

        try await otherProcess.updateProjectStatus(id: running.id, status: .completed)
        #expect(await store.pollRunningProjects() == false)
    }
}
