import Darwin
import Foundation
import os

public struct ProcessOutput: Sendable {
    public let exitCode: Int32
    public let stdoutData: Data
    public let stderrData: Data
    public let timedOut: Bool

    public var stdout: String {
        String(data: stdoutData, encoding: .utf8) ?? ""
    }

    public var stderr: String {
        String(data: stderrData, encoding: .utf8) ?? ""
    }
}

public enum ProcessRunnerError: Error, Sendable, LocalizedError {
    case launchFailed(String)
    case timedOut(TimeInterval)

    public var errorDescription: String? {
        switch self {
        case .launchFailed(let msg): return "Failed to launch process: \(msg)"
        case .timedOut(let seconds): return "Process timed out after \(Int(seconds))s"
        }
    }
}

public enum ProcessRunner {
    /// Strips Helm's internal API secrets from child CLI environments so agent bash commands cannot read them.
    public static func sanitizedEnvironment(
        base: [String: String] = ProcessInfo.processInfo.environment,
        extra: [String: String] = [:]
    ) -> [String: String] {
        var env = base
        let sensitivePrefixes = ["HELM_LLM_API_KEY", "HELM_ADMIN_", "HELM_HUB_MASTER_"]
        for key in Array(env.keys) {
            if sensitivePrefixes.contains(where: { key.hasPrefix($0) }) {
                env.removeValue(forKey: key)
            }
        }
        for (k, v) in extra {
            env[k] = v
        }
        return env
    }

    public static func run(
        executableURL: URL,
        arguments: [String],
        currentDirectoryURL: URL? = nil,
        environment: [String: String]? = nil,
        stdinData: Data? = nil,
        timeoutSeconds: TimeInterval = 60,
        idleTimeoutSeconds: TimeInterval? = nil,
        onStdoutChunk: (@Sendable (Data) -> Void)? = nil,
        onStderrChunk: (@Sendable (Data) -> Void)? = nil
    ) async throws -> ProcessOutput {
        let process = Process()
        process.executableURL = executableURL
        process.arguments = arguments
        if let currentDirectoryURL {
            process.currentDirectoryURL = currentDirectoryURL
        }
        if let environment {
            process.environment = environment
        }

        let stdoutPipe = Pipe()
        let stderrPipe = Pipe()
        process.standardOutput = stdoutPipe
        process.standardError = stderrPipe

        let stdinPipe: Pipe?
        if stdinData != nil {
            let pipe = Pipe()
            #if canImport(Darwin)
            _ = fcntl(pipe.fileHandleForWriting.fileDescriptor, F_SETNOSIGPIPE, 1)
            #endif
            process.standardInput = pipe
            stdinPipe = pipe
        } else {
            stdinPipe = nil
        }

        let timedOutReason = OSAllocatedUnfairLock<TimeInterval?>(initialState: nil)
        let lastActivity = OSAllocatedUnfairLock<CFAbsoluteTime>(initialState: CFAbsoluteTimeGetCurrent())
        let stdoutCollector = PipeCollector(pipe: stdoutPipe) { chunk in
            lastActivity.withLock { $0 = CFAbsoluteTimeGetCurrent() }
            onStdoutChunk?(chunk)
        }
        let stderrCollector = PipeCollector(pipe: stderrPipe) { chunk in
            lastActivity.withLock { $0 = CFAbsoluteTimeGetCurrent() }
            onStderrChunk?(chunk)
        }

        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                let completed = OSAllocatedUnfairLock(initialState: false)
                let watchdogTimer = OSAllocatedUnfairLock<DispatchSourceTimer?>(initialState: nil)

                let stopWatchdog: @Sendable () -> Void = {
                    let timer = watchdogTimer.withLock { t -> DispatchSourceTimer? in
                        let existing = t
                        t = nil
                        return existing
                    }
                    timer?.cancel()
                }

                process.terminationHandler = { proc in
                    stopWatchdog()
                    stdoutCollector.finish()
                    stderrCollector.finish()
                    let already = completed.withLock { done -> Bool in
                        if done { return true }
                        done = true
                        return false
                    }
                    guard !already else { return }
                    let timedOutSec = timedOutReason.withLock { $0 }
                    if let sec = timedOutSec {
                        continuation.resume(throwing: ProcessRunnerError.timedOut(sec))
                    } else {
                        continuation.resume(returning: ProcessOutput(
                            exitCode: proc.terminationStatus,
                            stdoutData: stdoutCollector.data(),
                            stderrData: stderrCollector.data(),
                            timedOut: false
                        ))
                    }
                }

                do {
                    try process.run()
                } catch {
                    stopWatchdog()
                    stdoutCollector.finish()
                    stderrCollector.finish()
                    let already = completed.withLock { done -> Bool in
                        if done { return true }
                        done = true
                        return false
                    }
                    if !already {
                        continuation.resume(throwing: ProcessRunnerError.launchFailed(error.localizedDescription))
                    }
                    return
                }

                let pid = process.processIdentifier
                if pid > 0 {
                    _ = setpgid(pid, pid)
                }

                if let stdinPipe, let stdinData {
                    DispatchQueue.global(qos: .userInitiated).async {
                        try? stdinPipe.fileHandleForWriting.write(contentsOf: stdinData)
                        try? stdinPipe.fileHandleForWriting.close()
                    }
                }

                // Hard wall-clock deadline + optional stream-idle watchdog
                let startedAt = CFAbsoluteTimeGetCurrent()
                if timeoutSeconds > 0 || (idleTimeoutSeconds ?? 0) > 0 {
                    let timer = DispatchSource.makeTimerSource(queue: DispatchQueue.global(qos: .utility))
                    timer.schedule(deadline: .now() + 0.5, repeating: 0.5)
                    timer.setEventHandler {
                        guard process.isRunning else {
                            stopWatchdog()
                            return
                        }
                        let now = CFAbsoluteTimeGetCurrent()
                        if timeoutSeconds > 0, (now - startedAt) >= timeoutSeconds {
                            timedOutReason.withLock { $0 = timeoutSeconds }
                            stopWatchdog()
                            terminateProcessTree(process)
                            return
                        }
                        if let idle = idleTimeoutSeconds, idle > 0 {
                            let silentFor = now - lastActivity.withLock { $0 }
                            if silentFor >= idle {
                                timedOutReason.withLock { $0 = idle }
                                stopWatchdog()
                                terminateProcessTree(process)
                                return
                            }
                        }
                    }
                    watchdogTimer.withLock { $0 = timer }
                    timer.resume()
                }
            }
        } onCancel: {
            terminateProcessTree(process)
        }
    }

    private static func terminateProcessTree(_ process: Process) {
        let pid = process.processIdentifier
        guard pid > 0, process.isRunning else { return }
        _ = kill(-pid, SIGTERM)
        _ = kill(pid, SIGTERM)
        DispatchQueue.global(qos: .utility).asyncAfter(deadline: .now() + 0.3) {
            if process.isRunning {
                _ = kill(-pid, SIGKILL)
                _ = kill(pid, SIGKILL)
            }
        }
    }
}

private final class PipeCollector: @unchecked Sendable {
    private let handle: FileHandle
    private let buffer = OSAllocatedUnfairLock(initialState: Data())
    private let eofSemaphore = DispatchSemaphore(value: 0)
    private let didSignal = OSAllocatedUnfairLock(initialState: false)

    init(pipe: Pipe, onChunk: (@Sendable (Data) -> Void)? = nil) {
        self.handle = pipe.fileHandleForReading
        self.handle.readabilityHandler = { [buffer, eofSemaphore, didSignal, onChunk] fileHandle in
            let chunk = fileHandle.availableData
            if !chunk.isEmpty {
                buffer.withLock { $0.append(chunk) }
                onChunk?(chunk)
            } else {
                fileHandle.readabilityHandler = nil
                let shouldSignal = didSignal.withLock { signaled -> Bool in
                    if signaled { return false }
                    signaled = true
                    return true
                }
                if shouldSignal {
                    eofSemaphore.signal()
                }
            }
        }
    }

    func finish() {
        _ = eofSemaphore.wait(timeout: .now() + 1.0)
        handle.readabilityHandler = nil
        let shouldSignal = didSignal.withLock { signaled -> Bool in
            if signaled { return false }
            signaled = true
            return true
        }
        if shouldSignal {
            eofSemaphore.signal()
        }
    }

    func data() -> Data {
        buffer.withLock { $0 }
    }
}
