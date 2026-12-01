import Foundation

public struct AgentSessionGrant: Sendable, Equatable {
    public let token: String
    public let projectID: UUID
    public let agentID: UUID
    public let agentName: String
    public let dispatchID: UUID
    public let createdAt: Date

    public init(
        token: String,
        projectID: UUID,
        agentID: UUID,
        agentName: String,
        dispatchID: UUID,
        createdAt: Date = Date()
    ) {
        self.token = token
        self.projectID = projectID
        self.agentID = agentID
        self.agentName = agentName
        self.dispatchID = dispatchID
        self.createdAt = createdAt
    }
}

/// Issues scoped, ephemeral bearer tokens for running agent sessions.
/// Scoped tokens can call `/api/v1/agent/*` (team, work, mail, delegate, ask-human),
/// and can NEVER approve holds or alter project trust policies.
public actor AgentSessionTokenRegistry {
    private var grants: [String: AgentSessionGrant] = [:]

    public init() {}

    public func issue(
        projectID: UUID,
        agentID: UUID,
        agentName: String,
        dispatchID: UUID
    ) -> AgentSessionGrant {
        let raw = "hsess_\(UUID().uuidString.replacingOccurrences(of: "-", with: "").lowercased())"
        let grant = AgentSessionGrant(
            token: raw,
            projectID: projectID,
            agentID: agentID,
            agentName: agentName,
            dispatchID: dispatchID
        )
        grants[raw] = grant
        return grant
    }

    public func validate(token: String) -> AgentSessionGrant? {
        grants[token]
    }

    public func revoke(token: String) {
        grants.removeValue(forKey: token)
    }
}
