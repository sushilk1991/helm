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
        let telemetry = Self.runnerTelemetry(activeDispatches: 0)
        let caps = telemetry.embedding(into: ["native", "macos", "git", GoalPatchJob.action, GoalPatchJob.subscriptionCapability])
        let body: [String: Any] = [
            "code": pairingCode.trimmingCharacters(in: .whitespacesAndNewlines),
            "name": machineName,
            "hostname": ts.selfDNSName ?? ProcessInfo.processInfo.hostName,
            "tailscale_ip": ts.selfIP ?? "",
            "os": "macOS",
            "harnesses": harnesses,
            "capabilities": caps,
            // Advertise the parent that actually holds project repos, so the
            // hub can send working_directory + folder name and this node can
            // resolve exactly one folder (never the home directory itself).
            "workspace_root": (NSHomeDirectory() as NSString).appendingPathComponent("Code"),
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
               let payload = poll["payload"] as? [String: Any] {
                if poll["action"] as? String == GoalPatchJob.action {
                    await sendHeartbeat(config: config, activeTask: "Writing isolated goal patch")
                    do {
                        guard let agent = (poll["agent_id"] as? String).flatMap(UUID.init(uuidString:)) else {
                            throw ControlPlaneError.invalidInput("Missing goal agent.")
                        }
                        let job = try JSONDecoder().decode(GoalPatchJob.self, from: JSONSerialization.data(withJSONObject: payload))
                        let result = try await writePatch(job, agent: agent, config: config, dispatchID: dispatchID)
                        let encoder = JSONEncoder()
                        encoder.outputFormatting = .withoutEscapingSlashes
                        let encoded = try encoder.encode(result)
                        await sendComplete(config: config, dispatchID: dispatchID, ok: true,
                            output: String(decoding: encoded, as: UTF8.self), files: [], sessionID: nil, retry: true)
                    } catch {
                        await sendComplete(config: config, dispatchID: dispatchID, ok: false,
                            output: String(error.localizedDescription.prefix(1000)), files: [], sessionID: nil, retry: true)
                    }
                    await sendHeartbeat(config: config, activeTask: "")
                    continue
                }
                guard let sessionToken = poll["session_token"] as? String else { continue }
                let backendRaw = (payload["backend"] as? String) ?? ""
                // Fail closed on an unparseable or not-installed provider:
                // never default to claude or substitute another harness.
                guard let backend = LLMBackendKind.parse(backendRaw),
                      FleetScheduler.isAdvertisedBackend(backend, in: Self.detectLocalHarnesses()) else {
                    await sendComplete(
                        config: config, dispatchID: dispatchID, ok: false,
                        output: "Requested harness '\(backendRaw)' is not available on this Mac; refusing to substitute another provider.",
                        files: [], sessionID: nil
                    )
                    continue
                }
                let prompt = (payload["prompt"] as? String) ?? ""
                let systemPrompt = (payload["system_prompt"] as? String) ?? ""
                let model = payload["model"] as? String
                let folderName = (payload["project_folder_name"] as? String) ?? ""
                let workPath = (payload["working_directory"] as? String) ?? ""
                // Resolve exactly <working_directory>/<folder>; there is no
                // parent-folder, ~/Code, or home-directory fallback.
                guard workPath == (NSHomeDirectory() as NSString).appendingPathComponent("Code"),
                      let workURL = Self.resolveRemoteWorkspace(
                    workingDirectory: workPath,
                    projectFolderName: folderName
                ) else {
                    await sendComplete(
                        config: config, dispatchID: dispatchID, ok: false,
                        output: "Workspace folder '\(folderName)' was not found under the advertised workspace root on this Mac; refusing to run in a fallback folder.",
                        files: [], sessionID: nil
                    )
                    continue
                }

                // Presence is independent of progress. A quiet worker should stay online without
                // overwriting its last useful step or extending the dispatch idle deadline.
                let activity = "Running " + backend.rawValue
                await sendHeartbeat(config: config, activeTask: activity)
                let heartbeat = Task {
                    while !Task.isCancelled {
                        do { try await Task.sleep(for: .seconds(15)) } catch { return }
                        await self.sendHeartbeat(config: config, activeTask: activity)
                    }
                }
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
                        timeoutSeconds: 1800,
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
                heartbeat.cancel()
                await sendHeartbeat(config: config, activeTask: "")
            }
            try? await Task.sleep(for: .seconds(2))
        }
    }

    private func writePatch(_ job: GoalPatchJob, agent: UUID, config: Config,
                            dispatchID: String) async throws -> GoalPatchJob.Result {
        try await withThrowingTaskGroup(of: GoalPatchJob.Result.self) { group in
            group.addTask { try await job.write(agentID: agent) }
            group.addTask {
                while true {
                    try await Task.sleep(for: .seconds(12))
                    let status = await self.sendEvent(config: config, dispatchID: dispatchID, step: "Writing goal patch")
                    if [401, 403, 404, 409].contains(status) {
                        throw ControlPlaneError.invalidInput("Hub withdrew the patch request.")
                    }
                }
            }
            defer { group.cancelAll() }
            guard let result = try await group.next() else { throw CancellationError() }
            return result
        }
    }

    private func sendHeartbeat(config: Config, activeTask: String) async {
        guard let url = URL(string: "\(config.hubURL)/api/v1/machines/heartbeat") else { return }
        var req = URLRequest(url: url)
        req.httpMethod = "POST"
        req.setValue("Bearer \(config.authToken)", forHTTPHeaderField: "Authorization")
        req.setValue("application/json", forHTTPHeaderField: "Content-Type")
        let telemetry = Self.runnerTelemetry(activeDispatches: activeTask.isEmpty ? 0 : 1)
        let caps = telemetry.embedding(into: ["native", "macos", "git", GoalPatchJob.action, GoalPatchJob.subscriptionCapability])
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

    @discardableResult
    private func sendEvent(config: Config, dispatchID: String, step: String) async -> Int {
        guard let url = URL(string: "\(config.hubURL)/api/v1/dispatches/\(dispatchID)/event") else { return 0 }
        var req = URLRequest(url: url)
        req.httpMethod = "POST"
        req.setValue("Bearer \(config.authToken)", forHTTPHeaderField: "Authorization")
        req.setValue("application/json", forHTTPHeaderField: "Content-Type")
        req.httpBody = try? JSONSerialization.data(withJSONObject: ["step": step])
        req.timeoutInterval = 10
        let response = try? await URLSession.shared.data(for: req)
        return (response?.1 as? HTTPURLResponse)?.statusCode ?? 0
    }

    private func sendComplete(config: Config, dispatchID: String, ok: Bool, output: String, files: [String],
                              sessionID: String?, retry: Bool = true) async {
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
        req.httpBody = try? JSONSerialization.data(withJSONObject: payload, options: [.withoutEscapingSlashes])
        if retry { req.timeoutInterval = 8 }
        for attempt in 0..<(retry ? 4 : 1) {
            if attempt > 0 { try? await Task.sleep(for: .seconds(1 << (attempt - 1))) }
            guard !Task.isCancelled else { return }
            let response = try? await URLSession.shared.data(for: req)
            let status = (response?.1 as? HTTPURLResponse)?.statusCode ?? 0
            if status == 200 || status == 409 { return }
            if [400, 401, 403, 404].contains(status) { break }
        }
        lastStatusMessage = "Could not deliver dispatch result to hub."
    }

    /// Resolve exactly `<workingDirectory>/<projectFolderName>` on this Mac.
    /// Returns nil — the caller must refuse to run — when the root is implicit
    /// (empty, relative, "~", "/"), the folder name is not a single path
    /// component, the candidate is the home directory itself, or the exact
    /// folder does not exist as a directory. There is deliberately no
    /// fallback to the parent root, `~/Code`, or the home directory.
    public static func resolveRemoteWorkspace(
        workingDirectory: String,
        projectFolderName: String,
        homeDirectory: String = NSHomeDirectory()
    ) -> URL? {
        let root = workingDirectory.trimmingCharacters(in: .whitespacesAndNewlines)
        let folder = projectFolderName.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !root.isEmpty, root.hasPrefix("/"), root != "/",
              !folder.isEmpty, folder != ".", folder != "..",
              !folder.contains("/"), !folder.contains("\\") else { return nil }
        let candidate = (root as NSString).appendingPathComponent(folder)
        let standardizedCandidate = (candidate as NSString).standardizingPath
        let standardizedHome = (homeDirectory as NSString).standardizingPath
        guard standardizedCandidate != standardizedHome,
              (candidate as NSString).lastPathComponent == folder else { return nil }
        var isDirectory: ObjCBool = false
        guard FileManager.default.fileExists(atPath: candidate, isDirectory: &isDirectory),
              isDirectory.boolValue else { return nil }
        let parent = URL(fileURLWithPath: root, isDirectory: true).resolvingSymlinksInPath()
        let resolved = URL(fileURLWithPath: candidate, isDirectory: true).resolvingSymlinksInPath()
        guard resolved.deletingLastPathComponent().path == parent.path,
              resolved.lastPathComponent == folder,
              resolved.path != URL(fileURLWithPath: homeDirectory).resolvingSymlinksInPath().path else { return nil }
        return resolved
    }

    private static func runnerTelemetry(activeDispatches: Int) -> MachineTelemetry {
        var telemetry = FleetScheduler.captureLocalTelemetry(activeDispatches: activeDispatches)
        let root = (NSHomeDirectory() as NSString).appendingPathComponent("Code")
        telemetry.workspaceRepos = telemetry.workspaceRepos.filter {
            resolveRemoteWorkspace(workingDirectory: root, projectFolderName: $0) != nil
        }
        return telemetry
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
