#if canImport(Darwin)
import Darwin
#endif
import Foundation

/// Why a fleet placement was refused. A non-nil failure on
/// `FleetPlacementDecision` means "do not execute anywhere" — explicit and
/// pinned requests fail closed instead of quietly landing on another machine,
/// with another provider, or in another folder.
public enum FleetEligibilityFailure: Equatable, Sendable {
    case machineNotFound(UUID)
    case machineOffline(id: UUID, name: String)
    case providerUnavailable(machineID: UUID, machineName: String, requested: LLMBackendKind, advertised: [String])
    case missingWorkspaceRoot(machineID: UUID, machineName: String)
    case missingRemoteWorkspace(machineID: UUID, machineName: String, repoName: String)
    case missingLocalWorkspace(path: String)
    case noEligibleMachine(reason: String)

    public var message: String {
        switch self {
        case .machineNotFound(let id):
            return "Requested machine \(id.uuidString) is not in the fleet inventory."
        case .machineOffline(_, let name):
            return "Requested machine '\(name)' is offline."
        case .providerUnavailable(_, let name, let requested, let advertised):
            let offered = advertised.isEmpty ? "none advertised" : advertised.sorted().joined(separator: ", ")
            return "Machine '\(name)' does not offer the requested provider '\(requested.rawValue)' (advertised: \(offered))."
        case .missingWorkspaceRoot(_, let name):
            return "Machine '\(name)' has no valid workspace root advertised, so the project folder cannot be resolved there."
        case .missingRemoteWorkspace(_, let name, let repoName):
            return "Machine '\(name)' does not have repo '\(repoName)' in its advertised workspace repos."
        case .missingLocalWorkspace(let path):
            return "Local workspace '\(path)' does not exist."
        case .noEligibleMachine(let reason):
            return reason
        }
    }
}

public struct FleetPlacementDecision: Sendable, Equatable {
    public let machine: MachineNode?
    public let backend: LLMBackendKind
    public let reason: String
    public let isAuto: Bool
    public let isRemote: Bool
    /// Non-nil when placement is blocked; the caller must not execute locally or remotely.
    public let failure: FleetEligibilityFailure?

    public init(
        machine: MachineNode?,
        backend: LLMBackendKind,
        reason: String,
        isAuto: Bool,
        isRemote: Bool,
        failure: FleetEligibilityFailure? = nil
    ) {
        self.machine = machine
        self.backend = backend
        self.reason = reason
        self.isAuto = isAuto
        self.isRemote = isRemote
        self.failure = failure
    }

    public var isEligible: Bool { failure == nil }

    public var displayMachineName: String {
        machine?.name ?? "This Mac"
    }
}

/// Compute-aware multi-machine scheduler that automatically selects the best online machine
/// and native harness for every task based on repo affinity, active task load, free memory,
/// CPU headroom, and warm native session cache affinity — while always honoring user overrides.
public enum FleetScheduler {

    public static func captureLocalTelemetry(activeDispatches: Int = 0) -> MachineTelemetry {
        let cores = max(1, ProcessInfo.processInfo.activeProcessorCount)
        let totalBytes = Double(ProcessInfo.processInfo.physicalMemory)
        let totalGB = (totalBytes / 1_073_741_824.0 * 10).rounded() / 10

        var cpuPercent = 10
        var freeGB = max(1.0, totalGB * 0.4)

        #if canImport(Darwin)
        var loads = [Double](repeating: 0, count: 3)
        if getloadavg(&loads, 3) > 0 {
            let ratio = loads[0] / Double(cores)
            cpuPercent = max(1, min(100, Int((ratio * 100.0).rounded())))
        }

        var pageSize: vm_size_t = 0
        host_page_size(mach_host_self(), &pageSize)
        var vmStats = vm_statistics64()
        var count = mach_msg_type_number_t(MemoryLayout<vm_statistics64_data_t>.stride / MemoryLayout<integer_t>.stride)
        let kr = withUnsafeMutablePointer(to: &vmStats) { ptr in
            ptr.withMemoryRebound(to: integer_t.self, capacity: Int(count)) { intPtr in
                host_statistics64(mach_host_self(), HOST_VM_INFO64, intPtr, &count)
            }
        }
        if kr == KERN_SUCCESS {
            let availPages = UInt64(vmStats.free_count) + UInt64(vmStats.inactive_count) + UInt64(vmStats.speculative_count)
            let availBytes = Double(availPages) * Double(pageSize)
            freeGB = (availBytes / 1_073_741_824.0 * 10).rounded() / 10
        }
        #endif

        let repos = discoverLocalWorkspaceRepos()
        return MachineTelemetry(
            cpuLoadPercent: cpuPercent,
            freeMemoryGB: freeGB,
            totalMemoryGB: totalGB,
            cpuCores: cores,
            activeDispatchCount: activeDispatches,
            workspaceRepos: repos
        )
    }

    public static func discoverLocalWorkspaceRepos(homeDirectory: String = NSHomeDirectory()) -> [String] {
        discoverLocalWorkspaceRepoURLs(homeDirectory: homeDirectory, limit: 60)
            .map(\.lastPathComponent)
            .sorted()
    }

    /// Discovers recent local repository / project folders under common dev roots (`~/Code`, `~/Projects`,
    /// `~/Developer`, `~/Repos`, `~/src`), sorted by most recently modified so onboarding quick-picks feel immediate.
    public static func discoverLocalWorkspaceRepoURLs(
        homeDirectory: String = NSHomeDirectory(),
        limit: Int = 60
    ) -> [URL] {
        let fm = FileManager.default
        let roots = ["Code", "Projects", "Developer", "Repos", "src"]
        var seenNames = Set<String>()
        var candidates: [(url: URL, modified: Date)] = []

        for folder in roots {
            let dirURL = URL(fileURLWithPath: (homeDirectory as NSString).appendingPathComponent(folder), isDirectory: true)
            guard let urls = try? fm.contentsOfDirectory(
                at: dirURL,
                includingPropertiesForKeys: [.isDirectoryKey, .contentModificationDateKey],
                options: [.skipsHiddenFiles]
            ) else { continue }

            for url in urls {
                let name = url.lastPathComponent
                guard !name.hasPrefix("."), seenNames.insert(name.lowercased()).inserted else { continue }
                let values = try? url.resourceValues(forKeys: [.isDirectoryKey, .contentModificationDateKey])
                guard values?.isDirectory == true else { continue }
                candidates.append((url, values?.contentModificationDate ?? .distantPast))
            }
        }

        return candidates
            .sorted { lhs, rhs in
                if lhs.modified != rhs.modified { return lhs.modified > rhs.modified }
                return lhs.url.lastPathComponent.localizedCaseInsensitiveCompare(rhs.url.lastPathComponent) == .orderedAscending
            }
            .prefix(limit)
            .map(\.url)
    }

    public static func harnessName(for backend: LLMBackendKind) -> String? {
        switch backend {
        case .claudeCLI: return "claude"
        case .codexCLI: return "codex"
        case .piCLI: return "pi"
        case .agyCLI: return "agy"
        default: return nil
        }
    }

    /// Strict advertised-harness check used for remote eligibility: the exact
    /// CLI harness must be advertised. Non-CLI backends have no native harness
    /// and can never run on a remote node, so they never match here.
    public static func isAdvertisedBackend(_ backend: LLMBackendKind, in advertisedHarnesses: [String]) -> Bool {
        guard let wanted = harnessName(for: backend) else { return false }
        return advertisedHarnesses.contains { harnessNameLower($0) == wanted }
    }

    private static func harnessNameLower(_ raw: String) -> String {
        raw.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
    }

    /// Whether `machine` can run `backend` without silently substituting a
    /// different provider. A local machine with no harnesses advertised yet is
    /// assumed capable (this Mac runs the requested CLI directly, preserving
    /// local-only behaviour); a remote machine must advertise the exact harness.
    public static func supportsBackend(_ backend: LLMBackendKind, on machine: MachineNode) -> Bool {
        if machine.role == .local && harnessName(for: backend) == nil { return true }
        if machine.harnesses.isEmpty { return machine.role == .local }
        return isAdvertisedBackend(backend, in: machine.harnesses)
    }

    /// A remote workspace root advertised by a node must be a concrete absolute
    /// directory path, never empty, relative, "~", or the filesystem root.
    public static func isValidRemoteWorkspaceRoot(_ root: String?) -> Bool {
        guard let root = root?.trimmingCharacters(in: .whitespacesAndNewlines),
              !root.isEmpty, root.hasPrefix("/"), root != "/" else { return false }
        return true
    }

    private static func eligibilityFailure(
        for machine: MachineNode,
        project: Project,
        backend: LLMBackendKind
    ) -> FleetEligibilityFailure? {
        guard supportsBackend(backend, on: machine) else {
            return .providerUnavailable(
                machineID: machine.id,
                machineName: machine.name,
                requested: backend,
                advertised: machine.harnesses.map { harnessNameLower($0) }
            )
        }
        if machine.role == .remote {
            guard isValidRemoteWorkspaceRoot(machine.defaultWorkspaceRoot) else {
                return .missingWorkspaceRoot(machineID: machine.id, machineName: machine.name)
            }
            let repoName = project.workspaceRoot.lastPathComponent
            let hasRepo = !repoName.isEmpty
                && (machine.telemetry?.workspaceRepos.contains { harnessNameLower($0) == repoName.lowercased() } ?? false)
            guard hasRepo else {
                return .missingRemoteWorkspace(machineID: machine.id, machineName: machine.name, repoName: repoName)
            }
        } else {
            guard FileManager.default.fileExists(atPath: project.workspaceRoot.path) else {
                return .missingLocalWorkspace(path: project.workspaceRoot.path)
            }
        }
        return nil
    }

    private static func blockedDecision(
        failure: FleetEligibilityFailure,
        backend: LLMBackendKind,
        isAuto: Bool = false
    ) -> FleetPlacementDecision {
        FleetPlacementDecision(
            machine: nil,
            backend: backend,
            reason: "Blocked · \(failure.message)",
            isAuto: isAuto,
            isRemote: false,
            failure: failure
        )
    }

    public static func chooseTarget(
        project: Project,
        agent: AgentProfile,
        explicitMachineOverrideID: UUID? = nil,
        machines: [MachineNode],
        activeDispatchCountByMachine: [UUID: Int] = [:],
        existingThread: ProviderThreadRecord? = nil
    ) -> FleetPlacementDecision {
        let online = machines.filter { $0.status == .online }
        let localMachine = online.first(where: { $0.role == .local }) ?? machines.first(where: { $0.role == .local })

        // 1. Explicit per-message or reroute user choice always wins — and
        // fails closed. An unknown/offline override, a provider the chosen
        // machine does not offer, or a repo it does not have must never
        // quietly fall through to the pin, Auto, or this Mac.
        if let overrideID = explicitMachineOverrideID {
            guard let chosen = machines.first(where: { $0.id == overrideID }) else {
                return blockedDecision(failure: .machineNotFound(overrideID), backend: agent.backend)
            }
            guard chosen.status == .online else {
                return blockedDecision(
                    failure: .machineOffline(id: chosen.id, name: chosen.name),
                    backend: agent.backend
                )
            }
            if let failure = eligibilityFailure(for: chosen, project: project, backend: agent.backend) {
                return blockedDecision(failure: failure, backend: agent.backend)
            }
            return FleetPlacementDecision(
                machine: chosen,
                backend: agent.backend,
                reason: "Selected by you",
                isAuto: false,
                isRemote: chosen.role == .remote
            )
        }

        // 2. Agent-level machine pin likewise fails closed when the pinned
        // machine is missing, offline, lacks the requested provider, or does
        // not have this repo — never silently re-homed to another machine.
        if let pinnedID = agent.preferredMachineID {
            guard let pinned = machines.first(where: { $0.id == pinnedID }) else {
                return blockedDecision(failure: .machineNotFound(pinnedID), backend: agent.backend)
            }
            guard pinned.status == .online else {
                return blockedDecision(
                    failure: .machineOffline(id: pinned.id, name: pinned.name),
                    backend: agent.backend
                )
            }
            if let failure = eligibilityFailure(for: pinned, project: project, backend: agent.backend) {
                return blockedDecision(failure: failure, backend: agent.backend)
            }
            return FleetPlacementDecision(
                machine: pinned,
                backend: agent.backend,
                reason: "Pinned to \(pinned.name)",
                isAuto: false,
                isRemote: pinned.role == .remote
            )
        }

        if machines.isEmpty {
            guard FileManager.default.fileExists(atPath: project.workspaceRoot.path) else {
                return blockedDecision(failure: .missingLocalWorkspace(path: project.workspaceRoot.path),
                    backend: agent.backend, isAuto: true)
            }
            return FleetPlacementDecision(
                machine: localMachine,
                backend: agent.backend,
                reason: "Local",
                isAuto: true,
                isRemote: false
            )
        }

        // 3. Smart Auto Compute-Aware Placement across eligible online machines.
        // Auto may only score machines that offer the exact requested provider
        // and actually have this repo; if none qualifies it fails closed
        // instead of substituting a provider or guessing a folder.
        let eligible = online.filter {
            eligibilityFailure(for: $0, project: project, backend: agent.backend) == nil
        }
        guard !eligible.isEmpty else {
            return blockedDecision(
                failure: .noEligibleMachine(
                    reason: "No online machine offers the requested provider '\(agent.backend.rawValue)' with repo '\(project.workspaceRoot.lastPathComponent)' ready."
                ),
                backend: agent.backend,
                isAuto: true
            )
        }

        struct ScoredCandidate {
            let machine: MachineNode
            let score: Int
            let reasons: [String]
        }

        let scored: [ScoredCandidate] = eligible.map { m in
            var score = 0
            var reasons: [String] = []
            let telemetry = m.telemetry

            // Active dispatch saturation (-35 per active task) — distributes parallel work across fleet
            let activeCount = max(activeDispatchCountByMachine[m.id] ?? 0, telemetry?.activeDispatchCount ?? 0)
            if activeCount == 0 {
                score += 15
                reasons.append("idle")
            } else {
                score -= activeCount * 35
            }

            // Compute headroom: free RAM & CPU availability
            if let t = telemetry {
                let ramBonus = min(20, Int(t.freeMemoryGB.rounded()))
                let cpuBonus = max(0, (100 - t.cpuLoadPercent) / 5)
                score += ramBonus + cpuBonus
                if t.freeMemoryGB >= 4.0 {
                    reasons.append(String(format: "%.0f GB free", t.freeMemoryGB))
                }
            } else if m.role == .local {
                score += 8
            }

            // Warm ProviderThread native session cache affinity (+18 when machine is idle)
            if let thread = existingThread,
               thread.machineID == m.id,
               thread.backendKind == agent.backend,
               activeCount == 0 {
                score += 18
                reasons.append("warm session")
            }

            return ScoredCandidate(machine: m, score: score, reasons: reasons)
        }

        let best = scored.max { lhs, rhs in
            if lhs.score != rhs.score { return lhs.score < rhs.score }
            // Deterministic tie-breaker: prefer local machine on equal score
            if lhs.machine.role != rhs.machine.role { return lhs.machine.role == .remote }
            return lhs.machine.name > rhs.machine.name
        }

        guard let winner = best else {
            return FleetPlacementDecision(
                machine: localMachine,
                backend: agent.backend,
                reason: "Local",
                isAuto: true,
                isRemote: false
            )
        }

        let reasonDetails = winner.reasons.prefix(3).joined(separator: ", ")
        let reasonText = reasonDetails.isEmpty ? "Auto" : "Auto · \(reasonDetails)"
        return FleetPlacementDecision(
            machine: winner.machine,
            backend: agent.backend,
            reason: reasonText,
            isAuto: true,
            isRemote: winner.machine.role == .remote
        )
    }
}
