import Foundation
import Network
import os

/// Callback hooks allowing `HelmHubServer` to trigger orchestrator actions (mail wakeup,
/// delegated sub-tasks, webhook bots, live UI activity updates) without tight coupling to SwiftUI.
public struct HelmHubDelegate: Sendable {
    public let onDelegateTask: @Sendable (UUID, UUID, UUID?, String, String?) async throws -> String
    public let onMailSent: @Sendable (AgentMailMessage) async -> Void
    public let onAskHuman: @Sendable (UUID, UUID, String) async throws -> Void
    public let onLiveDispatchEvent: @Sendable (UUID, String, String) async -> Void
    public let onDispatchCompleted: @Sendable (UUID, Bool, String, [String]) async -> Void
    public let onTriggerWebhookRoutine: @Sendable (UUID, String?) async throws -> String
    public let onMachineStateChanged: @Sendable () async -> Void
    public let onClientSnapshot: (@Sendable () async -> Data?)?
    public let onClientSendChat: (@Sendable (UUID, String, String, UUID?) async throws -> [String: String])?
    public let onClientRerouteTask: (@Sendable (UUID, UUID?, UUID?, String?, String?, UUID?) async throws -> [String: String])?
    public let onClientResolveException: (@Sendable (UUID, String, String?) async throws -> Void)?
    public let onClientSetAgentMachine: (@Sendable (UUID, UUID?) async throws -> Void)?
    public let onClientCancelTask: (@Sendable (UUID) async throws -> Void)?
    public let onClientRecover: (@Sendable (UUID, String) async throws -> Bool)?
    public let onClientAddMemoryNote: (@Sendable (UUID, String, String, Bool) async throws -> Void)?
    public let onClientSaveRoutine: (@Sendable (Data) async throws -> Data)?
    public let onClientDeleteRoutine: (@Sendable (UUID) async throws -> Void)?
    public let onClientRunRoutine: (@Sendable (UUID) async throws -> Data)?

    public init(
        onDelegateTask: @escaping @Sendable (UUID, UUID, UUID?, String, String?) async throws -> String,
        onMailSent: @escaping @Sendable (AgentMailMessage) async -> Void,
        onAskHuman: @escaping @Sendable (UUID, UUID, String) async throws -> Void,
        onLiveDispatchEvent: @escaping @Sendable (UUID, String, String) async -> Void,
        onDispatchCompleted: @escaping @Sendable (UUID, Bool, String, [String]) async -> Void,
        onTriggerWebhookRoutine: @escaping @Sendable (UUID, String?) async throws -> String,
        onMachineStateChanged: @escaping @Sendable () async -> Void,
        onClientSnapshot: (@Sendable () async -> Data?)? = nil,
        onClientSendChat: (@Sendable (UUID, String, String, UUID?) async throws -> [String: String])? = nil,
        onClientRerouteTask: (@Sendable (UUID, UUID?, UUID?, String?, String?, UUID?) async throws -> [String: String])? = nil,
        onClientResolveException: (@Sendable (UUID, String, String?) async throws -> Void)? = nil,
        onClientSetAgentMachine: (@Sendable (UUID, UUID?) async throws -> Void)? = nil,
        onClientCancelTask: (@Sendable (UUID) async throws -> Void)? = nil,
        onClientRecover: (@Sendable (UUID, String) async throws -> Bool)? = nil,
        onClientAddMemoryNote: (@Sendable (UUID, String, String, Bool) async throws -> Void)? = nil,
        onClientSaveRoutine: (@Sendable (Data) async throws -> Data)? = nil,
        onClientDeleteRoutine: (@Sendable (UUID) async throws -> Void)? = nil,
        onClientRunRoutine: (@Sendable (UUID) async throws -> Data)? = nil
    ) {
        self.onDelegateTask = onDelegateTask
        self.onMailSent = onMailSent
        self.onAskHuman = onAskHuman
        self.onLiveDispatchEvent = onLiveDispatchEvent
        self.onDispatchCompleted = onDispatchCompleted
        self.onTriggerWebhookRoutine = onTriggerWebhookRoutine
        self.onMachineStateChanged = onMachineStateChanged
        self.onClientSnapshot = onClientSnapshot
        self.onClientSendChat = onClientSendChat
        self.onClientRerouteTask = onClientRerouteTask
        self.onClientResolveException = onClientResolveException
        self.onClientSetAgentMachine = onClientSetAgentMachine
        self.onClientCancelTask = onClientCancelTask
        self.onClientRecover = onClientRecover
        self.onClientAddMemoryNote = onClientAddMemoryNote
        self.onClientSaveRoutine = onClientSaveRoutine
        self.onClientDeleteRoutine = onClientDeleteRoutine
        self.onClientRunRoutine = onClientRunRoutine
    }
}

/// Lightweight, zero-dependency HTTP Hub running on Network.framework (`NWListener`).
/// Binds on localhost + Tailscale port (default 7420) so local agents, remote Tailscale machines,
/// synced Helm clients, and webhook bots all share one simple, authenticated control plane.
public actor HelmHubServer {
    private var completingDispatches: Set<UUID> = []
    public static let defaultPort: UInt16 = 7420

    internal let database: HelmDatabase
    public let tokenRegistry: AgentSessionTokenRegistry
    internal var delegate: HelmHubDelegate?
    private var listener: NWListener?
    private var artifactLogin: String?
    var pendingAnswers: Set<UUID> = []
    var answering = false
    var runReview: (@Sendable (RoutineClaim, HelmArtifact.Message) async throws -> Void)?

    // Only the dedicated local reverse proxy may supply the Tailscale identity.
    // The regular hub listener never accepts these headers for authorization.
    func startArtifactProxy(login: String, port: UInt16,
                            runReview: @escaping @Sendable (RoutineClaim, HelmArtifact.Message) async throws -> Void) throws {
        guard !isRunning, !login.isEmpty, port > 0 else { throw ControlPlaneError.invalidInput("Invalid artifact listener.") }
        self.runReview = runReview
        artifactLogin = login
        try startListener(on: port)
    }
    public private(set) var port: UInt16 = defaultPort
    public private(set) var isRunning: Bool = false
    private var shouldKeepRunning: Bool = false
    private var bindRetryCount: Int = 0
    private let queue = DispatchQueue(label: "com.helm.hub.server", qos: .userInitiated)

    public init(
        database: HelmDatabase,
        tokenRegistry: AgentSessionTokenRegistry = AgentSessionTokenRegistry()
    ) {
        self.database = database
        self.tokenRegistry = tokenRegistry
    }

    public func setDelegate(_ delegate: HelmHubDelegate) {
        self.delegate = delegate
    }

    public var localBaseURL: String {
        "http://127.0.0.1:\(port)"
    }

    public func start(preferredPort: UInt16 = defaultPort) throws {
        guard !isRunning else { return }
        self.shouldKeepRunning = true
        self.bindRetryCount = 0
        try startListener(on: preferredPort)
    }

    private func startListener(on targetPort: UInt16) throws {
        listener?.cancel()
        let params = NWParameters.tcp
        params.allowLocalEndpointReuse = true
        let nwPort = targetPort == 0 ? NWEndpoint.Port.any : (NWEndpoint.Port(rawValue: targetPort) ?? .any)
        if artifactLogin != nil {
            params.requiredLocalEndpoint = .hostPort(host: "127.0.0.1", port: nwPort)
        }
        let newListener = try NWListener(using: params, on: artifactLogin == nil ? nwPort : .any)

        newListener.stateUpdateHandler = { [weak self] state in
            Task { await self?.handleListenerState(state, requestedPort: targetPort) }
        }
        newListener.newConnectionHandler = { [weak self] conn in
            Task { await self?.accept(conn) }
        }
        newListener.start(queue: queue)
        self.listener = newListener
        if targetPort > 0 {
            self.port = targetPort
        }
        self.isRunning = artifactLogin == nil
    }

    public func stop() {
        shouldKeepRunning = false
        listener?.cancel()
        listener = nil
        isRunning = false
    }

    private func handleListenerState(_ state: NWListener.State, requestedPort: UInt16) {
        switch state {
        case .ready:
            if let assigned = listener?.port?.rawValue, assigned > 0 {
                self.port = assigned
            }
            self.bindRetryCount = 0
            self.isRunning = true
        case .failed:
            self.isRunning = false
            guard shouldKeepRunning else { return }
            bindRetryCount += 1
            let nextPort: UInt16 = bindRetryCount <= 5 ? requestedPort : 0
            guard bindRetryCount <= 6 else { return }
            Task { [weak self] in
                try? await Task.sleep(for: .milliseconds(500))
                try? await self?.startListener(on: nextPort)
            }
        case .cancelled:
            self.isRunning = false
        default:
            break
        }
    }

    private func accept(_ connection: NWConnection) {
        connection.start(queue: queue)
        receiveHTTPRequest(on: connection, accumulated: Data())
    }

    private nonisolated func receiveHTTPRequest(on connection: NWConnection, accumulated: Data) {
        connection.receive(minimumIncompleteLength: 1, maximumLength: 262_144) { [weak self] data, _, isComplete, error in
            guard let self else {
                connection.cancel()
                return
            }
            var buffer = accumulated
            if let data, !data.isEmpty {
                buffer.append(data)
            }
            if let parsed = Self.tryParseHTTPRequest(buffer) {
                Task {
                    let response = await self.route(parsed)
                    await self.sendHTTPResponse(response, on: connection)
                }
                return
            }
            if isComplete || error != nil || buffer.count > 4_194_304 {
                connection.cancel()
                return
            }
            self.receiveHTTPRequest(on: connection, accumulated: buffer)
        }
    }

    private func sendHTTPResponse(_ resp: HTTPResponse, on connection: NWConnection) {
        let header = "HTTP/1.1 \(resp.statusCode) \(resp.reason)\r\n"
            + "Content-Type: \(resp.contentType)\r\n"
            + "Content-Length: \(resp.body.count)\r\n"
            + "Cache-Control: no-store\r\n"
            + "X-Content-Type-Options: nosniff\r\n"
            + "Referrer-Policy: no-referrer\r\n"
            + (artifactLogin == nil ? "" : "Content-Security-Policy: default-src 'none'; script-src 'unsafe-inline'; style-src 'unsafe-inline'; img-src data:; connect-src 'self'; frame-ancestors 'none'; base-uri 'none'; form-action 'none'\r\n")
            + "Connection: close\r\n\r\n"
        var raw = Data(header.utf8)
        raw.append(resp.body)
        connection.send(content: raw, contentContext: .finalMessage, isComplete: true, completion: .contentProcessed { _ in
            DispatchQueue.global(qos: .utility).asyncAfter(deadline: .now() + 0.05) {
                connection.cancel()
            }
        })
    }

    // MARK: - Routing

    /// Internal (not private) so authorization rules can be regression-tested without sockets.
    internal func route(_ req: HTTPRequest) async -> HTTPResponse {
        if let artifactLogin { return await routeArtifact(req, login: artifactLogin) }
        let pathOnly = req.path.split(separator: "?", maxSplits: 1).first.map(String.init) ?? req.path

        if req.method == "GET", pathOnly == "/api/v1/health" {
            let machines = (try? await database.listMachines()) ?? []
            let localName = machines.first(where: { $0.role == .local })?.name ?? Host.current().localizedName ?? "Helm Hub"
            let onlineCount = max(1, machines.filter { $0.status == .online }.count)
            return .json(200, [
                "ok": true,
                "service": "helm-hub",
                "version": "0.6.5",
                "port": Int(port),
                "hub_name": localName,
                "online_machines": onlineCount,
            ])
        }

        if (req.method == "GET" || req.method == "HEAD"), (pathOnly == "/" || pathOnly == "/index.html") {
            let htmlData = req.method == "HEAD" ? Data() : Data(Self.embeddedWebDashboardHTML.utf8)
            return HTTPResponse(
                statusCode: 200,
                reason: "OK",
                contentType: "text/html; charset=utf-8",
                body: htmlData
            )
        }

        if req.method == "GET", pathOnly == "/runner.py" {
            return HTTPResponse(
                statusCode: 200,
                reason: "OK",
                contentType: "text/x-python; charset=utf-8",
                body: Data(Self.embeddedCrossPlatformRunnerScript.utf8)
            )
        }

        // 0. Synced Multi-Client Control Plane (paired-device bearer required) + retired quick join
        if pathOnly.hasPrefix("/api/v1/client/") || pathOnly == "/api/v1/machines/join-tailnet" {
            return await handleClientSyncRoute(req, path: pathOnly)
        }

        if let response = await workerRoute(req, pathOnly: pathOnly) { return response }

        // 3. Scoped Agent Orchestration Endpoints (NEVER allows hold approvals or trust changes)
        if pathOnly.hasPrefix("/api/v1/agent/") {
            return await handleAgentEndpoint(req, path: pathOnly)
        }

        // 4. Webhook / Bot Triggers
        if req.method == "POST", pathOnly.hasPrefix("/api/v1/hooks/") {
            let idPart = String(pathOnly.dropFirst("/api/v1/hooks/".count))
            if let routineID = UUID(uuidString: idPart) {
                return await handleWebhookTrigger(req, routineID: routineID)
            }
        }

        return .json(404, ["error": "Not found: \(pathOnly)"])
    }

    // MARK: - Machine Handlers

    func workerRoute(_ req: HTTPRequest, pathOnly: String) async -> HTTPResponse? {
        // 1. Machine pairing (short pairing code from Helm UI)
        if req.method == "POST", pathOnly == "/api/v1/machines/pair" {
            return await handleMachinePair(req)
        }

        // 2. Machine heartbeat & dispatch poll (authenticated by machine authToken)
        if req.method == "POST", pathOnly == "/api/v1/machines/heartbeat" {
            return await handleMachineHeartbeat(req)
        }
        if req.method == "GET", pathOnly == "/api/v1/machines/poll" {
            return await handleMachinePoll(req)
        }
        if req.method == "POST", pathOnly.hasPrefix("/api/v1/dispatches/"), pathOnly.hasSuffix("/event") {
            let parts = pathOnly.split(separator: "/").map(String.init)
            if parts.count == 5, let dispatchID = UUID(uuidString: parts[3]) {
                return await handleDispatchEvent(req, dispatchID: dispatchID)
            }
        }
        if req.method == "POST", pathOnly.hasPrefix("/api/v1/dispatches/"), pathOnly.hasSuffix("/complete") {
            let parts = pathOnly.split(separator: "/").map(String.init)
            if parts.count == 5, let dispatchID = UUID(uuidString: parts[3]) {
                return await handleDispatchComplete(req, dispatchID: dispatchID)
            }
        }

        return nil
    }

    func handleMachinePair(_ req: HTTPRequest) async -> HTTPResponse {
        guard let body = req.jsonObject,
              let code = (body["code"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines),
              !code.isEmpty else {
            return .json(400, ["error": "Missing pairing 'code'."])
        }
        do {
            guard var machine = try await database.fetchMachineByPairingCode(code), machine.role == .remote, machine.status == .pairing else {
                return .json(401, ["error": "Invalid pairing code."])
            }
            // The hub assigns phone privileges when issuing the code, before any request arrives.
            guard (machine.osName == "iOS") == ((body["os"] as? String) == "iOS") else {
                return .json(401, ["error": "Use a pairing code for this device type."])
            }
            if let name = body["name"] as? String, !name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                machine.name = name.trimmingCharacters(in: .whitespacesAndNewlines)
            }
            if let host = body["hostname"] as? String, !host.isEmpty {
                machine.hostname = host
            }
            if let ip = body["tailscale_ip"] as? String, !ip.isEmpty {
                machine.tailscaleIP = ip
            }
            if let os = body["os"] as? String, !os.isEmpty {
                machine.osName = os
            }
            if let harnesses = body["harnesses"] as? [String] {
                machine.harnesses = harnesses
            }
            if let caps = body["capabilities"] as? [String] {
                machine.capabilities = caps
            }
            if let root = body["workspace_root"] as? String, !root.isEmpty {
                machine.defaultWorkspaceRoot = root
            }
            machine.status = .online
            machine.lastSeenAt = Date()
            guard try await database.consumePairingCode(machine) else {
                return .json(401, ["error": "Pairing code already used."])
            }
            await delegate?.onMachineStateChanged()
            return .json(200, [
                "machine_id": machine.id.uuidString,
                "name": machine.name,
                "auth_token": machine.authToken,
                "status": "online",
            ])
        } catch {
            return .json(500, ["error": error.localizedDescription])
        }
    }

    private func authenticateMachine(_ req: HTTPRequest) async -> MachineNode? {
        guard let machine = await authenticatePairedClient(req), machine.osName != "iOS" else { return nil }
        return machine
    }

    private func handleMachineHeartbeat(_ req: HTTPRequest) async -> HTTPResponse {
        guard var machine = await authenticateMachine(req) else {
            return .json(401, ["error": "Invalid machine token."])
        }
        let body = req.jsonObject ?? [:]
        if let harnesses = body["harnesses"] as? [String] { machine.harnesses = harnesses }
        if let caps = body["capabilities"] as? [String] { machine.capabilities = caps }
        if let os = body["os"] as? String, !os.isEmpty { machine.osName = os }
        if let ip = body["tailscale_ip"] as? String, !ip.isEmpty { machine.tailscaleIP = ip }
        if let active = body["active_task"] as? String {
            machine.activeTaskSummary = active.isEmpty ? nil : active
        }
        machine.status = .online
        machine.lastSeenAt = Date()
        try? await database.upsertMachine(machine)
        await delegate?.onMachineStateChanged()
        return .json(200, ["ok": true, "machine_id": machine.id.uuidString])
    }

    private func handleMachinePoll(_ req: HTTPRequest) async -> HTTPResponse {
        guard var machine = await authenticateMachine(req) else {
            return .json(401, ["error": "Invalid machine token."])
        }
        machine.status = .online
        machine.lastSeenAt = Date()
        try? await database.upsertMachine(machine)

        do {
            if let item = try await database.claimNextPendingDispatch(machineID: machine.id) {
                let payloadObj = (try? JSONSerialization.jsonObject(with: Data(item.payloadJSON.utf8)) as? [String: Any]) ?? [:]
                if item.action == GoalPatchJob.action {
                    // An isolated writer gets no hub agent privileges.
                    return .json(200, ["has_work": true, "dispatch_id": item.dispatchID.uuidString,
                        "agent_id": item.agentID.uuidString, "action": item.action, "payload": payloadObj])
                }
                let agentName = (payloadObj["agent_name"] as? String) ?? "Agent"
                let grant = await tokenRegistry.issue(
                    projectID: item.projectID,
                    agentID: item.agentID,
                    agentName: agentName,
                    dispatchID: item.dispatchID
                )
                return .json(200, [
                    "has_work": true,
                    "dispatch_id": item.dispatchID.uuidString,
                    "project_id": item.projectID.uuidString,
                    "agent_id": item.agentID.uuidString,
                    "action": item.action,
                    "attempt": item.attempt,
                    "session_token": grant.token,
                    "payload": payloadObj,
                ])
            }
            return .json(200, ["has_work": false])
        } catch {
            return .json(500, ["error": error.localizedDescription])
        }
    }

    private func handleDispatchEvent(_ req: HTTPRequest, dispatchID: UUID) async -> HTTPResponse {
        guard let machine = await authenticateMachine(req) else {
            return .json(401, ["error": "Invalid machine token."])
        }
        guard let existing = try? await database.fetchDispatch(dispatchID: dispatchID) else {
            return .json(404, ["error": "Unknown dispatch_id."])
        }
        // Any paired machine holds a valid token; only the machine the dispatch was claimed for may report on it.
        guard existing.machineID == machine.id else {
            return .json(403, ["error": "Dispatch is not assigned to this machine."])
        }
        guard existing.status == .pending || existing.status == .dispatched else {
            return .json(409, ["ok": false, "fenced": true, "error": "Stale dispatch_id rejected."])
        }
        let rawStep = (req.jsonObject?["step"] as? String) ?? "Working…"
        let step = RemoteMilestone.progress(rawStep)
        try? await database.touchDispatchActivity(dispatchID: dispatchID)
        if existing.action != GoalPatchJob.action {
            let fields = dispatchPayloadFields(existing)
            let elapsed = max(0, Int(Date().timeIntervalSince(existing.createdAt)))
            // One row per dispatch, overwritten in place: a token/step stream never grows the feed.
            try? await database.insertAgentWorkEntry(AgentWorkEntry(
                id: existing.id,
                projectID: existing.projectID,
                agentID: existing.agentID,
                agentName: fields.agentName,
                taskID: existing.taskID,
                taskTitle: fields.taskTitle,
                stepNumber: 2,
                phase: .toolCall,
                summary: step,
                toolName: "\(machine.name)\(RemoteMilestone.toolSuffix)",
                toolOutputSummary: "Elapsed: \(elapsed)s"
            ), replaceProgress: true)
            await delegate?.onLiveDispatchEvent(dispatchID, machine.name, step)
        }
        return .json(200, ["ok": true])
    }

    private func handleDispatchComplete(_ req: HTTPRequest, dispatchID: UUID) async -> HTTPResponse {
        guard let machine = await authenticateMachine(req) else {
            return .json(401, ["error": "Invalid machine token."])
        }
        let body = req.jsonObject ?? [:]
        guard let ok = body["ok"] as? Bool else {
            return .json(400, ["error": "Missing completion status."])
        }
        let rawOutput = (body["output"] as? String) ?? ""
        let rawFiles = (body["touched_files"] as? [String]) ?? []
        // Verify dispatch is still active before recording output, then atomically mark completed
        // AFTER onDispatchCompleted writes the Work Ledger entry so callers never race an empty read.
        guard let existing = try? await database.fetchDispatch(dispatchID: dispatchID) else {
            return .json(409, ["ok": false, "fenced": true, "error": "Stale dispatch_id rejected."])
        }
        // Ownership before anything else: a different paired machine must not be able to
        // write another machine's results into the Work Ledger or fence its dispatch.
        guard existing.machineID == machine.id else {
            return .json(403, ["error": "Dispatch is not assigned to this machine."])
        }
        guard existing.status == .pending || existing.status == .dispatched else {
            return .json(409, ["ok": false, "fenced": true, "error": "Stale dispatch_id rejected."])
        }
        if existing.action == GoalPatchJob.action {
            do {
                let accepted = try await database.returnGoalPatch(id: dispatchID, machineID: machine.id, ok: ok,
                    payload: ok ? rawOutput : String(rawOutput.prefix(1000)))
                return accepted ? .json(200, ["accepted": true]) : .json(409, ["fenced": true])
            } catch { return .json(503, ["error": "Could not store the patch. Retry delivery."]) }
        }
        guard completingDispatches.insert(dispatchID).inserted else {
            return .json(503, ["error": "Completion already in progress."])
        }
        defer { completingDispatches.remove(dispatchID) }
        let output = ok ? rawOutput : RemoteMilestone.boundedFinalReason(rawOutput)
        let files = RemoteMilestone.boundedFiles(rawFiles)
        let verdict = ok ? NativeAnswerOutcome.classify(output) : .completed
        let acceptedOK = ok && verdict == .completed
        let elapsed = max(0, Int(Date().timeIntervalSince(existing.createdAt)))
        let fields = dispatchPayloadFields(existing)
        let result = output.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            ? "No result was returned by \(machine.name)." : output
        let final = AgentWorkEntry(
            id: dispatchID,
            projectID: existing.projectID,
            agentID: existing.agentID,
            agentName: fields.agentName,
            taskID: existing.taskID,
            taskTitle: fields.taskTitle,
            stepNumber: 3,
            phase: acceptedOK ? .completed : .failed,
            summary: result,
            toolName: "\(machine.name)\(RemoteMilestone.toolSuffix)",
            toolOutputSummary: "Elapsed: \(elapsed)s",
            touchedFiles: files
        )
        do { try await database.insertAgentWorkEntry(final) }
        catch { return .json(503, ["error": "Could not save the result. Retry delivery."]) }
        await delegate?.onDispatchCompleted(dispatchID, acceptedOK, result, files)
        let accepted = (try? await database.completeDispatchFenced(
            dispatchID: dispatchID,
            status: acceptedOK ? .completed : .failed
        )) ?? false
        guard accepted else {
            return .json(409, ["ok": false, "fenced": true, "error": "Stale dispatch_id rejected."])
        }
        return .json(200, ["ok": true, "accepted": true])
    }

    /// Agent display fields already carried in the dispatch payload (no extra query per event).
    private func dispatchPayloadFields(_ item: DispatchOutboxItem) -> (agentName: String, taskTitle: String?) {
        let obj = (try? JSONSerialization.jsonObject(with: Data(item.payloadJSON.utf8)) as? [String: Any]) ?? [:]
        let rawName = (obj["agent_name"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines)
        let rawTitle = (obj["task_title"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines)
        return (
            agentName: (rawName?.isEmpty == false ? rawName : nil) ?? "Agent",
            taskTitle: (rawTitle?.isEmpty == false ? rawTitle : nil)
        )
    }

    // MARK: - Scoped Agent Orchestration Endpoints

    private func handleAgentEndpoint(_ req: HTTPRequest, path: String) async -> HTTPResponse {
        guard let token = req.bearerToken,
              let grant = await tokenRegistry.validate(token: token) else {
            return .json(401, ["error": "Missing or expired HELM_SESSION_TOKEN."])
        }
        do {
            switch (req.method, path) {
            case ("GET", "/api/v1/agent/team"):
                let agents = try await database.listAgents(projectID: grant.projectID)
                let machines = try await database.listMachines()
                return .json(200, [
                    "project_id": grant.projectID.uuidString,
                    "self_agent": grant.agentName,
                    "agents": agents.map { a in
                        [
                            "id": a.id.uuidString,
                            "name": a.name,
                            "role": a.role.rawValue,
                            "backend": a.backend.rawValue,
                            "state": a.activityState.rawValue,
                            "goal": a.goal,
                        ]
                    },
                    "machines": machines.map { m in
                        [
                            "id": m.id.uuidString,
                            "name": m.name,
                            "os": m.osName,
                            "status": m.status.rawValue,
                            "harnesses": m.harnesses,
                        ]
                    },
                ])

            case ("GET", "/api/v1/agent/work"):
                let entries = try await database.listWorkLedger(projectID: grant.projectID, afterSeq: 0, limit: 30)
                return .json(200, [
                    "entries": entries.map { e in
                        [
                            "seq": e.seq,
                            "agent": e.agentName,
                            "machine": e.machineName,
                            "summary": e.summary,
                            "files": e.touchedFiles,
                            "branch": e.branchName ?? "",
                        ]
                    },
                ])

            case ("GET", "/api/v1/agent/mail/inbox"):
                let unread = try await database.listUnreadMail(projectID: grant.projectID, toAgentID: grant.agentID)
                try await database.markMailDelivered(ids: unread.map(\.id))
                return .json(200, [
                    "messages": unread.map { m in
                        [
                            "id": m.id.uuidString,
                            "from": m.fromAgentName,
                            "body": m.body,
                            "created_at": m.createdAt.timeIntervalSince1970,
                        ]
                    },
                ])

            case ("POST", "/api/v1/agent/mail/send"):
                guard let body = req.jsonObject,
                      let toName = (body["to"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines),
                      let msg = (body["message"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines),
                      !toName.isEmpty, !msg.isEmpty else {
                    return .json(400, ["error": "Required fields: 'to' and 'message'."])
                }
                let agents = try await database.listAgents(projectID: grant.projectID)
                let norm = toName.trimmingCharacters(in: CharacterSet(charactersIn: "@ ")).lowercased()
                guard let target = agents.first(where: { $0.name.lowercased() == norm || $0.name.lowercased().contains(norm) }) else {
                    return .json(404, ["error": "Unknown teammate '\(toName)'."])
                }
                let mail = AgentMailMessage(
                    projectID: grant.projectID,
                    fromAgentID: grant.agentID,
                    fromAgentName: grant.agentName,
                    toAgentID: target.id,
                    toAgentName: target.name,
                    body: msg
                )
                try await database.insertMailMessage(mail)
                await delegate?.onMailSent(mail)
                return .json(200, ["ok": true, "mail_id": mail.id.uuidString, "to": target.name])

            case ("POST", "/api/v1/agent/delegate"):
                guard let body = req.jsonObject,
                      let toName = (body["to"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines),
                      let taskText = (body["task"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines),
                      !toName.isEmpty, !taskText.isEmpty else {
                    return .json(400, ["error": "Required fields: 'to' and 'task'."])
                }
                let agents = try await database.listAgents(projectID: grant.projectID)
                let norm = toName.trimmingCharacters(in: CharacterSet(charactersIn: "@ ")).lowercased()
                guard let target = agents.first(where: { $0.name.lowercased() == norm || $0.name.lowercased().contains(norm) }) else {
                    return .json(404, ["error": "Unknown teammate '\(toName)'."])
                }
                let machineName = (body["machine"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines)
                var targetMachineID: UUID?
                if let machineName, !machineName.isEmpty {
                    let machines = try await database.listMachines()
                    targetMachineID = machines.first(where: {
                        $0.name.lowercased() == machineName.lowercased()
                            || $0.hostname.lowercased() == machineName.lowercased()
                    })?.id
                }
                guard let delegate else {
                    return .json(503, ["error": "Hub orchestrator delegate not attached."])
                }
                let report = try await delegate.onDelegateTask(grant.projectID, target.id, targetMachineID, taskText, grant.agentName)
                return .json(200, ["ok": true, "agent": target.name, "report": report])

            case ("POST", "/api/v1/agent/ask-human"):
                guard let body = req.jsonObject,
                      let question = (body["question"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines),
                      !question.isEmpty else {
                    return .json(400, ["error": "Required field: 'question'."])
                }
                try await delegate?.onAskHuman(grant.projectID, grant.agentID, question)
                return .json(200, ["ok": true, "status": "queued_in_needs_review"])

            default:
                return .json(404, ["error": "Unknown agent endpoint '\(path)'."])
            }
        } catch {
            return .json(500, ["error": error.localizedDescription])
        }
    }

    // MARK: - Webhook / Bot Trigger

    private func handleWebhookTrigger(_ req: HTTPRequest, routineID: UUID) async -> HTTPResponse {
        do {
            guard let routine = try await database.fetchRoutine(id: routineID),
                  routine.isEnabled,
                  let expectedToken = routine.webhookToken, !expectedToken.isEmpty else {
                return .json(404, ["error": "Bot webhook not found or disabled."])
            }
            guard req.bearerToken == expectedToken else {
                return .json(401, ["error": "Invalid webhook bearer token."])
            }
            let payloadText: String?
            if let obj = req.jsonObject {
                payloadText = (obj["message"] as? String) ?? (obj["payload"] as? String) ?? String(data: req.body, encoding: .utf8)
            } else {
                payloadText = String(data: req.body, encoding: .utf8)
            }
            guard let delegate else {
                return .json(503, ["error": "Hub delegate unavailable."])
            }
            let summary = try await delegate.onTriggerWebhookRoutine(routineID, payloadText)
            return .json(200, ["ok": true, "routine": routine.title, "summary": summary])
        } catch {
            return .json(500, ["error": error.localizedDescription])
        }
    }

    // MARK: - Minimal HTTP/1.1 Parser

    internal struct HTTPRequest: Sendable {
        let method: String
        let path: String
        let headers: [String: String]
        let body: Data

        var bearerToken: String? {
            guard let auth = headers["authorization"] else { return nil }
            let trimmed = auth.trimmingCharacters(in: .whitespacesAndNewlines)
            if trimmed.lowercased().hasPrefix("bearer ") {
                return String(trimmed.dropFirst(7)).trimmingCharacters(in: .whitespacesAndNewlines)
            }
            return nil
        }

        var jsonObject: [String: Any]? {
            guard !body.isEmpty else { return nil }
            return try? JSONSerialization.jsonObject(with: body) as? [String: Any]
        }
    }

    internal struct HTTPResponse: Sendable {
        let statusCode: Int
        let reason: String
        let contentType: String
        let body: Data

        static func json(_ code: Int, _ obj: [String: Any]) -> HTTPResponse {
            let data = (try? JSONSerialization.data(withJSONObject: obj, options: [.sortedKeys])) ?? Data("{}".utf8)
            return jsonData(code, data)
        }

        static func jsonData(_ code: Int, _ data: Data) -> HTTPResponse {
            let reason: String
            switch code {
            case 200: reason = "OK"
            case 400: reason = "Bad Request"
            case 401: reason = "Unauthorized"
            case 403: reason = "Forbidden"
            case 404: reason = "Not Found"
            case 409: reason = "Conflict"
            case 410: reason = "Gone"
            case 503: reason = "Service Unavailable"
            default: reason = "Internal Server Error"
            }
            return HTTPResponse(statusCode: code, reason: reason, contentType: "application/json; charset=utf-8", body: data)
        }
    }

    private nonisolated static func tryParseHTTPRequest(_ data: Data) -> HTTPRequest? {
        let delimiter = Data("\r\n\r\n".utf8)
        guard let range = data.range(of: delimiter) else { return nil }
        let headData = data[..<range.lowerBound]
        guard let headStr = String(data: headData, encoding: .utf8) else { return nil }
        let lines = headStr.components(separatedBy: "\r\n")
        guard let requestLine = lines.first else { return nil }
        let parts = requestLine.split(separator: " ", maxSplits: 2).map(String.init)
        guard parts.count >= 2 else { return nil }

        var headers: [String: String] = [:]
        for line in lines.dropFirst() {
            if let colon = line.firstIndex(of: ":") {
                let key = line[..<colon].trimmingCharacters(in: .whitespaces).lowercased()
                let val = line[line.index(after: colon)...].trimmingCharacters(in: .whitespaces)
                headers[key] = val
            }
        }
        guard let contentLength = Int(headers["content-length"] ?? "0"),
              (0...4_194_304).contains(contentLength) else { return nil }
        let bodyStart = range.upperBound
        guard data.count >= bodyStart + contentLength else { return nil }
        let body = data.subdata(in: bodyStart..<(bodyStart + contentLength))
        return HTTPRequest(method: parts[0].uppercased(), path: parts[1], headers: headers, body: body)
    }

    // MARK: - Embedded Zero-Dependency Cross-Platform Runner (macOS / Linux / Windows)

    public static let embeddedCrossPlatformRunnerScript: String = #"""
#!/usr/bin/env python3
"""
Helm Cross-Platform Machine Runner (zero dependencies, Python 3.9+)
Connects any Mac, Linux box, or Windows PC to your Helm Hub over Tailscale,
runs native Claude Code / Codex / Pi sessions locally, and streams reports back.
"""
import argparse, base64, json, os, platform, shutil, socket, subprocess, sys, time, urllib.request, urllib.error

def api_request(hub, path, method="GET", token=None, payload=None, timeout=30):
    url = hub.rstrip("/") + path
    headers = {"Accept": "application/json"}
    if token:
        headers["Authorization"] = f"Bearer {token}"
    data = None
    if payload is not None:
        data = json.dumps(payload).encode("utf-8")
        headers["Content-Type"] = "application/json"
    req = urllib.request.Request(url, data=data, headers=headers, method=method)
    with urllib.request.urlopen(req, timeout=timeout) as resp:
        return json.loads(resp.read().decode("utf-8"))

def augmented_env(extra=None):
    env = dict(os.environ)
    env.pop("HELM_LLM_API_KEY", None)
    home = os.path.expanduser("~")
    prefixes = [f"{home}/.local/bin", "/opt/homebrew/bin", "/usr/local/bin", f"{home}/.npm-global/bin", f"{home}/.bun/bin"]
    cur = env.get("PATH", "")
    parts = [p for p in prefixes if os.path.isdir(p)] + ([cur] if cur else [])
    env["PATH"] = os.pathsep.join(parts)
    if extra:
        env.update(extra)
    return env

def detect_harnesses():
    path = augmented_env()["PATH"]
    found = []
    for name in ("claude", "codex", "pi", "agy"):
        if shutil.which(name, path=path):
            found.append(name)
    return found

def detect_capabilities(workspace, active_dispatches=0):
    path = augmented_env()["PATH"]
    caps = ["native"]
    if shutil.which("docker", path=path):
        caps.append("docker")
    if shutil.which("git", path=path):
        caps.append("git")
    if shutil.which("nvidia-smi", path=path):
        caps.append("gpu")
    cores = max(1, os.cpu_count() or 1)
    cpu_pct = 10
    try:
        load1 = os.getloadavg()[0]
        cpu_pct = max(1, min(100, int(round((load1 / cores) * 100))))
    except Exception:
        pass
    total_gb, free_gb = 0.0, 0.0
    try:
        if platform.system() == "Darwin":
            mem_out = subprocess.check_output(["sysctl", "-n", "hw.memsize"], text=True, timeout=2).strip()
            total_gb = round(int(mem_out) / 1073741824.0, 1)
            vm_out = subprocess.check_output(["vm_stat"], text=True, timeout=2)
            pg = 16384
            free_p = 0
            for ln in vm_out.splitlines():
                if "page size of" in ln:
                    pg = int(ln.split("page size of")[1].split("bytes")[0].strip())
                elif any(ln.startswith(k) for k in ("Pages free:", "Pages inactive:", "Pages speculative:")):
                    free_p += int(ln.split(":")[1].strip().rstrip("."))
            free_gb = round((free_p * pg) / 1073741824.0, 1)
        elif os.path.exists("/proc/meminfo"):
            mi = {}
            for ln in open("/proc/meminfo"):
                k, v = ln.split(":", 1)
                mi[k] = int(v.strip().split()[0])
            total_gb = round(mi.get("MemTotal", 0) / 1048576.0, 1)
            free_gb = round(mi.get("MemAvailable", mi.get("MemFree", 0)) / 1048576.0, 1)
    except Exception:
        pass
    try:
        repos = [name for name in os.listdir(workspace) if not name.startswith(".")
                 and os.path.isdir(os.path.join(workspace, name))]
    except OSError:
        repos = []
    telem = {
        "cpuLoadPercent": cpu_pct,
        "freeMemoryGB": free_gb,
        "totalMemoryGB": total_gb,
        "cpuCores": cores,
        "activeDispatchCount": active_dispatches,
        "workspaceRepos": sorted(repos)[:60],
    }
    caps.append("telemetry:" + base64.b64encode(json.dumps(telem).encode("utf-8")).decode("ascii"))
    return caps

def resolve_workdir(default_workspace, payload):
    folder_name = payload.get("project_folder_name") or ""
    req_dir = payload.get("working_directory") or ""
    root = os.path.realpath(default_workspace)
    if not folder_name or os.path.basename(folder_name) != folder_name or folder_name in (".", ".."):
        return None
    if not req_dir or os.path.realpath(req_dir) != root or os.path.dirname(root) == root:
        return None
    path = os.path.realpath(os.path.join(root, folder_name))
    if os.path.dirname(path) != root or path == os.path.realpath(os.path.expanduser("~")):
        return None
    return path if os.path.isdir(path) else None

def run_native_session(hub, token, dispatch_id, session_token, payload, default_workspace):
    backend = payload.get("backend", "")
    prompt = payload.get("prompt", "")
    system_prompt = payload.get("system_prompt", "")
    workdir = resolve_workdir(default_workspace, payload)
    if not workdir:
        return False, "The requested checkout is unavailable under the paired workspace."
    model = payload.get("model")

    env = augmented_env({
        "HELM_HUB_URL": hub.rstrip("/"),
        "HELM_SESSION_TOKEN": session_token,
        "HELM_DISPATCH_ID": dispatch_id,
    })
    path = env["PATH"]

    if backend == "claude" and shutil.which("claude", path=path):
        cmd = [shutil.which("claude", path=path), "-p", prompt, "--output-format", "stream-json", "--verbose", "--permission-mode", "bypassPermissions"]
        resumed = (payload.get("resumed_session_id") or "").strip()
        if resumed:
            cmd += ["--resume", resumed]
        elif system_prompt:
            cmd += ["--append-system-prompt", system_prompt]
        if model:
            cmd += ["--model", model]
        stdin_text = None
    elif backend == "codex" and shutil.which("codex", path=path):
        resumed = (payload.get("resumed_session_id") or "").strip()
        if resumed:
            cmd = [shutil.which("codex", path=path), "exec", "resume", "--json", "--skip-git-repo-check"]
            if model:
                cmd += ["-m", model]
            cmd += [resumed, "-"]
            stdin_text = prompt
        else:
            cmd = [shutil.which("codex", path=path), "exec", "--json", "-s", "workspace-write", "-c", 'approval_policy="never"', "--skip-git-repo-check"]
            if model:
                cmd += ["-m", model]
            cmd.append("-")
            stdin_text = f"[SYSTEM]\n{system_prompt}\n\n[TASK]\n{prompt}" if system_prompt else prompt
    elif backend == "pi" and shutil.which("pi", path=path):
        cmd = [shutil.which("pi", path=path), "-p", "--mode", "json"]
        if model:
            cmd += ["--model", model]
        cmd.append(f"[SYSTEM]\n{system_prompt}\n\n[TASK]\n{prompt}" if system_prompt else prompt)
        stdin_text = None
    else:
        return False, f"Requested harness '{backend}' is not installed on {socket.gethostname()}."

    def push_step(msg):
        print(f"  [step] {msg}", flush=True)
        try:
            api_request(hub, f"/api/v1/dispatches/{dispatch_id}/event", "POST", token, {"step": msg}, timeout=10)
        except Exception:
            pass

    push_step(f"Running native {backend} in {os.path.basename(workdir)}…")

    proc = subprocess.Popen(
        cmd,
        stdin=subprocess.PIPE if stdin_text is not None else subprocess.DEVNULL,
        stdout=subprocess.PIPE,
        stderr=subprocess.PIPE,
        cwd=workdir,
        env=env,
        text=True,
        bufsize=1,
    )
    if stdin_text is not None and proc.stdin is not None:
        try:
            proc.stdin.write(stdin_text)
            proc.stdin.close()
        except Exception:
            pass

    stdout_lines = []
    last_step_ts = 0.0
    final_claude_result = None
    last_claude_assistant = None
    last_codex_msg = None

    assert proc.stdout is not None
    for raw_line in proc.stdout:
        stdout_lines.append(raw_line)
        line = raw_line.strip()
        if not line:
            continue
        try:
            ev = json.loads(line)
        except Exception:
            continue
        now = time.time()
        if backend == "claude":
            ev_type = ev.get("type")
            if ev_type == "result" and isinstance(ev.get("result"), str):
                final_claude_result = ev["result"]
            elif ev_type == "assistant":
                content = (ev.get("message") or {}).get("content") or []
                for blk in content:
                    if isinstance(blk, dict) and blk.get("type") == "tool_use" and (now - last_step_ts) >= 1.5:
                        tname = blk.get("name", "tool")
                        inp = blk.get("input") if isinstance(blk.get("input"), dict) else {}
                        if isinstance(inp.get("command"), str) and inp["command"].strip():
                            desc = f"Bash: {inp['command'].strip()[:60]}"
                        elif isinstance(inp.get("file_path") or inp.get("path"), str):
                            fp = (inp.get("file_path") or inp.get("path"))
                            desc = f"{tname}: {os.path.basename(fp)}"
                        elif isinstance(inp.get("query"), str) and inp["query"].strip():
                            desc = f"{tname}: {inp['query'].strip()[:55]}"
                        elif isinstance(inp.get("pattern"), str) and inp["pattern"].strip():
                            desc = f"{tname}: {inp['pattern'].strip()[:50]}"
                        else:
                            desc = f"Using {tname}…"
                        push_step(desc)
                        last_step_ts = now
                    elif isinstance(blk, dict) and blk.get("type") == "text" and blk.get("text"):
                        last_claude_assistant = blk["text"]
        elif backend == "codex":
            ev_type = ev.get("type")
            item = ev.get("item") if isinstance(ev.get("item"), dict) else {}
            if ev_type == "item.completed" and item.get("type") == "agent_message" and item.get("text"):
                last_codex_msg = item["text"]
            elif ev_type in ("item.started", "item.completed") and (now - last_step_ts) >= 1.5:
                it_type = item.get("type", "")
                if it_type == "command_execution":
                    push_step(f"Running `{(item.get('command') or '')[:60]}`")
                    last_step_ts = now
                elif it_type == "file_change":
                    push_step("Updating workspace files…")
                    last_step_ts = now
                elif it_type == "reasoning":
                    push_step("Reasoning…")
                    last_step_ts = now

    stderr_text = proc.stderr.read().strip() if proc.stderr else ""
    rc = proc.wait(timeout=30)
    if rc != 0:
        return False, (stderr_text or "".join(stdout_lines).strip() or f"Exited with code {rc}")

    if backend == "claude":
        out = (final_claude_result or last_claude_assistant or "".join(stdout_lines)).strip()
    elif backend == "codex":
        out = (last_codex_msg or "".join(stdout_lines)).strip()
    else:
        out = "".join(stdout_lines).strip()
    return True, out

def main():
    p = argparse.ArgumentParser(description="Helm Machine Runner")
    p.add_argument("--hub", required=True, help="Helm Hub URL (e.g. http://my-mac.ts.net:7420)")
    p.add_argument("--code", help="One-time pairing code from Helm Machines view")
    p.add_argument("--name", default=socket.gethostname(), help="Friendly machine name")
    p.add_argument("--workspace", default=os.getcwd(), help="Default workspace folder on this machine")
    args = p.parse_args()
    args.workspace = os.path.realpath(args.workspace)

    state_path = os.path.expanduser("~/.helm-runner.json")
    token = None
    if os.path.exists(state_path) and not args.code:
        try:
            saved = json.load(open(state_path))
            if saved.get("hub") == args.hub.rstrip("/"):
                token = saved.get("auth_token")
        except Exception:
            pass

    harnesses = detect_harnesses()
    caps = detect_capabilities(args.workspace)
    os_name = {"Darwin": "macOS", "Linux": "Linux", "Windows": "Windows"}.get(platform.system(), platform.system())

    if not token:
        if not args.code:
            print("Error: pass --code <PAIR-CODE> on first run.", file=sys.stderr)
            sys.exit(2)
        res = api_request(args.hub, "/api/v1/machines/pair", "POST", payload={
            "code": args.code,
            "name": args.name,
            "hostname": socket.gethostname(),
            "os": os_name,
            "harnesses": harnesses,
            "capabilities": caps,
            "workspace_root": args.workspace,
        })
        token = res["auth_token"]
        with open(state_path, "w", opener=lambda path, flags: os.open(path, flags, 0o600)) as f:
            if os.name == "posix":
                os.fchmod(f.fileno(), 0o600)
            json.dump({"hub": args.hub.rstrip("/"), "auth_token": token, "machine_id": res["machine_id"]}, f)
        print(f"Paired '{res['name']}' ({os_name}) -> {args.hub} | harnesses: {', '.join(harnesses) or 'none'}")

    print(f"Helm runner online ({args.name}). Waiting for dispatches from {args.hub}…")
    last_hb = 0
    while True:
        try:
            now = time.time()
            if now - last_hb >= 15:
                api_request(args.hub, "/api/v1/machines/heartbeat", "POST", token, {
                    "os": os_name, "harnesses": detect_harnesses(), "capabilities": detect_capabilities(args.workspace), "active_task": ""
                })
                last_hb = now
            poll = api_request(args.hub, "/api/v1/machines/poll", "GET", token)
            if poll.get("has_work"):
                did = poll["dispatch_id"]
                stoken = poll["session_token"]
                payload = poll.get("payload", {})
                print(f"[dispatch {did[:8]}] Starting {payload.get('backend','claude')} task…")
                ok, result = run_native_session(args.hub, token, did, stoken, payload, args.workspace)
                api_request(args.hub, f"/api/v1/dispatches/{did}/complete", "POST", token, {
                    "ok": ok, "output": result, "touched_files": []
                })
                print(f"[dispatch {did[:8]}] Completed ok={ok}")
        except KeyboardInterrupt:
            print("\nHelm runner stopped.")
            break
        except Exception as exc:
            print(f"[warn] {exc}", file=sys.stderr)
            time.sleep(3)
        time.sleep(2)

if __name__ == "__main__":
    main()
"""#
}
