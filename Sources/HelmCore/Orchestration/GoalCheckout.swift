import Foundation

/// A continuous goal's isolated workspace: a throwaway local clone of committed history.
/// The user's checkout is only read. The goal branch moves only by compare-and-swap and
/// is never checked out, pushed or merged here.
struct GoalCheckout: Sendable {
    let source: URL
    /// Fully qualified, e.g. refs/heads/helm/goal-<uuid>.
    let branch: String
    /// Commit this cycle builds on: the branch tip, or the source HEAD for a new goal.
    let base: String
    /// The source HEAD when this cycle opened, used to show the goal's own commits.
    let head: String
    /// Expected current value for the compare-and-swap. Empty means the branch must not exist yet.
    let expected: String
    let directory: URL
    var clone: URL { directory.appendingPathComponent("work", isDirectory: true) }

    static func branch(for routineID: UUID) -> String {
        "refs/heads/helm/goal-" + routineID.uuidString.lowercased()
    }

    static func open(source: URL, routineID: UUID) async throws -> GoalCheckout {
        let branch = Self.branch(for: routineID)
        if try await git(["symbolic-ref", "-q", "HEAD"], in: source, allowFailure: true) == branch {
            throw ControlPlaneError.invalidInput("Check out another branch. The goal branch \(branch) is in use.")
        }
        let head = try await git(["rev-parse", "--verify", "HEAD^{commit}"], in: source)
        let tip = try await git(["rev-parse", "--verify", "-q", branch + "^{commit}"], in: source, allowFailure: true)
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("helm-goal-\(UUID().uuidString.lowercased())", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false)
        let checkout = GoalCheckout(source: source, branch: branch, base: tip ?? head, head: head,
                                    expected: tip ?? "", directory: directory)
        do {
            try await checkout.materialize(checkout.base, from: source, at: checkout.clone)
            return checkout
        } catch {
            checkout.remove()
            throw error
        }
    }

    /// The goal's commits since the source HEAD, newest first, for the planner.
    func progress() async throws -> String {
        guard base != head else { return "No goal commits yet on \(branch)." }
        let log = try await Self.git(["log", "--oneline", "--no-decorate", "-n", "20", "\(head)..\(base)"], in: clone)
        return "Goal branch \(branch) at \(base). Commits not in the project HEAD:\n"
            + (log.isEmpty ? "None (already merged)." : log)
    }

    /// Records everything the writer left in the clone as one commit on top of `base`.
    func commit(message: String) async throws -> String {
        _ = try await Self.git(["add", "-A"], in: clone)
        if try await Self.git(["diff", "--cached", "--quiet"], in: clone, allowFailure: true) == nil {
            _ = try await Self.git(["-c", "user.name=Helm", "-c", "user.email=helm@localhost",
                                    "-c", "commit.gpgsign=false", "commit", "-q", "--no-verify", "-m", message], in: clone)
        }
        let result = try await Self.git(["rev-parse", "--verify", "HEAD^{commit}"], in: clone)
        guard result != base else { throw ControlPlaneError.invalidInput("The writer made no change.") }
        guard try await Self.git(["merge-base", "--is-ancestor", base, result], in: clone, allowFailure: true) != nil else {
            throw ControlPlaneError.invalidInput("The change does not build on \(base). Nothing was integrated.")
        }
        return result
    }

    /// A fresh checkout of exactly `commit`, without the writer's ignored files or build output.
    func cleanCheckout(_ commit: String) async throws -> URL {
        let clean = directory.appendingPathComponent("clean-\(UUID().uuidString)", isDirectory: true)
        try await materialize(commit, from: clone, at: clean)
        guard try await Self.git(["status", "--porcelain", "--untracked-files=all"], in: clean).isEmpty else {
            throw ControlPlaneError.invalidInput("The clean checkout of \(commit) is not clean.")
        }
        return clean
    }

    /// Copies `commit` into the source object store and moves only the goal branch,
    /// and only if nobody else moved it since this cycle opened.
    func integrate(_ commit: String) async throws {
        let worktrees = try await Self.git(["worktree", "list", "--porcelain"], in: source)
        guard !worktrees.components(separatedBy: .newlines).contains("branch \(branch)") else {
            throw ControlPlaneError.invalidInput("The goal branch is checked out in another worktree.")
        }
        let handoff = "refs/helm/result"
        _ = try await Self.git(["update-ref", handoff, commit], in: clone)
        _ = try await Self.git(["-c", "gc.auto=0", "-c", "maintenance.auto=false", "fetch", "-q", "--no-tags",
                                "--no-write-fetch-head", "--no-recurse-submodules", clone.path, handoff], in: source)
        if expected.isEmpty {
            let transaction = "verify HEAD \(base)\ncreate \(branch) \(commit)\n"
            try await Self.git(["update-ref", "-m", "helm goal", "--stdin"], in: source, input: Data(transaction.utf8))
        } else {
            try await Self.git(["update-ref", "-m", "helm goal", branch, commit, expected], in: source)
        }
    }

    /// Discard even ignored files and local Git configuration left by a failed writer.
    func restoreBase() async throws {
        try FileManager.default.removeItem(at: clone)
        try await materialize(base, from: source, at: clone)
    }

    func remove() {
        try? FileManager.default.removeItem(at: directory)
    }

    private func materialize(_ commit: String, from origin: URL, at path: URL) async throws {
        _ = try await Self.git(["clone", "-q", "--no-hardlinks", "--no-checkout", origin.path, path.path], in: directory)
        _ = try await Self.git(["checkout", "-q", "--detach", commit], in: path)
    }

    /// Hooks never run: not the user's, not global ones, not any the writer installs in the clone.
    /// Returns nil for a non-zero exit when `allowFailure` is set.
    @discardableResult
    static func git(_ args: [String], in root: URL, allowFailure: Bool, input: Data? = nil) async throws -> String? {
        var env = ProcessRunner.sanitizedEnvironment(extra: ["GIT_TERMINAL_PROMPT": "0"])
        env.removeValue(forKey: "GIT_DIR")
        env.removeValue(forKey: "GIT_WORK_TREE")
        let output = try await ProcessRunner.run(executableURL: URL(fileURLWithPath: "/usr/bin/git"),
            arguments: ["-c", "core.hooksPath=/dev/null"] + args, currentDirectoryURL: root,
            environment: env, stdinData: input, timeoutSeconds: 120)
        guard output.exitCode == 0 else {
            if allowFailure { return nil }
            throw ControlPlaneError.invalidInput("git \(args.first ?? "") failed: "
                + String(output.stderr.trimmingCharacters(in: .whitespacesAndNewlines).prefix(300)))
        }
        return output.stdout.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    @discardableResult
    static func git(_ args: [String], in root: URL, input: Data? = nil) async throws -> String {
        try await git(args, in: root, allowFailure: false, input: input) ?? ""
    }
}

extension HelmControlPlane {
    /// Freeze the tested goal tip into a local source archive. Signing and distribution
    /// belong to a repository's release pipeline, never to a generated shell command.
    func prepareCandidate(id: UUID, commit: String, destination: URL) async throws -> [String: String] {
        guard let goal = try await database.fetchRoutine(id: id), goal.mode == .continuous,
              let check = goal.deliveryCheck, let project = try await database.fetchProject(id: goal.projectID),
              project.sandboxTrustPolicy != .sandboxed,
              ["advanced", "met"].contains(goal.lastRunStatus ?? ""),
              let receipt = try await database.listRoutineRuns(routineID: id, limit: 20).first(where: { $0.status == "advanced" }),
              receipt.summary.hasPrefix("Advanced helm/goal-\(id.uuidString.lowercased()) · commit \(commit) · base ") else {
            throw ControlPlaneError.invalidInput("Select the full reviewed commit from this continuous goal’s history.")
        }
        let snapshot = try await GoalCheckout.open(source: project.workspaceRoot, routineID: id)
        defer { snapshot.remove() }
        guard snapshot.expected == commit else {
            throw ControlPlaneError.invalidInput("The goal branch moved. Review the new commit first.")
        }
        let result = try await check.verify(in: snapshot.clone, timeout: project.budgetPolicy.stepTimeoutSeconds)
        guard result.stop == nil else { throw ControlPlaneError.invalidInput("Candidate tests failed.\n" + result.receipt) }
        let zip = snapshot.directory.appendingPathComponent("source.zip")
        _ = try await GoalCheckout.git(["archive", "--format=zip", "--output", zip.path, commit], in: snapshot.clone)
        let digest = try await ProcessRunner.run(executableURL: URL(fileURLWithPath: "/usr/bin/shasum"),
            arguments: ["-a", "256", zip.path], timeoutSeconds: 120)
        guard digest.exitCode == 0, let hash = digest.stdout.split(separator: " ").first, hash.count == 64 else {
            throw ControlPlaneError.invalidInput("Could not verify the source archive.")
        }
        try FileManager.default.copyItem(at: zip, to: destination)
        return ["commit": commit, "sha256": String(hash), "source": destination.path, "tests": result.receipt]
    }
}
