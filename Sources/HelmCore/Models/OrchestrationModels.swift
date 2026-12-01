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

/// Live activity entry for the optional Advanced Fleet View (showing which machine runs what).
public struct LiveDispatchActivity: Identifiable, Sendable, Equatable {
    public let id: UUID
    public let projectID: UUID
    public let agentID: UUID
    public let agentName: String
    public let machineName: String
    public let taskTitle: String
    public var latestStep: String
    public let startedAt: Date
    public var isRunning: Bool

    public init(
        id: UUID = UUID(),
        projectID: UUID,
        agentID: UUID,
        agentName: String,
        machineName: String,
        taskTitle: String,
        latestStep: String,
        startedAt: Date = Date(),
        isRunning: Bool = true
    ) {
        self.id = id
        self.projectID = projectID
        self.agentID = agentID
        self.agentName = agentName
        self.machineName = machineName
        self.taskTitle = taskTitle
        self.latestStep = latestStep
        self.startedAt = startedAt
        self.isRunning = isRunning
    }
}
