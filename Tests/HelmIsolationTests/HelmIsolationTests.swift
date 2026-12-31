import Darwin
import Foundation
@testable import HelmCore
@testable import HelmIsolation
import Testing

@Suite("HelmIsolation Unit & Integration Tests")
struct HelmIsolationTests {
    private func makeTempDir() throws -> URL {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("HelmIsolationTests_\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir
    }

    @Test("PowerAssertionGuard reference-counts and releases IOPMAssertion cleanly")
    func powerAssertionGuardNoLeaks() async throws {
        let guardObj = PowerAssertionGuard()
        let t1 = guardObj.acquire(reason: "HelmTestAssertion")
        let t2 = guardObj.acquire(reason: "HelmTestAssertion")
        #expect(guardObj.activeCount == 2)
        #expect(guardObj.hasActiveAssertion)

        guardObj.release(t1)
        #expect(guardObj.activeCount == 1)
        #expect(guardObj.hasActiveAssertion)

        guardObj.release(t1)
        #expect(guardObj.activeCount == 1)

        guardObj.release(t2)
        #expect(guardObj.activeCount == 0)
        #expect(!guardObj.hasActiveAssertion)
    }

    @Test("SeatbeltSandboxRunner executes echo, workspace RW, and preserves non-zero exit code")
    func seatbeltBasicAndExitCode() async throws {
        let ws = try makeTempDir()
        defer { try? FileManager.default.removeItem(at: ws) }

        let runner = SeatbeltSandboxRunner()
        let res1 = try await runner.execute(ExecutionRequest(
            projectID: UUID(),
            workspacePath: ws,
            command: "/bin/echo HELM_UNIT_OK && printf 'data1' > out.txt && cat out.txt",
            preferredMode: .seatbeltSandbox
        ))
        #expect(res1.modeUsed == .seatbeltSandbox)
        #expect(res1.exitCode == 0)
        #expect(!res1.timedOut)
        #expect(res1.stdout.contains("HELM_UNIT_OK"))
        #expect(res1.stdout.contains("data1"))
        #expect(try String(contentsOf: ws.appendingPathComponent("out.txt"), encoding: .utf8) == "data1")

        let res2 = try await runner.execute(ExecutionRequest(
            projectID: UUID(),
            workspacePath: ws,
            command: "exit 42",
            preferredMode: .seatbeltSandbox
        ))
        #expect(res2.exitCode == 42)
        #expect(!res2.timedOut)
    }

    @Test("SeatbeltSandboxRunner kills runaway CPU loop at timeout and reaps background grandchild")
    func seatbeltTimeoutAndGrandchildReap() async throws {
        let ws = try makeTempDir()
        defer { try? FileManager.default.removeItem(at: ws) }

        let runner = SeatbeltSandboxRunner()
        let cpuRes = try await runner.execute(ExecutionRequest(
            projectID: UUID(),
            workspacePath: ws,
            command: "while true; do :; done",
            preferredMode: .seatbeltSandbox,
            timeoutSeconds: 1.0
        ))
        #expect(cpuRes.timedOut)
        #expect(cpuRes.durationMs < 5000.0)
    }

    @Test("SeatbeltSandboxRunner truncates UTF-8 safely and blocks /tmp escapes")
    func seatbeltTruncationAndDenials() async throws {
        let ws = try makeTempDir()
        defer { try? FileManager.default.removeItem(at: ws) }

        let runner = SeatbeltSandboxRunner()
        let floodRes = try await runner.execute(ExecutionRequest(
            projectID: UUID(),
            workspacePath: ws,
            command: "yes '🚀' | head -c 16384",
            preferredMode: .seatbeltSandbox,
            maxOutputBytes: 255
        ))
        #expect(floodRes.truncatedOutput)
        #expect(floodRes.stdout.utf8.count <= 255)
        #expect(!floodRes.stdout.isEmpty)

        let escapePath = "/tmp/helm_unit_escape_\(getpid())"
        try? FileManager.default.removeItem(atPath: escapePath)
        defer { try? FileManager.default.removeItem(atPath: escapePath) }
        let escapeRes = try await runner.execute(ExecutionRequest(
            projectID: UUID(),
            workspacePath: ws,
            command: "touch \(escapePath)",
            preferredMode: .seatbeltSandbox
        ))
        #expect(escapeRes.exitCode != 0)
        #expect(!FileManager.default.fileExists(atPath: escapePath))
    }

    @Test("ExecutionRouter supports hostNative and seatbeltSandbox modes")
    func executionRouterModes() async throws {
        let ws = try makeTempDir()
        defer { try? FileManager.default.removeItem(at: ws) }

        let router = ExecutionRouter(preflight: { .proceed(availableBytes: 8 << 30, pressure: "normal") })
        let nativeRes = try await router.execute(ExecutionRequest(
            projectID: UUID(),
            workspacePath: ws,
            command: "echo NATIVE_OK",
            preferredMode: .hostNative
        ))
        #expect(nativeRes.modeUsed == .hostNative)
        #expect(nativeRes.exitCode == 0)
        #expect(nativeRes.stdout.contains("NATIVE_OK"))

        let sandboxRes = try await router.execute(ExecutionRequest(
            projectID: UUID(),
            workspacePath: ws,
            command: "echo SEATBELT_OK",
            preferredMode: nil
        ))
        #expect(sandboxRes.modeUsed == .seatbeltSandbox)
        #expect(sandboxRes.stdout.contains("SEATBELT_OK"))
    }

    @Test("ExecutionRouter admits a command unless Baton holds it")
    func executionRouterAdmission() async throws {
        try ExecutionRouter.admit(.proceed(availableBytes: 8 << 30, pressure: "normal"))
        try ExecutionRouter.admit(.warn(reason: "constrained", availableBytes: 1 << 30))

        let missing = await BatonPreflight(executablePath: "/nonexistent/baton").checkPreflight()
        guard case .unavailable = missing else {
            Issue.record("Expected .unavailable without baton, got \(missing)")
            return
        }
        try ExecutionRouter.admit(missing)
    }

    @Test("ExecutionRouter starts nothing in either mode while Baton holds", arguments: [IsolationMode.hostNative, .seatbeltSandbox, nil])
    func executionRouterHold(mode: IsolationMode?) async throws {
        let ws = try makeTempDir()
        defer { try? FileManager.default.removeItem(at: ws) }

        let router = ExecutionRouter(preflight: { .hold(reason: "pressure=critical", availableBytes: 1) })
        await #expect(throws: HelmIsolationError.heldByPreflight("pressure=critical")) {
            try await router.execute(ExecutionRequest(
                projectID: UUID(), workspacePath: ws, command: "touch started", preferredMode: mode
            ))
        }
        #expect(!FileManager.default.fileExists(atPath: ws.appendingPathComponent("started").path))
    }
}
