#if canImport(Darwin)
import Darwin
#endif
import Foundation

public struct FleetPlacementDecision: Sendable, Equatable {
    public let machine: MachineNode?
    public let backend: LLMBackendKind
    public let reason: String
    public let isAuto: Bool
    public let isRemote: Bool

    public init(
        machine: MachineNode?,
        backend: LLMBackendKind,
        reason: String,
        isAuto: Bool,
        isRemote: Bool
    ) {
        self.machine = machine
        self.backend = backend
        self.reason = reason
        self.isAuto = isAuto
        self.isRemote = isRemote
    }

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

    public static func bestBackend(preferred: LLMBackendKind, on machine: MachineNode) -> LLMBackendKind {
        let advertised = Set(machine.harnesses.map { $0.lowercased() })
        guard !advertised.isEmpty else { return preferred }
        if let wanted = harnessName(for: preferred), advertised.contains(wanted) {
            return preferred
        }
        for candidate in ["claude", "codex", "pi", "agy"] {
            if advertised.contains(candidate), let kind = LLMBackendKind.parse(candidate) {
                return kind
            }
        }
        return preferred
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

        // 1. Explicit per-message or reroute user choice always wins
        if let overrideID = explicitMachineOverrideID,
           let chosen = online.first(where: { $0.id == overrideID }) {
            let resolvedBackend = bestBackend(preferred: agent.backend, on: chosen)
            let suffix = resolvedBackend == agent.backend ? "" : " (\(resolvedBackend.rawValue))"
            return FleetPlacementDecision(
                machine: chosen,
                backend: resolvedBackend,
                reason: "Selected by you\(suffix)",
                isAuto: false,
                isRemote: chosen.role == .remote
            )
        }

        // 2. Agent-level machine pin (if explicitly set in Agent settings and online)
        if let pinnedID = agent.preferredMachineID,
           let pinned = online.first(where: { $0.id == pinnedID }) {
            let resolvedBackend = bestBackend(preferred: agent.backend, on: pinned)
            return FleetPlacementDecision(
                machine: pinned,
                backend: resolvedBackend,
                reason: "Pinned to \(pinned.name)",
                isAuto: false,
                isRemote: pinned.role == .remote
            )
        }

        guard !online.isEmpty else {
            return FleetPlacementDecision(
                machine: localMachine,
                backend: agent.backend,
                reason: "Local",
                isAuto: true,
                isRemote: false
            )
        }

        // 3. Smart Auto Compute-Aware Placement across all online machines
        let repoName = project.workspaceRoot.lastPathComponent.lowercased()
        let wantedHarness = harnessName(for: agent.backend)

        // Prefer machines that have the desired harness installed
        let harnessMatched: [MachineNode]
        if let wantedHarness {
            let matching = online.filter { $0.harnesses.contains { $0.lowercased() == wantedHarness } }
            harnessMatched = matching.isEmpty ? online : matching
        } else {
            harnessMatched = online
        }

        struct ScoredCandidate {
            let machine: MachineNode
            let score: Int
            let reasons: [String]
        }

        let scored: [ScoredCandidate] = harnessMatched.map { m in
            var score = 0
            var reasons: [String] = []
            let telemetry = m.telemetry

            // Repo readiness affinity (+40)
            let hasLocalRepo: Bool
            if m.role == .local {
                hasLocalRepo = FileManager.default.fileExists(atPath: project.workspaceRoot.path)
            } else {
                hasLocalRepo = telemetry?.workspaceRepos.contains(where: { $0.lowercased() == repoName }) ?? false
            }
            if hasLocalRepo {
                score += 40
                reasons.append("repo ready")
            }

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

        let resolvedBackend = bestBackend(preferred: agent.backend, on: winner.machine)
        let reasonDetails = winner.reasons.prefix(3).joined(separator: ", ")
        let reasonText = reasonDetails.isEmpty ? "Auto" : "Auto · \(reasonDetails)"
        return FleetPlacementDecision(
            machine: winner.machine,
            backend: resolvedBackend,
            reason: reasonText,
            isAuto: true,
            isRemote: winner.machine.role == .remote
        )
    }
}
