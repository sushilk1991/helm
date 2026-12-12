import Foundation

/// Multi-client Control Plane client allowing any Mac running `Helm.app` to connect
/// to a primary Helm Hub over Tailscale, mirror the exact single view in real time,
/// dispatch/reroute tasks, and persist connection credentials cleanly.
public enum RemoteHubClient {

    public static var clientConfigURL: URL {
        URL(fileURLWithPath: NSHomeDirectory()).appendingPathComponent(".helm-client.json")
    }

    public static var legacyRunnerConfigURL: URL {
        URL(fileURLWithPath: NSHomeDirectory()).appendingPathComponent(".helm-runner.json")
    }

    public static func saveConfig(_ config: HelmNodeClient.Config, to destination: URL = clientConfigURL) throws {
        let temp = destination.deletingLastPathComponent().appendingPathComponent(".helm-\(UUID()).tmp")
        let data = try JSONEncoder().encode(config)
        guard FileManager.default.createFile(atPath: temp.path, contents: data, attributes: [.posixPermissions: 0o600]) else {
            throw ControlPlaneError.invalidInput("Could not save this pairing.")
        }
        defer { try? FileManager.default.removeItem(at: temp) }
        guard rename(temp.path, destination.path) == 0 else {
            throw ControlPlaneError.invalidInput("Could not replace the saved pairing.")
        }
    }

    public static func clearSavedConfig() {
        try? FileManager.default.removeItem(at: clientConfigURL)
    }

    /// Loads saved Hub connection from `~/.helm-client.json`, or seamlessly imports an existing
    /// `~/.helm-runner.json` pairing so a second Mac syncs on launch with zero re-pairing.
    public static func loadSavedConfig(from file: URL? = nil) -> HelmNodeClient.Config? {
        if let data = try? Data(contentsOf: file ?? clientConfigURL),
           let cfg = try? JSONDecoder().decode(HelmNodeClient.Config.self, from: data),
           !cfg.hubURL.isEmpty, !cfg.authToken.isEmpty {
            return cfg
        }
        if file == nil, let data = try? Data(contentsOf: legacyRunnerConfigURL),
           let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
           let hub = obj["hub"] as? String,
           let token = obj["auth_token"] as? String,
           let mid = obj["machine_id"] as? String,
           !hub.isEmpty, !token.isEmpty {
            let name = Host.current().localizedName ?? ProcessInfo.processInfo.hostName
            let migrated = HelmNodeClient.Config(hubURL: hub, machineID: mid, authToken: token, machineName: name)
            try? saveConfig(migrated)
            return migrated
        }
        return nil
    }

    public static func checkHubHealth(hubURL: String) async -> Bool {
        let clean = hubURL.trimmingCharacters(in: .whitespacesAndNewlines).trimmingCharacters(in: CharacterSet(charactersIn: "/"))
        guard let url = URL(string: "\(clean)/api/v1/health") else { return false }
        let cfg = URLSessionConfiguration.ephemeral
        cfg.timeoutIntervalForRequest = 2.0
        let session = URLSession(configuration: cfg)
        guard let (data, resp) = try? await session.data(from: url),
              (resp as? HTTPURLResponse)?.statusCode == 200,
              let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              (obj["service"] as? String) == "helm-hub" else {
            return false
        }
        return true
    }

    /// Retired. The Hub's `/api/v1/machines/join-tailnet` endpoint handed a bearer token to any
    /// unauthenticated caller, so it now answers 410. This throws without touching the network;
    /// pair with a code via `HelmNodeClient.pair(hubURL:pairingCode:machineName:)` instead.
    public static func quickJoinTailnet(
        hubURL: String,
        machineName: String = Host.current().localizedName ?? ProcessInfo.processInfo.hostName
    ) async throws -> HelmNodeClient.Config {
        throw ControlPlaneError.invalidInput(
            "Quick join was retired for security. Enter the pairing code shown in the Hub's Machines view."
        )
    }

    public static func fetchSnapshot(hubURL: String, authToken: String?) async throws -> RemoteFleetSnapshot {
        let clean = hubURL.trimmingCharacters(in: .whitespacesAndNewlines).trimmingCharacters(in: CharacterSet(charactersIn: "/"))
        guard let url = URL(string: "\(clean)/api/v1/client/snapshot") else {
            throw ControlPlaneError.invalidInput("Invalid Hub URL.")
        }
        guard let authToken, !authToken.isEmpty else {
            throw ControlPlaneError.invalidInput("This Mac is not paired with the Hub. Pair with a pairing code first.")
        }
        var req = URLRequest(url: url)
        req.timeoutInterval = 5.0
        req.setValue("Bearer \(authToken)", forHTTPHeaderField: "Authorization")
        let (data, resp) = try await URLSession.shared.data(for: req)
        let status = (resp as? HTTPURLResponse)?.statusCode ?? 0
        if status == 401 {
            throw ControlPlaneError.invalidInput("The Hub rejected this Mac's pairing. Re-pair with a new pairing code.")
        }
        guard status == 200 else {
            throw ControlPlaneError.invalidInput("Snapshot failed (HTTP \(status)).")
        }
        return try HelmJSON.makeDecoder().decode(RemoteFleetSnapshot.self, from: data)
    }

    public static func sendChat(
        hubURL: String,
        authToken: String?,
        projectID: UUID,
        channel: ChatChannelKind,
        content: String,
        machineOverrideID: UUID?
    ) async throws {
        let clean = hubURL.trimmingCharacters(in: .whitespacesAndNewlines).trimmingCharacters(in: CharacterSet(charactersIn: "/"))
        guard let url = URL(string: "\(clean)/api/v1/client/chat/send") else {
            throw ControlPlaneError.invalidInput("Invalid Hub URL.")
        }
        let channelRaw: String
        switch channel {
        case .crew: channelRaw = "crew"
        case .direct(let aid): channelRaw = "direct:\(aid.uuidString)"
        }
        var payload: [String: Any] = [
            "project_id": projectID.uuidString,
            "channel": channelRaw,
            "content": content,
        ]
        if let machineOverrideID {
            payload["machine_id"] = machineOverrideID.uuidString
        }
        try await postJSON(url: url, authToken: authToken, payload: payload)
    }

    public static func rerouteTask(
        hubURL: String,
        authToken: String?,
        projectID: UUID,
        taskID: UUID?,
        targetMachineID: UUID?,
        promptOverride: String?,
        channel: ChatChannelKind,
        agentID: UUID?
    ) async throws {
        let clean = hubURL.trimmingCharacters(in: .whitespacesAndNewlines).trimmingCharacters(in: CharacterSet(charactersIn: "/"))
        guard let url = URL(string: "\(clean)/api/v1/client/tasks/reroute") else {
            throw ControlPlaneError.invalidInput("Invalid Hub URL.")
        }
        let channelRaw: String
        switch channel {
        case .crew: channelRaw = "crew"
        case .direct(let aid): channelRaw = "direct:\(aid.uuidString)"
        }
        var payload: [String: Any] = [
            "project_id": projectID.uuidString,
            "channel": channelRaw,
        ]
        if let taskID { payload["task_id"] = taskID.uuidString }
        if let targetMachineID { payload["machine_id"] = targetMachineID.uuidString }
        if let promptOverride { payload["prompt"] = promptOverride }
        if let agentID { payload["agent_id"] = agentID.uuidString }
        try await postJSON(url: url, authToken: authToken, payload: payload)
    }

    public static func resolveException(
        hubURL: String,
        authToken: String?,
        exceptionID: UUID,
        resolution: ExceptionResolution
    ) async throws {
        let clean = hubURL.trimmingCharacters(in: .whitespacesAndNewlines).trimmingCharacters(in: CharacterSet(charactersIn: "/"))
        guard let url = URL(string: "\(clean)/api/v1/client/exceptions/\(exceptionID.uuidString)/resolve") else {
            throw ControlPlaneError.invalidInput("Invalid Hub URL.")
        }
        var payload: [String: Any] = [:]
        switch resolution {
        case .approve: payload["action"] = "approve"
        case .retry: payload["action"] = "retry"
        case .abort: payload["action"] = "abort"
        case .redirect(let instructions):
            payload["action"] = "redirect"
            payload["note"] = instructions
        }
        try await postJSON(url: url, authToken: authToken, payload: payload)
    }

    public static func setAgentMachine(
        hubURL: String,
        authToken: String?,
        agentID: UUID,
        machineID: UUID?
    ) async throws {
        let clean = hubURL.trimmingCharacters(in: .whitespacesAndNewlines).trimmingCharacters(in: CharacterSet(charactersIn: "/"))
        guard let url = URL(string: "\(clean)/api/v1/client/agents/\(agentID.uuidString)/machine") else {
            throw ControlPlaneError.invalidInput("Invalid Hub URL.")
        }
        var payload: [String: Any] = [:]
        if let machineID { payload["machine_id"] = machineID.uuidString }
        try await postJSON(url: url, authToken: authToken, payload: payload)
    }

    public static func cancelTask(hubURL: String, authToken: String?, taskID: UUID) async throws {
        let clean = hubURL.trimmingCharacters(in: .whitespacesAndNewlines).trimmingCharacters(in: CharacterSet(charactersIn: "/"))
        guard let url = URL(string: "\(clean)/api/v1/client/tasks/\(taskID.uuidString)/cancel") else {
            throw ControlPlaneError.invalidInput("Invalid Hub URL.")
        }
        try await postJSON(url: url, authToken: authToken, payload: [:])
    }

    public static func addMemoryNote(
        hubURL: String,
        authToken: String?,
        projectID: UUID,
        title: String,
        content: String,
        isRule: Bool
    ) async throws {
        let clean = hubURL.trimmingCharacters(in: .whitespacesAndNewlines).trimmingCharacters(in: CharacterSet(charactersIn: "/"))
        guard let url = URL(string: "\(clean)/api/v1/client/memory/add") else {
            throw ControlPlaneError.invalidInput("Invalid Hub URL.")
        }
        try await postJSON(url: url, authToken: authToken, payload: [
            "project_id": projectID.uuidString,
            "title": title,
            "content": content,
            "is_rule": isRule,
        ])
    }

    public static func saveRoutine(hubURL: String, authToken: String?, routine: ProjectRoutine) async throws -> ProjectRoutine {
        let clean = hubURL.trimmingCharacters(in: .whitespacesAndNewlines).trimmingCharacters(in: CharacterSet(charactersIn: "/"))
        guard let url = URL(string: "\(clean)/api/v1/client/routines/save") else {
            throw ControlPlaneError.invalidInput("Invalid Hub URL.")
        }
        var req = URLRequest(url: url)
        req.httpMethod = "POST"
        req.timeoutInterval = 15.0
        req.setValue("application/json", forHTTPHeaderField: "Content-Type")
        if let authToken, !authToken.isEmpty {
            req.setValue("Bearer \(authToken)", forHTTPHeaderField: "Authorization")
        }
        req.httpBody = try HelmJSON.makeEncoder().encode(routine)
        let (data, resp) = try await URLSession.shared.data(for: req)
        let status = (resp as? HTTPURLResponse)?.statusCode ?? 0
        guard (200..<300).contains(status) else {
            let msg = String(data: data, encoding: .utf8) ?? "HTTP \(status)"
            throw ControlPlaneError.invalidInput("Save automation failed: \(msg)")
        }
        return try HelmJSON.makeDecoder().decode(ProjectRoutine.self, from: data)
    }

    public static func deleteRoutine(hubURL: String, authToken: String?, routineID: UUID) async throws {
        let clean = hubURL.trimmingCharacters(in: .whitespacesAndNewlines).trimmingCharacters(in: CharacterSet(charactersIn: "/"))
        guard let url = URL(string: "\(clean)/api/v1/client/routines/\(routineID.uuidString)/delete") else {
            throw ControlPlaneError.invalidInput("Invalid Hub URL.")
        }
        try await postJSON(url: url, authToken: authToken, payload: [:])
    }

    public static func runRoutineNow(hubURL: String, authToken: String?, routineID: UUID) async throws -> RoutineRunRecord {
        let clean = hubURL.trimmingCharacters(in: .whitespacesAndNewlines).trimmingCharacters(in: CharacterSet(charactersIn: "/"))
        guard let url = URL(string: "\(clean)/api/v1/client/routines/\(routineID.uuidString)/run") else {
            throw ControlPlaneError.invalidInput("Invalid Hub URL.")
        }
        var req = URLRequest(url: url)
        req.httpMethod = "POST"
        req.timeoutInterval = 30.0
        req.setValue("application/json", forHTTPHeaderField: "Content-Type")
        if let authToken, !authToken.isEmpty {
            req.setValue("Bearer \(authToken)", forHTTPHeaderField: "Authorization")
        }
        req.httpBody = Data("{}".utf8)
        let (data, resp) = try await URLSession.shared.data(for: req)
        let status = (resp as? HTTPURLResponse)?.statusCode ?? 0
        guard (200..<300).contains(status) else {
            let msg = String(data: data, encoding: .utf8) ?? "HTTP \(status)"
            throw ControlPlaneError.invalidInput("Run automation failed: \(msg)")
        }
        return try HelmJSON.makeDecoder().decode(RoutineRunRecord.self, from: data)
    }

    private static func postJSON(url: URL, authToken: String?, payload: [String: Any]) async throws {
        var req = URLRequest(url: url)
        req.httpMethod = "POST"
        req.timeoutInterval = 15.0
        req.setValue("application/json", forHTTPHeaderField: "Content-Type")
        if let authToken, !authToken.isEmpty {
            req.setValue("Bearer \(authToken)", forHTTPHeaderField: "Authorization")
        }
        req.httpBody = try JSONSerialization.data(withJSONObject: payload)
        let (data, resp) = try await URLSession.shared.data(for: req)
        let status = (resp as? HTTPURLResponse)?.statusCode ?? 0
        guard (200..<300).contains(status) else {
            let msg = String(data: data, encoding: .utf8) ?? "HTTP \(status)"
            throw ControlPlaneError.invalidInput("Hub request failed: \(msg)")
        }
    }
}
