import Foundation
@testable import HelmCore
import Testing

struct GoalCheckoutTests {
    @discardableResult
    private func git(_ args: [String], in root: URL) async throws -> String {
        let result = try await ProcessRunner.run(executableURL: URL(fileURLWithPath: "/usr/bin/git"),
            arguments: args, currentDirectoryURL: root)
        try #require(result.exitCode == 0, "git \(args.joined(separator: " ")): \(result.stderr)")
        return result.stdout.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private func read(_ url: URL) throws -> String { try String(contentsOf: url, encoding: .utf8) }

    @Test("A partial patch or a changed source tip cannot advance the first goal revision")
    func patchIntegrity() async throws {
        let source = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: source, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: source) }
        try await git(["init", "-q", "-b", "main"], in: source)
        let commit = ["-c", "user.email=test@example.org", "-c", "user.name=Test", "commit", "--no-gpg-sign", "--allow-empty", "-qm"]
        try await git(commit + ["initial"], in: source)
        let hub = try await GoalCheckout.open(source: source, routineID: UUID())
        defer { hub.remove() }
        let binary = Data([0, 1, 255, 2])
        try binary.write(to: source.appendingPathComponent("asset"))
        try await git(["add", "asset"], in: source)
        let patchURL = hub.directory.appendingPathComponent("binary.patch")
        try await git(["diff", "--cached", "--binary", "--output=" + patchURL.path], in: source)
        let diff = try Data(contentsOf: patchURL)
        let tree = try await git(["write-tree"], in: source)
        await #expect(throws: ControlPlaneError.self) {
            try await hub.apply(.init(base: hub.base, tree: "wrong", diff: diff, report: "passed"))
        }
        try await hub.restoreBase()
        #expect(!FileManager.default.fileExists(atPath: hub.clone.appendingPathComponent("asset").path))
        _ = try await hub.apply(.init(base: hub.base, tree: tree, diff: diff, report: ""))
        #expect(try Data(contentsOf: hub.clone.appendingPathComponent("asset")) == binary)
        let candidate = try await hub.commit(message: "candidate")
        try await git(commit + ["concurrent change"], in: source)
        await #expect(throws: ControlPlaneError.self) { try await hub.integrate(candidate) }
        #expect(try await git(["branch", "--list", "helm/goal-*"], in: source).isEmpty)
    }

    @Test("A goal branch advances from committed bytes by compare-and-swap and leaves user work alone")
    func goalBranchAdvancesWithoutTouchingUserWork() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        try await git(["init", "-q", "-b", "main"], in: root)
        try "v1\n".write(to: root.appendingPathComponent("app.txt"), atomically: true, encoding: .utf8)
        try await git(["add", "app.txt"], in: root)
        try await git(["-c", "user.email=test@example.org", "-c", "user.name=Test", "commit",
                       "--no-gpg-sign", "-qm", "Initial"], in: root)
        let head = try await git(["rev-parse", "HEAD"], in: root)

        // The user's hooks must never run, and their uncommitted work must survive every cycle.
        let marker = root.appendingPathComponent("hook-ran")
        for hook in ["reference-transaction", "post-checkout", "pre-commit"] {
            let path = root.appendingPathComponent(".git/hooks/\(hook)")
            try "#!/bin/sh\ntouch '\(marker.path)'\n".write(to: path, atomically: true, encoding: .utf8)
            try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: path.path)
        }
        try "user edit\n".write(to: root.appendingPathComponent("app.txt"), atomically: true, encoding: .utf8)
        try "draft\n".write(to: root.appendingPathComponent("notes.txt"), atomically: true, encoding: .utf8)
        let userStatus = try await git(["status", "--porcelain"], in: root)

        let routineID = UUID()
        let branch = GoalCheckout.branch(for: routineID)
        #expect(branch == "refs/heads/helm/goal-" + routineID.uuidString.lowercased())

        let first = try await GoalCheckout.open(source: root, routineID: routineID)
        defer { first.remove() }
        #expect(first.base == head && first.expected.isEmpty)
        #expect(try read(first.clone.appendingPathComponent("app.txt")) == "v1\n")
        #expect(!FileManager.default.fileExists(atPath: first.clone.appendingPathComponent("notes.txt").path))
        await #expect(throws: ControlPlaneError.self) { try await first.commit(message: "Nothing") }

        try "one\n".write(to: first.clone.appendingPathComponent("feature.txt"), atomically: true, encoding: .utf8)
        let one = try await first.commit(message: "One")
        let clean = try await first.cleanCheckout(one)
        #expect(try read(clean.appendingPathComponent("feature.txt")) == "one\n")
        try await first.integrate(one)
        #expect(try await git(["rev-parse", branch], in: root) == one)

        // The next cycle builds on the branch and reports it as progress.
        let second = try await GoalCheckout.open(source: root, routineID: routineID)
        defer { second.remove() }
        #expect(second.base == one && second.expected == one)
        #expect(try await second.progress().contains(String(one.prefix(7))))

        // A cycle that opened before the branch moved cannot clobber it.
        try "stale\n".write(to: first.clone.appendingPathComponent("feature.txt"), atomically: true, encoding: .utf8)
        let stale = try await first.commit(message: "Stale")
        await #expect(throws: ControlPlaneError.self) { try await first.integrate(stale) }
        #expect(try await git(["rev-parse", branch], in: root) == one)

        try "two\n".write(to: second.clone.appendingPathComponent("feature.txt"), atomically: true, encoding: .utf8)
        let two = try await second.commit(message: "Two")
        try await second.integrate(two)
        #expect(try await git(["rev-parse", branch], in: root) == two)
        #expect(try await git(["rev-parse", "\(two)^"], in: root) == one)

        #expect(try await git(["rev-parse", "HEAD"], in: root) == head)
        #expect(try await git(["symbolic-ref", "HEAD"], in: root) == "refs/heads/main")
        #expect(try await git(["status", "--porcelain"], in: root) == userStatus)
        #expect(try read(root.appendingPathComponent("app.txt")) == "user edit\n")
        #expect(!FileManager.default.fileExists(atPath: marker.path))
        #expect(!FileManager.default.fileExists(atPath: root.appendingPathComponent("feature.txt").path))
    }
}
