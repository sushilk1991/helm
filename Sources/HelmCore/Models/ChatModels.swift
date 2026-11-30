import Foundation

public enum ChatChannelKind: Codable, Sendable, Equatable, Hashable {
    case crew
    case direct(agentID: UUID)

    public var channelKey: String {
        switch self {
        case .crew:
            return "crew"
        case .direct(let agentID):
            return "agent:\(agentID.uuidString)"
        }
    }

    public init?(channelKey: String) {
        let trimmed = channelKey.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed == "crew" {
            self = .crew
            return
        }
        if trimmed.hasPrefix("agent:") {
            let uuidPart = String(trimmed.dropFirst("agent:".count))
            if let uuid = UUID(uuidString: uuidPart) {
                self = .direct(agentID: uuid)
                return
            }
        }
        return nil
    }

    public init(from decoder: Decoder) throws {
        let container = try decoder.singleValueContainer()
        let key = try container.decode(String.self)
        guard let parsed = ChatChannelKind(channelKey: key) else {
            throw DecodingError.dataCorruptedError(
                in: container,
                debugDescription: "Invalid ChatChannelKind key: \(key)"
            )
        }
        self = parsed
    }

    public func encode(to encoder: Encoder) throws {
        var container = encoder.singleValueContainer()
        try container.encode(channelKey)
    }
}

public enum ChatSenderKind: String, Codable, Sendable, CaseIterable, Hashable {
    case user
    case agent
    case orchestrator
    case system
}

public struct ChatMessage: Identifiable, Codable, Sendable, Equatable, Hashable {
    public let id: UUID
    public let projectID: UUID
    public let channelKey: String
    public let channelKind: ChatChannelKind
    public let senderKind: ChatSenderKind
    public let senderAgentID: UUID?
    public let senderName: String
    public let content: String
    public let referencedFiles: [String]
    public let relatedTaskID: UUID?
    public let mentionedAgentIDs: [UUID]
    public let createdAt: Date

    public init(
        id: UUID = UUID(),
        projectID: UUID,
        channelKind: ChatChannelKind,
        senderKind: ChatSenderKind,
        senderAgentID: UUID? = nil,
        senderName: String,
        content: String,
        referencedFiles: [String] = [],
        relatedTaskID: UUID? = nil,
        mentionedAgentIDs: [UUID] = [],
        createdAt: Date = Date()
    ) {
        self.id = id
        self.projectID = projectID
        self.channelKey = channelKind.channelKey
        self.channelKind = channelKind
        self.senderKind = senderKind
        self.senderAgentID = senderAgentID
        self.senderName = senderName
        self.content = content
        self.referencedFiles = referencedFiles
        self.relatedTaskID = relatedTaskID
        self.mentionedAgentIDs = mentionedAgentIDs
        self.createdAt = createdAt
    }

    private enum CodingKeys: String, CodingKey {
        case id, projectID, channelKey, channelKind, senderKind, senderAgentID
        case senderName, content, referencedFiles, relatedTaskID, mentionedAgentIDs, createdAt
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        self.id = try c.decode(UUID.self, forKey: .id)
        self.projectID = try c.decode(UUID.self, forKey: .projectID)
        let kind = try c.decode(ChatChannelKind.self, forKey: .channelKind)
        self.channelKind = kind
        self.channelKey = try c.decodeIfPresent(String.self, forKey: .channelKey) ?? kind.channelKey
        self.senderKind = try c.decode(ChatSenderKind.self, forKey: .senderKind)
        self.senderAgentID = try c.decodeIfPresent(UUID.self, forKey: .senderAgentID)
        self.senderName = try c.decode(String.self, forKey: .senderName)
        self.content = try c.decode(String.self, forKey: .content)
        self.referencedFiles = try c.decodeIfPresent([String].self, forKey: .referencedFiles) ?? []
        self.relatedTaskID = try c.decodeIfPresent(UUID.self, forKey: .relatedTaskID)
        self.mentionedAgentIDs = try c.decodeIfPresent([UUID].self, forKey: .mentionedAgentIDs) ?? []
        self.createdAt = try c.decode(Date.self, forKey: .createdAt)
    }

    public func encode(to encoder: Encoder) throws {
        var c = encoder.container(keyedBy: CodingKeys.self)
        try c.encode(id, forKey: .id)
        try c.encode(projectID, forKey: .projectID)
        try c.encode(channelKey, forKey: .channelKey)
        try c.encode(channelKind, forKey: .channelKind)
        try c.encode(senderKind, forKey: .senderKind)
        try c.encodeIfPresent(senderAgentID, forKey: .senderAgentID)
        try c.encode(senderName, forKey: .senderName)
        try c.encode(content, forKey: .content)
        try c.encode(referencedFiles, forKey: .referencedFiles)
        try c.encodeIfPresent(relatedTaskID, forKey: .relatedTaskID)
        try c.encode(mentionedAgentIDs, forKey: .mentionedAgentIDs)
        try c.encode(createdAt, forKey: .createdAt)
    }
}

// MARK: - @mention Parsing

/// Resolves `@AgentName` mentions (case-insensitive; full name or first word) and
/// `@all` / `@everyone` (every agent) from chat content, in mention order.
public func parseMentionedAgentIDs(in content: String, agents: [AgentProfile]) -> [UUID] {
    guard !agents.isEmpty, content.contains("@") else { return [] }
    let lowered = content.lowercased()

    // @all / @everyone fans out to the whole roster.
    if lowered.contains("@all") || lowered.contains("@everyone") {
        // Guard against "@all" being the prefix of a longer handle (e.g. "@allie").
        let isBroadcast = ["@all", "@everyone"].contains { token in
            var searchRange = lowered.startIndex..<lowered.endIndex
            while let r = lowered.range(of: token, range: searchRange) {
                let after = r.upperBound
                if after == lowered.endIndex { return true }
                let next = lowered[after]
                if !next.isLetter && !next.isNumber && next != "_" { return true }
                searchRange = after..<lowered.endIndex
            }
            return false
        }
        if isBroadcast {
            return agents.map(\.id)
        }
    }

    // Collect (position, agentID) for the earliest mention of each agent.
    var earliest: [(index: String.Index, id: UUID)] = []
    var seen: Set<UUID> = []
    for agent in agents {
        let fullName = agent.name.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard !fullName.isEmpty else { continue }
        let firstWord = fullName.split(separator: " ").first.map(String.init) ?? fullName
        let candidates = fullName == firstWord ? [fullName] : [fullName, firstWord]
        var best: String.Index?
        for candidate in candidates {
            let needle = "@" + candidate
            var searchRange = lowered.startIndex..<lowered.endIndex
            while let r = lowered.range(of: needle, range: searchRange) {
                // For first-word matches require a word boundary so "@for" never
                // matches inside "@forge" when that is a different agent's handle.
                if candidate == firstWord, fullName != firstWord {
                    let after = r.upperBound
                    if after < lowered.endIndex {
                        let next = lowered[after]
                        if next.isLetter || next.isNumber || next == "_" {
                            searchRange = after..<lowered.endIndex
                            continue
                        }
                    }
                }
                if best == nil || r.lowerBound < best! {
                    best = r.lowerBound
                }
                break
            }
        }
        if let best, seen.insert(agent.id).inserted {
            earliest.append((index: best, id: agent.id))
        }
    }
    return earliest.sorted { $0.index < $1.index }.map(\.id)
}
