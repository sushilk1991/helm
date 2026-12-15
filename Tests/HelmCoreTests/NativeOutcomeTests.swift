import Foundation
@testable import HelmCore
import Testing

/// Regression tests for conservative native refusal/partial holds and bounded remote progress.
struct NativeOutcomeTests {

    // MARK: - Classification

    @Test func refusalAndPartialAreNotSuccess() {
        #expect(NativeAnswerOutcome.classify("I could not do the work.") == .refused)
        #expect(NativeAnswerOutcome.classify("**Partial result.** Finished the parser; tests still fail.") == .partial)
        #expect(NativeAnswerOutcome.classify("I couldn't complete the task.") == .refused)
        #expect(NativeAnswerOutcome.classify("> I could not finish the work.") == .refused)
        #expect(NativeAnswerOutcome.classify("Partial result: updated the handler.") == .partial)
        #expect(NativeAnswerOutcome.classify("No work was done.") == .refused)
        #expect(NativeAnswerOutcome.classify("I only completed half of the audit.") == .partial)
        #expect(NativeAnswerOutcome.classify("I must decline.") == .refused)
    }

    @Test func ordinaryRepliesStayCompleted() {
        #expect(NativeAnswerOutcome.classify("Done. Fixed the parser and added a regression test.") == .completed)
        #expect(NativeAnswerOutcome.classify("I could not reproduce the failure, so I fixed the race and added logging.") == .completed)
        #expect(NativeAnswerOutcome.classify("Here is the summary.\n\nI could not do the work on the first pass.") == .completed)
        #expect(NativeAnswerOutcome.classify("Partial list of matching files: Sources/HelmCore.") == .completed)
        #expect(NativeAnswerOutcome.classify("") == .empty)
    }

    @Test func failureSummaryKeepsReadableBoundedAnswer() {
        let answer = "**Partial result.** Finished half the change.\n" + String(repeating: "x", count: 5_000)
        let summary = NativeAnswerOutcome.failureSummary(.partial, answer: answer, context: "Builder on Remote Mac")
        #expect(summary.contains("Builder on Remote Mac returned a partial result."))
        #expect(summary.contains("**Partial result.** Finished half the change."))
        #expect(summary.hasSuffix("…[truncated]"))
        #expect(summary.count < answer.count)
    }

    @Test func remoteMilestonesAreSingleLineAndBounded() {
        let raw = "Running `swift test`\nline two\t\u{0007}" + String(repeating: "z", count: 1_000)
        let step = RemoteMilestone.progress(raw)
        #expect(step.count <= RemoteMilestone.maxProgressChars)
        #expect(!step.contains("\n"))
        #expect(step.contains("Running `swift test` line two"))
        #expect(RemoteMilestone.progress(" \n\t") == "Working…")

        let reason = RemoteMilestone.boundedFinalReason(String(repeating: "a", count: 5_000) + "\u{0000}")
        #expect(reason.count <= NativeAnswerOutcome.maxSummaryChars)
        #expect(reason.hasSuffix("…[truncated]"))
        #expect(RemoteMilestone.boundedFiles(Array(repeating: "a/b", count: 1_000)).count == RemoteMilestone.maxTouchedFiles)
    }

    // MARK: - Hub ordinary dispatch progress/completion

    private struct HubFixture {
        let db: HelmDatabase
        let server: HelmHubServer
        let project: Project
        let agent: AgentProfile
        let machine: MachineNode
        let task: DelegatedTask
        let dispatchID: UUID
    }

    private func makeHubFixture() async throws -> HubFixture {
        let db = try HelmDatabase(path: ":memory:")
        let workspace = FileManager.default.temporaryDirectory
            .appendingPathComponent("NativeOutcome_\(UUID().uuidString)", isDirectory: true)
        let project = Project(name: "Native Outcome", goal: "Verify", workspaceRoot: workspace)
        try await db.insertProject(project)
        let agent = AgentProfile(projectID: project.id, name: "Builder", role: .coder, goal: "Build", backend: .claudeCLI)
        try await db.insertAgent(agent)
        let machine = MachineNode(name: "Remote Mac", hostname: "remote.ts.net", role: .remote,
                                  status: .online, harnesses: ["claude"])
        try await db.upsertMachine(machine)
        let task = DelegatedTask(projectID: project.id, assignedAgentID: agent.id,
                                 title: "Fix the build", instructions: "Fix", status: .running)
        try await db.insertTask(task)
        let item = DispatchOutboxItem(
            projectID: project.id,
            taskID: task.id,
            agentID: agent.id,
            machineID: machine.id,
            action: "run_native_session",
            payloadJSON: #"{"agent_name":"Builder","task_title":"Fix the build"}"#,
            status: .dispatched
        )
        try await db.enqueueDispatch(item)
        return HubFixture(
            db: db,
            server: HelmHubServer(database: db),
            project: project,
            agent: agent,
            machine: machine,
            task: task,
            dispatchID: item.dispatchID
        )
    }

    private func request(
        _ method: String,
        _ path: String,
        token: String,
        json: [String: Any]
    ) throws -> HelmHubServer.HTTPRequest {
        let body = try JSONSerialization.data(withJSONObject: json)
        return HelmHubServer.HTTPRequest(
            method: method,
            path: path,
            headers: ["authorization": "Bearer \(token)", "content-type": "application/json"],
            body: body
        )
    }

    @Test func hubKeepsOneBoundedProgressRowPerDispatch() async throws {
        let f = try await makeHubFixture()
        for index in 0..<25 {
            let raw = "step \(index)\n" + String(repeating: "x", count: 400)
            let response = await f.server.route(try request(
                "POST", "/api/v1/dispatches/\(f.dispatchID.uuidString)/event",
                token: f.machine.authToken, json: ["step": raw]
            ))
            #expect(response.statusCode == 200)
        }
        let entries = try await f.db.listAgentWorkEntries(projectID: f.project.id, agentID: f.agent.id)
        #expect(entries.count == 1)
        let entry = try #require(entries.first)
        #expect(entry.summary.hasPrefix("step 24"))
        #expect(entry.summary.count <= RemoteMilestone.maxProgressChars)
        #expect(!entry.summary.contains("\n"))
        #expect(entry.toolName == "\(f.machine.name)\(RemoteMilestone.toolSuffix)")
        #expect(entry.taskID == f.task.id)
        #expect(entry.toolOutputSummary?.hasPrefix("Elapsed:") == true)
    }

    @Test func hubFailsRefusalAndPartialRemoteCompletions() async throws {
        for output in ["I could not do the work.", "**Partial result.** Fixed half."] {
            let f = try await makeHubFixture()
            let response = await f.server.route(try request(
                "POST", "/api/v1/dispatches/\(f.dispatchID.uuidString)/complete",
                token: f.machine.authToken, json: ["ok": true, "output": output]
            ))
            #expect(response.statusCode == 200)
            let stored = try #require(try await f.db.fetchDispatch(dispatchID: f.dispatchID))
            #expect(stored.status == .failed)
            let entries = try await f.db.listAgentWorkEntries(projectID: f.project.id, agentID: f.agent.id)
            #expect(entries.count == 1)
            #expect(entries.first?.summary == output)
            #expect(entries.first?.phase == .failed)
        }
    }

    @Test func hubKeepsLastProgressAndFullSuccessfulResult() async throws {
        let f = try await makeHubFixture()
        _ = await f.server.route(try request("POST", "/api/v1/dispatches/\(f.dispatchID)/event",
            token: f.machine.authToken, json: ["step": "Testing"]))
        let long = "Done.\n" + String(repeating: "r", count: 5_000)
        let response = await f.server.route(try request(
            "POST", "/api/v1/dispatches/\(f.dispatchID.uuidString)/complete",
            token: f.machine.authToken,
            json: ["ok": true, "output": long, "touched_files": Array(repeating: "a/b", count: 1_000)]
        ))
        #expect(response.statusCode == 200)
        let stored = try #require(try await f.db.fetchDispatch(dispatchID: f.dispatchID))
        #expect(stored.status == .completed)
        let entries = try await f.db.listAgentWorkEntries(projectID: f.project.id, agentID: f.agent.id)
        #expect(entries.count == 2)
        #expect(entries.first?.summary == "Testing")
        let entry = try #require(entries.last)
        #expect(entry.phase == .completed)
        #expect(entry.summary.hasPrefix("Done.\n"))
        #expect(entry.summary == long)
        #expect(entry.touchedFiles.count == RemoteMilestone.maxTouchedFiles)
    }
}
