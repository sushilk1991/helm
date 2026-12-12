import Foundation
@testable import HelmCore
import Testing

@Suite("Fleet placement eligibility (fail closed)")
struct FleetEligibilityTests {
    private func makeProject() throws -> (Project, URL) {
        let base = FileManager.default.temporaryDirectory
            .appendingPathComponent("FleetEligibility_\(UUID().uuidString)")
        let workspace = base.appendingPathComponent("Helm")
        try FileManager.default.createDirectory(at: workspace, withIntermediateDirectories: true)
        return (Project(name: "Helm", goal: "Fleet eligibility", workspaceRoot: workspace), base)
    }

    private func makeAgent(projectID: UUID, backend: LLMBackendKind = .claudeCLI, pinnedID: UUID? = nil) -> AgentProfile {
        AgentProfile(
            projectID: projectID, name: "Coder", role: .coder, goal: "Code",
            backend: backend, preferredMachineID: pinnedID
        )
    }

    private func makeRemote(
        name: String = "Mac Mini",
        status: MachineStatus = .online,
        harnesses: [String] = ["claude"],
        repos: [String] = ["Helm"],
        workspaceRoot: String? = "/tmp/other/Code"
    ) -> MachineNode {
        let telemetry = MachineTelemetry(workspaceRepos: repos)
        return MachineNode(
            name: name, hostname: "mini.local", role: .remote, status: status,
            capabilities: telemetry.embedding(into: []),
            harnesses: harnesses, defaultWorkspaceRoot: workspaceRoot
        )
    }

    private func makeLocal(workspacePath: String) -> MachineNode {
        let telemetry = MachineTelemetry(workspaceRepos: ["Helm"])
        return MachineNode(
            name: "This Mac", hostname: "local.local", role: .local, status: .online,
            capabilities: telemetry.embedding(into: []),
            harnesses: ["claude"], defaultWorkspaceRoot: workspacePath
        )
    }

    @Test("Valid remote override is eligible with the exact requested provider")
    func validRemoteOverride() throws {
        let (project, base) = try makeProject()
        defer { try? FileManager.default.removeItem(at: base) }
        let remote = makeRemote()
        let local = makeLocal(workspacePath: project.workspaceRoot.path)
        let agent = makeAgent(projectID: project.id)

        let decision = FleetScheduler.chooseTarget(
            project: project, agent: agent,
            explicitMachineOverrideID: remote.id,
            machines: [local, remote]
        )

        #expect(decision.failure == nil)
        #expect(decision.machine?.id == remote.id)
        #expect(decision.isRemote)
        #expect(!decision.isAuto)
        #expect(decision.backend == .claudeCLI)
    }

    @Test("Offline or unknown explicit override fails closed instead of falling back")
    func offlineOverrideFailsClosed() throws {
        let (project, base) = try makeProject()
        defer { try? FileManager.default.removeItem(at: base) }
        let remote = makeRemote(status: .offline)
        let local = makeLocal(workspacePath: project.workspaceRoot.path)
        let agent = makeAgent(projectID: project.id)

        let offline = FleetScheduler.chooseTarget(
            project: project, agent: agent,
            explicitMachineOverrideID: remote.id,
            machines: [local, remote]
        )
        #expect(offline.failure == .machineOffline(id: remote.id, name: remote.name))
        #expect(offline.machine == nil)
        #expect(!offline.isRemote)
        #expect(offline.backend == .claudeCLI)

        let unknownID = UUID()
        let unknown = FleetScheduler.chooseTarget(
            project: project, agent: agent,
            explicitMachineOverrideID: unknownID,
            machines: [local, remote]
        )
        #expect(unknown.failure == .machineNotFound(unknownID))
        #expect(unknown.machine == nil)
    }

    @Test("Offline pinned machine fails closed instead of re-homing the agent")
    func offlinePinFailsClosed() throws {
        let (project, base) = try makeProject()
        defer { try? FileManager.default.removeItem(at: base) }
        let remote = makeRemote(status: .offline)
        let local = makeLocal(workspacePath: project.workspaceRoot.path)
        let agent = makeAgent(projectID: project.id, pinnedID: remote.id)

        let decision = FleetScheduler.chooseTarget(
            project: project, agent: agent, machines: [local, remote]
        )

        #expect(decision.failure == .machineOffline(id: remote.id, name: remote.name))
        #expect(decision.machine == nil)
    }

    @Test("Remote missing the repo fails closed on override and is skipped by Auto")
    func missingRemoteRepo() throws {
        let (project, base) = try makeProject()
        defer { try? FileManager.default.removeItem(at: base) }
        let remote = makeRemote(repos: ["OtherRepo"])
        let local = makeLocal(workspacePath: project.workspaceRoot.path)
        let agent = makeAgent(projectID: project.id)

        let explicit = FleetScheduler.chooseTarget(
            project: project, agent: agent,
            explicitMachineOverrideID: remote.id,
            machines: [local, remote]
        )
        #expect(explicit.failure == .missingRemoteWorkspace(
            machineID: remote.id, machineName: remote.name, repoName: "Helm"
        ))
        #expect(explicit.machine == nil)

        let auto = FleetScheduler.chooseTarget(
            project: project, agent: agent, machines: [local, remote]
        )
        #expect(auto.failure == nil)
        #expect(auto.machine?.id == local.id)
        #expect(!auto.isRemote)
    }

    @Test("Remote without an advertised workspace root fails closed")
    func missingRemoteWorkspaceRoot() throws {
        let (project, base) = try makeProject()
        defer { try? FileManager.default.removeItem(at: base) }
        let remote = makeRemote(workspaceRoot: nil)
        let local = makeLocal(workspacePath: project.workspaceRoot.path)
        let agent = makeAgent(projectID: project.id)

        let decision = FleetScheduler.chooseTarget(
            project: project, agent: agent,
            explicitMachineOverrideID: remote.id,
            machines: [local, remote]
        )

        #expect(decision.failure == .missingWorkspaceRoot(machineID: remote.id, machineName: remote.name))
        #expect(decision.machine == nil)
    }

    @Test("Mismatched provider on the requested machine fails closed without substitution")
    func mismatchedProviderFailsClosed() throws {
        let (project, base) = try makeProject()
        defer { try? FileManager.default.removeItem(at: base) }
        let remote = makeRemote(harnesses: ["codex"])
        let local = makeLocal(workspacePath: project.workspaceRoot.path)
        let agent = makeAgent(projectID: project.id)

        let explicit = FleetScheduler.chooseTarget(
            project: project, agent: agent,
            explicitMachineOverrideID: remote.id,
            machines: [local, remote]
        )
        #expect(explicit.failure == .providerUnavailable(
            machineID: remote.id, machineName: remote.name,
            requested: .claudeCLI, advertised: ["codex"]
        ))
        // The requested provider is reported back, never silently swapped.
        #expect(explicit.backend == .claudeCLI)
        #expect(explicit.machine == nil)

        let pinnedAgent = makeAgent(projectID: project.id, pinnedID: remote.id)
        let pinned = FleetScheduler.chooseTarget(
            project: project, agent: pinnedAgent, machines: [local, remote]
        )
        #expect(pinned.failure == explicit.failure)
        #expect(pinned.backend == .claudeCLI)
    }

    @Test("Auto with no eligible provider fails closed instead of substituting")
    func autoNoEligibleProvider() throws {
        let (project, base) = try makeProject()
        defer { try? FileManager.default.removeItem(at: base) }
        let remote = makeRemote(harnesses: ["codex"])
        let agent = makeAgent(projectID: project.id)

        let decision = FleetScheduler.chooseTarget(
            project: project, agent: agent, machines: [remote]
        )

        #expect(decision.failure == .noEligibleMachine(
            reason: "No online machine offers the requested provider 'claude' with repo 'Helm' ready."
        ))
        #expect(decision.backend == .claudeCLI)
        #expect(decision.machine == nil)
    }

    @Test("Empty inventory preserves local-only execution with no failure")
    func emptyInventoryIsLocalOnly() throws {
        let (project, base) = try makeProject()
        defer { try? FileManager.default.removeItem(at: base) }
        let agent = makeAgent(projectID: project.id)

        let decision = FleetScheduler.chooseTarget(
            project: project, agent: agent, machines: []
        )

        #expect(decision.failure == nil)
        #expect(decision.machine == nil)
        #expect(!decision.isRemote)
        #expect(decision.isAuto)
        #expect(decision.backend == .claudeCLI)
        #expect(decision.displayMachineName == "This Mac")
    }

    @Test("Node resolves exactly one folder and rejects implicit or missing fallbacks")
    func nodeWorkspaceResolution() throws {
        let base = FileManager.default.temporaryDirectory
            .appendingPathComponent("FleetNode_\(UUID().uuidString)")
        let codeRoot = base.appendingPathComponent("Code")
        let repo = codeRoot.appendingPathComponent("Helm")
        let home = base.appendingPathComponent("home")
        try FileManager.default.createDirectory(at: repo, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: home, withIntermediateDirectories: true)
        // A same-named folder directly under the parent must not be picked
        // up when the exact <root>/<folder> candidate is missing.
        try FileManager.default.createDirectory(
            at: base.appendingPathComponent("Helm"), withIntermediateDirectories: true
        )
        defer { try? FileManager.default.removeItem(at: base) }

        // Valid exact resolution.
        #expect(
            HelmNodeClient.resolveRemoteWorkspace(
                workingDirectory: codeRoot.path, projectFolderName: "Helm",
                homeDirectory: home.path
            )?.path == repo.path
        )
        // Missing folder: no parent-folder fallback even though <root> exists.
        #expect(
            HelmNodeClient.resolveRemoteWorkspace(
                workingDirectory: codeRoot.path, projectFolderName: "Nope",
                homeDirectory: home.path
            ) == nil
        )
        // Once the exact candidate is gone, a same-named folder under the
        // parent directory must not be picked up instead.
        try FileManager.default.removeItem(at: repo)
        #expect(
            HelmNodeClient.resolveRemoteWorkspace(
                workingDirectory: codeRoot.path, projectFolderName: "Helm",
                homeDirectory: home.path
            ) == nil
        )
        // Implicit roots are rejected.
        for root in ["", "   ", "~", "~/Code", "Code", "/"] {
            #expect(
                HelmNodeClient.resolveRemoteWorkspace(
                    workingDirectory: root, projectFolderName: "Helm",
                    homeDirectory: home.path
                ) == nil
            )
        }
        // Folder names must be single components.
        for folder in ["", ".", "..", "a/b", "../Helm"] {
            #expect(
                HelmNodeClient.resolveRemoteWorkspace(
                    workingDirectory: codeRoot.path, projectFolderName: folder,
                    homeDirectory: home.path
                ) == nil
            )
        }
        // The home directory itself is never a valid resolved workspace.
        #expect(
            HelmNodeClient.resolveRemoteWorkspace(
                workingDirectory: base.path, projectFolderName: "home",
                homeDirectory: home.path
            ) == nil
        )
    }
}
