import Foundation
import Observation

public enum ControlPlaneError: Error, Sendable, LocalizedError, Equatable {
    case invalidInput(String)
    case unwritableWorkspace(String)
    case projectNotFound(UUID)
    case duplicateAgentName(String)

    public var errorDescription: String? {
        switch self {
        case .invalidInput(let msg): return "Invalid input: \(msg)"
        case .unwritableWorkspace(let path): return "Workspace is not writable: \(path)"
        case .projectNotFound(let id): return "Project not found: \(id.uuidString)"
        case .duplicateAgentName(let name): return "Agent named '\(name)' already exists in this project."
        }
    }
}

@MainActor
@Observable
public final class HelmControlPlane: Sendable {
    public typealias ChatDispatchHook = @Sendable (
        _ project: Project,
        _ message: ChatMessage,
        _ controlPlane: HelmControlPlane
    ) async throws -> [ChatMessage]

    public internal(set) var projects: [Project] = []
    public internal(set) var openExceptionsByProject: [UUID: [ExceptionAlert]] = [:]
    public internal(set) var agentsByProject: [UUID: [AgentProfile]] = [:]
    public internal(set) var tasksByProject: [UUID: [DelegatedTask]] = [:]
    public internal(set) var chatMessagesByProject: [UUID: [ChatMessage]] = [:]
    public internal(set) var workFeedByProject: [UUID: [AgentWorkEntry]] = [:]
    public internal(set) var routinesByProject: [UUID: [ProjectRoutine]] = [:]
    public internal(set) var machines: [MachineNode] = []
    public internal(set) var tailscaleStatus: TailscaleStatusSnapshot = .unavailable
    public internal(set) var workLedgerByProject: [UUID: [WorkLedgerEntry]] = [:]
    public internal(set) var mailByProject: [UUID: [AgentMailMessage]] = [:]
    public internal(set) var liveActivities: [LiveDispatchActivity] = []

    /// Populates in-memory machine & live dispatch preview state (used by headless snapshots and UI tests).
    public func seedFleetState(machines: [MachineNode], liveActivities: [LiveDispatchActivity] = []) {
        self.machines = machines
        self.liveActivities = liveActivities
    }
    public internal(set) var hubRunning: Bool = false
    public internal(set) var hubPort: UInt16 = HelmHubServer.defaultPort
    public var nextMachineOverrideByMessageID: [UUID: UUID] = [:]

    public var chatDispatchHook: ChatDispatchHook?

    public let database: HelmDatabase
    public let sharedStateStore: SharedStateStore
    public let hubServer: HelmHubServer
    public let nodeClient: HelmNodeClient
    internal let providerRegistry: LLMProviderRegistry
    internal let sandboxExecutor: (any SandboxExecutor)?
    internal let browserService: (any BrowserOCRService)?
    internal let environment: [String: String]
    private var activeRunTasks: [UUID: Task<Void, Never>] = [:]
    private var runGenerationByProject: [UUID: UInt64] = [:]
    private var hasReconciledBoot: Bool = false
    private var bootReconcileTask: Task<Void, Error>?

    public init(
        database: HelmDatabase,
        providerRegistry: LLMProviderRegistry = .makeDefault(),
        sandboxExecutor: (any SandboxExecutor)? = nil,
        browserService: (any BrowserOCRService)? = nil,
        environment: [String: String] = ProcessInfo.processInfo.environment
    ) {
        self.database = database
        self.sharedStateStore = SharedStateStore(database: database)
        self.hubServer = HelmHubServer(database: database)
        self.nodeClient = HelmNodeClient()
        self.providerRegistry = providerRegistry
        self.sandboxExecutor = sandboxExecutor
        self.browserService = browserService
        self.environment = environment
    }

    public convenience init(
        databasePath: String = HelmDatabase.defaultDatabasePath(),
        providerRegistry: LLMProviderRegistry = .makeDefault(),
        sandboxExecutor: (any SandboxExecutor)? = nil,
        browserService: (any BrowserOCRService)? = nil,
        environment: [String: String] = ProcessInfo.processInfo.environment
    ) throws {
        let db = try HelmDatabase(path: databasePath)
        self.init(
            database: db,
            providerRegistry: providerRegistry,
            sandboxExecutor: sandboxExecutor,
            browserService: browserService,
            environment: environment
        )
    }

    // MARK: - Locked Control Plane Surface

    public func createProject(
        name: String,
        goal: String,
        workspaceRoot: URL,
        sandboxTrustPolicy: SandboxTrustPolicy = .standardWorkspace
    ) async throws -> Project {
        let trimmedName = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmedName.isEmpty else {
            throw ControlPlaneError.invalidInput("Project name cannot be empty.")
        }
        let trimmedGoal = goal.trimmingCharacters(in: .whitespacesAndNewlines)

        try Self.validateAndPrepareWorkspace(workspaceRoot)

        let project = Project(
            name: trimmedName,
            goal: trimmedGoal,
            workspaceRoot: workspaceRoot,
            sandboxTrustPolicy: sandboxTrustPolicy
        )
        try await database.insertProject(project)
        try await database.appendEvent(RunEvent(
            projectID: project.id,
            kind: .projectCreated,
            summary: "Created project '\(project.name)'",
            trustLevel: .humanAuthoritative
        ))
        try await refreshSnapshots(projectID: project.id)
        return project
    }

    @discardableResult
    public func updateProjectTrustPolicy(
        projectID: UUID,
        policy: SandboxTrustPolicy
    ) async throws -> Project {
        guard try await database.fetchProject(id: projectID) != nil else {
            throw ControlPlaneError.projectNotFound(projectID)
        }
        try await database.updateProjectTrustPolicy(id: projectID, policy: policy)
        try await database.appendEvent(RunEvent(
            projectID: projectID,
            kind: .sharedStateWritten,
            summary: "Updated project trust policy to \(policy.displayName)",
            trustLevel: .humanAuthoritative
        ))
        try await refreshSnapshots(projectID: projectID)
        guard let updated = try await database.fetchProject(id: projectID) else {
            throw ControlPlaneError.projectNotFound(projectID)
        }
        return updated
    }

    public func addAgent(
        projectID: UUID,
        name: String,
        role: AgentRole,
        goal: String,
        backend: LLMBackendKind,
        capabilities: Set<AgentCapability>? = nil,
        personality: AgentPersonality? = nil,
        personalityNotes: String = "",
        systemPrompt: String? = nil
    ) async throws -> AgentProfile {
        guard try await database.fetchProject(id: projectID) != nil else {
            throw ControlPlaneError.projectNotFound(projectID)
        }
        let trimmedName = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmedName.isEmpty else {
            throw ControlPlaneError.invalidInput("Agent name cannot be empty.")
        }
        let trimmedGoal = goal.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmedGoal.isEmpty else {
            throw ControlPlaneError.invalidInput("Agent goal cannot be empty.")
        }

        let existing = try await database.listAgents(projectID: projectID)
        if existing.contains(where: { $0.name.caseInsensitiveCompare(trimmedName) == .orderedSame }) {
            throw ControlPlaneError.duplicateAgentName(trimmedName)
        }

        let resolvedCapabilities = capabilities ?? AgentProfile.RolePreset.preset(for: role).capabilities
        let agent = AgentProfile(
            projectID: projectID,
            name: trimmedName,
            role: role,
            goal: trimmedGoal,
            personality: personality ?? AgentPersonality.defaultForRole(role),
            personalityNotes: personalityNotes.trimmingCharacters(in: .whitespacesAndNewlines),
            systemPrompt: systemPrompt,
            capabilities: resolvedCapabilities,
            backend: backend
        )
        try await database.insertAgent(agent)
        try await database.appendEvent(RunEvent(
            projectID: projectID,
            agentID: agent.id,
            kind: .agentAdded,
            summary: "Added agent '\(agent.name)' (\(agent.role.rawValue), \(agent.personality.displayName), backend: \(agent.backend.rawValue))",
            trustLevel: .humanAuthoritative
        ))
        try await refreshSnapshots(projectID: projectID)
        return agent
    }

    public func updateAgent(
        agentID: UUID,
        name: String? = nil,
        goal: String? = nil,
        backend: LLMBackendKind? = nil,
        personality: AgentPersonality? = nil,
        personalityNotes: String? = nil,
        capabilities: Set<AgentCapability>? = nil,
        modelOverride: String?? = nil,
        systemPrompt: String? = nil
    ) async throws -> AgentProfile {
        guard var agent = try await database.fetchAgent(id: agentID) else {
            throw HelmDatabaseError.notFound("Agent \(agentID.uuidString)")
        }

        if let name {
            let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmed.isEmpty else {
                throw ControlPlaneError.invalidInput("Agent name cannot be empty.")
            }
            let siblings = try await database.listAgents(projectID: agent.projectID)
            if siblings.contains(where: { $0.id != agent.id && $0.name.caseInsensitiveCompare(trimmed) == .orderedSame }) {
                throw ControlPlaneError.duplicateAgentName(trimmed)
            }
            agent.name = trimmed
        }
        if let goal {
            let trimmed = goal.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmed.isEmpty else {
                throw ControlPlaneError.invalidInput("Agent goal cannot be empty.")
            }
            agent.goal = trimmed
        }
        if let backend { agent.backend = backend }
        if let personality { agent.personality = personality }
        if let personalityNotes {
            agent.personalityNotes = personalityNotes.trimmingCharacters(in: .whitespacesAndNewlines)
        }
        if let capabilities { agent.capabilities = capabilities }
        if let modelOverride { agent.modelOverride = modelOverride }
        if let systemPrompt {
            let trimmedPrompt = systemPrompt.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmedPrompt.isEmpty else {
                throw ControlPlaneError.invalidInput("Agent system prompt cannot be empty.")
            }
            agent.systemPrompt = trimmedPrompt
        }
        agent.updatedAt = Date()

        try await database.updateAgent(agent)
        try await database.appendEvent(RunEvent(
            projectID: agent.projectID,
            agentID: agent.id,
            kind: .agentStateChanged,
            summary: "Updated \(agent.name) (\(agent.personality.displayName), \(agent.backend.rawValue))",
            trustLevel: .humanAuthoritative
        ))
        try await refreshSnapshots(projectID: agent.projectID)
        return agent
    }

    public func startProject(projectID: UUID) async throws {
        guard try await database.fetchProject(id: projectID) != nil else {
            throw ControlPlaneError.projectNotFound(projectID)
        }
        let generation = (runGenerationByProject[projectID] ?? 0) &+ 1
        runGenerationByProject[projectID] = generation

        if let previous = activeRunTasks[projectID] {
            previous.cancel()
            await previous.value
        }

        guard runGenerationByProject[projectID] == generation else {
            return
        }

        let task = Task { [weak self] in
            guard let self else { return }
            do {
                _ = try await self.runProjectUntilSettled(projectID: projectID)
            } catch is CancellationError {
                // Expected on pauseProject or superseding startProject
            } catch {
                await self.recordUnexpectedRunFailure(projectID: projectID, error: error)
            }
            if self.runGenerationByProject[projectID] == generation {
                self.activeRunTasks.removeValue(forKey: projectID)
            }
        }
        activeRunTasks[projectID] = task
    }

    public func pauseProject(projectID: UUID) async throws {
        guard try await database.fetchProject(id: projectID) != nil else {
            throw ControlPlaneError.projectNotFound(projectID)
        }
        let generation = (runGenerationByProject[projectID] ?? 0) &+ 1
        runGenerationByProject[projectID] = generation

        if let previous = activeRunTasks[projectID] {
            previous.cancel()
            await previous.value
        }

        guard runGenerationByProject[projectID] == generation else {
            return
        }

        activeRunTasks.removeValue(forKey: projectID)
        let openExceptions = try await database.listExceptions(projectID: projectID, openOnly: true)
        if openExceptions.isEmpty {
            try await database.updateProjectStatus(id: projectID, status: .paused)
            try await database.appendEvent(RunEvent(
                projectID: projectID,
                kind: .projectPaused,
                summary: "Project paused by operator",
                trustLevel: .humanAuthoritative
            ))
        } else {
            try await database.updateProjectStatus(id: projectID, status: .held)
        }
        try await refreshSnapshots(projectID: projectID)
    }

    @discardableResult
    public func resolveException(exceptionID: UUID, resolution: ExceptionResolution) async throws -> ExceptionAlert {
        let gate = HumanDecisionGate(database: database)
        let resolved = try await gate.resolve(exceptionID: exceptionID, resolution: resolution)

        // If operator explicitly approved an unauthorized capability request, grant the requested capability
        // so resuming the agent doesn't immediately re-trip the exact same hold.
        if resolution == .approve,
           let agentID = resolved.agentID,
           resolved.title.localizedCaseInsensitiveContains("Unauthorized Capability"),
           var agent = try await database.fetchAgent(id: agentID) {
            let lower = resolved.summary.lowercased()
            var changed = false
            if lower.contains("codeexec") || lower.contains("run_command") {
                agent.capabilities.insert(.codeExec)
                changed = true
            }
            if lower.contains("browser") || lower.contains("browser_act") {
                agent.capabilities.insert(.browser)
                agent.capabilities.insert(.ocr)
                changed = true
            }
            if changed {
                agent.updatedAt = Date()
                try await database.updateAgent(agent)
                try await database.appendEvent(RunEvent(
                    projectID: resolved.projectID,
                    agentID: agent.id,
                    kind: .agentStateChanged,
                    summary: "Granted approved capability to \(agent.name)",
                    trustLevel: .humanAuthoritative
                ))
            }
        }

        try await refreshSnapshots(projectID: resolved.projectID)
        return resolved
    }

    public func simulateCondition(projectID: UUID, kind: SimulatedConditionKind) async throws {
        guard try await database.fetchProject(id: projectID) != nil else {
            throw ControlPlaneError.projectNotFound(projectID)
        }
        let generation = (runGenerationByProject[projectID] ?? 0) &+ 1
        runGenerationByProject[projectID] = generation

        if let previous = activeRunTasks[projectID] {
            previous.cancel()
            await previous.value
        }

        guard runGenerationByProject[projectID] == generation else {
            return
        }

        let simTask = Task { @MainActor [weak self] () -> Result<Void, Error> in
            guard let self else { return .success(()) }
            do {
                _ = try await self.runProjectUntilSettled(
                    projectID: projectID,
                    maxSteps: nil,
                    simulatedCondition: kind
                )
                return .success(())
            } catch {
                return .failure(error)
            }
        }
        let trackedTask = Task { @MainActor [weak self] in
            _ = await withTaskCancellationHandler {
                await simTask.value
            } onCancel: {
                simTask.cancel()
            }
            if let self, self.runGenerationByProject[projectID] == generation {
                self.activeRunTasks.removeValue(forKey: projectID)
            }
        }
        activeRunTasks[projectID] = trackedTask
        let result = await simTask.value
        await trackedTask.value
        if case .failure(let error) = result, !(error is CancellationError) {
            throw error
        }
    }

    private func recordUnexpectedRunFailure(projectID: UUID, error: Error) async {
        let gate = HumanDecisionGate(database: database)
        let alert = ExceptionAlert(
            projectID: projectID,
            kind: .providerFailure,
            severity: .critical,
            title: "Orchestrator Execution Error",
            summary: error.localizedDescription,
            suggestedOptions: ["retry", "redirect", "abort"],
            dedupKey: "run_failure:\(projectID.uuidString):\(error.localizedDescription.prefix(64))"
        )
        _ = try? await gate.triggerHold(alert: alert)
        try? await database.appendEvent(RunEvent(
            projectID: projectID,
            kind: .exceptionRaised,
            summary: "Unexpected orchestrator run failure: \(error.localizedDescription)",
            trustLevel: .orchestratorVerified
        ))
        try? await refreshSnapshots(projectID: projectID)
    }

    // MARK: - Execution & Queries

    public func runProjectUntilSettled(
        projectID: UUID,
        maxSteps: Int? = nil,
        simulatedCondition: SimulatedConditionKind? = nil
    ) async throws -> ProjectRunReport {
        guard try await database.fetchProject(id: projectID) != nil else {
            throw ControlPlaneError.projectNotFound(projectID)
        }
        try await reconcileBootIfNeeded()
        let orchestrator = OrchestratorActor(
            projectID: projectID,
            database: database,
            sharedStateStore: sharedStateStore,
            providerRegistry: providerRegistry,
            sandboxExecutor: sandboxExecutor,
            browserService: browserService,
            hubServer: hubServer,
            onLiveStep: { [weak self] dispatchID, machineName, step in
                Task { @MainActor in
                    self?.recordLiveStep(dispatchID: dispatchID, projectID: projectID, machineName: machineName, step: step)
                }
            },
            environment: environment
        )
        let report = try await orchestrator.run(maxSteps: maxSteps, simulatedCondition: simulatedCondition)
        try await refreshSnapshots(projectID: projectID)
        return report
    }

    public func listProjects() async throws -> [Project] {
        let list = try await database.listProjects()
        self.projects = list
        return list
    }

    public func fetchProject(id: UUID) async throws -> Project? {
        try await database.fetchProject(id: id)
    }

    public func listAgents(projectID: UUID) async throws -> [AgentProfile] {
        guard try await database.fetchProject(id: projectID) != nil else {
            throw ControlPlaneError.projectNotFound(projectID)
        }
        let list = try await database.listAgents(projectID: projectID)
        self.agentsByProject[projectID] = list
        return list
    }

    public func listTasks(projectID: UUID) async throws -> [DelegatedTask] {
        guard try await database.fetchProject(id: projectID) != nil else {
            throw ControlPlaneError.projectNotFound(projectID)
        }
        let list = try await database.listTasks(projectID: projectID)
        self.tasksByProject[projectID] = list
        return list
    }

    public func listSharedState(projectID: UUID) async throws -> [RunSharedStateSummary] {
        guard try await database.fetchProject(id: projectID) != nil else {
            throw ControlPlaneError.projectNotFound(projectID)
        }
        let entries = try await database.listSharedState(projectID: projectID, scope: .projectShared)
        return entries.map(RunSharedStateSummary.init(from:))
    }

    public func listExceptions(projectID: UUID, openOnly: Bool = false) async throws -> [ExceptionAlert] {
        guard try await database.fetchProject(id: projectID) != nil else {
            throw ControlPlaneError.projectNotFound(projectID)
        }
        let list = try await database.listExceptions(projectID: projectID, openOnly: openOnly)
        if openOnly {
            self.openExceptionsByProject[projectID] = list
        }
        return list
    }

    public func listEvents(projectID: UUID, limit: Int = 1_000) async throws -> [RunEvent] {
        try await database.listEvents(projectID: projectID, limit: limit)
    }

    // MARK: - Chat & Live Work Feed

    public static func makeOrchestratedChatDispatchHook() -> ChatDispatchHook {
        { project, incoming, controlPlane in
            let machineOverride = await MainActor.run {
                controlPlane.nextMachineOverrideByMessageID.removeValue(forKey: incoming.id)
            }
            let orchestrator = OrchestratorActor(
                projectID: project.id,
                database: controlPlane.database,
                sharedStateStore: controlPlane.sharedStateStore,
                providerRegistry: controlPlane.providerRegistry,
                sandboxExecutor: controlPlane.sandboxExecutor,
                browserService: controlPlane.browserService,
                hubServer: controlPlane.hubServer,
                onLiveStep: { [weak controlPlane] dispatchID, machineName, step in
                    Task { @MainActor in
                        controlPlane?.recordLiveStep(dispatchID: dispatchID, projectID: project.id, machineName: machineName, step: step)
                    }
                },
                environment: controlPlane.environment
            )
            return try await orchestrator.handleChatMessage(incoming, machineOverrideID: machineOverride)
        }
    }

    public func enableAutonomousChatDispatch() {
        self.chatDispatchHook = Self.makeOrchestratedChatDispatchHook()
    }

    @discardableResult
    public func sendChatMessageAndWait(
        projectID: UUID,
        channel: ChatChannelKind,
        content: String,
        senderKind: ChatSenderKind = .user,
        senderAgentID: UUID? = nil,
        senderName: String? = nil,
        referencedFiles: [String] = [],
        relatedTaskID: UUID? = nil,
        mentionedAgentIDs: [UUID] = [],
        messageID: UUID = UUID()
    ) async throws -> ChatMessage {
        let overrideHook: ChatDispatchHook? = (chatDispatchHook == nil && senderKind == .user)
            ? Self.makeOrchestratedChatDispatchHook()
            : nil
        let message = try await sendChatMessageImpl(
            projectID: projectID,
            channel: channel,
            content: content,
            senderKind: senderKind,
            senderAgentID: senderAgentID,
            senderName: senderName,
            referencedFiles: referencedFiles,
            relatedTaskID: relatedTaskID,
            mentionedAgentIDs: mentionedAgentIDs,
            dispatchHookOverride: overrideHook,
            messageID: messageID
        )
        try await refreshSnapshots(projectID: projectID)
        return message
    }

    public func listChatMessages(
        projectID: UUID,
        channel: ChatChannelKind? = nil,
        limit: Int = 200
    ) async throws -> [ChatMessage] {
        guard try await database.fetchProject(id: projectID) != nil else {
            throw ControlPlaneError.projectNotFound(projectID)
        }
        let messages = try await database.listChatMessages(
            projectID: projectID,
            channel: channel,
            limit: limit
        )
        if channel == nil {
            self.chatMessagesByProject[projectID] = messages
        }
        return messages
    }

    @discardableResult
    public func appendChatMessage(_ message: ChatMessage) async throws -> ChatMessage {
        guard try await database.fetchProject(id: message.projectID) != nil else {
            throw ControlPlaneError.projectNotFound(message.projectID)
        }
        let agents = try await database.listAgents(projectID: message.projectID)
        try await validateChatMessageFields(
            projectID: message.projectID,
            channel: message.channelKind,
            content: message.content,
            senderAgentID: message.senderAgentID,
            relatedTaskID: message.relatedTaskID,
            agents: agents
        )
        try await database.insertChatMessage(message)
        self.chatMessagesByProject[message.projectID] = try await database.listChatMessages(
            projectID: message.projectID,
            channel: nil,
            limit: 200
        )
        return message
    }

    @discardableResult
    public func sendChatMessage(
        projectID: UUID,
        channel: ChatChannelKind,
        content: String,
        senderKind: ChatSenderKind = .user,
        senderAgentID: UUID? = nil,
        senderName: String? = nil,
        referencedFiles: [String] = [],
        relatedTaskID: UUID? = nil,
        mentionedAgentIDs: [UUID] = [],
        messageID: UUID = UUID()
    ) async throws -> ChatMessage {
        try await sendChatMessageImpl(
            projectID: projectID,
            channel: channel,
            content: content,
            senderKind: senderKind,
            senderAgentID: senderAgentID,
            senderName: senderName,
            referencedFiles: referencedFiles,
            relatedTaskID: relatedTaskID,
            mentionedAgentIDs: mentionedAgentIDs,
            dispatchHookOverride: nil,
            messageID: messageID
        )
    }

    private func sendChatMessageImpl(
        projectID: UUID,
        channel: ChatChannelKind,
        content: String,
        senderKind: ChatSenderKind,
        senderAgentID: UUID?,
        senderName: String?,
        referencedFiles: [String],
        relatedTaskID: UUID?,
        mentionedAgentIDs: [UUID] = [],
        dispatchHookOverride: ChatDispatchHook?,
        messageID: UUID = UUID()
    ) async throws -> ChatMessage {
        guard let project = try await database.fetchProject(id: projectID) else {
            throw ControlPlaneError.projectNotFound(projectID)
        }
        if senderKind == .user { try await database.requireNoPendingDelivery(projectID: projectID) }
        let trimmedContent = content.trimmingCharacters(in: .whitespacesAndNewlines)
        let agents = try await database.listAgents(projectID: projectID)
        try await validateChatMessageFields(
            projectID: projectID,
            channel: channel,
            content: trimmedContent,
            senderAgentID: senderAgentID,
            relatedTaskID: relatedTaskID,
            agents: agents
        )

        let resolvedSenderName: String
        if let senderName {
            let trimmedSender = senderName.trimmingCharacters(in: .whitespacesAndNewlines)
            if !trimmedSender.isEmpty {
                resolvedSenderName = trimmedSender
            } else {
                resolvedSenderName = Self.defaultSenderName(
                    senderKind: senderKind,
                    senderAgentID: senderAgentID,
                    agents: agents
                )
            }
        } else {
            resolvedSenderName = Self.defaultSenderName(
                senderKind: senderKind,
                senderAgentID: senderAgentID,
                agents: agents
            )
        }

        let resolvedMentions: [UUID]
        if !mentionedAgentIDs.isEmpty {
            resolvedMentions = mentionedAgentIDs.filter { id in agents.contains(where: { $0.id == id }) }
        } else if channel == .crew {
            resolvedMentions = parseMentionedAgentIDs(in: trimmedContent, agents: agents)
        } else {
            resolvedMentions = []
        }

        let message = ChatMessage(
            id: messageID,
            projectID: projectID,
            channelKind: channel,
            senderKind: senderKind,
            senderAgentID: senderAgentID,
            senderName: resolvedSenderName,
            content: trimmedContent,
            referencedFiles: referencedFiles,
            relatedTaskID: relatedTaskID,
            mentionedAgentIDs: resolvedMentions
        )
        try await database.insertChatMessage(message)
        self.chatMessagesByProject[projectID] = try await database.listChatMessages(
            projectID: projectID,
            channel: nil,
            limit: 200
        )

        let effectiveHook = dispatchHookOverride ?? chatDispatchHook
        if senderKind == .user, let hook = effectiveHook {
            let replies = try await hook(project, message, self)
            if !replies.isEmpty {
                let currentAgents = try await database.listAgents(projectID: projectID)
                var unpersistedReplies: [ChatMessage] = []
                var seenReplyIDs: Set<UUID> = []
                for reply in replies {
                    guard reply.projectID == projectID else {
                        throw ControlPlaneError.invalidInput(
                            "Chat reply project '\(reply.projectID.uuidString)' does not match project '\(projectID.uuidString)'."
                        )
                    }
                    if let existing = try await database.fetchChatMessage(id: reply.id) {
                        guard existing.projectID == projectID else {
                            throw ControlPlaneError.invalidInput(
                                "Existing chat reply '\(reply.id.uuidString)' does not belong to project '\(projectID.uuidString)'."
                            )
                        }
                        continue
                    }
                    try await validateChatMessageFields(
                        projectID: projectID,
                        channel: reply.channelKind,
                        content: reply.content,
                        senderAgentID: reply.senderAgentID,
                        relatedTaskID: reply.relatedTaskID,
                        agents: currentAgents
                    )
                    if seenReplyIDs.insert(reply.id).inserted {
                        unpersistedReplies.append(reply)
                    }
                }
                for reply in unpersistedReplies {
                    try await database.insertChatMessage(reply)
                }
                self.chatMessagesByProject[projectID] = try await database.listChatMessages(
                    projectID: projectID,
                    channel: nil,
                    limit: 200
                )
            }
        }

        return message
    }

    private func validateChatMessageFields(
        projectID: UUID,
        channel: ChatChannelKind,
        content: String,
        senderAgentID: UUID?,
        relatedTaskID: UUID?,
        agents: [AgentProfile]
    ) async throws {
        let trimmed = content.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else {
            throw ControlPlaneError.invalidInput("Chat message content cannot be empty.")
        }
        if case .direct(let targetAgentID) = channel {
            guard agents.contains(where: { $0.id == targetAgentID }) else {
                throw ControlPlaneError.invalidInput("Target agent '\(targetAgentID.uuidString)' does not belong to project.")
            }
        }
        if let senderAgentID {
            guard agents.contains(where: { $0.id == senderAgentID }) else {
                throw ControlPlaneError.invalidInput("Sender agent '\(senderAgentID.uuidString)' does not belong to project.")
            }
        }
        if let relatedTaskID {
            guard let task = try await database.fetchTask(id: relatedTaskID),
                  task.projectID == projectID else {
                throw ControlPlaneError.invalidInput("Related task '\(relatedTaskID.uuidString)' does not belong to project.")
            }
        }
    }

    public func listAgentWorkFeed(
        projectID: UUID,
        agentID: UUID? = nil,
        limit: Int = 200
    ) async throws -> [AgentWorkEntry] {
        guard try await database.fetchProject(id: projectID) != nil else {
            throw ControlPlaneError.projectNotFound(projectID)
        }
        let entries = try await database.listAgentWorkEntries(
            projectID: projectID,
            agentID: agentID,
            limit: limit
        )
        if agentID == nil {
            self.workFeedByProject[projectID] = entries
        }
        return entries
    }

    @discardableResult
    public func recordAgentWorkEntry(_ entry: AgentWorkEntry) async throws -> AgentWorkEntry {
        guard try await database.fetchProject(id: entry.projectID) != nil else {
            throw ControlPlaneError.projectNotFound(entry.projectID)
        }
        let trimmedSummary = entry.summary.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmedSummary.isEmpty else {
            throw ControlPlaneError.invalidInput("Agent work entry summary cannot be empty.")
        }
        guard entry.stepNumber >= 0 else {
            throw ControlPlaneError.invalidInput("Agent work entry step number cannot be negative.")
        }
        let agents = try await database.listAgents(projectID: entry.projectID)
        guard agents.contains(where: { $0.id == entry.agentID }) else {
            throw ControlPlaneError.invalidInput("Agent '\(entry.agentID.uuidString)' does not belong to project.")
        }
        if let taskID = entry.taskID {
            guard let task = try await database.fetchTask(id: taskID),
                  task.projectID == entry.projectID else {
                throw ControlPlaneError.invalidInput("Task '\(taskID.uuidString)' does not belong to project.")
            }
        }
        try await database.insertAgentWorkEntry(entry)
        self.workFeedByProject[entry.projectID] = try await database.listAgentWorkEntries(
            projectID: entry.projectID,
            agentID: nil,
            limit: 200
        )
        return entry
    }

    private static func defaultSenderName(
        senderKind: ChatSenderKind,
        senderAgentID: UUID?,
        agents: [AgentProfile]
    ) -> String {
        switch senderKind {
        case .user:
            return "You"
        case .agent, .orchestrator:
            if let senderAgentID, let match = agents.first(where: { $0.id == senderAgentID }) {
                return match.name
            }
            return senderKind == .orchestrator ? "Helm Orchestrator" : "Agent"
        case .system:
            return "Helm"
        }
    }

    public func reloadFromStore() async throws {
        try await reconcileBootIfNeeded()
        let loaded = try await database.listProjects()
        self.projects = loaded
        for project in loaded {
            self.agentsByProject[project.id] = try await database.listAgents(projectID: project.id)
            self.tasksByProject[project.id] = try await database.listTasks(projectID: project.id)
            self.openExceptionsByProject[project.id] = try await database.listExceptions(projectID: project.id, openOnly: true)
            self.chatMessagesByProject[project.id] = try await database.listChatMessages(projectID: project.id, channel: nil, limit: 200)
            self.workFeedByProject[project.id] = try await database.listAgentWorkEntries(projectID: project.id, agentID: nil, limit: 200)
            self.routinesByProject[project.id] = try await database.listRoutines(projectID: project.id)
            self.workLedgerByProject[project.id] = try await database.listWorkLedger(projectID: project.id, afterSeq: 0, limit: 60)
            self.mailByProject[project.id] = try await database.listProjectMail(projectID: project.id, limit: 60)
        }
        self.machines = try await database.listMachines()
    }

    private func reconcileBootIfNeeded() async throws {
        if hasReconciledBoot { return }
        if let existingTask = bootReconcileTask {
            try await existingTask.value
            return
        }
        let db = self.database
        let task = Task {
            _ = try await db.reconcileOrphanedRunsOnBoot()
        }
        bootReconcileTask = task
        do {
            try await task.value
            hasReconciledBoot = true
            bootReconcileTask = nil
        } catch {
            bootReconcileTask = nil
            throw error
        }
    }

    private func refreshSnapshots(projectID: UUID) async throws {
        self.projects = try await database.listProjects()
        self.agentsByProject[projectID] = try await database.listAgents(projectID: projectID)
        self.tasksByProject[projectID] = try await database.listTasks(projectID: projectID)
        self.openExceptionsByProject[projectID] = try await database.listExceptions(projectID: projectID, openOnly: true)
        self.chatMessagesByProject[projectID] = try await database.listChatMessages(projectID: projectID, channel: nil, limit: 200)
        self.workFeedByProject[projectID] = try await database.listAgentWorkEntries(projectID: projectID, agentID: nil, limit: 200)
        self.routinesByProject[projectID] = try await database.listRoutines(projectID: projectID)
        self.workLedgerByProject[projectID] = try await database.listWorkLedger(projectID: projectID, afterSeq: 0, limit: 60)
        self.mailByProject[projectID] = try await database.listProjectMail(projectID: projectID, limit: 60)
        self.machines = try await database.listMachines()
    }

    private static func validateAndPrepareWorkspace(_ workspaceRoot: URL) throws {
        let fm = FileManager.default
        let path = workspaceRoot.path
        var isDir: ObjCBool = false
        if fm.fileExists(atPath: path, isDirectory: &isDir) {
            guard isDir.boolValue else {
                throw ControlPlaneError.unwritableWorkspace("\(path) exists and is not a directory")
            }
        } else {
            do {
                try fm.createDirectory(at: workspaceRoot, withIntermediateDirectories: true)
            } catch {
                throw ControlPlaneError.unwritableWorkspace("\(path): \(error.localizedDescription)")
            }
        }

        guard fm.isWritableFile(atPath: path) else {
            throw ControlPlaneError.unwritableWorkspace("\(path) is read-only or not writable")
        }

        // Verify actual write capability with an ephemeral probe file (handles POSIX chmod 0555 & ACLs)
        let probeURL = workspaceRoot.appendingPathComponent(".helm_write_probe_\(UUID().uuidString)")
        do {
            try Data("ok".utf8).write(to: probeURL)
            try? fm.removeItem(at: probeURL)
        } catch {
            throw ControlPlaneError.unwritableWorkspace("\(path): \(error.localizedDescription)")
        }
    }
    // MARK: - Routines

    @discardableResult
    public func createRoutine(_ routine: ProjectRoutine) async throws -> ProjectRoutine {
        guard try await database.fetchProject(id: routine.projectID) != nil else {
            throw ControlPlaneError.projectNotFound(routine.projectID)
        }
        var routine = routine
        routine.title = routine.title.trimmingCharacters(in: .whitespacesAndNewlines)
        routine.prompt = routine.prompt.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !routine.title.isEmpty else {
            throw ControlPlaneError.invalidInput("Routine title cannot be empty.")
        }
        guard !routine.prompt.isEmpty else {
            throw ControlPlaneError.invalidInput("Routine prompt cannot be empty.")
        }
        let agents = try await database.listAgents(projectID: routine.projectID)
        routine.targetAgentIDs = routine.targetAgentIDs.filter { id in agents.contains(where: { $0.id == id }) }
        if routine.isEnabled, routine.nextRunAt == nil {
            routine.nextRunAt = routine.schedule.nextFireDate(after: Date())
        }
        try await database.insertRoutine(routine)
        try await database.appendEvent(RunEvent(
            projectID: routine.projectID,
            kind: .sharedStateWritten,
            summary: "Created routine '\(routine.title)' (\(routine.schedule.humanDisplayString))",
            trustLevel: .humanAuthoritative
        ))
        try await refreshSnapshots(projectID: routine.projectID)
        return routine
    }

    @discardableResult
    public func updateRoutine(_ routine: ProjectRoutine) async throws -> ProjectRoutine {
        guard let existing = try await database.fetchRoutine(id: routine.id) else {
            throw HelmDatabaseError.notFound("Routine \(routine.id.uuidString)")
        }
        var routine = routine
        routine.title = routine.title.trimmingCharacters(in: .whitespacesAndNewlines)
        routine.prompt = routine.prompt.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !routine.title.isEmpty else {
            throw ControlPlaneError.invalidInput("Routine title cannot be empty.")
        }
        guard !routine.prompt.isEmpty else {
            throw ControlPlaneError.invalidInput("Routine prompt cannot be empty.")
        }
        let agents = try await database.listAgents(projectID: existing.projectID)
        routine.targetAgentIDs = routine.targetAgentIDs.filter { id in agents.contains(where: { $0.id == id }) }
        // Recompute the next fire when the schedule or enabled flag changes.
        if routine.schedule != existing.schedule || routine.isEnabled != existing.isEnabled {
            routine.nextRunAt = routine.isEnabled ? routine.schedule.nextFireDate(after: Date()) : nil
        }
        routine.updatedAt = Date()
        try await database.updateRoutine(routine)
        try await refreshSnapshots(projectID: existing.projectID)
        return routine
    }

    public func deleteRoutine(id: UUID) async throws {
        guard let existing = try await database.fetchRoutine(id: id) else {
            throw HelmDatabaseError.notFound("Routine \(id.uuidString)")
        }
        try await database.deleteRoutine(id: id)
        try await refreshSnapshots(projectID: existing.projectID)
    }

    public func listRoutines(projectID: UUID) async throws -> [ProjectRoutine] {
        guard try await database.fetchProject(id: projectID) != nil else {
            throw ControlPlaneError.projectNotFound(projectID)
        }
        let list = try await database.listRoutines(projectID: projectID)
        self.routinesByProject[projectID] = list
        return list
    }

    public func listRoutineRuns(routineID: UUID, limit: Int = 20) async throws -> [RoutineRunRecord] {
        try await database.listRoutineRuns(routineID: routineID, limit: limit)
    }

    @discardableResult
    public func runRoutineNow(routineID: UUID) async throws -> RoutineRunRecord {
        guard var routine = try await database.fetchRoutine(id: routineID) else {
            throw HelmDatabaseError.notFound("Routine \(routineID.uuidString)")
        }
        guard let project = try await database.fetchProject(id: routine.projectID) else {
            throw ControlPlaneError.projectNotFound(routine.projectID)
        }
        let agents = try await database.listAgents(projectID: project.id)
        let targets = routine.targetAgentIDs.filter { id in agents.contains(where: { $0.id == id }) }

        var run = RoutineRunRecord(routineID: routine.id, projectID: project.id, status: "running", summary: "Running \(routine.title)…")
        try await database.insertRoutineRun(run)

        let startedAt = run.startedAt
        do {
            _ = try await sendChatMessageAndWait(
                projectID: project.id,
                channel: .crew,
                content: routine.prompt,
                senderKind: .user,
                senderName: "Routine · \(routine.title)",
                mentionedAgentIDs: targets
            )
            let messages = try await database.listChatMessages(projectID: project.id, channel: .crew, limit: 50)
            let replies = messages.filter { $0.createdAt >= startedAt && $0.senderKind != .user }
            let summaryBody = replies.isEmpty
                ? "Routine dispatched to Team Chat."
                : replies.map { "\($0.senderName): \(String($0.content.prefix(280)))" }.joined(separator: "\n\n")
            let receiptPath = try Self.writeRoutineReceipt(
                routine: routine,
                project: project,
                status: "completed",
                summary: summaryBody,
                startedAt: startedAt,
                agentNames: targets.compactMap { id in agents.first(where: { $0.id == id })?.name }
            )
            run.completedAt = Date()
            run.status = "completed"
            run.summary = summaryBody
            run.receiptRelativePath = receiptPath
            try await database.updateRoutineRun(run)

            routine.lastRunAt = startedAt
            routine.lastRunStatus = "completed"
            routine.lastRunSummary = String(summaryBody.prefix(500))
            routine.nextRunAt = routine.isEnabled ? routine.schedule.nextFireDate(after: Date()) : nil
            routine.updatedAt = Date()
            try await database.updateRoutine(routine)
            try await refreshSnapshots(projectID: project.id)
            return run
        } catch {
            let failureSummary = error.localizedDescription
            let receiptPath = try? Self.writeRoutineReceipt(
                routine: routine,
                project: project,
                status: "failed",
                summary: failureSummary,
                startedAt: startedAt,
                agentNames: targets.compactMap { id in agents.first(where: { $0.id == id })?.name }
            )
            run.completedAt = Date()
            run.status = "failed"
            run.summary = failureSummary
            run.receiptRelativePath = receiptPath
            try? await database.updateRoutineRun(run)
            routine.lastRunAt = startedAt
            routine.lastRunStatus = "failed"
            routine.lastRunSummary = String(failureSummary.prefix(500))
            routine.nextRunAt = routine.isEnabled ? routine.schedule.nextFireDate(after: Date()) : nil
            routine.updatedAt = Date()
            try? await database.updateRoutine(routine)
            try? await refreshSnapshots(projectID: project.id)
            throw error
        }
    }

    private static func writeRoutineReceipt(
        routine: ProjectRoutine,
        project: Project,
        status: String,
        summary: String,
        startedAt: Date,
        agentNames: [String]
    ) throws -> String {
        let relativePath = ".helm/routines/\(routine.receiptSlug).md"
        let dir = project.workspaceRoot.appendingPathComponent(".helm/routines", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let formatter = ISO8601DateFormatter()
        let agentsLine = agentNames.isEmpty ? "Team Chat (coordinator)" : agentNames.joined(separator: ", ")
        let nextLine = routine.schedule.nextFireDate(after: Date()).map { formatter.string(from: $0) } ?? "—"
        let body = """
        # \(routine.title)

        - **Project:** \(project.name)
        - **Schedule:** \(routine.schedule.humanDisplayString)
        - **Agents:** \(agentsLine)
        - **Last run:** \(formatter.string(from: startedAt))
        - **Status:** \(status)
        - **Next run:** \(nextLine)

        ## Prompt

        \(routine.prompt)

        ## Latest Result

        \(summary)
        """
        try body.write(to: dir.appendingPathComponent("\(routine.receiptSlug).md"), atomically: true, encoding: .utf8)
        return relativePath
    }

}
