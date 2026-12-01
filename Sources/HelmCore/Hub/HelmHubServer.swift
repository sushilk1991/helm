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

    public init(
        onDelegateTask: @escaping @Sendable (UUID, UUID, UUID?, String, String?) async throws -> String,
        onMailSent: @escaping @Sendable (AgentMailMessage) async -> Void,
        onAskHuman: @escaping @Sendable (UUID, UUID, String) async throws -> Void,
        onLiveDispatchEvent: @escaping @Sendable (UUID, String, String) async -> Void,
        onDispatchCompleted: @escaping @Sendable (UUID, Bool, String, [String]) async -> Void,
        onTriggerWebhookRoutine: @escaping @Sendable (UUID, String?) async throws -> String,
        onMachineStateChanged: @escaping @Sendable () async -> Void
    ) {
        self.onDelegateTask = onDelegateTask
        self.onMailSent = onMailSent
        self.onAskHuman = onAskHuman
        self.onLiveDispatchEvent = onLiveDispatchEvent
        self.onDispatchCompleted = onDispatchCompleted
        self.onTriggerWebhookRoutine = onTriggerWebhookRoutine
        self.onMachineStateChanged = onMachineStateChanged
    }
}

/// Lightweight, zero-dependency HTTP Hub running on Network.framework (`NWListener`).
/// Binds on localhost + Tailscale port (default 7420) so local agents, remote Tailscale machines,
/// and webhook bots all share one simple, authenticated control plane.
public actor HelmHubServer {
    public static let defaultPort: UInt16 = 7420

    private let database: HelmDatabase
    public let tokenRegistry: AgentSessionTokenRegistry
    private var delegate: HelmHubDelegate?
    private var listener: NWListener?
    public private(set) var port: UInt16 = defaultPort
    public private(set) var isRunning: Bool = false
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
        let params = NWParameters.tcp
        params.allowLocalEndpointReuse = true
        let nwPort = NWEndpoint.Port(rawValue: preferredPort) ?? .any
        let newListener = try NWListener(using: params, on: nwPort)

        newListener.stateUpdateHandler = { [weak self] state in
            Task { await self?.handleListenerState(state) }
        }
        newListener.newConnectionHandler = { [weak self] conn in
            Task { await self?.accept(conn) }
        }
        newListener.start(queue: queue)
        self.listener = newListener
        self.port = preferredPort
        self.isRunning = true
    }

    public func stop() {
        listener?.cancel()
        listener = nil
        isRunning = false
    }

    private func handleListenerState(_ state: NWListener.State) {
        switch state {
        case .ready:
            if let assigned = listener?.port?.rawValue, assigned > 0 {
                self.port = assigned
            }
            self.isRunning = true
        case .failed, .cancelled:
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
                    self.sendHTTPResponse(response, on: connection)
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

    private nonisolated func sendHTTPResponse(_ resp: HTTPResponse, on connection: NWConnection) {
        let header = """
        HTTP/1.1 \(resp.statusCode) \(resp.reason)\r
        Content-Type: \(resp.contentType)\r
        Content-Length: \(resp.body.count)\r
        Connection: close\r
        \r
        """
        var raw = Data(header.utf8)
        raw.append(resp.body)
        connection.send(content: raw, completion: .contentProcessed { _ in
            connection.cancel()
        })
    }

    // MARK: - Routing

    private func route(_ req: HTTPRequest) async -> HTTPResponse {
        let pathOnly = req.path.split(separator: "?", maxSplits: 1).first.map(String.init) ?? req.path

        if req.method == "GET", pathOnly == "/api/v1/health" {
            return .json(200, ["ok": true, "service": "helm-hub", "version": "0.5.0", "port": Int(port)])
        }

        if req.method == "GET", pathOnly == "/runner.py" {
            return HTTPResponse(
                statusCode: 200,
                reason: "OK",
                contentType: "text/x-python; charset=utf-8",
                body: Data(Self.embeddedCrossPlatformRunnerScript.utf8)
            )
        }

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

    private func handleMachinePair(_ req: HTTPRequest) async -> HTTPResponse {
        guard let body = req.jsonObject,
              let code = (body["code"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines),
              !code.isEmpty else {
            return .json(400, ["error": "Missing pairing 'code'."])
        }
        do {
            guard var machine = try await database.fetchMachineByPairingCode(code) else {
                return .json(401, ["error": "Invalid pairing code."])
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
            try await database.upsertMachine(machine)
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
        guard let token = req.bearerToken else { return nil }
        return try? await database.fetchMachineByToken(token)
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
        let step = (req.jsonObject?["step"] as? String) ?? "Working…"
        await delegate?.onLiveDispatchEvent(dispatchID, machine.name, step)
        return .json(200, ["ok": true])
    }

    private func handleDispatchComplete(_ req: HTTPRequest, dispatchID: UUID) async -> HTTPResponse {
        guard await authenticateMachine(req) != nil else {
            return .json(401, ["error": "Invalid machine token."])
        }
        let body = req.jsonObject ?? [:]
        let ok = (body["ok"] as? Bool) ?? true
        let output = (body["output"] as? String) ?? ""
        let files = (body["touched_files"] as? [String]) ?? []
        let accepted = (try? await database.completeDispatchFenced(
            dispatchID: dispatchID,
            status: ok ? .completed : .failed
        )) ?? false
        guard accepted else {
            return .json(409, ["ok": false, "fenced": true, "error": "Stale dispatch_id rejected."])
        }
        await delegate?.onDispatchCompleted(dispatchID, ok, output, files)
        return .json(200, ["ok": true, "accepted": true])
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

    private struct HTTPRequest: Sendable {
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

    private struct HTTPResponse: Sendable {
        let statusCode: Int
        let reason: String
        let contentType: String
        let body: Data

        static func json(_ code: Int, _ obj: [String: Any]) -> HTTPResponse {
            let data = (try? JSONSerialization.data(withJSONObject: obj, options: [.sortedKeys])) ?? Data("{}".utf8)
            let reason: String
            switch code {
            case 200: reason = "OK"
            case 400: reason = "Bad Request"
            case 401: reason = "Unauthorized"
            case 404: reason = "Not Found"
            case 409: reason = "Conflict"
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
        let contentLength = Int(headers["content-length"] ?? "0") ?? 0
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
import argparse, json, os, platform, shutil, socket, subprocess, sys, time, urllib.request, urllib.error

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

def detect_harnesses():
    found = []
    for name in ("claude", "codex", "pi", "agy"):
        if shutil.which(name):
            found.append(name)
    return found

def detect_capabilities():
    caps = ["native"]
    if shutil.which("docker"):
        caps.append("docker")
    if shutil.which("git"):
        caps.append("git")
    if shutil.which("nvidia-smi"):
        caps.append("gpu")
    return caps

def run_native_session(hub, token, dispatch_id, session_token, payload):
    backend = payload.get("backend", "claude")
    prompt = payload.get("prompt", "")
    system_prompt = payload.get("system_prompt", "")
    workdir = payload.get("working_directory") or os.getcwd()
    if not os.path.isdir(workdir):
        workdir = os.getcwd()
    model = payload.get("model")

    env = dict(os.environ)
    env.pop("HELM_LLM_API_KEY", None)
    env["HELM_HUB_URL"] = hub.rstrip("/")
    env["HELM_SESSION_TOKEN"] = session_token
    env["HELM_DISPATCH_ID"] = dispatch_id

    if backend == "claude" and shutil.which("claude"):
        cmd = ["claude", "-p", prompt, "--output-format", "json", "--permission-mode", "acceptEdits"]
        if system_prompt:
            cmd += ["--append-system-prompt", system_prompt]
        if model:
            cmd += ["--model", model]
        stdin_text = None
    elif backend == "codex" and shutil.which("codex"):
        cmd = ["codex", "exec", "-", "--json", "--full-auto", "--skip-git-repo-check"]
        if model:
            cmd += ["-m", model]
        stdin_text = f"[SYSTEM]\n{system_prompt}\n\n[TASK]\n{prompt}" if system_prompt else prompt
    elif backend == "pi" and shutil.which("pi"):
        cmd = ["pi", "-p", "--mode", "json"]
        if model:
            cmd += ["--model", model]
        cmd.append(f"[SYSTEM]\n{system_prompt}\n\n[TASK]\n{prompt}" if system_prompt else prompt)
        stdin_text = None
    else:
        return False, f"Requested harness '{backend}' is not installed on {socket.gethostname()}."

    try:
        api_request(hub, f"/api/v1/dispatches/{dispatch_id}/event", "POST", token,
                    {"step": f"Running native {backend} in {os.path.basename(workdir)}…"})
    except Exception:
        pass

    proc = subprocess.run(cmd, input=stdin_text, cwd=workdir, env=env,
                          capture_output=True, text=True, timeout=900)
    if proc.returncode != 0:
        return False, (proc.stderr or proc.stdout or f"Exited with code {proc.returncode}").strip()

    out = proc.stdout.strip()
    if backend == "claude":
        try:
            obj = json.loads(out)
            out = obj.get("result") or out
        except Exception:
            pass
    elif backend == "codex":
        last_msg = None
        for line in out.splitlines():
            try:
                ev = json.loads(line)
                if ev.get("type") == "item.completed" and ev.get("item", {}).get("type") == "agent_message":
                    last_msg = ev["item"].get("text")
            except Exception:
                pass
        if last_msg:
            out = last_msg
    return True, out

def main():
    p = argparse.ArgumentParser(description="Helm Machine Runner")
    p.add_argument("--hub", required=True, help="Helm Hub URL (e.g. http://my-mac.ts.net:7420)")
    p.add_argument("--code", help="One-time pairing code from Helm Machines view")
    p.add_argument("--name", default=socket.gethostname(), help="Friendly machine name")
    p.add_argument("--workspace", default=os.getcwd(), help="Default workspace folder on this machine")
    args = p.parse_args()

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
    caps = detect_capabilities()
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
        with open(state_path, "w") as f:
            json.dump({"hub": args.hub.rstrip("/"), "auth_token": token, "machine_id": res["machine_id"]}, f)
        print(f"Paired '{res['name']}' ({os_name}) -> {args.hub} | harnesses: {', '.join(harnesses) or 'none'}")

    print(f"Helm runner online ({args.name}). Waiting for dispatches from {args.hub}…")
    last_hb = 0
    while True:
        try:
            now = time.time()
            if now - last_hb >= 15:
                api_request(args.hub, "/api/v1/machines/heartbeat", "POST", token, {
                    "os": os_name, "harnesses": detect_harnesses(), "capabilities": detect_capabilities(), "active_task": ""
                })
                last_hb = now
            poll = api_request(args.hub, "/api/v1/machines/poll", "GET", token)
            if poll.get("has_work"):
                did = poll["dispatch_id"]
                stoken = poll["session_token"]
                payload = poll.get("payload", {})
                print(f"[dispatch {did[:8]}] Starting {payload.get('backend','claude')} task…")
                ok, result = run_native_session(args.hub, token, did, stoken, payload)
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
