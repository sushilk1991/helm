import Foundation

extension HelmControlPlane {

    // MARK: - Hub Lifecycle & Tailscale Fleet

    func makeHubDelegate() -> HelmHubDelegate {
        HelmHubDelegate(
            onDelegateTask: { [weak self] projectID, targetAgentID, targetMachineID, prompt, fromAgentName in
                guard let self else { return "Hub unavailable." }
                return try await self.executeDelegatedSubtask(
                    projectID: projectID,
                    targetAgentID: targetAgentID,
                    targetMachineID: targetMachineID,
                    prompt: prompt,
                    fromAgentName: fromAgentName
                )
            },
            onMailSent: { [weak self] mail in
                guard let self else { return }
                await self.handleIncomingAgentMail(mail)
            },
            onAskHuman: { [weak self] projectID, agentID, question in
                guard let self else { return }
                try await self.raiseAgentQuestionHold(projectID: projectID, agentID: agentID, question: question)
            },
            onLiveDispatchEvent: { [weak self] dispatchID, machineName, step in
                await MainActor.run {
                    self?.recordLiveStep(dispatchID: dispatchID, projectID: nil, machineName: machineName, step: step)
                }
            },
            onDispatchCompleted: { [weak self] dispatchID, ok, output, touchedFiles in
                guard let self else { return }
                await self.handleRemoteDispatchCompletion(dispatchID: dispatchID, ok: ok, output: output, touchedFiles: touchedFiles)
            },
            onTriggerWebhookRoutine: { [weak self] routineID, payload in
                guard let self else { return "Hub unavailable." }
                return try await self.triggerWebhookRoutine(routineID: routineID, payload: payload)
            },
            onMachineStateChanged: { [weak self] in
                guard let self else { return }
                await MainActor.run {
                    _ = Task { try? await self.reloadMachines() }
                }
            },
            onClientSnapshot: { [weak self] in
                guard let self else { return nil }
                return await self.buildClientSnapshotData()
            },
            onClientSendChat: { [weak self] projectID, channelRaw, content, machineOverrideID in
                guard let self else { return ["ok": "false", "error": "Hub unavailable."] }
                return try await self.handleClientSendChat(
                    projectID: projectID,
                    channelRaw: channelRaw,
                    content: content,
                    machineOverrideID: machineOverrideID
                )
            },
            onClientRerouteTask: { [weak self] projectID, taskID, targetMachineID, promptOverride, channelRaw, agentID in
                guard let self else { return ["ok": "false", "error": "Hub unavailable."] }
                return try await self.handleClientRerouteTask(
                    projectID: projectID,
                    taskID: taskID,
                    targetMachineID: targetMachineID,
                    promptOverride: promptOverride,
                    channelRaw: channelRaw,
                    agentID: agentID
                )
            },
            onClientResolveException: { [weak self] exceptionID, action, note in
                guard let self else { return }
                let res: ExceptionResolution
                switch action.lowercased() {
                case "approve": res = .approve
                case "retry": res = .retry
                case "redirect": res = .redirect(note: note ?? "Continue with updated guidance.")
                case "abort": res = .abort
                default: throw ControlPlaneError.invalidInput("Unknown resolution.")
                }
                let resolved = try await self.resolveException(exceptionID: exceptionID, resolution: res)
                if res != .abort, let taskID = resolved.taskID,
                   let task = try await self.database.fetchTask(id: taskID),
                   task.status == .queued, task.taskKind == .delivery,
                   try await self.database.listExceptions(projectID: resolved.projectID, openOnly: true).isEmpty {
                    try await self.startProject(projectID: resolved.projectID)
                }
            },
            onClientSetAgentMachine: { [weak self] agentID, machineID in
                guard let self else { return }
                try await self.setAgentPreferredMachine(agentID: agentID, machineID: machineID)
            },
            onClientCancelTask: { [weak self] taskID in
                guard let self else { return }
                try await self.cancelOrDismissTask(taskID: taskID)
            },
            onClientRecover: { [weak self] projectID, revision in
                guard let self else { return false }
                return try await self.recoverProject(projectID, revision: revision)
            },
            onClientAddMemoryNote: { [weak self] projectID, title, content, isRule in
                guard let self else { return }
                try await self.addHumanMemoryNote(projectID: projectID, title: title, content: content, isRule: isRule)
            },
            onClientSaveRoutine: { [weak self] bodyData in
                guard let self else { throw ControlPlaneError.invalidInput("Hub unavailable.") }
                let routine = try HelmJSON.makeDecoder().decode(ProjectRoutine.self, from: bodyData)
                guard routine.mode == .chat, try await self.database.fetchRoutine(id: routine.id)?.mode ?? .chat == .chat else {
                    throw ControlPlaneError.invalidInput("Configure goal loops on the hub Mac.")
                }
                let saved: ProjectRoutine
                if (try? await self.database.fetchRoutine(id: routine.id)) != nil {
                    saved = try await self.updateRoutine(routine)
                } else {
                    saved = try await self.createRoutine(routine)
                }
                return try HelmJSON.makeEncoder().encode(saved)
            },
            onClientDeleteRoutine: { [weak self] routineID in
                guard let self else { return }
                guard try await self.database.fetchRoutine(id: routineID)?.mode == .chat else {
                    throw ControlPlaneError.invalidInput("Delete goal loops on the hub Mac.")
                }
                try await self.deleteRoutine(id: routineID)
            },
            onClientRunRoutine: { [weak self] routineID in
                guard let self else { throw ControlPlaneError.invalidInput("Hub unavailable.") }
                guard try await self.database.fetchRoutine(id: routineID)?.mode == .chat else {
                    throw ControlPlaneError.invalidInput("Start goal loops on the hub Mac.")
                }
                let run = try await self.runRoutineNow(routineID: routineID)
                return try HelmJSON.makeEncoder().encode(run)
            }
        )
    }

    public func startHub(port: UInt16 = HelmHubServer.defaultPort) async {
        await hubServer.setDelegate(makeHubDelegate())
        do {
            try await hubServer.start(preferredPort: port)
            self.hubRunning = await hubServer.isRunning
            self.hubPort = await hubServer.port
        } catch {
            // Try ephemeral port if 7420 is already occupied (e.g. second instance / tests)
            try? await hubServer.start(preferredPort: 0)
            self.hubRunning = await hubServer.isRunning
            self.hubPort = await hubServer.port
        }
        await refreshTailscaleAndMachines()
    }

    public func stopHub() async {
        await hubServer.stop()
        self.hubRunning = false
    }

    public func reloadMachines() async throws {
        var loaded = try await database.listMachines()
        // Mark remote machines offline if no heartbeat for >90s
        let now = Date()
        for idx in loaded.indices where loaded[idx].role == .remote && loaded[idx].status == .online {
            if let last = loaded[idx].lastSeenAt, now.timeIntervalSince(last) > 90 {
                loaded[idx].status = .offline
                try? await database.upsertMachine(loaded[idx])
            }
        }
        self.machines = loaded
    }

    public func refreshTailscaleAndMachines() async {
        let ts = await TailscaleDiscovery.discover()
        self.tailscaleStatus = ts

        let existing = (try? await database.listMachines()) ?? []
        let localHost = ts.selfDNSName ?? Host.current().localizedName ?? ProcessInfo.processInfo.hostName
        let localHarnesses = HelmNodeClient.detectLocalHarnesses()
        let activeCounts = (try? await database.activeDispatchCountsByMachine()) ?? [:]

        if var localNode = existing.first(where: { $0.role == .local }) {
            let localActive = activeCounts[localNode.id] ?? 0
            let telemetry = FleetScheduler.captureLocalTelemetry(activeDispatches: localActive)
            localNode.hostname = localHost
            localNode.tailscaleIP = ts.selfIP
            localNode.harnesses = localHarnesses
            localNode.capabilities = telemetry.embedding(into: ["native", "macos", "git", "hub"])
            localNode.status = .online
            localNode.lastSeenAt = Date()
            try? await database.upsertMachine(localNode)
        } else {
            let telemetry = FleetScheduler.captureLocalTelemetry(activeDispatches: 0)
            let localNode = MachineNode(
                name: Host.current().localizedName ?? "This Mac",
                hostname: localHost,
                tailscaleIP: ts.selfIP,
                osName: "macOS",
                role: .local,
                status: .online,
                capabilities: telemetry.embedding(into: ["native", "macos", "git", "hub"]),
                harnesses: localHarnesses,
                defaultWorkspaceRoot: NSHomeDirectory(),
                lastSeenAt: Date()
            )
            try? await database.upsertMachine(localNode)
        }
        try? await reloadMachines()
    }

    @discardableResult
    public func addRemoteMachine(
        name: String,
        hostname: String,
        tailscaleIP: String? = nil,
        osName: String = "Linux"
    ) async throws -> MachineNode {
        let cleanName = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !cleanName.isEmpty else {
            throw ControlPlaneError.invalidInput("Machine name cannot be empty.")
        }
        let cleanHost = hostname.trimmingCharacters(in: .whitespacesAndNewlines)
        let node = MachineNode(
            name: cleanName,
            hostname: cleanHost.isEmpty ? cleanName : cleanHost,
            tailscaleIP: tailscaleIP?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty == false ? tailscaleIP : nil,
            osName: osName,
            role: .remote,
            status: .pairing
        )
        try await database.upsertMachine(node)
        try await reloadMachines()
        return node
    }

    public func deleteMachine(id: UUID) async throws {
        try await database.deleteMachine(id: id)
        try await reloadMachines()
    }

    /// Hub address reachable from other machines on the same Tailnet (falls back to localhost).
    public var tailscaleHubBaseURL: String {
        if let dns = tailscaleStatus.selfDNSName, !dns.isEmpty {
            return "http://\(dns):\(hubPort)"
        }
        if let ip = tailscaleStatus.selfIP, !ip.isEmpty {
            return "http://\(ip):\(hubPort)"
        }
        return "http://127.0.0.1:\(hubPort)"
    }

    /// 1-paste connect command for Linux / Windows / macOS remote machines (zero dependencies).
    public func remoteRunnerConnectCommand(for machine: MachineNode) -> String {
        let hub = tailscaleHubBaseURL
        let safeName = machine.name.replacingOccurrences(of: "\"", with: "")
        return "curl -fsSL \(hub)/runner.py | python3 - --hub \(hub) --code \(machine.pairingCode) --name \"\(safeName)\""
    }

    /// Same-software `helmctl` connect command for another Mac with Helm installed.
    public func macCLIConnectCommand(for machine: MachineNode) -> String {
        let hub = HelmArtifact.origin ?? tailscaleHubBaseURL
        let safeName = machine.name.replacingOccurrences(of: "'", with: "'\\''")
        let config = HelmArtifact.origin == nil ? "" : " --config \"$HOME/.helm-goal-writer.json\""
        return "helmctl node join --hub \(hub) --code \(machine.pairingCode) --name '\(safeName)'\(config)"
    }

    public func webhookURL(for routine: ProjectRoutine) -> String {
        "\(tailscaleHubBaseURL)/api/v1/hooks/\(routine.id.uuidString)"
    }

    public func webhookCurlCommand(for routine: ProjectRoutine) -> String {
        let url = webhookURL(for: routine)
        let token = routine.webhookToken ?? "<token>"
        return "curl -X POST \(url) -H \"Authorization: Bearer \(token)\" -H \"Content-Type: application/json\" -d '{\"message\":\"Run check\"}'"
    }

    // MARK: - Live Activity Feed (Unified Single View & Synced Clients)

    public func recordLiveStep(dispatchID: UUID, projectID: UUID?, machineName: String, step: String) {
        let lower = step.lowercased()
        let isDone = lower == "completed" || lower == "failed" || lower.hasPrefix("moved to ")
        if let idx = liveActivities.firstIndex(where: { $0.id == dispatchID }) {
            liveActivities[idx].latestStep = step
            liveActivities[idx].machineName = machineName
            liveActivities[idx].isRunning = !isDone
            return
        }
        let pid = projectID ?? projects.first?.id ?? UUID()
        let agentName = agentsByProject[pid]?.first?.name ?? "Agent"
        let placeholder = LiveDispatchActivity(
            id: dispatchID,
            projectID: pid,
            taskID: nil,
            agentID: UUID(),
            agentName: agentName,
            machineID: machines.first(where: { $0.name == machineName })?.id,
            machineName: machineName,
            backendName: "claude",
            placementReason: "Auto",
            taskTitle: "Active Session",
            latestStep: step,
            isRunning: !isDone
        )
        liveActivities.insert(placeholder, at: 0)
        if liveActivities.count > 25 {
            liveActivities = Array(liveActivities.prefix(25))
        }
        // Hydrate full dispatch metadata (taskID, agentName, backendName, placementReason) asynchronously
        Task { [weak self] in
            guard let self,
                  let item = try? await self.database.fetchDispatch(dispatchID: dispatchID) else { return }
            let payloadObj = (try? JSONSerialization.jsonObject(with: Data(item.payloadJSON.utf8)) as? [String: Any]) ?? [:]
            let resolvedAgentName = (payloadObj["agent_name"] as? String)
                ?? self.agentsByProject[item.projectID]?.first(where: { $0.id == item.agentID })?.name
                ?? agentName
            let resolvedBackend = (payloadObj["backend"] as? String) ?? "claude"
            let resolvedReason = (payloadObj["placement_reason"] as? String) ?? "Auto"
            let resolvedTitle = (payloadObj["task_title"] as? String) ?? "Active Session"
            await MainActor.run {
                if let idx = self.liveActivities.firstIndex(where: { $0.id == dispatchID }) {
                    let existing = self.liveActivities[idx]
                    self.liveActivities[idx] = LiveDispatchActivity(
                        id: dispatchID,
                        projectID: item.projectID,
                        taskID: item.taskID,
                        agentID: item.agentID,
                        agentName: resolvedAgentName,
                        machineID: item.machineID,
                        machineName: machineName,
                        backendName: resolvedBackend,
                        placementReason: resolvedReason,
                        taskTitle: resolvedTitle,
                        latestStep: existing.latestStep,
                        startedAt: existing.startedAt,
                        isRunning: existing.isRunning
                    )
                }
            }
        }
    }

    // MARK: - Multi-Client Synced Control Plane & Task Rerouting

    public func setAgentPreferredMachine(agentID: UUID, machineID: UUID?) async throws {
        guard var agent = try await database.fetchAgent(id: agentID) else {
            throw ControlPlaneError.invalidInput("Agent not found.")
        }
        agent.preferredMachineID = machineID
        try await database.updateAgent(agent)
        self.agentsByProject[agent.projectID] = try await database.listAgents(projectID: agent.projectID)
    }

    /// Fences any active dispatch for `taskID` and re-runs the work on `targetMachineID` (or Smart Auto if nil).
    @discardableResult
    public func rerouteTaskToMachine(
        projectID: UUID,
        taskID: UUID?,
        targetMachineID: UUID?,
        promptOverride: String? = nil,
        channel: ChatChannelKind = .crew,
        agentID: UUID? = nil
    ) async throws -> String {
        guard let project = try await database.fetchProject(id: projectID) else {
            throw ControlPlaneError.projectNotFound(projectID)
        }
        let agents = try await database.listAgents(projectID: projectID)
        guard !agents.isEmpty else {
            throw ControlPlaneError.invalidInput("No agents available in '\(project.name)'.")
        }

        let targetMachineName = targetMachineID.flatMap { mid in machines.first(where: { $0.id == mid })?.name } ?? "Auto (Smart)"
        var resolvedPrompt = promptOverride?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        var resolvedAgentID = agentID

        if let taskID {
            guard try await database.fetchTask(id: taskID)?.taskKind != .delivery else {
                throw ControlPlaneError.invalidInput("Resume the checklist to preserve its verification steps.")
            }
            try? await database.fenceActiveDispatches(taskID: taskID)
            for idx in liveActivities.indices where liveActivities[idx].taskID == taskID && liveActivities[idx].isRunning {
                liveActivities[idx].isRunning = false
                liveActivities[idx].latestStep = "Moved to \(targetMachineName)"
            }
            let tasks = (try? await database.listTasks(projectID: projectID)) ?? []
            if let existing = tasks.first(where: { $0.id == taskID }) {
                if resolvedPrompt.isEmpty { resolvedPrompt = existing.instructions }
                if resolvedAgentID == nil { resolvedAgentID = existing.assignedAgentID }
            }
        }

        if resolvedPrompt.isEmpty {
            let msgs = (try? await database.listChatMessages(projectID: projectID, channel: channel, limit: 20)) ?? []
            resolvedPrompt = msgs.last(where: { $0.senderKind == .user })?.content ?? project.goal
        }
        let targetAgent = resolvedAgentID.flatMap { aid in agents.first(where: { $0.id == aid }) }
            ?? agents.first(where: { $0.role == .orchestrator })
            ?? agents[0]

        return try await executeDelegatedSubtask(
            projectID: projectID,
            targetAgentID: targetAgent.id,
            targetMachineID: targetMachineID,
            prompt: resolvedPrompt,
            fromAgentName: "Moved to \(targetMachineName)",
            channel: channel,
            forceAutoWhenNil: targetMachineID == nil
        )
    }

    public func cancelOrDismissTask(taskID: UUID) async throws {
        if let task = try await database.fetchTask(id: taskID), task.taskKind == .delivery {
            guard ![.done, .cancelled, .failed].contains(task.status) else { return }
            try await pauseProject(projectID: task.projectID)
            try await database.abortDelivery(containing: task)
            try await refreshProjectFleetState(projectID: task.projectID)
            return
        }
        try? await database.fenceActiveDispatches(taskID: taskID)
        for idx in liveActivities.indices where liveActivities[idx].taskID == taskID && liveActivities[idx].isRunning {
            liveActivities[idx].isRunning = false
            liveActivities[idx].latestStep = "Dismissed"
        }
        guard var task = try await database.fetchTask(id: taskID) else { return }
        task.status = .cancelled
        task.completedAt = Date()
        task.updatedAt = Date()
        try await database.updateTask(task)
        // Resolve any open exception alerts linked to this task so it leaves Needs Attention cleanly
        let openAlerts = (try? await database.listExceptions(projectID: task.projectID, openOnly: true)) ?? []
        for alert in openAlerts where alert.taskID == taskID {
            _ = try? await resolveException(exceptionID: alert.id, resolution: .abort)
        }
        try? await refreshProjectFleetState(projectID: task.projectID)
    }

    public func addHumanMemoryNote(projectID: UUID, title: String, content: String, isRule: Bool) async throws {
        guard try await database.fetchProject(id: projectID) != nil else {
            throw ControlPlaneError.projectNotFound(projectID)
        }
        let slug = title.lowercased()
            .replacingOccurrences(of: "[^a-z0-9]+", with: "-", options: .regularExpression)
            .trimmingCharacters(in: CharacterSet(charactersIn: "-"))
        let key = "human.\(isRule ? "rule" : "note").\(slug.isEmpty ? UUID().uuidString.prefix(8).lowercased() : slug)"
        let req = SharedStateWriteRequest(
            projectID: projectID,
            scope: .projectShared,
            category: isRule ? .rule : .fact,
            key: key,
            title: title,
            content: content,
            claimedTrust: .humanAuthoritative,
            provenance: ProvenanceRecord(source: .humanOwner),
            pinned: true
        )
        _ = try await sharedStateStore.write(req)
    }

    internal func buildClientSnapshotData() async -> Data? {
        let currentProjects = (try? await database.listProjects()) ?? self.projects
        var currentMachines = (try? await database.listMachines()) ?? self.machines
        if let localIdx = currentMachines.firstIndex(where: { $0.role == .local }) {
            let activeCounts = (try? await database.activeDispatchCountsByMachine()) ?? [:]
            let localActive = activeCounts[currentMachines[localIdx].id] ?? 0
            let telem = FleetScheduler.captureLocalTelemetry(activeDispatches: localActive)
            currentMachines[localIdx].capabilities = telem.embedding(into: currentMachines[localIdx].humanCapabilities)
            currentMachines[localIdx].lastSeenAt = Date()
        }
        var agentsMap: [String: [AgentProfile]] = [:]
        var tasksMap: [String: [DelegatedTask]] = [:]
        var chatMap: [String: [ChatMessage]] = [:]
        var workFeedMap: [String: [AgentWorkEntry]] = [:]
        var ledgerMap: [String: [WorkLedgerEntry]] = [:]
        var mailMap: [String: [AgentMailMessage]] = [:]
        var excMap: [String: [ExceptionAlert]] = [:]
        var routinesMap: [String: [ProjectRoutine]] = [:]
        var sharedStateMap: [String: [RunSharedStateSummary]] = [:]

        for p in currentProjects {
            let k = p.id.uuidString
            agentsMap[k] = (try? await database.listAgents(projectID: p.id)) ?? []
            tasksMap[k] = (try? await database.listTasks(projectID: p.id)) ?? []
            chatMap[k] = (try? await database.listChatMessages(projectID: p.id, channel: nil, limit: 150)) ?? []
            workFeedMap[k] = (try? await database.listAgentWorkEntries(projectID: p.id, agentID: nil, limit: 150)) ?? []
            ledgerMap[k] = (try? await database.listWorkLedger(projectID: p.id, afterSeq: 0, limit: 60)) ?? []
            mailMap[k] = (try? await database.listProjectMail(projectID: p.id, limit: 60)) ?? []
            excMap[k] = (try? await database.listExceptions(projectID: p.id, openOnly: true)) ?? []
            routinesMap[k] = (try? await database.listRoutines(projectID: p.id)) ?? []
            sharedStateMap[k] = (try? await listSharedState(projectID: p.id)) ?? []
        }

        let hubName = currentMachines.first(where: { $0.role == .local })?.name
            ?? Host.current().localizedName
            ?? "Helm Hub"
        let snap = RemoteFleetSnapshot(
            hubName: hubName,
            hubURL: tailscaleHubBaseURL,
            version: "0.6.4",
            machines: currentMachines,
            projects: currentProjects,
            agentsByProject: agentsMap,
            tasksByProject: tasksMap,
            chatMessagesByProject: chatMap,
            workFeedByProject: workFeedMap,
            workLedgerByProject: ledgerMap,
            mailByProject: mailMap,
            openExceptionsByProject: excMap,
            routinesByProject: routinesMap,
            sharedStateByProject: sharedStateMap,
            liveActivities: self.liveActivities
        )
        return try? HelmJSON.makeEncoder().encode(snap)
    }

    internal func handleClientSendChat(
        projectID: UUID,
        channelRaw: String,
        content: String,
        machineOverrideID: UUID?
    ) async throws -> [String: String] {
        let channel: ChatChannelKind
        if channelRaw.hasPrefix("direct:"), let aid = UUID(uuidString: String(channelRaw.dropFirst(7))) {
            channel = .direct(agentID: aid)
        } else {
            channel = .crew
        }
        let messageID = UUID()
        if let machineOverrideID {
            self.nextMachineOverrideByMessageID[messageID] = machineOverrideID
        }
        // Run async so the remote client gets an immediate ACK and watches live streaming via snapshot
        Task { [weak self] in
            guard let self else { return }
            _ = try? await self.sendChatMessageAndWait(
                projectID: projectID,
                channel: channel,
                content: content,
                messageID: messageID
            )
            try? await self.refreshProjectFleetState(projectID: projectID)
        }
        return ["ok": "true", "message_id": messageID.uuidString]
    }

    internal func handleClientRerouteTask(
        projectID: UUID,
        taskID: UUID?,
        targetMachineID: UUID?,
        promptOverride: String?,
        channelRaw: String?,
        agentID: UUID?
    ) async throws -> [String: String] {
        let channel: ChatChannelKind
        if let raw = channelRaw, raw.hasPrefix("direct:"), let aid = UUID(uuidString: String(raw.dropFirst(7))) {
            channel = .direct(agentID: aid)
        } else {
            channel = .crew
        }
        Task { [weak self] in
            guard let self else { return }
            _ = try? await self.rerouteTaskToMachine(
                projectID: projectID,
                taskID: taskID,
                targetMachineID: targetMachineID,
                promptOverride: promptOverride,
                channel: channel,
                agentID: agentID
            )
        }
        return ["ok": "true"]
    }

    // MARK: - Orchestrator Delegation, Mailbox Wakeup, Holds & Webhooks

    private func executeDelegatedSubtask(
        projectID: UUID,
        targetAgentID: UUID,
        targetMachineID: UUID?,
        prompt: String,
        fromAgentName: String?,
        channel: ChatChannelKind = .crew,
        forceAutoWhenNil: Bool = false
    ) async throws -> String {
        guard let project = try await database.fetchProject(id: projectID) else {
            throw ControlPlaneError.projectNotFound(projectID)
        }
        let agents = try await database.listAgents(projectID: projectID)
        guard var targetAgent = agents.first(where: { $0.id == targetAgentID }) else {
            throw ControlPlaneError.invalidInput("Target agent not found.")
        }
        if forceAutoWhenNil && targetMachineID == nil {
            targetAgent.preferredMachineID = nil
        }
        let header = fromAgentName.map { "Delegated by \($0): " } ?? ""
        let task = DelegatedTask(
            projectID: projectID,
            assignedAgentID: targetAgent.id,
            title: "\(header)\(String(prompt.prefix(56)))",
            instructions: prompt,
            status: .running,
            startedAt: Date(),
            taskKind: .chat
        )
        try await database.insertTask(task)

        let runner = AgentWorkerRunner(
            database: database,
            sharedStateStore: sharedStateStore,
            providerRegistry: providerRegistry,
            sandboxExecutor: sandboxExecutor,
            browserService: browserService,
            stallDetector: StallDetector(),
            driftDetector: DriftDetector(),
            hubServer: hubServer,
            onLiveStep: { [weak self] dispatchID, machineName, step in
                Task { @MainActor in
                    self?.recordLiveStep(dispatchID: dispatchID, projectID: projectID, machineName: machineName, step: step)
                }
            },
            environment: environment
        )
        let outcome = await runner.executeAttempt(
            project: project,
            agent: targetAgent,
            task: task,
            stepIndex: 1,
            maxTurns: 12,
            machineOverrideID: targetMachineID
        )
        switch outcome {
        case .completed(let summary, _, _):
            var updated = task
            updated.status = .done
            updated.resultSummary = summary
            updated.completedAt = Date()
            try? await database.updateTask(updated)
            try? await database.insertChatMessage(ChatMessage(
                projectID: projectID,
                channelKind: channel,
                senderKind: targetAgent.role == .orchestrator ? .orchestrator : .agent,
                senderAgentID: targetAgent.id,
                senderName: targetAgent.name,
                content: summary,
                relatedTaskID: task.id
            ))
            try? await refreshProjectFleetState(projectID: projectID)
            return summary
        case .hold(_, _, let title, let summary, _):
            return "Blocked (\(title)): \(summary)"
        case .retryableError(_, _, let msg):
            return "Failed: \(msg)"
        }
    }

    private func handleIncomingAgentMail(_ mail: AgentMailMessage) async {
        self.mailByProject[mail.projectID] = (try? await database.listProjectMail(projectID: mail.projectID, limit: 60)) ?? []
        // Wake idle target agent asynchronously so peer-to-peer mailbox works without blocking sender
        let agents = (try? await database.listAgents(projectID: mail.projectID)) ?? []
        guard let target = agents.first(where: { $0.id == mail.toAgentID }),
              target.activityState == .idle || target.activityState == .completed else {
            return
        }
        Task { [weak self] in
            guard let self else { return }
            _ = try? await self.executeDelegatedSubtask(
                projectID: mail.projectID,
                targetAgentID: target.id,
                targetMachineID: target.preferredMachineID,
                prompt: "You received a mailbox message from \(mail.fromAgentName): \(mail.body)\n\nRespond cleanly and send back a reply via `helmctl agent mail send --to \"\(mail.fromAgentName)\"` if needed.",
                fromAgentName: mail.fromAgentName
            )
        }
    }

    private func raiseAgentQuestionHold(projectID: UUID, agentID: UUID, question: String) async throws {
        let agents = try await database.listAgents(projectID: projectID)
        let name = agents.first(where: { $0.id == agentID })?.name ?? "Agent"
        let gate = HumanDecisionGate(database: database)
        let alert = ExceptionAlert(
            projectID: projectID,
            agentID: agentID,
            kind: .humanDecision,
            severity: .attention,
            title: "\(name) Needs Your Input",
            summary: question,
            suggestedOptions: ["approve", "redirect", "abort"],
            dedupKey: "agent_ask:\(agentID.uuidString):\(question.prefix(48))"
        )
        _ = try await gate.triggerHold(alert: alert)
        self.openExceptionsByProject[projectID] = try await database.listExceptions(projectID: projectID, openOnly: true)
    }

    private func handleRemoteDispatchCompletion(
        dispatchID: UUID,
        ok: Bool,
        output: String,
        touchedFiles: [String]
    ) async {
        guard let item = try? await database.fetchDispatch(dispatchID: dispatchID) else { return }
        let agents = (try? await database.listAgents(projectID: item.projectID)) ?? []
        let agentName = agents.first(where: { $0.id == item.agentID })?.name ?? "Agent"
        let machineName: String
        if let mid = item.machineID, let m = try? await database.fetchMachine(id: mid) {
            machineName = m.name
        } else {
            machineName = "Remote Machine"
        }
        let summary = output.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            ? (ok ? "Completed on \(machineName)." : "Failed on \(machineName).")
            : output
        _ = try? await database.appendWorkLedger(WorkLedgerEntry(
            projectID: item.projectID,
            agentID: item.agentID,
            agentName: agentName,
            machineID: item.machineID,
            machineName: machineName,
            taskID: item.taskID,
            summary: summary,
            touchedFiles: touchedFiles
        ))
        recordLiveStep(dispatchID: dispatchID, projectID: item.projectID, machineName: machineName, step: ok ? "Completed" : "Failed")
        try? await refreshProjectFleetState(projectID: item.projectID)
    }

    private func triggerWebhookRoutine(routineID: UUID, payload: String?) async throws -> String {
        guard let run = try await executeRoutine(id: routineID, webhookPayload: payload ?? "") else {
            throw ControlPlaneError.invalidInput("This project is busy.")
        }
        return run.summary
    }

    /// Applies a live synced snapshot fetched from a remote Helm Hub so any connected Mac
    /// renders the exact same single view as the Hub in real time.
    public func applyRemoteSnapshot(_ snapshot: RemoteFleetSnapshot) {
        self.projects = snapshot.projects
        self.machines = snapshot.machines
        self.liveActivities = snapshot.liveActivities
        var agents: [UUID: [AgentProfile]] = [:]
        var tasks: [UUID: [DelegatedTask]] = [:]
        var chats: [UUID: [ChatMessage]] = [:]
        var work: [UUID: [AgentWorkEntry]] = [:]
        var ledger: [UUID: [WorkLedgerEntry]] = [:]
        var mail: [UUID: [AgentMailMessage]] = [:]
        var excs: [UUID: [ExceptionAlert]] = [:]
        var routines: [UUID: [ProjectRoutine]] = [:]
        for p in snapshot.projects {
            let k = p.id.uuidString
            agents[p.id] = snapshot.agentsByProject[k] ?? []
            tasks[p.id] = snapshot.tasksByProject[k] ?? []
            chats[p.id] = snapshot.chatMessagesByProject[k] ?? []
            work[p.id] = snapshot.workFeedByProject[k] ?? []
            ledger[p.id] = snapshot.workLedgerByProject[k] ?? []
            mail[p.id] = snapshot.mailByProject[k] ?? []
            excs[p.id] = snapshot.openExceptionsByProject[k] ?? []
            routines[p.id] = snapshot.routinesByProject[k] ?? []
        }
        self.agentsByProject = agents
        self.tasksByProject = tasks
        self.chatMessagesByProject = chats
        self.workFeedByProject = work
        self.workLedgerByProject = ledger
        self.mailByProject = mail
        self.openExceptionsByProject = excs
        self.routinesByProject = routines
    }

    private func refreshProjectFleetState(projectID: UUID) async throws {
        self.workLedgerByProject[projectID] = try await database.listWorkLedger(projectID: projectID, afterSeq: 0, limit: 60)
        self.mailByProject[projectID] = try await database.listProjectMail(projectID: projectID, limit: 60)
        self.chatMessagesByProject[projectID] = try await database.listChatMessages(projectID: projectID, channel: nil, limit: 200)
        self.tasksByProject[projectID] = try await database.listTasks(projectID: projectID)
        self.openExceptionsByProject[projectID] = try await database.listExceptions(projectID: projectID, openOnly: true)
        try await reloadMachines()
    }
}
