import Foundation

extension HelmControlPlane {

    // MARK: - Hub Lifecycle & Tailscale Fleet

    public func startHub(port: UInt16 = HelmHubServer.defaultPort) async {
        let delegate = HelmHubDelegate(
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
            }
        )
        await hubServer.setDelegate(delegate)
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

        if var localNode = existing.first(where: { $0.role == .local }) {
            localNode.hostname = localHost
            localNode.tailscaleIP = ts.selfIP
            localNode.harnesses = localHarnesses
            localNode.capabilities = ["native", "macos", "git", "hub"]
            localNode.status = .online
            localNode.lastSeenAt = Date()
            try? await database.upsertMachine(localNode)
        } else {
            let localNode = MachineNode(
                name: Host.current().localizedName ?? "This Mac",
                hostname: localHost,
                tailscaleIP: ts.selfIP,
                osName: "macOS",
                role: .local,
                status: .online,
                capabilities: ["native", "macos", "git", "hub"],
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
        let hub = tailscaleHubBaseURL
        let safeName = machine.name.replacingOccurrences(of: "\"", with: "")
        return "helmctl node join --hub \(hub) --code \(machine.pairingCode) --name \"\(safeName)\""
    }

    public func webhookURL(for routine: ProjectRoutine) -> String {
        "\(tailscaleHubBaseURL)/api/v1/hooks/\(routine.id.uuidString)"
    }

    public func webhookCurlCommand(for routine: ProjectRoutine) -> String {
        let url = webhookURL(for: routine)
        let token = routine.webhookToken ?? "<token>"
        return "curl -X POST \(url) -H \"Authorization: Bearer \(token)\" -H \"Content-Type: application/json\" -d '{\"message\":\"Run check\"}'"
    }

    // MARK: - Live Activity Feed (Advanced View)

    public func recordLiveStep(dispatchID: UUID, projectID: UUID?, machineName: String, step: String) {
        let isDone = step.lowercased() == "completed" || step.lowercased() == "failed"
        if let idx = liveActivities.firstIndex(where: { $0.id == dispatchID }) {
            liveActivities[idx].latestStep = step
            liveActivities[idx].isRunning = !isDone
        } else if let pid = projectID {
            let agentName = agentsByProject[pid]?.first?.name ?? "Agent"
            liveActivities.insert(LiveDispatchActivity(
                id: dispatchID,
                projectID: pid,
                agentID: UUID(),
                agentName: agentName,
                machineName: machineName,
                taskTitle: "Active Session",
                latestStep: step,
                isRunning: !isDone
            ), at: 0)
            if liveActivities.count > 20 {
                liveActivities = Array(liveActivities.prefix(20))
            }
        }
    }

    // MARK: - Orchestrator Delegation, Mailbox Wakeup, Holds & Webhooks

    private func executeDelegatedSubtask(
        projectID: UUID,
        targetAgentID: UUID,
        targetMachineID: UUID?,
        prompt: String,
        fromAgentName: String?
    ) async throws -> String {
        guard let project = try await database.fetchProject(id: projectID) else {
            throw ControlPlaneError.projectNotFound(projectID)
        }
        let agents = try await database.listAgents(projectID: projectID)
        guard var targetAgent = agents.first(where: { $0.id == targetAgentID }) else {
            throw ControlPlaneError.invalidInput("Target agent not found.")
        }
        if let targetMachineID {
            targetAgent.preferredMachineID = targetMachineID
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
            maxTurns: 12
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
                channelKind: .crew,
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
        guard var routine = try await database.fetchRoutine(id: routineID) else {
            throw HelmDatabaseError.notFound("Routine \(routineID.uuidString)")
        }
        let originalPrompt = routine.prompt
        if let payload, !payload.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            routine.prompt = "\(originalPrompt)\n\n[Incoming Webhook Payload]\n\(payload)"
            try await database.updateRoutine(routine)
            defer {
                var restored = routine
                restored.prompt = originalPrompt
                Task { try? await self.database.updateRoutine(restored) }
            }
            let run = try await runRoutineNow(routineID: routineID)
            return run.summary
        }
        let run = try await runRoutineNow(routineID: routineID)
        return run.summary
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
