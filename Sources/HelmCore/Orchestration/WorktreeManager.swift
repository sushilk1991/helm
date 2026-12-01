import Foundation

/// Lightweight git worktree manager so parallel agents working on the same git repo
/// never overwrite each other's files. Falls back cleanly to the workspace root for non-git folders.
public enum WorktreeManager {
    public struct PreparedWorkspace: Sendable, Equatable {
        public let workingDirectory: URL
        public let branchName: String?
        public let isWorktree: Bool

        public init(workingDirectory: URL, branchName: String?, isWorktree: Bool) {
            self.workingDirectory = workingDirectory
            self.branchName = branchName
            self.isWorktree = isWorktree
        }
    }

    public static func isGitRepository(at url: URL) -> Bool {
        let dotGit = url.appendingPathComponent(".git")
        return FileManager.default.fileExists(atPath: dotGit.path)
    }

    /// Creates an isolated worktree under `<workspace>/.helm/worktrees/<shortID>` when `isolate == true`
    /// and the workspace is a git repo with at least one commit. Otherwise returns `workspaceRoot` directly.
    public static func prepareWorkspace(
        workspaceRoot: URL,
        agentName: String,
        taskID: UUID,
        isolate: Bool
    ) async -> PreparedWorkspace {
        guard isolate, isGitRepository(at: workspaceRoot) else {
            return PreparedWorkspace(workingDirectory: workspaceRoot, branchName: nil, isWorktree: false)
        }

        let shortID = String(taskID.uuidString.prefix(8)).lowercased()
        let slug = agentName.lowercased()
            .replacingOccurrences(of: " ", with: "-")
            .filter { $0.isLetter || $0.isNumber || $0 == "-" }
        let safeSlug = slug.isEmpty ? "agent" : slug
        let branchName = "helm/\(safeSlug)/\(shortID)"
        let worktreesRoot = workspaceRoot
            .appendingPathComponent(".helm", isDirectory: true)
            .appendingPathComponent("worktrees", isDirectory: true)
        let worktreeURL = worktreesRoot.appendingPathComponent(shortID, isDirectory: true)

        do {
            try FileManager.default.createDirectory(at: worktreesRoot, withIntermediateDirectories: true)
            let gitURL = URL(fileURLWithPath: "/usr/bin/git")
            let output = try await ProcessRunner.run(
                executableURL: gitURL,
                arguments: ["worktree", "add", "-b", branchName, worktreeURL.path, "HEAD"],
                currentDirectoryURL: workspaceRoot,
                timeoutSeconds: 20
            )
            if output.exitCode == 0 {
                return PreparedWorkspace(workingDirectory: worktreeURL, branchName: branchName, isWorktree: true)
            }
        } catch {
            // Fall back cleanly to main workspace if repo has no commits or worktree fails
        }
        return PreparedWorkspace(workingDirectory: workspaceRoot, branchName: nil, isWorktree: false)
    }

    /// Returns files modified or added in the given git directory (best-effort, empty for non-git dirs).
    public static func changedFiles(in directory: URL) async -> [String] {
        guard isGitRepository(at: directory) || FileManager.default.fileExists(atPath: directory.appendingPathComponent(".git").path) else {
            return []
        }
        do {
            let output = try await ProcessRunner.run(
                executableURL: URL(fileURLWithPath: "/usr/bin/git"),
                arguments: ["status", "--porcelain"],
                currentDirectoryURL: directory,
                timeoutSeconds: 10
            )
            guard output.exitCode == 0 else { return [] }
            return output.stdout
                .split(separator: "\n", omittingEmptySubsequences: true)
                .compactMap { line -> String? in
                    let s = String(line)
                    guard s.count > 3 else { return nil }
                    return String(s.dropFirst(3)).trimmingCharacters(in: .whitespaces)
                }
                .prefix(25)
                .map { $0 }
        } catch {
            return []
        }
    }
}
