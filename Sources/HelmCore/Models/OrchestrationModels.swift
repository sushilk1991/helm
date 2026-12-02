import Foundation

// MARK: - Dual-Layer Context Handoff (ProviderThread)

/// Maps an agent's conversation inside a project channel to its underlying native harness session ID
/// and sync cursors, so switching models/agents sends only missing delta turns + Work Ledger updates.
public struct ProviderThreadRecord: Codable, Sendable, Equatable, Hashable {
    public let projectID: UUID
    public let channelKey: String
    public let agentID: UUID
    public var machineID: UUID?
    public var backendKind: LLMBackendKind
    public var nativeSessionID: String
    public var lastSyncedMessageAt: Date
    public var lastSyncedLedgerSeq: Int64
    public var updatedAt: Date

    public init(
        projectID: UUID,
        channelKey: String,
        agentID: UUID,
        machineID: UUID? = nil,
        backendKind: LLMBackendKind,
        nativeSessionID: String,
        lastSyncedMessageAt: Date = Date(),
        lastSyncedLedgerSeq: Int64 = 0,
        updatedAt: Date = Date()
    ) {
        self.projectID = projectID
        self.channelKey = channelKey
        self.agentID = agentID
        self.machineID = machineID
        self.backendKind = backendKind
        self.nativeSessionID = nativeSessionID
        self.lastSyncedMessageAt = lastSyncedMessageAt
        self.lastSyncedLedgerSeq = lastSyncedLedgerSeq
        self.updatedAt = updatedAt
    }
}

// MARK: - Shared Team Work Ledger ("Every agent knows what others worked on")

public struct WorkLedgerEntry: Identifiable, Codable, Sendable, Equatable, Hashable {
    public let seq: Int64
    public let id: UUID
    public let projectID: UUID
    public let agentID: UUID?
    public let agentName: String
    public let machineID: UUID?
    public let machineName: String
    public let taskID: UUID?
    public let summary: String
    public let touchedFiles: [String]
    public let branchName: String?
    public let createdAt: Date

    public init(
        seq: Int64 = 0,
        id: UUID = UUID(),
        projectID: UUID,
        agentID: UUID? = nil,
        agentName: String,
        machineID: UUID? = nil,
        machineName: String = "This Mac",
        taskID: UUID? = nil,
        summary: String,
        touchedFiles: [String] = [],
        branchName: String? = nil,
        createdAt: Date = Date()
    ) {
        self.seq = seq
        self.id = id
        self.projectID = projectID
        self.agentID = agentID
        self.agentName = agentName
        self.machineID = machineID
        self.machineName = machineName
        self.taskID = taskID
        self.summary = summary
        self.touchedFiles = touchedFiles
        self.branchName = branchName
        self.createdAt = createdAt
    }
}

// MARK: - Persistent Mailbox Queue (Peer-to-Peer Async Agent Messaging)

public enum AgentMailStatus: String, Codable, Sendable, CaseIterable {
    case unread
    case delivered
    case replied
}

public struct AgentMailMessage: Identifiable, Codable, Sendable, Equatable, Hashable {
    public let id: UUID
    public let projectID: UUID
    public let fromAgentID: UUID?
    public let fromAgentName: String
    public let toAgentID: UUID
    public let toAgentName: String
    public let body: String
    public let replyToID: UUID?
    public var status: AgentMailStatus
    public let createdAt: Date
    public var deliveredAt: Date?

    public init(
        id: UUID = UUID(),
        projectID: UUID,
        fromAgentID: UUID? = nil,
        fromAgentName: String,
        toAgentID: UUID,
        toAgentName: String,
        body: String,
        replyToID: UUID? = nil,
        status: AgentMailStatus = .unread,
        createdAt: Date = Date(),
        deliveredAt: Date? = nil
    ) {
        self.id = id
        self.projectID = projectID
        self.fromAgentID = fromAgentID
        self.fromAgentName = fromAgentName
        self.toAgentID = toAgentID
        self.toAgentName = toAgentName
        self.body = body
        self.replyToID = replyToID
        self.status = status
        self.createdAt = createdAt
        self.deliveredAt = deliveredAt
    }
}

// MARK: - Transactional Outbox + Dispatch Fencing

public enum DispatchOutboxStatus: String, Codable, Sendable, CaseIterable {
    case pending
    case dispatched
    case completed
    case failed
    case fenced
}

public struct DispatchOutboxItem: Identifiable, Codable, Sendable, Equatable, Hashable {
    public let id: UUID
    public let dispatchID: UUID
    public let projectID: UUID
    public let taskID: UUID?
    public let agentID: UUID
    public let machineID: UUID?
    public let action: String
    public let payloadJSON: String
    public var status: DispatchOutboxStatus
    public var attempt: Int
    public let createdAt: Date
    public var updatedAt: Date

    public init(
        id: UUID = UUID(),
        dispatchID: UUID = UUID(),
        projectID: UUID,
        taskID: UUID? = nil,
        agentID: UUID,
        machineID: UUID? = nil,
        action: String,
        payloadJSON: String,
        status: DispatchOutboxStatus = .pending,
        attempt: Int = 1,
        createdAt: Date = Date(),
        updatedAt: Date = Date()
    ) {
        self.id = id
        self.dispatchID = dispatchID
        self.projectID = projectID
        self.taskID = taskID
        self.agentID = agentID
        self.machineID = machineID
        self.action = action
        self.payloadJSON = payloadJSON
        self.status = status
        self.attempt = attempt
        self.createdAt = createdAt
        self.updatedAt = updatedAt
    }
}

// MARK: - Tailscale / Connected Machines Registry

public enum MachineRole: String, Codable, Sendable, CaseIterable {
    case local
    case remote
}

public enum MachineStatus: String, Codable, Sendable, CaseIterable {
    case online
    case offline
    case pairing
}

public struct MachineNode: Identifiable, Codable, Sendable, Equatable, Hashable {
    public let id: UUID
    public var name: String
    public var hostname: String
    public var tailscaleIP: String?
    public var osName: String
    public var role: MachineRole
    public var pairingCode: String
    public var authToken: String
    public var status: MachineStatus
    public var capabilities: [String]
    public var harnesses: [String]
    public var defaultWorkspaceRoot: String?
    public var activeTaskSummary: String?
    public var lastSeenAt: Date?
    public let createdAt: Date

    public init(
        id: UUID = UUID(),
        name: String,
        hostname: String,
        tailscaleIP: String? = nil,
        osName: String = "macOS",
        role: MachineRole = .remote,
        pairingCode: String = MachineNode.generatePairingCode(),
        authToken: String = UUID().uuidString.replacingOccurrences(of: "-", with: ""),
        status: MachineStatus = .pairing,
        capabilities: [String] = [],
        harnesses: [String] = [],
        defaultWorkspaceRoot: String? = nil,
        activeTaskSummary: String? = nil,
        lastSeenAt: Date? = nil,
        createdAt: Date = Date()
    ) {
        self.id = id
        self.name = name
        self.hostname = hostname
        self.tailscaleIP = tailscaleIP
        self.osName = osName
        self.role = role
        self.pairingCode = pairingCode
        self.authToken = authToken
        self.status = status
        self.capabilities = capabilities
        self.harnesses = harnesses
        self.defaultWorkspaceRoot = defaultWorkspaceRoot
        self.activeTaskSummary = activeTaskSummary
        self.lastSeenAt = lastSeenAt
        self.createdAt = createdAt
    }

    public static func generatePairingCode() -> String {
        let chars = Array("ABCDEFGHJKLMNPQRSTUVWXYZ23456789")
        let part1 = String((0..<4).map { _ in chars.randomElement()! })
        let part2 = String((0..<4).map { _ in chars.randomElement()! })
        return "\(part1)-\(part2)"
    }

    public var telemetry: MachineTelemetry? {
        MachineTelemetry.extract(from: capabilities)
    }

    public var humanCapabilities: [String] {
        capabilities.filter { !$0.hasPrefix(MachineTelemetry.capabilityPrefix) }
    }

    public var compactLoadSummary: String {
        guard let t = telemetry else {
            return activeTaskSummary.map { "Busy · \($0)" } ?? (status == .online ? "Idle" : status.rawValue.capitalized)
        }
        var parts: [String] = []
        if t.activeDispatchCount > 0 {
            parts.append("\(t.activeDispatchCount) active")
        } else if let active = activeTaskSummary, !active.isEmpty {
            parts.append("Busy")
        } else {
            parts.append("Idle")
        }
        parts.append("\(t.cpuLoadPercent)% CPU")
        if t.freeMemoryGB > 0.1 {
            parts.append(String(format: "%.0f GB free", t.freeMemoryGB))
        }
        return parts.joined(separator: " · ")
    }
}

public struct MachineTelemetry: Codable, Sendable, Equatable, Hashable {
    public static let capabilityPrefix = "telemetry:"

    public var cpuLoadPercent: Int
    public var freeMemoryGB: Double
    public var totalMemoryGB: Double
    public var cpuCores: Int
    public var activeDispatchCount: Int
    public var workspaceRepos: [String]

    public init(
        cpuLoadPercent: Int = 0,
        freeMemoryGB: Double = 0,
        totalMemoryGB: Double = 0,
        cpuCores: Int = 1,
        activeDispatchCount: Int = 0,
        workspaceRepos: [String] = []
    ) {
        self.cpuLoadPercent = max(0, min(100, cpuLoadPercent))
        self.freeMemoryGB = max(0, freeMemoryGB)
        self.totalMemoryGB = max(0, totalMemoryGB)
        self.cpuCores = max(1, cpuCores)
        self.activeDispatchCount = max(0, activeDispatchCount)
        self.workspaceRepos = workspaceRepos
    }

    public static func extract(from capabilities: [String]) -> MachineTelemetry? {
        guard let tag = capabilities.first(where: { $0.hasPrefix(capabilityPrefix) }) else { return nil }
        let b64 = String(tag.dropFirst(capabilityPrefix.count))
        guard let data = Data(base64Encoded: b64) else { return nil }
        return try? JSONDecoder().decode(MachineTelemetry.self, from: data)
    }

    public func embedding(into existingCapabilities: [String]) -> [String] {
        var clean = existingCapabilities.filter { !$0.hasPrefix(Self.capabilityPrefix) }
        if let data = try? JSONEncoder().encode(self) {
            clean.append(Self.capabilityPrefix + data.base64EncodedString())
        }
        return clean
    }
}

public struct DiscoveredHelmHub: Identifiable, Codable, Sendable, Equatable, Hashable {
    public var id: String { hubURL }
    public let hubURL: String
    public let hubName: String
    public let hostname: String
    public let tailscaleIP: String
    public let version: String
    public let onlineMachines: Int

    public init(
        hubURL: String,
        hubName: String,
        hostname: String,
        tailscaleIP: String,
        version: String,
        onlineMachines: Int = 1
    ) {
        self.hubURL = hubURL
        self.hubName = hubName
        self.hostname = hostname
        self.tailscaleIP = tailscaleIP
        self.version = version
        self.onlineMachines = onlineMachines
    }
}

public struct TailscalePeer: Identifiable, Codable, Sendable, Equatable, Hashable {
    public let id: String
    public let hostname: String
    public let dnsName: String
    public let tailscaleIP: String
    public let os: String
    public let online: Bool
    public let isSelf: Bool

    public init(
        id: String,
        hostname: String,
        dnsName: String,
        tailscaleIP: String,
        os: String,
        online: Bool,
        isSelf: Bool
    ) {
        self.id = id
        self.hostname = hostname
        self.dnsName = dnsName
        self.tailscaleIP = tailscaleIP
        self.os = os
        self.online = online
        self.isSelf = isSelf
    }
}

/// Live activity entry showing where each active/recent task is running, why it was placed there, and its live step.
public struct LiveDispatchActivity: Identifiable, Codable, Sendable, Equatable {
    public let id: UUID
    public let projectID: UUID
    public var taskID: UUID?
    public let agentID: UUID
    public let agentName: String
    public var machineID: UUID?
    public var machineName: String
    public var backendName: String
    public var placementReason: String
    public let taskTitle: String
    public var latestStep: String
    public let startedAt: Date
    public var isRunning: Bool

    public init(
        id: UUID = UUID(),
        projectID: UUID,
        taskID: UUID? = nil,
        agentID: UUID,
        agentName: String,
        machineID: UUID? = nil,
        machineName: String,
        backendName: String = "claude",
        placementReason: String = "Auto",
        taskTitle: String,
        latestStep: String,
        startedAt: Date = Date(),
        isRunning: Bool = true
    ) {
        self.id = id
        self.projectID = projectID
        self.taskID = taskID
        self.agentID = agentID
        self.agentName = agentName
        self.machineID = machineID
        self.machineName = machineName
        self.backendName = backendName
        self.placementReason = placementReason
        self.taskTitle = taskTitle
        self.latestStep = latestStep
        self.startedAt = startedAt
        self.isRunning = isRunning
    }
}

/// Full synced control-plane state returned by `GET /api/v1/client/snapshot` so every connected Mac
/// and browser sees the exact same single view in real time.
public struct RemoteFleetSnapshot: Codable, Sendable {
    public let hubName: String
    public let hubURL: String
    public let version: String
    public let generatedAt: Date
    public let machines: [MachineNode]
    public let projects: [Project]
    public let agentsByProject: [String: [AgentProfile]]
    public let tasksByProject: [String: [DelegatedTask]]
    public let chatMessagesByProject: [String: [ChatMessage]]
    public let workFeedByProject: [String: [AgentWorkEntry]]
    public let workLedgerByProject: [String: [WorkLedgerEntry]]
    public let mailByProject: [String: [AgentMailMessage]]
    public let openExceptionsByProject: [String: [ExceptionAlert]]
    public let routinesByProject: [String: [ProjectRoutine]]
    public let sharedStateByProject: [String: [RunSharedStateSummary]]
    public let liveActivities: [LiveDispatchActivity]

    public init(
        hubName: String,
        hubURL: String,
        version: String,
        generatedAt: Date = Date(),
        machines: [MachineNode],
        projects: [Project],
        agentsByProject: [String: [AgentProfile]],
        tasksByProject: [String: [DelegatedTask]],
        chatMessagesByProject: [String: [ChatMessage]],
        workFeedByProject: [String: [AgentWorkEntry]],
        workLedgerByProject: [String: [WorkLedgerEntry]],
        mailByProject: [String: [AgentMailMessage]],
        openExceptionsByProject: [String: [ExceptionAlert]],
        routinesByProject: [String: [ProjectRoutine]],
        sharedStateByProject: [String: [RunSharedStateSummary]] = [:],
        liveActivities: [LiveDispatchActivity]
    ) {
        self.hubName = hubName
        self.hubURL = hubURL
        self.version = version
        self.generatedAt = generatedAt
        self.machines = machines
        self.projects = projects
        self.agentsByProject = agentsByProject
        self.tasksByProject = tasksByProject
        self.chatMessagesByProject = chatMessagesByProject
        self.workFeedByProject = workFeedByProject
        self.workLedgerByProject = workLedgerByProject
        self.mailByProject = mailByProject
        self.openExceptionsByProject = openExceptionsByProject
        self.routinesByProject = routinesByProject
        self.sharedStateByProject = sharedStateByProject
        self.liveActivities = liveActivities
    }
}
