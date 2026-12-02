import Foundation

/// Same-software Node Client allowing another Mac running `Helm.app` or `helmctl node join`
/// to pair with a primary Helm Hub over Tailscale, run native CLI sessions locally, and stream results back.
public actor HelmNodeClient {
    public struct Config: Codable, Sendable, Equatable {
        public let hubURL: String
        public let machineID: String
        public let authToken: String
        public let machineName: String

        public init(hubURL: String, machineID: String, authToken: String, machineName: String) {
            self.hubURL = hubURL
            self.machineID = machineID
            self.authToken = authToken
            self.machineName = machineName
        }
    }

    private var config: Config?
    private var loopTask: Task<Void, Never>?
    public private(set) var isConnected: Bool = false
    public private(set) var lastStatusMessage: String = "Disconnected"

    public init() {}

    public func pair(
        hubURL: String,
        pairingCode: String,
        machineName: String = Host.current().localizedName ?? ProcessInfo.processInfo.hostName
    ) async throws -> Config {
        let cleanHub = hubURL.trimmingCharacters(in: .whitespacesAndNewlines).trimmingCharacters(in: CharacterSet(charactersIn: "/"))
        guard let url = URL(string: "\(cleanHub)/api/v1/machines/pair") else {
            throw ControlPlaneError.invalidInput("Invalid Hub URL '\(hubURL)'.")
        }
        let ts = await TailscaleDiscovery.discover()
        let harnesses = Self.detectLocalHarnesses()
        let telemetry = FleetScheduler.captureLocalTelemetry(activeDispatches: 0)
        let caps = telemetry.embedding(into: ["native", "macos", "git"])
        let body: [String: Any] = [
            "code": pairingCode.trimmingCharacters(in: .whitespacesAndNewlines),
            "name": machineName,
            "hostname": ts.selfDNSName ?? ProcessInfo.processInfo.hostName,
            "tailscale_ip": ts.selfIP ?? "",
            "os": "macOS",
            "harnesses": harnesses,
            "capabilities": caps,
            "workspace_root": NSHomeDirectory(),
        ]
        var req = URLRequest(url: url)
        req.httpMethod = "POST"
        req.setValue("application/json", forHTTPHeaderField: "Content-Type")
        req.httpBody = try JSONSerialization.data(withJSONObject: body)
        let (data, resp) = try await URLSession.shared.data(for: req)
        let status = (resp as? HTTPURLResponse)?.statusCode ?? 0
        guard status == 200,
              let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let machineID = obj["machine_id"] as? String,
              let token = obj["auth_token"] as? String else {
            let err = String(data: data, encoding: .utf8) ?? "HTTP \(status)"
            throw ControlPlaneError.invalidInput("Pairing failed: \(err)")
        }
        let cfg = Config(hubURL: cleanHub, machineID: machineID, authToken: token, machineName: machineName)
        self.config = cfg
        self.isConnected = true
        self.lastStatusMessage = "Connected to \(cleanHub)"
        return cfg
    }

    public func startLoop(with config: Config) {
        self.config = config
        self.isConnected = true
        self.lastStatusMessage = "Connected to \(config.hubURL)"
        loopTask?.cancel()
        loopTask = Task { [weak self] in
            await self?.runPollLoop(config: config)
        }
    }

    public func disconnect() {
        loopTask?.cancel()
        loopTask = nil
        isConnected = false
        lastStatusMessage = "Disconnected"
    }

    private func runPollLoop(config: Config) async {
        var lastHeartbeat = Date.distantPast
        while !Task.isCancelled {
            if Date().timeIntervalSince(lastHeartbeat) >= 15 {
                await sendHeartbeat(config: config, activeTask: "")
                lastHeartbeat = Date()
            }
            if let poll = await pollOnce(config: config),
               (poll["has_work"] as? Bool) == true,
               let dispatchID = poll["dispatch_id"] as? String,
               let sessionToken = poll["session_token"] as? String,
               let payload = poll["payload"] as? [String: Any] {
                let backendRaw = (payload["backend"] as? String) ?? "claude"
                let backend = LLMBackendKind.parse(backendRaw) ?? .claudeCLI
                let prompt = (payload["prompt"] as? String) ?? ""
                let systemPrompt = (payload["system_prompt"] as? String) ?? ""
                let model = payload["model"] as? String
                let folderName = (payload["project_folder_name"] as? String) ?? ""
                let workPath = (payload["working_directory"] as? String) ?? ""
                let codeCandidate = folderName.isEmpty ? "" : "\(NSHomeDirectory())/Code/\(folderName)"
                let joinedWork = (!workPath.isEmpty && !folderName.isEmpty) ? (workPath as NSString).appendingPathComponent(folderName) : ""
                let workURL: URL
                if !joinedWork.isEmpty, FileManager.default.fileExists(atPath: joinedWork) {
                    workURL = URL(fileURLWithPath: joinedWork)
                } else if !workPath.isEmpty, FileManager.default.fileExists(atPath: workPath) {
                    workURL = URL(fileURLWithPath: workPath)
                } else if !codeCandidate.isEmpty, FileManager.default.fileExists(atPath: codeCandidate) {
                    workURL = URL(fileURLWithPath: codeCandidate)
                } else {
                    workURL = URL(fileURLWithPath: NSHomeDirectory())
                }

                await sendHeartbeat(config: config, activeTask: String(prompt.prefix(60)))
                do {
                    let result = try await NativeHarnessRunner.run(
                        backend: backend,
                        model: model,
                        prompt: prompt,
                        systemPrompt: systemPrompt,
                        workingDirectory: workURL,
                        resumedSessionID: payload["resumed_session_id"] as? String,
                        agentID: UUID(uuidString: (poll["agent_id"] as? String) ?? "") ?? UUID(),
                        extraEnv: [
                            "HELM_HUB_URL": config.hubURL,
                            "HELM_SESSION_TOKEN": sessionToken,
                            "HELM_DISPATCH_ID": dispatchID,
                        ],
                        timeoutSeconds: 600,
                        idleTimeoutSeconds: 300,
                        onLiveStep: { step in
                            Task { await self.sendEvent(config: config, dispatchID: dispatchID, step: step) }
                        }
                    )
                    await sendComplete(
                        config: config,
                        dispatchID: dispatchID,
                        ok: true,
                        output: result.text,
                        files: result.touchedFiles,
                        sessionID: result.nativeSessionID
                    )
                } catch {
                    await sendComplete(config: config, dispatchID: dispatchID, ok: false, output: error.localizedDescription, files: [], sessionID: nil)
                }
                await sendHeartbeat(config: config, activeTask: "")
            }
            try? await Task.sleep(for: .seconds(2))
        }
    }

    private func sendHeartbeat(config: Config, activeTask: String) async {
        guard let url = URL(string: "\(config.hubURL)/api/v1/machines/heartbeat") else { return }
        var req = URLRequest(url: url)
        req.httpMethod = "POST"
        req.setValue("Bearer \(config.authToken)", forHTTPHeaderField: "Authorization")
        req.setValue("application/json", forHTTPHeaderField: "Content-Type")
        let telemetry = FleetScheduler.captureLocalTelemetry(activeDispatches: activeTask.isEmpty ? 0 : 1)
        let caps = telemetry.embedding(into: ["native", "macos", "git"])
        let body: [String: Any] = [
            "os": "macOS",
            "harnesses": Self.detectLocalHarnesses(),
            "capabilities": caps,
            "active_task": activeTask,
        ]
        req.httpBody = try? JSONSerialization.data(withJSONObject: body)
        _ = try? await URLSession.shared.data(for: req)
    }

    private func pollOnce(config: Config) async -> [String: Any]? {
        guard let url = URL(string: "\(config.hubURL)/api/v1/machines/poll") else { return nil }
        var req = URLRequest(url: url)
        req.setValue("Bearer \(config.authToken)", forHTTPHeaderField: "Authorization")
        guard let (data, resp) = try? await URLSession.shared.data(for: req),
              (resp as? HTTPURLResponse)?.statusCode == 200 else {
            return nil
        }
        return try? JSONSerialization.jsonObject(with: data) as? [String: Any]
    }

    private func sendEvent(config: Config, dispatchID: String, step: String) async {
        guard let url = URL(string: "\(config.hubURL)/api/v1/dispatches/\(dispatchID)/event") else { return }
        var req = URLRequest(url: url)
        req.httpMethod = "POST"
        req.setValue("Bearer \(config.authToken)", forHTTPHeaderField: "Authorization")
        req.setValue("application/json", forHTTPHeaderField: "Content-Type")
        req.httpBody = try? JSONSerialization.data(withJSONObject: ["step": step])
        _ = try? await URLSession.shared.data(for: req)
    }

    private func sendComplete(config: Config, dispatchID: String, ok: Bool, output: String, files: [String], sessionID: String?) async {
        guard let url = URL(string: "\(config.hubURL)/api/v1/dispatches/\(dispatchID)/complete") else { return }
        var req = URLRequest(url: url)
        req.httpMethod = "POST"
        req.setValue("Bearer \(config.authToken)", forHTTPHeaderField: "Authorization")
        req.setValue("application/json", forHTTPHeaderField: "Content-Type")
        var payload: [String: Any] = [
            "ok": ok,
            "output": output,
            "touched_files": files,
        ]
        if let sessionID, !sessionID.isEmpty {
            payload["session_id"] = sessionID
        }
        req.httpBody = try? JSONSerialization.data(withJSONObject: payload)
        _ = try? await URLSession.shared.data(for: req)
    }

    public static func detectLocalHarnesses() -> [String] {
        var list: [String] = []
        if ClaudeCLIProvider.resolveExecutablePath() != "/usr/bin/env" { list.append("claude") }
        if CodexCLIProvider.resolveExecutablePath() != "/usr/bin/env" { list.append("codex") }
        if PiCLIProvider.resolveExecutablePath() != "/usr/bin/env" { list.append("pi") }
        if AgyCLIProvider.resolveExecutablePath() != "/usr/bin/env" { list.append("agy") }
        return list
    }
}
