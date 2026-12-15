import Foundation
@testable import HelmCore
import Testing

/// Regression tests for Hub authorization. Requests go straight into `HelmHubServer.route`,
/// so no listener is started and no socket is opened.
@Suite("Hub authorization: paired-device bearer, retired quick join, dispatch ownership, redaction")
struct HubAuthorizationTests {

    // MARK: - Fixture

    private actor CallLog {
        private(set) var calls: [String] = []
        private(set) var lastRoutineBody: Data?
        func record(_ name: String) { calls.append(name) }
        func recordRoutineBody(_ data: Data) { lastRoutineBody = data }
    }

    private struct Fixture {
        let db: HelmDatabase
        let server: HelmHubServer
        let log: CallLog
        let project: Project
        let agent: AgentProfile
        let paired: MachineNode
        let otherPaired: MachineNode
        let pending: MachineNode
        let local: MachineNode
        let routine: ProjectRoutine
    }

    private static let webhookSecret = "webhooksecretvalue0123456789abcd"

    private func makeFixture() async throws -> Fixture {
        let db = try HelmDatabase(path: ":memory:")
        let ws = FileManager.default.temporaryDirectory.appendingPathComponent("HubAuth_\(UUID().uuidString)")
        let project = Project(name: "Hub Auth", goal: "Authorization", workspaceRoot: ws)
        try await db.insertProject(project)
        let agent = AgentProfile(projectID: project.id, name: "Builder", role: .coder, goal: "Build", backend: .mock)
        try await db.insertAgent(agent)

        let paired = MachineNode(name: "Paired Mac", hostname: "paired.ts.net", role: .remote, status: .online, harnesses: ["claude"])
        let otherPaired = MachineNode(name: "Other Mac", hostname: "other.ts.net", role: .remote, status: .offline, harnesses: ["codex"])
        let pending = MachineNode(name: "Pending Mac", hostname: "pending.ts.net", role: .remote, status: .pairing)
        let local = MachineNode(name: "Hub Mac", hostname: "hub.ts.net", role: .local, status: .online)
        for m in [paired, otherPaired, pending, local] {
            try await db.upsertMachine(m)
        }

        let routine = ProjectRoutine(
            projectID: project.id,
            title: "Bot",
            prompt: "Run check",
            schedule: .manual,
            triggerKind: .webhook,
            webhookToken: Self.webhookSecret
        )
        try await db.insertRoutine(routine)

        let log = CallLog()
        let snapshotMachines = [paired, otherPaired, pending, local]
        let snapshot = RemoteFleetSnapshot(
            hubName: "Hub Mac",
            hubURL: "http://hub.ts.net:7420",
            version: "test",
            machines: snapshotMachines,
            projects: [project],
            agentsByProject: [project.id.uuidString: [agent]],
            tasksByProject: [:],
            chatMessagesByProject: [:],
            workFeedByProject: [:],
            workLedgerByProject: [:],
            mailByProject: [:],
            openExceptionsByProject: [:],
            routinesByProject: [project.id.uuidString: [routine]],
            liveActivities: []
        )
        let snapshotData = try HelmJSON.makeEncoder().encode(snapshot)

        let delegate = HelmHubDelegate(
            onDelegateTask: { _, _, _, _, _ in await log.record("delegateTask"); return "" },
            onMailSent: { _ in await log.record("mailSent") },
            onAskHuman: { _, _, _ in await log.record("askHuman") },
            onLiveDispatchEvent: { _, _, _ in await log.record("dispatchEvent") },
            onDispatchCompleted: { _, _, _, _ in await log.record("dispatchCompleted") },
            onTriggerWebhookRoutine: { _, _ in await log.record("webhook"); return "" },
            onMachineStateChanged: { await log.record("machineStateChanged") },
            onClientSnapshot: { await log.record("snapshot"); return snapshotData },
            onClientSendChat: { _, _, _, _ in await log.record("chatSend"); return ["ok": "true"] },
            onClientRerouteTask: { _, _, _, _, _, _ in await log.record("reroute"); return ["ok": "true"] },
            onClientResolveException: { _, _, _ in await log.record("resolveException") },
            onClientSetAgentMachine: { _, _ in await log.record("setAgentMachine") },
            onClientCancelTask: { _ in await log.record("cancelTask") },
            onClientAddMemoryNote: { _, _, _, _ in await log.record("addMemory") },
            onClientSaveRoutine: { body in
                await log.record("saveRoutine")
                await log.recordRoutineBody(body)
                return body
            },
            onClientDeleteRoutine: { _ in await log.record("deleteRoutine") },
            onClientRunRoutine: { _ in await log.record("runRoutine"); return Data("{}".utf8) }
        )
        let server = HelmHubServer(database: db)
        await server.setDelegate(delegate)
        return Fixture(
            db: db, server: server, log: log, project: project, agent: agent,
            paired: paired, otherPaired: otherPaired, pending: pending, local: local, routine: routine
        )
    }

    private func request(
        _ method: String,
        _ path: String,
        token: String? = nil,
        json: [String: Any]? = nil,
        body: Data? = nil
    ) throws -> HelmHubServer.HTTPRequest {
        var headers: [String: String] = [:]
        if let token { headers["authorization"] = "Bearer \(token)" }
        let payload = try body ?? json.map { try JSONSerialization.data(withJSONObject: $0) } ?? Data()
        if !payload.isEmpty { headers["content-type"] = "application/json" }
        return HelmHubServer.HTTPRequest(method: method, path: path, headers: headers, body: payload)
    }

    /// Every client-plane route, with a body that would pass validation, so a 401 can only come
    /// from the authorization gate.
    private func clientRoutes(_ f: Fixture) throws -> [(String, String, [String: Any]?, Data?)] {
        let pid = f.project.id.uuidString
        return [
            ("GET", "/api/v1/client/snapshot", nil, nil),
            ("POST", "/api/v1/client/chat/send", ["project_id": pid, "content": "hi"], nil),
            ("POST", "/api/v1/client/tasks/reroute", ["project_id": pid], nil),
            ("POST", "/api/v1/client/exceptions/\(UUID().uuidString)/resolve", ["action": "approve"], nil),
            ("POST", "/api/v1/client/agents/\(f.agent.id.uuidString)/machine", ["machine_id": f.paired.id.uuidString], nil),
            ("POST", "/api/v1/client/tasks/\(UUID().uuidString)/cancel", [:], nil),
            ("POST", "/api/v1/client/memory/add", ["project_id": pid, "title": "t", "content": "c"], nil),
            ("POST", "/api/v1/client/routines/save", nil, try HelmJSON.makeEncoder().encode(f.routine)),
            ("POST", "/api/v1/client/routines/\(f.routine.id.uuidString)/delete", [:], nil),
            ("POST", "/api/v1/client/routines/\(f.routine.id.uuidString)/run", [:], nil),
        ]
    }

    @MainActor @Test func phonePairingAndAbortRoundTrip() async throws {
        let f = try await makeFixture()
        let plane = HelmControlPlane(database: f.db)
        await f.server.setDelegate(plane.makeHubDelegate())
        var phone = f.pending
        phone.osName = "iOS"
        try await f.db.upsertMachine(phone)
        let path = "/api/v1/machines/pair"
        let wrong = try request("POST", path, json: ["code": phone.pairingCode, "os": "macOS"])
        #expect(await f.server.route(wrong).statusCode == 401)
        let pair = try request("POST", path, json: ["code": phone.pairingCode, "os": "iOS", "harnesses": []])
        let ticket = await f.server.route(pair)
        let data = try #require(JSONSerialization.jsonObject(with: ticket.body) as? [String: Any])
        let token = try #require(data["auth_token"] as? String)
        let first = DelegatedTask(projectID: f.project.id, assignedAgentID: f.agent.id, title: "First",
            instructions: "Build", taskKind: .delivery)
        try await f.db.insertTask(first)
        let second = DelegatedTask(projectID: f.project.id, parentTaskID: first.id, assignedAgentID: f.agent.id,
            title: "Second", instructions: "Verify", status: .blocked, waitingOn: [first.id], taskKind: .delivery)
        try await f.db.insertTask(second)
        let gate = HumanDecisionGate(database: f.db)
        let hold = try await gate.triggerHold(alert: ExceptionAlert(projectID: f.project.id, taskID: first.id,
            agentID: f.agent.id, kind: .humanDecision, title: "Held", summary: "Review", dedupKey: "phone"))
        let snap = await f.server.route(try request("GET", "/api/v1/client/snapshot", token: token))
        #expect(String(decoding: snap.body, as: UTF8.self).contains(hold.id.uuidString))
        let abort = try request("POST", "/api/v1/client/exceptions/\(hold.id)/resolve", token: token, json: ["action": "abort"])
        #expect(await f.server.route(abort).statusCode == 200)
        #expect(await f.server.route(abort).statusCode != 200)
        #expect(try await f.db.listTasks(projectID: f.project.id).allSatisfy { $0.status == .cancelled })
        #expect(try await f.db.fetchProject(id: f.project.id)?.status == .paused)
    }

    @MainActor @Test func phoneCanRetryCancelledPrerequisiteOnce() async throws {
        let f = try await makeFixture()
        let plane = HelmControlPlane(database: f.db)
        await f.server.setDelegate(plane.makeHubDelegate())
        var phone = f.paired
        phone.osName = "iOS"
        try await f.db.upsertMachine(phone)
        try await f.db.updateProjectStatus(id: f.project.id, status: .paused)
        var first = DelegatedTask(projectID: f.project.id, assignedAgentID: f.agent.id,
                                  title: "Audit", instructions: "Inspect", status: .cancelled)
        let second = DelegatedTask(projectID: f.project.id, assignedAgentID: f.agent.id,
                                   title: "Plan", instructions: "Plan", status: .blocked, waitingOn: [first.id])
        try await f.db.insertTask(first)
        try await f.db.insertTask(second)
        func recovery() async throws -> [String: Any]? {
            let snap = await f.server.route(try request("GET", "/api/v1/client/snapshot", token: phone.authToken))
            let data = try #require(JSONSerialization.jsonObject(with: snap.body) as? [String: Any])
            let projects = try #require(data["projects"] as? [[String: Any]])
            return projects.first?["recovery"] as? [String: Any]
        }
        let plan = try #require(try await recovery())
        #expect(plan["retryIDs"] as? [String] == [first.id.uuidString])
        let path = "/api/v1/client/projects/\(f.project.id)/recover"
        let post = try request("POST", path, token: phone.authToken, json: plan)
        first.hasExternalSideEffect = true
        try await f.db.updateTask(first)
        #expect(try await recovery() == nil)
        #expect(await f.server.route(post).statusCode == 409)
        first.hasExternalSideEffect = false
        try await f.db.updateTask(first)
        #expect(await f.server.route(post).statusCode == 200)
        #expect(await f.server.route(post).statusCode == 409)
        await plane.activeRunTasks[f.project.id]?.value
        #expect(try await f.db.listTasks(projectID: f.project.id).allSatisfy { $0.status == .done })
    }

    @Test func phoneControlsOnlyScheduledMonitorOnItsHub() async throws {
        let f = try await makeFixture()
        var phone = f.paired
        phone.osName = "iOS"
        try await f.db.upsertMachine(phone)
        var monitor = ProjectRoutine(projectID: f.project.id, title: "Review", prompt: "private monitor instructions")
        monitor.mode = .monitor
        try await f.db.insertRoutine(monitor)
        var writer = ProjectRoutine(projectID: f.project.id, title: "Build", prompt: "private writer instructions")
        writer.mode = .continuous
        try await f.db.insertRoutine(writer)
        let path = "/api/v1/client/goals"
        let board = await f.server.route(try request("GET", path, token: phone.authToken))
        let payload = String(decoding: board.body, as: UTF8.self)
        #expect(payload.contains(monitor.id.uuidString) && payload.contains(writer.id.uuidString))
        #expect(!payload.contains(monitor.prompt) && !payload.contains(writer.prompt))
        let forbidden = try request("POST", "\(path)/\(writer.id)/run", token: phone.authToken)
        #expect(await f.server.route(forbidden).statusCode == 409)
        for action in ["pause", "resume", "run"] {
            let req = try request("POST", "\(path)/\(monitor.id)/\(action)", token: phone.authToken)
            #expect(await f.server.route(req).statusCode == 200)
            let saved = try #require(try await f.db.fetchRoutine(id: monitor.id))
            #expect(saved.isEnabled == (action != "pause"))
            if action == "run" { #expect((saved.nextRunAt ?? .distantFuture) <= Date()) }
        }
    }

    @Test func phoneReadsOneExactGoalRunOnDemand() async throws {
        let f = try await makeFixture()
        var phone = f.paired
        phone.osName = "iOS"
        try await f.db.upsertMachine(phone)

        var monitor = ProjectRoutine(projectID: f.project.id, title: "Review", prompt: "PRIVATE-GOAL-PROMPT")
        monitor.mode = .monitor
        try await f.db.insertRoutine(monitor)
        let started = Date(timeIntervalSince1970: 1_800_000_000)
        let run = RoutineRunRecord(
            routineID: monitor.id, projectID: f.project.id, startedAt: started,
            completedAt: started.addingTimeInterval(95), status: "completed",
            summary: "Result preview. " + String(repeating: "x", count: 750) + "\n\n- Checked item\nFINAL-LINE-MARKER",
            receiptRelativePath: "/private/receipts/run.md"
        )
        try await f.db.insertRoutineRun(run)
        monitor.lastRunAt = started
        monitor.lastRunStatus = run.status
        monitor.lastRunSummary = run.summary
        try await f.db.updateRoutine(monitor)

        // The board stays light: run UUID, time and bounded preview, never the prompt or full text.
        let board = await f.server.route(try request("GET", "/api/v1/client/goals", token: phone.authToken))
        #expect(board.statusCode == 200)
        let boardText = String(decoding: board.body, as: UTF8.self)
        #expect(boardText.contains(run.id.uuidString))
        #expect(boardText.contains("Result preview."))
        #expect(!boardText.contains("FINAL-LINE-MARKER"))
        #expect(!boardText.contains("PRIVATE-GOAL-PROMPT"))
        #expect(!boardText.contains("receipts"))
        let boardJSON = try #require(JSONSerialization.jsonObject(with: board.body) as? [String: Any])
        let groups = try #require(boardJSON["projects"] as? [[String: Any]])
        let goals = try #require(groups.first?["goals"] as? [[String: Any]])
        let goalJSON = try #require(goals.first { $0["id"] as? String == monitor.id.uuidString })
        let runs = try #require(goalJSON["recentRuns"] as? [[String: Any]])
        let runJSON = try #require(runs.first)
        #expect(Set(runJSON.keys) == ["id", "startedAt", "completedAt", "status", "summary"])
        #expect(runJSON["id"] as? String == run.id.uuidString)
        #expect(runJSON["startedAt"] != nil && runJSON["completedAt"] != nil)

        // Opening one run returns its exact full result and times, still without prompt or paths.
        let runPath = "/api/v1/client/goals/\(monitor.id)/runs/\(run.id)"
        let exact = await f.server.route(try request("GET", runPath, token: phone.authToken))
        #expect(exact.statusCode == 200)
        let exactJSON = try #require(JSONSerialization.jsonObject(with: exact.body) as? [String: Any])
        #expect(Set(exactJSON.keys) == ["id", "startedAt", "completedAt", "status", "summary"])
        #expect(exactJSON["summary"] as? String == run.summary)
        #expect(exactJSON["status"] as? String == "completed")
        #expect(exactJSON["startedAt"] != nil && exactJSON["completedAt"] != nil)
        let exactText = String(decoding: exact.body, as: UTF8.self)
        #expect(!exactText.contains("PRIVATE-GOAL-PROMPT"))
        #expect(!exactText.contains("receipts"))

        // The run route needs a paired-device bearer, like the rest of the client plane.
        for token in [nil, "", f.pending.authToken, f.local.authToken] as [String?] {
            #expect(await f.server.route(try request("GET", runPath, token: token)).statusCode == 401)
        }

        // Another goal, a chat goal and a missing run all answer the same 404.
        var other = ProjectRoutine(projectID: f.project.id, title: "Other", prompt: "Other prompt")
        other.mode = .monitor
        try await f.db.insertRoutine(other)
        let chat = ProjectRoutine(projectID: f.project.id, title: "Chat", prompt: "Chat prompt")
        try await f.db.insertRoutine(chat)
        let chatRun = RoutineRunRecord(routineID: chat.id, projectID: f.project.id, status: "completed", summary: "chat")
        try await f.db.insertRoutineRun(chatRun)
        let wrongGoal = await f.server.route(try request(
            "GET", "/api/v1/client/goals/\(other.id)/runs/\(run.id)", token: phone.authToken))
        let unknownGoal = await f.server.route(try request(
            "GET", "/api/v1/client/goals/\(UUID())/runs/\(run.id)", token: phone.authToken))
        let chatGoal = await f.server.route(try request(
            "GET", "/api/v1/client/goals/\(chat.id)/runs/\(chatRun.id)", token: phone.authToken))
        let missingRun = await f.server.route(try request(
            "GET", "/api/v1/client/goals/\(monitor.id)/runs/\(UUID())", token: phone.authToken))
        #expect(wrongGoal.statusCode == 404 && unknownGoal.statusCode == 404)
        #expect(chatGoal.statusCode == 404 && missingRun.statusCode == 404)
        #expect(wrongGoal.body == unknownGoal.body && wrongGoal.body == chatGoal.body && wrongGoal.body == missingRun.body)
    }

    @Test func phoneReceivesOnlyMonitoringDataAndCanResolveDecisions() async throws {
        let f = try await makeFixture()
        var phone = f.paired
        phone.osName = "iOS"
        try await f.db.upsertMachine(phone)
        for (method, path, json, body) in try clientRoutes(f) {
            let req = try request(method, path, token: phone.authToken, json: json, body: body)
            let resp = await f.server.route(req)
            if path.hasSuffix("/snapshot") {
                #expect(resp.statusCode == 200)
                let data = try #require(JSONSerialization.jsonObject(with: resp.body) as? [String: Any])
                #expect(Set(data.keys) == ["hubName", "generatedAt", "projects", "tasksByProject", "openExceptionsByProject", "liveActivities"])
                let projects = try #require(data["projects"] as? [[String: Any]])
                #expect(Set(projects[0].keys) == ["id", "name"])
            } else {
                #expect(resp.statusCode == (path.hasSuffix("/resolve") ? 200 : 403))
            }
        }
        let invalid = try request("POST", "/api/v1/client/exceptions/\(UUID())/resolve", token: phone.authToken, json: ["action": "other"])
        #expect(await f.server.route(invalid).statusCode == 400)
        #expect(await f.log.calls == ["snapshot", "resolveException"])
    }

    // MARK: - Client API requires a paired-device bearer

    @Test("Every client route rejects missing, unknown, pending-pairing and local-Hub tokens without invoking handlers")
    func clientRoutesRejectUnpairedCallers() async throws {
        let f = try await makeFixture()
        let badTokens: [String?] = [nil, "", "not-a-real-token", f.pending.authToken, f.local.authToken]
        for (method, path, json, body) in try clientRoutes(f) {
            for token in badTokens {
                let resp = await f.server.route(try request(method, path, token: token, json: json, body: body))
                #expect(resp.statusCode == 401, "\(method) \(path) with token \(token ?? "nil") returned \(resp.statusCode)")
            }
        }
        #expect(await f.log.calls.isEmpty)
    }

    @Test("Basic auth or a bare token is not accepted as a bearer")
    func nonBearerAuthorizationRejected() async throws {
        let f = try await makeFixture()
        for header in [f.paired.authToken, "Basic \(f.paired.authToken)"] {
            let req = HelmHubServer.HTTPRequest(
                method: "GET", path: "/api/v1/client/snapshot",
                headers: ["authorization": header], body: Data()
            )
            #expect(await f.server.route(req).statusCode == 401)
        }
        #expect(await f.log.calls.isEmpty)
    }

    @Test("Paired remote devices, online or offline, can use every client route")
    func pairedDevicesAuthorized() async throws {
        let f = try await makeFixture()
        for token in [f.paired.authToken, f.otherPaired.authToken] {
            for (method, path, json, body) in try clientRoutes(f) {
                let resp = await f.server.route(try request(method, path, token: token, json: json, body: body))
                #expect(resp.statusCode == 200, "\(method) \(path) returned \(resp.statusCode)")
            }
        }
        let calls = await f.log.calls
        for expected in ["snapshot", "chatSend", "reroute", "resolveException", "setAgentMachine",
                         "cancelTask", "addMemory", "saveRoutine", "deleteRoutine", "runRoutine"] {
            #expect(calls.filter { $0 == expected }.count == 2, "\(expected) not called once per token")
        }
    }

    @Test("Query strings do not bypass the client gate")
    func queryStringDoesNotBypassGate() async throws {
        let f = try await makeFixture()
        let resp = await f.server.route(try request("GET", "/api/v1/client/snapshot?token=\(f.paired.authToken)"))
        #expect(resp.statusCode == 401)
        #expect(await f.log.calls.isEmpty)
    }

    // MARK: - Quick join retired, explicit pairing retained

    @Test("Unauthenticated quick join is gone and creates no machine or credential")
    func quickJoinRetired() async throws {
        let f = try await makeFixture()
        let before = try await f.db.listMachines()
        let resp = await f.server.route(try request("POST", "/api/v1/machines/join-tailnet", json: [
            "name": f.paired.name, "hostname": f.paired.hostname, "os": "macOS",
        ]))
        #expect(resp.statusCode == 410)
        let text = String(decoding: resp.body, as: UTF8.self)
        #expect(!text.contains("auth_token"))
        for m in before { #expect(!text.contains(m.authToken)) }
        let after = try await f.db.listMachines()
        #expect(after.count == before.count)
        #expect(await f.log.calls.isEmpty)
    }

    @Test("Explicit code pairing still issues a token that then unlocks the client API")
    func explicitPairingStillWorks() async throws {
        let f = try await makeFixture()
        let pre = await f.server.route(try request("GET", "/api/v1/client/snapshot", token: f.pending.authToken))
        #expect(pre.statusCode == 401)

        let pair = await f.server.route(try request("POST", "/api/v1/machines/pair", json: [
            "code": f.pending.pairingCode.lowercased(), "name": "Laptop", "os": "macOS",
        ]))
        #expect(pair.statusCode == 200)
        let obj = try #require(try JSONSerialization.jsonObject(with: pair.body) as? [String: Any])
        let token = try #require(obj["auth_token"] as? String)
        #expect(token == f.pending.authToken)
        let replay = await f.server.route(try request("POST", "/api/v1/machines/pair", json: ["code": f.pending.pairingCode]))
        #expect(replay.statusCode == 401)

        let snap = await f.server.route(try request("GET", "/api/v1/client/snapshot", token: token))
        #expect(snap.statusCode == 200)
    }

    @Test("Wrong pairing code is rejected")
    func wrongPairingCodeRejected() async throws {
        let f = try await makeFixture()
        let resp = await f.server.route(try request("POST", "/api/v1/machines/pair", json: ["code": "ZZZZ-ZZZZ"]))
        #expect(resp.statusCode == 401)
        #expect(!String(decoding: resp.body, as: UTF8.self).contains("auth_token"))
    }

    // MARK: - Snapshot redaction

    @Test("Snapshot sent to a paired client carries no machine tokens, pairing codes or webhook tokens")
    func snapshotRedactsSecrets() async throws {
        let f = try await makeFixture()
        let resp = await f.server.route(try request("GET", "/api/v1/client/snapshot", token: f.paired.authToken))
        #expect(resp.statusCode == 200)
        let text = String(decoding: resp.body, as: UTF8.self)
        for m in [f.paired, f.otherPaired, f.pending, f.local] {
            #expect(!text.contains(m.authToken), "auth token for \(m.name) leaked")
            #expect(!text.contains(m.pairingCode), "pairing code for \(m.name) leaked")
        }
        #expect(!text.contains(Self.webhookSecret))

        // Still decodes for native clients, with non-secret fields intact.
        let snap = try HelmJSON.makeDecoder().decode(RemoteFleetSnapshot.self, from: resp.body)
        #expect(snap.machines.count == 4)
        #expect(snap.machines.allSatisfy {
            $0.authToken == HelmHubServer.redactedSecretPlaceholder
                && $0.pairingCode == HelmHubServer.redactedSecretPlaceholder
        })
        #expect(Set(snap.machines.map(\.name)) == ["Paired Mac", "Other Mac", "Pending Mac", "Hub Mac"])
        let routine = try #require(snap.routinesByProject[f.project.id.uuidString]?.first)
        #expect(routine.webhookToken == HelmHubServer.redactedSecretPlaceholder)
        #expect(routine.triggerKind == .webhook)
    }

    @Test("Undecodable snapshot payload fails closed instead of passing raw bytes through")
    func redactionFailsClosed() {
        let raw = Data(#"{"auth_token":"leak-me"}"#.utf8)
        #expect(HelmHubServer.redactedClientSnapshot(raw) == nil)
    }

    @Test("Re-saving a routine that carries the redaction placeholder keeps the stored webhook token")
    func routineSavePreservesRedactedToken() async throws {
        let f = try await makeFixture()
        var edited = f.routine
        edited.title = "Bot (edited)"
        edited.webhookToken = HelmHubServer.redactedSecretPlaceholder
        let resp = await f.server.route(try request(
            "POST", "/api/v1/client/routines/save",
            token: f.paired.authToken,
            body: try HelmJSON.makeEncoder().encode(edited)
        ))
        #expect(resp.statusCode == 200)
        let forwarded = try #require(await f.log.lastRoutineBody)
        let decoded = try HelmJSON.makeDecoder().decode(ProjectRoutine.self, from: forwarded)
        #expect(decoded.webhookToken == Self.webhookSecret)
        #expect(decoded.title == "Bot (edited)")
    }

    @Test("Saving with a real new webhook token is forwarded unchanged")
    func routineSaveWithExplicitTokenUnchanged() async throws {
        let f = try await makeFixture()
        var edited = f.routine
        edited.webhookToken = "rotatedtoken"
        _ = await f.server.route(try request(
            "POST", "/api/v1/client/routines/save",
            token: f.paired.authToken,
            body: try HelmJSON.makeEncoder().encode(edited)
        ))
        let forwarded = try #require(await f.log.lastRoutineBody)
        let decoded = try HelmJSON.makeDecoder().decode(ProjectRoutine.self, from: forwarded)
        #expect(decoded.webhookToken == "rotatedtoken")
    }

    // MARK: - Dispatch ownership

    @Test("A lost patch claim is reissued with a fresh ID, and only one matching reply can win")
    func patchRedelivery() async throws {
        let f = try await makeFixture()
        let job = DispatchOutboxItem(projectID: f.project.id, agentID: f.agent.id, machineID: f.paired.id,
                                     action: GoalPatchJob.action, payloadJSON: "{}")
        try await f.db.enqueueDispatch(job)
        let first = try #require(try await f.db.claimNextPendingDispatch(machineID: f.paired.id))
        _ = try await f.db.goalPatchResult(job.id, now: first.updatedAt.addingTimeInterval(61))
        let second = try #require(try await f.db.claimNextPendingDispatch(machineID: f.paired.id))
        #expect(first.dispatchID != second.dispatchID && second.attempt == 2)
        func completion(_ id: UUID, from machine: MachineNode) throws -> HelmHubServer.HTTPRequest {
            try request("POST", "/api/v1/dispatches/\(id.uuidString)/complete",
                        token: machine.authToken, json: ["ok": false, "output": "Stopped"])
        }
        #expect(await f.server.route(try completion(first.dispatchID, from: f.paired)).statusCode == 409)
        #expect(await f.server.route(try completion(second.dispatchID, from: f.otherPaired)).statusCode == 403)
        let final = try completion(second.dispatchID, from: f.paired)
        #expect(await f.server.route(final).statusCode == 200)
        #expect(await f.server.route(final).statusCode == 409)
        #expect(await f.log.calls.isEmpty)
    }

    @Test("Automatic offload needs pressure and a fresh idle subscription writer. Withdrawal fences a late patch.")
    func automaticPatch() async throws {
        let f = try await makeFixture()
        var peer = f.paired
        let now = Date()
        peer.lastSeenAt = now
        peer.harnesses = ["codex"]
        peer.capabilities = MachineTelemetry(freeMemoryGB: 8).embedding(into:
            [GoalPatchJob.action, GoalPatchJob.subscriptionCapability])
        try await f.db.upsertMachine(peer)
        let pressure = PreflightVerdict.warn(reason: "Memory", availableBytes: 1 << 30)
        #expect(try await f.db.idleGoalWriter(pressure: .proceed(availableBytes: 8 << 30, pressure: "normal")) == nil)
        #expect(try await f.db.idleGoalWriter(pressure: pressure, now: now.addingTimeInterval(90)) == nil)
        #expect(try await f.db.idleGoalWriter(pressure: pressure) == peer.id)
        let job = DispatchOutboxItem(projectID: f.project.id, agentID: f.agent.id, machineID: peer.id,
                                     action: GoalPatchJob.action, payloadJSON: "{}")
        try await f.db.enqueueDispatch(job)
        let claim = try #require(try await f.db.claimNextPendingDispatch(machineID: peer.id))
        #expect(try await f.db.idleGoalWriter(pressure: pressure) == nil)
        await #expect(throws: WriterUnavailable.self) {
            try await f.db.goalPatchResult(job.id, automatic: true, now: claim.updatedAt.addingTimeInterval(61))
        }
        try await f.db.clearGoalPatches(projectID: f.project.id)
        #expect(try await !f.db.returnGoalPatch(id: claim.dispatchID, machineID: peer.id, ok: true, payload: "{}"))
    }

    private func enqueueDispatched(_ f: Fixture, machineID: UUID) async throws -> UUID {
        let item = DispatchOutboxItem(
            projectID: f.project.id,
            agentID: f.agent.id,
            machineID: machineID,
            action: "run",
            payloadJSON: "{}",
            status: .dispatched
        )
        try await f.db.enqueueDispatch(item)
        return item.dispatchID
    }

    @Test("Another paired machine cannot post progress or complete a dispatch it does not own")
    func dispatchOwnershipEnforced() async throws {
        let f = try await makeFixture()
        let did = try await enqueueDispatched(f, machineID: f.paired.id)

        let event = await f.server.route(try request(
            "POST", "/api/v1/dispatches/\(did.uuidString)/event",
            token: f.otherPaired.authToken, json: ["step": "spoofed"]
        ))
        #expect(event.statusCode == 403)

        let complete = await f.server.route(try request(
            "POST", "/api/v1/dispatches/\(did.uuidString)/complete",
            token: f.otherPaired.authToken, json: ["ok": true, "output": "spoofed"]
        ))
        #expect(complete.statusCode == 403)

        #expect(await f.log.calls.isEmpty)
        let stored = try #require(try await f.db.fetchDispatch(dispatchID: did))
        #expect(stored.status == .dispatched)
    }

    @Test("The owning machine can post progress and complete exactly once")
    func dispatchOwnerAccepted() async throws {
        let f = try await makeFixture()
        let did = try await enqueueDispatched(f, machineID: f.paired.id)

        let event = await f.server.route(try request(
            "POST", "/api/v1/dispatches/\(did.uuidString)/event",
            token: f.paired.authToken, json: ["step": "Working"]
        ))
        #expect(event.statusCode == 200)

        let complete = await f.server.route(try request(
            "POST", "/api/v1/dispatches/\(did.uuidString)/complete",
            token: f.paired.authToken, json: ["ok": true, "output": "done"]
        ))
        #expect(complete.statusCode == 200)
        let stored = try #require(try await f.db.fetchDispatch(dispatchID: did))
        #expect(stored.status == .completed)

        let again = await f.server.route(try request(
            "POST", "/api/v1/dispatches/\(did.uuidString)/complete",
            token: f.paired.authToken, json: ["ok": true, "output": "dup"]
        ))
        #expect(again.statusCode == 409)
        let lateEvent = await f.server.route(try request(
            "POST", "/api/v1/dispatches/\(did.uuidString)/event",
            token: f.paired.authToken, json: ["step": "late"]
        ))
        #expect(lateEvent.statusCode == 409)

        let calls = await f.log.calls
        #expect(calls.filter { $0 == "dispatchEvent" }.count == 1)
        #expect(calls.filter { $0 == "dispatchCompleted" }.count == 1)
    }

    @Test("Dispatch routes reject missing tokens and unknown dispatch IDs")
    func dispatchRoutesRejectUnauthenticated() async throws {
        let f = try await makeFixture()
        let did = try await enqueueDispatched(f, machineID: f.paired.id)
        for suffix in ["event", "complete"] {
            let resp = await f.server.route(try request("POST", "/api/v1/dispatches/\(did.uuidString)/\(suffix)", json: ["ok": true]))
            #expect(resp.statusCode == 401)
        }
        let unknownEvent = await f.server.route(try request(
            "POST", "/api/v1/dispatches/\(UUID().uuidString)/event", token: f.paired.authToken, json: ["step": "x"]
        ))
        #expect(unknownEvent.statusCode == 404)
        let unknownComplete = await f.server.route(try request(
            "POST", "/api/v1/dispatches/\(UUID().uuidString)/complete", token: f.paired.authToken, json: ["ok": true]
        ))
        #expect(unknownComplete.statusCode == 409)
        #expect(await f.log.calls.isEmpty)
    }

    // MARK: - Native client (offline: both calls fail before any network I/O)

    @Test("Native quick join throws without contacting the Hub")
    func nativeQuickJoinRetired() async {
        await #expect(throws: ControlPlaneError.self) {
            _ = try await RemoteHubClient.quickJoinTailnet(hubURL: "http://192.0.2.1:7420", machineName: "Test")
        }
    }

    @Test("Native snapshot fetch refuses to run without a paired token")
    func nativeSnapshotRequiresToken() async {
        for token in [nil, ""] as [String?] {
            await #expect(throws: ControlPlaneError.self) {
                _ = try await RemoteHubClient.fetchSnapshot(hubURL: "http://192.0.2.1:7420", authToken: token)
            }
        }
    }
}
