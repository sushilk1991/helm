import Foundation
import HelmCore

/// Handles scoped `helmctl agent <team|work|mail|delegate|ask-human>` orchestration calls
/// (authenticated via HELM_HUB_URL + HELM_SESSION_TOKEN) and `helmctl node join` for connecting Macs over Tailscale.
enum AgentAndNodeCLICommand {
    private static let scopedAgentSubcommands: Set<String> = [
        "team", "work", "mail", "delegate", "ask-human",
    ]

    static func handles(arguments: [String]) -> Bool {
        guard let first = arguments.first else { return false }
        if first == "node" { return true }
        if first == "agent", arguments.count >= 2, scopedAgentSubcommands.contains(arguments[1]) {
            return true
        }
        return false
    }

    static func run(
        arguments: [String],
        environment: [String: String] = ProcessInfo.processInfo.environment
    ) async -> CLIExecutionOutput {
        guard let first = arguments.first else {
            return CLIExecutionOutput(exitCode: 2, stdout: "", stderr: "{\"error\":\"Missing command\"}")
        }
        if first == "node" {
            return await handleNode(Array(arguments.dropFirst()))
        }
        if first == "agent" {
            return await handleScopedAgent(Array(arguments.dropFirst()), environment: environment)
        }
        return CLIExecutionOutput(exitCode: 2, stdout: "", stderr: "{\"error\":\"Unsupported command\"}")
    }

    // MARK: - `helmctl node join --hub <url> --code <CODE> [--name <Name>] [--config <file>]`

    private static func handleNode(_ args: [String]) async -> CLIExecutionOutput {
        guard let sub = args.first else {
            return CLIExecutionOutput(
                exitCode: 2,
                stdout: "",
                stderr: "Usage: helmctl node join --hub http://<tailscale-host>:7420 --code <PAIR-CODE> [--name <Name>] [--config <file>]"
            )
        }
        guard sub == "join" else {
            return CLIExecutionOutput(exitCode: 2, stdout: "", stderr: "Unknown node subcommand '\(sub)'. Expected 'join'.")
        }
        let flags = parseFlags(Array(args.dropFirst()))
        guard let hub = flags["hub"], !hub.isEmpty else {
            return CLIExecutionOutput(
                exitCode: 2,
                stdout: "",
                stderr: "Missing --hub. Usage: helmctl node join --hub <url> --code <PAIR-CODE>"
            )
        }
        let name = flags["name"] ?? Host.current().localizedName ?? ProcessInfo.processInfo.hostName
        let client = HelmNodeClient()
        do {
            let cfg: HelmNodeClient.Config
            let file = flags["config"].map { URL(fileURLWithPath: $0) }
            let pairingCode = try flags["code-file"].map { try String(contentsOfFile: $0, encoding: .utf8) } ?? flags["code"]
            if let code = pairingCode, !code.isEmpty {
                cfg = try await client.pair(hubURL: hub, pairingCode: code, machineName: name)
                try RemoteHubClient.saveConfig(cfg, to: file ?? RemoteHubClient.clientConfigURL)
            } else if let saved = RemoteHubClient.loadSavedConfig(from: file),
                      saved.hubURL == hub.trimmingCharacters(in: CharacterSet(charactersIn: "/")) {
                cfg = saved
            } else {
                return CLIExecutionOutput(exitCode: 2, stdout: "", stderr: "Pass --code to pair with this hub first.")
            }
            print("Paired '\(cfg.machineName)' with \(cfg.hubURL). Listening for dispatches (Ctrl+C to stop)…")
            await client.startLoop(with: cfg)
            while true {
                try await Task.sleep(for: .seconds(60))
            }
        } catch {
            return CLIExecutionOutput(exitCode: 1, stdout: "", stderr: "{\"error\":\"\(error.localizedDescription)\"}")
        }
    }

    // MARK: - `helmctl agent team | work | mail | delegate | ask-human`

    private static func handleScopedAgent(
        _ args: [String],
        environment: [String: String]
    ) async -> CLIExecutionOutput {
        guard let hub = environment["HELM_HUB_URL"]?.trimmingCharacters(in: .whitespacesAndNewlines),
              !hub.isEmpty,
              let token = environment["HELM_SESSION_TOKEN"]?.trimmingCharacters(in: .whitespacesAndNewlines),
              !token.isEmpty else {
            return CLIExecutionOutput(
                exitCode: 1,
                stdout: "",
                stderr: "{\"error\":\"HELM_HUB_URL and HELM_SESSION_TOKEN are required for scoped agent commands.\"}"
            )
        }
        guard let sub = args.first else {
            return CLIExecutionOutput(exitCode: 2, stdout: "", stderr: "{\"error\":\"Missing agent subcommand.\"}")
        }
        let rest = Array(args.dropFirst())
        switch sub {
        case "team":
            return await httpCall(hub: hub, path: "/api/v1/agent/team", method: "GET", token: token, body: nil)
        case "work":
            return await httpCall(hub: hub, path: "/api/v1/agent/work", method: "GET", token: token, body: nil)
        case "mail":
            guard let mailSub = rest.first else {
                return CLIExecutionOutput(exitCode: 2, stdout: "", stderr: "{\"error\":\"Usage: helmctl agent mail <send|inbox>\"}")
            }
            if mailSub == "inbox" {
                return await httpCall(hub: hub, path: "/api/v1/agent/mail/inbox", method: "GET", token: token, body: nil)
            }
            if mailSub == "send" {
                let flags = parseFlags(Array(rest.dropFirst()))
                guard let to = flags["to"], let msg = flags["message"] ?? flags["body"] else {
                    return CLIExecutionOutput(exitCode: 2, stdout: "", stderr: "{\"error\":\"Usage: helmctl agent mail send --to <Agent> --message <Text>\"}")
                }
                return await httpCall(hub: hub, path: "/api/v1/agent/mail/send", method: "POST", token: token, body: ["to": to, "message": msg])
            }
            return CLIExecutionOutput(exitCode: 2, stdout: "", stderr: "{\"error\":\"Unknown mail subcommand '\(mailSub)'\"}")

        case "delegate":
            let flags = parseFlags(rest)
            guard let to = flags["to"], let task = flags["task"] ?? flags["prompt"] else {
                return CLIExecutionOutput(exitCode: 2, stdout: "", stderr: "{\"error\":\"Usage: helmctl agent delegate --to <Agent> [--machine <Machine>] --task <Prompt>\"}")
            }
            var body: [String: Any] = ["to": to, "task": task]
            if let m = flags["machine"], !m.isEmpty { body["machine"] = m }
            return await httpCall(hub: hub, path: "/api/v1/agent/delegate", method: "POST", token: token, body: body, timeout: 600)

        case "ask-human":
            let flags = parseFlags(rest)
            guard let q = flags["question"] ?? flags["message"] else {
                return CLIExecutionOutput(exitCode: 2, stdout: "", stderr: "{\"error\":\"Usage: helmctl agent ask-human --question <Text>\"}")
            }
            return await httpCall(hub: hub, path: "/api/v1/agent/ask-human", method: "POST", token: token, body: ["question": q])

        default:
            return CLIExecutionOutput(exitCode: 2, stdout: "", stderr: "{\"error\":\"Unknown agent subcommand '\(sub)'\"}")
        }
    }

    private static func httpCall(
        hub: String,
        path: String,
        method: String,
        token: String,
        body: [String: Any]?,
        timeout: TimeInterval = 30
    ) async -> CLIExecutionOutput {
        let base = hub.trimmingCharacters(in: CharacterSet(charactersIn: "/"))
        guard let url = URL(string: base + path) else {
            return CLIExecutionOutput(exitCode: 1, stdout: "", stderr: "{\"error\":\"Invalid Hub URL\"}")
        }
        var req = URLRequest(url: url, timeoutInterval: timeout)
        req.httpMethod = method
        req.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
        if let body {
            req.setValue("application/json", forHTTPHeaderField: "Content-Type")
            req.httpBody = try? JSONSerialization.data(withJSONObject: body)
        }
        do {
            let (data, resp) = try await URLSession.shared.data(for: req)
            let code = (resp as? HTTPURLResponse)?.statusCode ?? 0
            let text = String(data: data, encoding: .utf8) ?? "{}"
            if (200..<300).contains(code) {
                return CLIExecutionOutput(exitCode: 0, stdout: text, stderr: "")
            }
            return CLIExecutionOutput(exitCode: 1, stdout: "", stderr: text)
        } catch {
            return CLIExecutionOutput(exitCode: 1, stdout: "", stderr: "{\"error\":\"\(error.localizedDescription)\"}")
        }
    }

    private static func parseFlags(_ args: [String]) -> [String: String] {
        var result: [String: String] = [:]
        var idx = 0
        while idx < args.count {
            let arg = args[idx]
            if arg.hasPrefix("--") {
                let stripped = String(arg.dropFirst(2))
                if let eq = stripped.firstIndex(of: "=") {
                    result[String(stripped[..<eq])] = String(stripped[stripped.index(after: eq)...])
                    idx += 1
                } else if idx + 1 < args.count {
                    result[stripped] = args[idx + 1]
                    idx += 2
                } else {
                    idx += 1
                }
            } else {
                idx += 1
            }
        }
        return result
    }
}
