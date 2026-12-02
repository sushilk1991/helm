import Foundation
import os

public struct NativeHarnessResult: Sendable, Equatable {
    public let text: String
    public let nativeSessionID: String?
    public let usage: LLMUsage?
    public let touchedFiles: [String]
    public let latencyMs: Double

    public init(
        text: String,
        nativeSessionID: String? = nil,
        usage: LLMUsage? = nil,
        touchedFiles: [String] = [],
        latencyMs: Double = 0
    ) {
        self.text = text
        self.nativeSessionID = nativeSessionID
        self.usage = usage
        self.touchedFiles = touchedFiles
        self.latencyMs = latencyMs
    }
}

/// Runs native CLI agent harnesses (Claude Code, Codex, Pi, Agy) with their OWN native tool loops,
/// persistent session IDs (`--resume` / `codex exec resume` / `--session`), live chunk streaming,
/// and real stream-idle timeout supervision.
public enum NativeHarnessRunner {

    public static func supportsNativeHarness(_ backend: LLMBackendKind) -> Bool {
        switch backend {
        case .claudeCLI, .codexCLI, .piCLI, .agyCLI:
            return true
        case .mock, .directHTTP, .foundationModels:
            return false
        }
    }

    /// Builds the compact Helm Orchestrator Skill appended to every native session's system prompt
    /// so agents know their team, machines, and exact scoped `helmctl agent` commands.
    public static func buildOrchestratorSkillPrompt(
        project: Project,
        agent: AgentProfile,
        teammates: [AgentProfile],
        machines: [MachineNode],
        hasHub: Bool
    ) -> String {
        let roster = teammates.map { a in
            let tag = a.id == agent.id ? " (you)" : ""
            return "- \(a.name)\(tag) [\(a.role.rawValue), \(a.backend.rawValue)]: \(a.goal)"
        }.joined(separator: "\n")

        let machineLines = machines.map { m in
            let harnesses = m.harnesses.isEmpty ? "native" : m.harnesses.joined(separator: ", ")
            let load = m.compactLoadSummary
            let repoName = project.workspaceRoot.lastPathComponent.lowercased()
            let hasRepo = m.role == .local || (m.telemetry?.workspaceRepos.contains(where: { $0.lowercased() == repoName }) ?? false)
            let repoTag = hasRepo ? ", repo ready" : ""
            return "- \(m.name) (\(m.osName), \(m.status.rawValue), \(load), harnesses: \(harnesses)\(repoTag))"
        }.joined(separator: "\n")

        let leadDirective: String
        if agent.role == .orchestrator {
            leadDirective = """
            You are the Lead Orchestrator for '\(project.name)'.
            Coordinate the team actively: check what teammates already worked on, delegate specialist or parallel work to teammates (omit `--machine` to let Helm's Smart Compute Scheduler auto-pick the best idle machine across the fleet, or pass `--machine` to target a specific machine), synthesize clear reports, and only escalate genuine blockers to the human.
            """
        } else {
            leadDirective = """
            You are '\(agent.name)' (\(agent.role.rawValue)) on the '\(project.name)' team.
            Execute your mission thoroughly using your native tools, stay aware of teammate updates in the Work Ledger, and coordinate with teammates via mailbox when you need input or handoff.
            """
        }

        let cliBlock: String
        if hasHub {
            cliBlock = """
            [Helm Orchestrator Commands — pre-authenticated via HELM_HUB_URL & HELM_SESSION_TOKEN]
            - See team & online machines: `helmctl agent team`
            - Read what teammates worked on: `helmctl agent work`
            - Message a teammate (persistent mailbox): `helmctl agent mail send --to "<AgentName>" --message "<msg>"`
            - Check your inbox: `helmctl agent mail inbox`
            - Delegate a task (local or remote Tailscale machine): `helmctl agent delegate --to "<AgentName>" [--machine "<MachineName>"] --task "<instructions>"`
            - Ask the human for a decision (pauses cleanly in Needs Review): `helmctl agent ask-human --question "<question>"`
            """
        } else {
            cliBlock = ""
        }

        return """
        \(agent.systemPrompt)

        [Helm Team Context]
        \(leadDirective)
        Project: \(project.name)
        Workspace: \(project.workspaceRoot.path)
        Team Roster:
        \(roster)
        Available Machines:
        \(machineLines.isEmpty ? "- This Mac (local, online)" : machineLines)

        \(cliBlock)
        """.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    public static func run(
        backend: LLMBackendKind,
        model: String?,
        prompt: String,
        systemPrompt: String,
        workingDirectory: URL,
        resumedSessionID: String?,
        agentID: UUID,
        extraEnv: [String: String],
        timeoutSeconds: TimeInterval,
        idleTimeoutSeconds: TimeInterval? = nil,
        onLiveStep: (@Sendable (String) -> Void)? = nil
    ) async throws -> NativeHarnessResult {
        switch backend {
        case .claudeCLI:
            return try await runClaudeNative(
                model: model,
                prompt: prompt,
                systemPrompt: systemPrompt,
                workingDirectory: workingDirectory,
                resumedSessionID: resumedSessionID,
                extraEnv: extraEnv,
                timeoutSeconds: timeoutSeconds,
                idleTimeoutSeconds: idleTimeoutSeconds,
                onLiveStep: onLiveStep
            )
        case .codexCLI:
            return try await runCodexNative(
                model: model,
                prompt: prompt,
                systemPrompt: systemPrompt,
                workingDirectory: workingDirectory,
                resumedSessionID: resumedSessionID,
                extraEnv: extraEnv,
                timeoutSeconds: timeoutSeconds,
                idleTimeoutSeconds: idleTimeoutSeconds,
                onLiveStep: onLiveStep
            )
        case .piCLI:
            return try await runPiNative(
                model: model,
                prompt: prompt,
                systemPrompt: systemPrompt,
                workingDirectory: workingDirectory,
                agentID: agentID,
                extraEnv: extraEnv,
                timeoutSeconds: timeoutSeconds,
                idleTimeoutSeconds: idleTimeoutSeconds,
                onLiveStep: onLiveStep
            )
        case .agyCLI:
            return try await runAgyNative(
                model: model,
                prompt: prompt,
                systemPrompt: systemPrompt,
                workingDirectory: workingDirectory,
                extraEnv: extraEnv,
                timeoutSeconds: timeoutSeconds,
                idleTimeoutSeconds: idleTimeoutSeconds,
                onLiveStep: onLiveStep
            )
        default:
            throw LLMProviderError.modelUnavailable("Backend '\(backend.rawValue)' does not use native CLI harness mode.")
        }
    }

    // MARK: - Claude Code Native (`--output-format stream-json --permission-mode acceptEdits [--resume]`)

    private static func runClaudeNative(
        model: String?,
        prompt: String,
        systemPrompt: String,
        workingDirectory: URL,
        resumedSessionID: String?,
        extraEnv: [String: String],
        timeoutSeconds: TimeInterval,
        idleTimeoutSeconds: TimeInterval?,
        onLiveStep: (@Sendable (String) -> Void)?
    ) async throws -> NativeHarnessResult {
        let start = CFAbsoluteTimeGetCurrent()
        let path = ClaudeCLIProvider.resolveExecutablePath()
        let execURL: URL
        var args: [String] = []
        if path == "/usr/bin/env" {
            execURL = URL(fileURLWithPath: "/usr/bin/env")
            args.append("claude")
        } else {
            execURL = URL(fileURLWithPath: path)
        }

        args.append(contentsOf: [
            "-p", prompt,
            "--output-format", "stream-json",
            "--verbose",
            "--permission-mode", "bypassPermissions",
        ])
        if let sessionID = resumedSessionID, !sessionID.isEmpty {
            args.append(contentsOf: ["--resume", sessionID])
        } else if !systemPrompt.isEmpty {
            args.append(contentsOf: ["--append-system-prompt", systemPrompt])
        }
        if let model, !model.isEmpty {
            args.append(contentsOf: ["--model", model])
        }

        var env = ProcessRunner.sanitizedEnvironment(extra: extraEnv)
        env["PATH"] = CLIAuthService.augmentedPATH(from: env["PATH"])
        if env["CLAUDE_CONFIG_DIR"]?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty != false,
           let helmDir = env["HELM_CLAUDE_CONFIG_DIR"]?.trimmingCharacters(in: .whitespacesAndNewlines),
           !helmDir.isEmpty {
            env["CLAUDE_CONFIG_DIR"] = helmDir
        }

        let lineAcc = LineStreamAccumulator()
        let output: ProcessOutput
        do {
            output = try await ProcessRunner.run(
                executableURL: execURL,
                arguments: args,
                currentDirectoryURL: workingDirectory,
                environment: env,
                timeoutSeconds: timeoutSeconds,
                idleTimeoutSeconds: idleTimeoutSeconds,
                onStdoutChunk: { chunk in
                    for line in lineAcc.append(chunk) {
                        if let step = parseClaudeLiveStep(line) {
                            onLiveStep?(step)
                        }
                    }
                }
            )
        } catch ProcessRunnerError.timedOut(let sec) {
            throw LLMProviderError.timeout(sec)
        } catch {
            throw LLMProviderError.processFailed(exitCode: -1, stderr: error.localizedDescription)
        }

        guard output.exitCode == 0 else {
            throw LLMProviderError.processFailed(exitCode: output.exitCode, stderr: output.stderr.isEmpty ? output.stdout : output.stderr)
        }

        let parsed = try parseClaudeStreamOutput(output.stdout)
        let touched = await WorktreeManager.changedFiles(in: workingDirectory)
        return NativeHarnessResult(
            text: parsed.text,
            nativeSessionID: parsed.sessionID ?? resumedSessionID,
            usage: parsed.usage,
            touchedFiles: touched,
            latencyMs: (CFAbsoluteTimeGetCurrent() - start) * 1000.0
        )
    }

    private static func parseClaudeLiveStep(_ line: String) -> String? {
        guard let data = line.data(using: .utf8),
              let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let type = obj["type"] as? String else { return nil }
        if type == "assistant",
           let msg = obj["message"] as? [String: Any],
           let content = msg["content"] as? [[String: Any]] {
            for block in content {
                if (block["type"] as? String) == "tool_use",
                   let name = block["name"] as? String {
                    if let input = block["input"] as? [String: Any] {
                        if let cmd = input["command"] as? String {
                            return "Running `\(cmd.prefix(70))`"
                        }
                        if let file = (input["file_path"] as? String) ?? (input["path"] as? String) {
                            return "\(name): \((file as NSString).lastPathComponent)"
                        }
                    }
                    return "Using \(name)…"
                }
            }
        }
        return nil
    }

    private static func parseClaudeStreamOutput(_ raw: String) throws -> (text: String, sessionID: String?, usage: LLMUsage?) {
        var sessionID: String?
        var finalResult: String?
        var lastAssistantText: String?
        var usage: LLMUsage?

        for rawLine in raw.split(separator: "\n", omittingEmptySubsequences: true) {
            let line = String(rawLine).trimmingCharacters(in: .whitespacesAndNewlines)
            guard let data = line.data(using: .utf8),
                  let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else { continue }
            if let sid = obj["session_id"] as? String, !sid.isEmpty {
                sessionID = sid
            }
            let type = obj["type"] as? String
            if type == "result" {
                if let isErr = obj["is_error"] as? Bool, isErr {
                    let msg = (obj["result"] as? String) ?? "Claude CLI returned is_error=true"
                    throw LLMProviderError.processFailed(exitCode: 1, stderr: msg)
                }
                if let r = obj["result"] as? String {
                    finalResult = r
                }
                if let u = obj["usage"] as? [String: Any] {
                    let input = u["input_tokens"] as? Int ?? 0
                    let output = u["output_tokens"] as? Int ?? 0
                    let cached = (u["cache_read_input_tokens"] as? Int ?? 0) + (u["cache_creation_input_tokens"] as? Int ?? 0)
                    usage = LLMUsage(inputTokens: input, outputTokens: output, cachedTokens: cached, costUSD: obj["total_cost_usd"] as? Double)
                }
            } else if type == "assistant",
                      let msg = obj["message"] as? [String: Any],
                      let content = msg["content"] as? [[String: Any]] {
                let texts = content.compactMap { ($0["type"] as? String) == "text" ? ($0["text"] as? String) : nil }
                if !texts.isEmpty {
                    lastAssistantText = texts.joined(separator: "\n")
                }
            }
        }

        let resolved = (finalResult ?? lastAssistantText ?? raw).trimmingCharacters(in: .whitespacesAndNewlines)
        guard !resolved.isEmpty else {
            throw LLMProviderError.invalidResponse("Claude native stream produced empty response.")
        }
        return (resolved, sessionID, usage)
    }

    // MARK: - Codex Native (`codex exec --json --full-auto` / `codex exec resume`)

    private static func runCodexNative(
        model: String?,
        prompt: String,
        systemPrompt: String,
        workingDirectory: URL,
        resumedSessionID: String?,
        extraEnv: [String: String],
        timeoutSeconds: TimeInterval,
        idleTimeoutSeconds: TimeInterval?,
        onLiveStep: (@Sendable (String) -> Void)?
    ) async throws -> NativeHarnessResult {
        let start = CFAbsoluteTimeGetCurrent()
        let path = CodexCLIProvider.resolveExecutablePath()
        let execURL: URL
        var args: [String] = []
        if path == "/usr/bin/env" {
            execURL = URL(fileURLWithPath: "/usr/bin/env")
            args.append("codex")
        } else {
            execURL = URL(fileURLWithPath: path)
        }

        let stdinPayload: String
        if let sessionID = resumedSessionID, !sessionID.isEmpty {
            args.append(contentsOf: ["exec", "resume", "--json", "--skip-git-repo-check"])
            if let model, !model.isEmpty {
                args.append(contentsOf: ["-m", model])
            }
            args.append(contentsOf: [sessionID, "-"])
            stdinPayload = prompt
        } else {
            args.append(contentsOf: ["exec", "--json", "-s", "workspace-write", "-c", "approval_policy=\"never\"", "--skip-git-repo-check"])
            if let model, !model.isEmpty {
                args.append(contentsOf: ["-m", model])
            }
            args.append("-")
            stdinPayload = systemPrompt.isEmpty ? prompt : "[SYSTEM INSTRUCTIONS]\n\(systemPrompt)\n\n[TASK]\n\(prompt)"
        }

        var env = ProcessRunner.sanitizedEnvironment(extra: extraEnv)
        env["PATH"] = CLIAuthService.augmentedPATH(from: env["PATH"])
        if env["CODEX_HOME"]?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty != false,
           let helmDir = env["HELM_CODEX_HOME"]?.trimmingCharacters(in: .whitespacesAndNewlines),
           !helmDir.isEmpty {
            env["CODEX_HOME"] = helmDir
        }

        let lineAcc = LineStreamAccumulator()
        let output: ProcessOutput
        do {
            output = try await ProcessRunner.run(
                executableURL: execURL,
                arguments: args,
                currentDirectoryURL: workingDirectory,
                environment: env,
                stdinData: Data(stdinPayload.utf8),
                timeoutSeconds: timeoutSeconds,
                idleTimeoutSeconds: idleTimeoutSeconds,
                onStdoutChunk: { chunk in
                    for line in lineAcc.append(chunk) {
                        if let step = parseCodexLiveStep(line) {
                            onLiveStep?(step)
                        }
                    }
                }
            )
        } catch ProcessRunnerError.timedOut(let sec) {
            throw LLMProviderError.timeout(sec)
        } catch {
            throw LLMProviderError.processFailed(exitCode: -1, stderr: error.localizedDescription)
        }

        guard output.exitCode == 0 else {
            throw LLMProviderError.processFailed(exitCode: output.exitCode, stderr: output.stderr.isEmpty ? output.stdout : output.stderr)
        }

        var threadID = resumedSessionID
        var lastMessage: String?
        var usage: LLMUsage?
        for rawLine in output.stdout.split(separator: "\n", omittingEmptySubsequences: true) {
            guard let data = String(rawLine).data(using: .utf8),
                  let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
                  let type = obj["type"] as? String else { continue }
            if type == "thread.started", let tid = obj["thread_id"] as? String, !tid.isEmpty {
                threadID = tid
            } else if type == "turn.failed" || type == "error" {
                let errMsg = (obj["message"] as? String)
                    ?? ((obj["error"] as? [String: Any])?["message"] as? String)
                    ?? "Codex turn failed"
                throw LLMProviderError.processFailed(exitCode: 1, stderr: errMsg)
            } else if type == "item.completed",
                      let item = obj["item"] as? [String: Any],
                      (item["type"] as? String) == "agent_message",
                      let text = item["text"] as? String {
                lastMessage = text
            } else if type == "turn.completed", let u = obj["usage"] as? [String: Any] {
                usage = LLMUsage(
                    inputTokens: u["input_tokens"] as? Int ?? 0,
                    outputTokens: u["output_tokens"] as? Int ?? 0,
                    cachedTokens: u["cached_input_tokens"] as? Int ?? 0
                )
            }
        }

        guard let message = lastMessage?.trimmingCharacters(in: .whitespacesAndNewlines), !message.isEmpty else {
            throw LLMProviderError.invalidResponse("Codex native run produced no agent_message.")
        }
        let touched = await WorktreeManager.changedFiles(in: workingDirectory)
        return NativeHarnessResult(
            text: message,
            nativeSessionID: threadID,
            usage: usage,
            touchedFiles: touched,
            latencyMs: (CFAbsoluteTimeGetCurrent() - start) * 1000.0
        )
    }

    private static func parseCodexLiveStep(_ line: String) -> String? {
        guard let data = line.data(using: .utf8),
              let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let type = obj["type"] as? String else { return nil }
        if (type == "item.started" || type == "item.completed"),
           let item = obj["item"] as? [String: Any],
           let itemType = item["type"] as? String {
            if itemType == "command_execution", let cmd = item["command"] as? String {
                return "Running `\(cmd.prefix(70))`"
            }
            if itemType == "file_change" {
                return "Updating workspace files…"
            }
            if itemType == "reasoning" {
                return "Reasoning…"
            }
        }
        return nil
    }

    // MARK: - Pi Native (`pi -p --mode json --session <file>`)

    private static func runPiNative(
        model: String?,
        prompt: String,
        systemPrompt: String,
        workingDirectory: URL,
        agentID: UUID,
        extraEnv: [String: String],
        timeoutSeconds: TimeInterval,
        idleTimeoutSeconds: TimeInterval?,
        onLiveStep: (@Sendable (String) -> Void)?
    ) async throws -> NativeHarnessResult {
        let start = CFAbsoluteTimeGetCurrent()
        let path = PiCLIProvider.resolveExecutablePath()
        let execURL: URL
        var args: [String] = []
        if path == "/usr/bin/env" {
            execURL = URL(fileURLWithPath: "/usr/bin/env")
            args.append("pi")
        } else {
            execURL = URL(fileURLWithPath: path)
        }

        let sessionsDir = workingDirectory
            .appendingPathComponent(".helm", isDirectory: true)
            .appendingPathComponent("sessions", isDirectory: true)
        try? FileManager.default.createDirectory(at: sessionsDir, withIntermediateDirectories: true)
        let sessionFile = sessionsDir.appendingPathComponent("pi_\(agentID.uuidString.lowercased()).jsonl")
        let sessionExists = FileManager.default.fileExists(atPath: sessionFile.path)

        let combined = (!sessionExists && !systemPrompt.isEmpty)
            ? "[SYSTEM INSTRUCTIONS]\n\(systemPrompt)\n\n[TASK]\n\(prompt)"
            : prompt

        args.append(contentsOf: ["-p", "--mode", "json", "--session", sessionFile.path])
        if let model, !model.isEmpty {
            args.append(contentsOf: ["--model", model])
        }
        args.append(combined)

        var env = ProcessRunner.sanitizedEnvironment(extra: extraEnv)
        env["PATH"] = CLIAuthService.augmentedPATH(from: env["PATH"])
        if env["PI_CODING_AGENT_DIR"]?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty != false,
           let helmDir = env["HELM_PI_CONFIG_DIR"]?.trimmingCharacters(in: .whitespacesAndNewlines),
           !helmDir.isEmpty {
            env["PI_CODING_AGENT_DIR"] = helmDir
        }

        let output: ProcessOutput
        do {
            output = try await ProcessRunner.run(
                executableURL: execURL,
                arguments: args,
                currentDirectoryURL: workingDirectory,
                environment: env,
                timeoutSeconds: timeoutSeconds,
                idleTimeoutSeconds: idleTimeoutSeconds,
                onStdoutChunk: { _ in
                    onLiveStep?("Pi agent working…")
                }
            )
        } catch ProcessRunnerError.timedOut(let sec) {
            throw LLMProviderError.timeout(sec)
        } catch {
            throw LLMProviderError.processFailed(exitCode: -1, stderr: error.localizedDescription)
        }

        guard output.exitCode == 0 else {
            throw LLMProviderError.processFailed(exitCode: output.exitCode, stderr: output.stderr.isEmpty ? output.stdout : output.stderr)
        }

        let parsed = try PiCLIProvider.parsePiOutput(output.stdout, hasTools: false, latencyMs: (CFAbsoluteTimeGetCurrent() - start) * 1000.0)
        let touched = await WorktreeManager.changedFiles(in: workingDirectory)
        return NativeHarnessResult(
            text: parsed.text,
            nativeSessionID: sessionFile.path,
            usage: parsed.usage,
            touchedFiles: touched,
            latencyMs: parsed.latencyMs
        )
    }

    // MARK: - Agy Native (`agy --print ... --output-format json`)

    private static func runAgyNative(
        model: String?,
        prompt: String,
        systemPrompt: String,
        workingDirectory: URL,
        extraEnv: [String: String],
        timeoutSeconds: TimeInterval,
        idleTimeoutSeconds: TimeInterval?,
        onLiveStep: (@Sendable (String) -> Void)?
    ) async throws -> NativeHarnessResult {
        let start = CFAbsoluteTimeGetCurrent()
        let path = AgyCLIProvider.resolveExecutablePath()
        let execURL: URL
        var args: [String] = []
        if path == "/usr/bin/env" {
            execURL = URL(fileURLWithPath: "/usr/bin/env")
            args.append("agy")
        } else {
            execURL = URL(fileURLWithPath: path)
        }

        let combined = systemPrompt.isEmpty ? prompt : "[SYSTEM INSTRUCTIONS]\n\(systemPrompt)\n\n[TASK]\n\(prompt)"
        args.append(contentsOf: ["--print", combined, "--output-format", "json", "--disable-slash-commands", "--print-timeout", "0s"])
        if let model, !model.isEmpty {
            args.append(contentsOf: ["--model", model])
        }

        var env = ProcessRunner.sanitizedEnvironment(extra: extraEnv)
        env["PATH"] = CLIAuthService.augmentedPATH(from: env["PATH"])

        let output: ProcessOutput
        do {
            output = try await ProcessRunner.run(
                executableURL: execURL,
                arguments: args,
                currentDirectoryURL: workingDirectory,
                environment: env,
                timeoutSeconds: timeoutSeconds,
                idleTimeoutSeconds: idleTimeoutSeconds,
                onStdoutChunk: { _ in
                    onLiveStep?("Agent working…")
                }
            )
        } catch ProcessRunnerError.timedOut(let sec) {
            throw LLMProviderError.timeout(sec)
        } catch {
            throw LLMProviderError.processFailed(exitCode: -1, stderr: error.localizedDescription)
        }

        guard output.exitCode == 0 else {
            throw LLMProviderError.processFailed(exitCode: output.exitCode, stderr: output.stderr.isEmpty ? output.stdout : output.stderr)
        }

        let parsed = try AgyCLIProvider.parseAgyOutput(output.stdout, hasTools: false, latencyMs: (CFAbsoluteTimeGetCurrent() - start) * 1000.0)
        let touched = await WorktreeManager.changedFiles(in: workingDirectory)
        return NativeHarnessResult(
            text: parsed.text,
            nativeSessionID: nil,
            usage: parsed.usage,
            touchedFiles: touched,
            latencyMs: parsed.latencyMs
        )
    }
}

private final class LineStreamAccumulator: @unchecked Sendable {
    private let buffer = OSAllocatedUnfairLock(initialState: Data())

    func append(_ chunk: Data) -> [String] {
        buffer.withLock { data in
            data.append(chunk)
            var lines: [String] = []
            while let nl = data.firstIndex(of: 0x0A) {
                let slice = data[..<nl]
                data.removeSubrange(...nl)
                if let str = String(data: slice, encoding: .utf8)?.trimmingCharacters(in: .whitespacesAndNewlines),
                   !str.isEmpty {
                    lines.append(str)
                }
            }
            return lines
        }
    }
}
