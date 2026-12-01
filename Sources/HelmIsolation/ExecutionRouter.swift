import Foundation
import HelmCore

public actor ExecutionRouter: SandboxExecutor {
    private let seatbeltRunner: SeatbeltSandboxRunner
    private let powerGuard: PowerAssertionGuard
    private let batonPreflight: BatonPreflight

    public init(
        seatbeltRunner: SeatbeltSandboxRunner = SeatbeltSandboxRunner(),
        powerGuard: PowerAssertionGuard = PowerAssertionGuard(),
        batonPreflight: BatonPreflight = BatonPreflight()
    ) {
        self.seatbeltRunner = seatbeltRunner
        self.powerGuard = powerGuard
        self.batonPreflight = batonPreflight
    }

    public func execute(_ request: ExecutionRequest) async throws -> ExecutionResult {
        let trimmedCmd = request.command.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmedCmd.isEmpty else {
            throw HelmIsolationError.emptyCommand
        }
        let canonicalWorkspace = try SeatbeltSandboxRunner.resolveCanonicalWorkspace(request.workspacePath)

        let token = powerGuard.acquire(reason: "Helm Workspace Execution")
        defer { powerGuard.release(token) }

        switch request.preferredMode {
        case .hostNative:
            return try await executeHostNative(request, workspaceURL: URL(fileURLWithPath: canonicalWorkspace))
        case .seatbeltSandbox, nil:
            return try await seatbeltRunner.execute(request)
        }
    }

    private func executeHostNative(_ request: ExecutionRequest, workspaceURL: URL) async throws -> ExecutionResult {
        let start = CFAbsoluteTimeGetCurrent()
        var env = ProcessRunner.sanitizedEnvironment(extra: request.environment)
        env["PATH"] = CLIAuthService.augmentedPATH(from: env["PATH"])

        do {
            let output = try await ProcessRunner.run(
                executableURL: URL(fileURLWithPath: "/bin/zsh"),
                arguments: ["-lc", request.command],
                currentDirectoryURL: workspaceURL,
                environment: env,
                timeoutSeconds: request.timeoutSeconds
            )
            let durationMs = (CFAbsoluteTimeGetCurrent() - start) * 1000.0
            let (stdout, truncOut) = Self.truncateUTF8(output.stdoutData, limit: request.maxOutputBytes)
            let (stderr, truncErr) = Self.truncateUTF8(output.stderrData, limit: request.maxOutputBytes)
            return ExecutionResult(
                requestID: request.id,
                modeUsed: .hostNative,
                exitCode: output.exitCode,
                stdout: stdout,
                stderr: stderr,
                timedOut: output.timedOut,
                truncatedOutput: truncOut || truncErr,
                durationMs: durationMs
            )
        } catch ProcessRunnerError.timedOut {
            let durationMs = (CFAbsoluteTimeGetCurrent() - start) * 1000.0
            return ExecutionResult(
                requestID: request.id,
                modeUsed: .hostNative,
                exitCode: 124,
                stdout: "",
                stderr: "Command timed out after \(Int(request.timeoutSeconds))s",
                timedOut: true,
                truncatedOutput: false,
                durationMs: durationMs
            )
        } catch {
            throw HelmIsolationError.seatbeltFailed(error.localizedDescription)
        }
    }

    private static func truncateUTF8(_ data: Data, limit: Int) -> (String, Bool) {
        guard limit >= 0, data.count > limit else {
            return (String(decoding: data, as: UTF8.self), false)
        }
        var end = limit
        while end > 0 && (data[end] & 0xC0) == 0x80 {
            end -= 1
        }
        return (String(decoding: data.prefix(end), as: UTF8.self), true)
    }

    public func shutdownWorkspace(_ projectID: UUID) async {
        await seatbeltRunner.shutdownWorkspace(projectID)
    }

    public func shutdownAll() async {
        await seatbeltRunner.shutdownAll()
    }
}
