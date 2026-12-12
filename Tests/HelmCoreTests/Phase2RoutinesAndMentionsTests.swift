import Foundation
@testable import HelmCore
import Testing

@Suite("Phase 2: Legacy Migration, @Mentions & Routines")
struct Phase2RoutinesAndMentionsTests {

    private func makeWorkspace() throws -> URL {
        let ws = FileManager.default.temporaryDirectory
            .appendingPathComponent("HelmPhase2_\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: ws, withIntermediateDirectories: true)
        return ws
    }

    // MARK: - Legacy 120s Migration

    @Test("Legacy 120s/180s budget upgrades to 600s/900s; custom budgets untouched")
    func legacyTimeoutMigration() async throws {
        let db = try HelmDatabase(path: ":memory:")
        let ws = try makeWorkspace()
        defer { try? FileManager.default.removeItem(at: ws) }

        let legacy = Project(
            name: "Legacy",
            goal: "old defaults",
            workspaceRoot: ws,
            budgetPolicy: BudgetPolicy(stepTimeoutSeconds: 120, coordinatorStallSeconds: 180)
        )
        try await db.insertProject(legacy)
        let fetchedLegacy = try #require(try await db.fetchProject(id: legacy.id))
        #expect(fetchedLegacy.budgetPolicy.stepTimeoutSeconds == 600)
        #expect(fetchedLegacy.budgetPolicy.coordinatorStallSeconds == 900)

        for (step, stall) in [(0.25, 0.5), (5.0, 10.0), (10.0, 30.0), (120.0, 999.0), (42.0, 180.0)] {
            let custom = Project(
                name: "Custom \(step)",
                goal: "tuned",
                workspaceRoot: ws,
                budgetPolicy: BudgetPolicy(stepTimeoutSeconds: step, coordinatorStallSeconds: stall)
            )
            try await db.insertProject(custom)
            let fetched = try #require(try await db.fetchProject(id: custom.id))
            #expect(fetched.budgetPolicy.stepTimeoutSeconds == step)
            #expect(fetched.budgetPolicy.coordinatorStallSeconds == stall)
        }
    }

    // MARK: - @mention Parsing

    @Test("@mention parsing: full name, first word, case-insensitive, @all, order")
    func mentionParsing() {
        let projectID = UUID()
        let compass = AgentProfile(projectID: projectID, name: "Compass", role: .orchestrator, goal: "Lead", backend: .mock)
        let forge = AgentProfile(projectID: projectID, name: "Forge Coder", role: .coder, goal: "Build", backend: .mock)
        let chart = AgentProfile(projectID: projectID, name: "Chart", role: .researcher, goal: "Research", backend: .mock)
        let agents = [compass, forge, chart]

        #expect(parseMentionedAgentIDs(in: "@Forge please rebuild", agents: agents) == [forge.id])
        #expect(parseMentionedAgentIDs(in: "@forge coder please rebuild", agents: agents) == [forge.id])
        #expect(parseMentionedAgentIDs(in: "hey @CHART look", agents: agents) == [chart.id])
        #expect(parseMentionedAgentIDs(in: "@Chart and @Forge sync up", agents: agents) == [chart.id, forge.id])
        #expect(parseMentionedAgentIDs(in: "@all standup time", agents: agents) == agents.map(\.id))
        #expect(parseMentionedAgentIDs(in: "@everyone standup time", agents: agents) == agents.map(\.id))
        #expect(parseMentionedAgentIDs(in: "no mentions here", agents: agents).isEmpty)
        #expect(parseMentionedAgentIDs(in: "@Forge @Forge again", agents: agents) == [forge.id])
    }

    @Test("ChatMessage mentionedAgentIDs persists through SQLite and legacy JSON decodes empty")
    func mentionPersistence() async throws {
        let db = try HelmDatabase(path: ":memory:")
        let ws = try makeWorkspace()
        defer { try? FileManager.default.removeItem(at: ws) }
        let project = Project(name: "Mentions", goal: "tag", workspaceRoot: ws)
        try await db.insertProject(project)
        let agent = AgentProfile(projectID: project.id, name: "Forge", role: .coder, goal: "Build", backend: .mock)
        try await db.insertAgent(agent)

        let msg = ChatMessage(
            projectID: project.id,
            channelKind: .crew,
            senderKind: .user,
            senderName: "You",
            content: "@Forge rebuild it",
            mentionedAgentIDs: [agent.id]
        )
        try await db.insertChatMessage(msg)
        let fetched = try #require(try await db.fetchChatMessage(id: msg.id))
        #expect(fetched.mentionedAgentIDs == [agent.id])

        // Backward-compatible Codable: JSON without the new key decodes as [].
        let legacyJSON = """
        {"id":"\(UUID().uuidString)","projectID":"\(project.id.uuidString)","channelKey":"crew","channelKind":"crew","senderKind":"user","senderName":"You","content":"hi","referencedFiles":[],"createdAt":"2025-01-01T00:00:00Z"}
        """
        let decoded = try HelmJSON.makeDecoder().decode(ChatMessage.self, from: Data(legacyJSON.utf8))
        #expect(decoded.mentionedAgentIDs.isEmpty)
    }

    // MARK: - Multi-Agent Team Chat Dispatch

    @MainActor
    private func makeChatFixture() async throws -> (cp: HelmControlPlane, project: Project, compass: AgentProfile, forge: AgentProfile, chart: AgentProfile, ws: URL) {
        let db = try HelmDatabase(path: ":memory:")
        let ws = try makeWorkspace()
        let cp = HelmControlPlane(
            database: db,
            providerRegistry: .makeDefault(mockProvider: MockLLMProvider(scenario: .nominalSteadyOK))
        )
        cp.enableAutonomousChatDispatch()
        let project = try await cp.createProject(name: "Crew", goal: "Ship it", workspaceRoot: ws)
        let compass = try await cp.addAgent(projectID: project.id, name: "Compass", role: .orchestrator, goal: "Lead", backend: .mock)
        let forge = try await cp.addAgent(projectID: project.id, name: "Forge", role: .coder, goal: "Build", backend: .mock)
        let chart = try await cp.addAgent(projectID: project.id, name: "Chart", role: .researcher, goal: "Research", backend: .mock)
        return (cp, project, compass, forge, chart, ws)
    }

    @Test("Tagging two agents dispatches to each in Team Chat; untagged keeps coordinator")
    @MainActor
    func multiAgentMentionDispatch() async throws {
        let (cp, project, compass, forge, chart, ws) = try await makeChatFixture()
        defer { try? FileManager.default.removeItem(at: ws) }

        _ = try await cp.sendChatMessageAndWait(
            projectID: project.id,
            channel: .crew,
            content: "@Forge rebuild the fixtures and @Chart verify the schema notes."
        )
        var messages = try await cp.listChatMessages(projectID: project.id, channel: .crew, limit: 50)
        let userMsg = try #require(messages.first(where: { $0.senderKind == .user }))
        #expect(userMsg.mentionedAgentIDs == [forge.id, chart.id])
        let replySenders = Set(messages.filter { $0.senderKind != .user }.compactMap(\.senderAgentID))
        #expect(replySenders.contains(forge.id))
        #expect(replySenders.contains(chart.id))

        _ = try await cp.sendChatMessageAndWait(
            projectID: project.id,
            channel: .crew,
            content: "Status check please."
        )
        messages = try await cp.listChatMessages(projectID: project.id, channel: .crew, limit: 50)
        let lastReply = try #require(messages.last(where: { $0.senderKind != .user }))
        #expect(lastReply.senderAgentID == compass.id)
    }

    // MARK: - Routines

    @Test("Routine schedule display strings and nextFireDate")
    func scheduleMath() {
        #expect(RoutineScheduleKind.daily(hour: 9, minute: 0).humanDisplayString == "Daily at 9:00 AM")
        #expect(RoutineScheduleKind.intervalHours(6).humanDisplayString == "Every 6 hours")
        #expect(RoutineScheduleKind.intervalHours(1).humanDisplayString == "Every hour")
        #expect(RoutineScheduleKind.weekly(weekday: 2, hour: 9, minute: 0).humanDisplayString == "Weekly · Mon 9:00 AM")
        #expect(RoutineScheduleKind.manual.humanDisplayString == "Manual")

        let now = Date()
        #expect(RoutineScheduleKind.manual.nextFireDate(after: now) == nil)
        let dailyNext = try! #require(RoutineScheduleKind.daily(hour: 9, minute: 0).nextFireDate(after: now))
        #expect(dailyNext > now)
        #expect(dailyNext.timeIntervalSince(now) <= 24 * 3600 + 60)
        let weeklyNext = try! #require(RoutineScheduleKind.weekly(weekday: 2, hour: 8, minute: 30).nextFireDate(after: now))
        #expect(weeklyNext > now)
        #expect(weeklyNext.timeIntervalSince(now) <= 7 * 24 * 3600 + 60)
        let intervalNext = try! #require(RoutineScheduleKind.intervalHours(6).nextFireDate(after: now))
        #expect(abs(intervalNext.timeIntervalSince(now) - 6 * 3600) < 1)
    }

    @Test("ProjectRoutine CRUD + runRoutineNow writes receipt and updates run state")
    @MainActor
    func routineCRUDAndRun() async throws {
        let (cp, project, _, forge, _, ws) = try await makeChatFixture()
        defer { try? FileManager.default.removeItem(at: ws) }

        let routine = ProjectRoutine(
            projectID: project.id,
            title: "Daily Build Check",
            prompt: "@Forge run the test suite and summarize.",
            targetAgentIDs: [forge.id],
            schedule: .daily(hour: 9, minute: 0),
            isEnabled: true
        )
        let created = try await cp.createRoutine(routine)
        #expect(created.nextRunAt != nil)

        var listed = try await cp.listRoutines(projectID: project.id)
        #expect(listed.count == 1)
        #expect(listed.first?.title == "Daily Build Check")

        let run = try await cp.runRoutineNow(routineID: created.id)
        #expect(run.status == "completed")
        let receiptRel = try #require(run.receiptRelativePath)
        #expect(receiptRel == ".helm/routines/daily-build-check.md")
        let receiptURL = ws.appendingPathComponent(receiptRel)
        #expect(FileManager.default.fileExists(atPath: receiptURL.path))
        let receiptBody = try String(contentsOf: receiptURL, encoding: .utf8)
        #expect(receiptBody.contains("Daily Build Check"))
        #expect(receiptBody.contains("Daily at 9:00 AM"))

        let runs = try await cp.listRoutineRuns(routineID: created.id)
        #expect(runs.count == 1)
        #expect(runs.first?.status == "completed")

        listed = try await cp.listRoutines(projectID: project.id)
        let afterRun = try #require(listed.first)
        #expect(afterRun.lastRunStatus == "completed")
        #expect(afterRun.lastRunAt != nil)
        #expect(afterRun.nextRunAt != nil)

        var disabled = afterRun
        disabled.isEnabled = false
        let updated = try await cp.updateRoutine(disabled)
        #expect(updated.isEnabled == false)
        #expect(updated.nextRunAt == nil)

        try await cp.deleteRoutine(id: created.id)
        #expect(try await cp.listRoutines(projectID: project.id).isEmpty)
    }

    @MainActor @Test func silentDispatchCannotEarnACompletedReceipt() async throws {
        let (cp, project, _, _, _, ws) = try await makeChatFixture()
        defer { try? FileManager.default.removeItem(at: ws) }
        cp.chatDispatchHook = { _, _, _ in [] }
        let routine = try await cp.createRoutine(ProjectRoutine(
            projectID: project.id, title: "Silent", prompt: "Check CI", schedule: .manual))
        _ = try? await cp.runRoutineNow(routineID: routine.id)
        let history = try await cp.listRoutineRuns(routineID: routine.id)
        #expect(history.first?.status == "failed")
    }

    @Test("Two schedulers share a claim and a lost owner pauses the run without replay")
    func interruptedGoal() async throws {
        let root = try makeWorkspace()
        defer { try? FileManager.default.removeItem(at: root) }
        let path = root.appendingPathComponent("state.sqlite").path
        let db = try HelmDatabase(path: path)
        let other = try HelmDatabase(path: path)
        let project = Project(name: "Demo", goal: "Watch", workspaceRoot: root)
        try await db.insertProject(project)
        var goal = ProjectRoutine(projectID: project.id, title: "Watch", prompt: "CI", nextRunAt: .distantPast)
        goal.mode = .monitor
        goal.lastRunStatus = "completed"
        try await db.insertRoutine(goal)
        do {
            let claim = try await db.claimRoutine(id: goal.id, dueAt: Date(), webhook: false, modes: [.monitor])
            defer { withExtendedLifetime(claim) {} }
            #expect(claim?.0.lastRunStatus == "completed")
            try await other.recoverInterruptedRoutines()
            #expect(try await other.hasRunningRoutine(projectID: project.id))
            let duplicate = try await other.claimRoutine(id: goal.id, dueAt: nil, webhook: false, modes: [.monitor])
            #expect(duplicate == nil)
        }
        try await other.recoverInterruptedRoutines()
        let saved = try #require(try await other.fetchRoutine(id: goal.id))
        #expect(!saved.isEnabled && saved.nextRunAt == nil)
        #expect(saved.lastRunStatus == "interrupted")
    }

    @Test("A section comment stays on its revision and a stale tab cannot overwrite a newer brief")
    func artifactRevisions() async throws {
        let db = try HelmDatabase(path: ":memory:")
        let id = UUID()
        let draft = HelmArtifact.Draft.markdown("# Build\n## Evidence\nTwo checks passed")
        let first = try await db.publishDocument(draft, id: id)
        let note = HelmArtifact.Message(section: "evidence", kind: "feedback", text: "Show the names", version: first.version)
        _ = try await db.appendMessage(note, to: id)
        let second = try await db.publishDocument(.markdown("# Build\n## Evidence\nUnit and integration passed"), id: id)
        #expect(second.version == 2)
        await #expect(throws: ControlPlaneError.self) { try await db.appendMessage(note, to: id) }
        #expect(try await db.document(id)?.messages.map(\.version) == [1])
        #expect(try await db.document(id, version: 1)?.sections.first?.body == "Two checks passed")
    }

    @Test("An old comment can start one monitor review and follows the actual receipt across revisions")
    func reviewFromFeedback() async throws {
        let db = try HelmDatabase(path: ":memory:")
        let project = Project(name: "Review", goal: "Watch", workspaceRoot: FileManager.default.temporaryDirectory)
        try await db.insertProject(project)
        var monitor = ProjectRoutine(projectID: project.id, title: "Check", prompt: "Read CI")
        monitor.mode = .monitor
        try await db.insertRoutine(monitor)
        let id = UUID()
        let draft = HelmArtifact.Draft.markdown("# Overview\n## Status\nReview")
        _ = try await db.publishDocument(draft, id: id)
        let note = HelmArtifact.Message(section: "status", kind: "feedback", text: "Continue", version: 1)
        let saved = try await db.appendMessage(note, to: id)
        #expect(saved.unanswered.map(\.id) == [note.id])
        await #expect(throws: ControlPlaneError.self) {
            try await db.claimArtifactReview(id, version: 1, note: nil, existingID: note.id)
        }
        _ = try await db.publishDocument(draft, id: id, monitorID: monitor.id)
        let (claim, input, pending) = try await db.claimArtifactReview(id, version: 2, note: nil, existingID: note.id)
        #expect(input.text == "Continue" && pending.messages.last?.runStatus == "running")
        #expect(pending.unanswered.isEmpty)
        var run = claim.1
        run.status = "completed"
        run.summary = "No workflow runs."
        try await db.finishRoutine(run, pause: false, preserveDeadline: claim.0.nextRunAt)
        let reply = try #require(try await db.document(id)?.messages.last)
        #expect(reply.replyTo == note.id && reply.version == 1 && reply.text == run.summary)
        await #expect(throws: ControlPlaneError.self) {
            try await db.claimArtifactReview(id, version: 2, note: nil, existingID: note.id)
        }
        #expect(try await db.listRoutineRuns(routineID: monitor.id).count == 1)
        #expect(try await !db.hasRunningRoutine(projectID: project.id))
    }

    @MainActor @Test("Saving an old edit cannot restart a paused continuous goal")
    func staleGoalEdit() async throws {
        let (cp, project, _, _, _, ws) = try await makeChatFixture()
        defer { try? FileManager.default.removeItem(at: ws) }
        let writer = try await cp.addAgent(projectID: project.id, name: "Writer", role: .coder, goal: "Edit", backend: .codexCLI)
        var goal = ProjectRoutine(projectID: project.id, title: "Fix", prompt: "Fix tests", targetAgentIDs: [writer.id])
        goal.mode = .continuous
        goal.deliveryCheck = .swift
        var stale = try await cp.createRoutine(goal)
        var paused = stale
        paused.isEnabled = false
        try await cp.updateRoutine(paused)
        stale.title = "Renamed"
        await #expect(throws: ControlPlaneError.self) { try await cp.updateRoutine(stale) }
        let saved = try #require(try await cp.database.fetchRoutine(id: goal.id))
        #expect(!saved.isEnabled && saved.nextRunAt == nil && saved.title == "Fix")
    }
}
