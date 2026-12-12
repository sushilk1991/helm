import Foundation

extension AgentWorkerRunner {
    internal func executeNativeHarnessAttempt(
        project: Project,
        agent: AgentProfile,
        task: DelegatedTask,
        machineOverrideID: UUID? = nil,
        onProgress: (@Sendable () -> Void)? = nil
    ) async -> WorkerOutcome {
        let channelKey = task.conversationChannel == .crew ? "crew" : "direct:\(agent.id.uuidString)"
        let teammates = (try? await database.listAgents(projectID: project.id)) ?? [agent]
        var machines = (try? await database.listMachines()) ?? []
        let activeCounts = (try? await database.activeDispatchCountsByMachine()) ?? [:]

        // Refresh local machine telemetry right before placement so scheduler has live CPU/RAM/repos
        if let localIdx = machines.firstIndex(where: { $0.role == .local }) {
            let localActive = activeCounts[machines[localIdx].id] ?? 0
            let localTelemetry = FleetScheduler.captureLocalTelemetry(activeDispatches: localActive)
            machines[localIdx].capabilities = localTelemetry.embedding(into: machines[localIdx].capabilities)
        }

        // 1. Dual-Layer Thread lookup (ProviderThread)
        let existingThread = try? await database.fetchProviderThread(
            projectID: project.id,
            channelKey: channelKey,
            agentID: agent.id
        )

        // 1b. Smart Compute-Aware Placement across all online machines
        let decision = FleetScheduler.chooseTarget(
            project: project,
            agent: agent,
            explicitMachineOverrideID: machineOverrideID,
            machines: machines,
            activeDispatchCountByMachine: activeCounts,
            existingThread: existingThread
        )
        // Fail closed on any blocked placement: an explicit override or pin
        // that is unknown/offline, lacks the requested provider, or lacks
        // this repo must not execute locally or on another remote machine.
        if let failure = decision.failure {
            try? await database.insertAgentWorkEntry(AgentWorkEntry(
                projectID: project.id,
                agentID: agent.id,
                agentName: agent.name,
                taskID: task.id,
                taskTitle: task.title,
                stepNumber: 1,
                phase: .failed,
                summary: "Fleet placement blocked: \(failure.message)",
                toolName: "FleetScheduler · \(decision.backend.rawValue)"
            ))
            return .hold(
                kind: .providerFailure,
                severity: .critical,
                title: "Fleet Placement Blocked",
                summary: failure.message,
                options: ["retry", "redirect", "abort"]
            )
        }
        let effectiveBackend = decision.backend
        let chosenMachineName = decision.displayMachineName
        let chosenMachineID = decision.machine?.id

        // Only resume a native harness session ID if it lives on the SAME machine & SAME backend;
        // otherwise T3 Dual-Layer Context Handoff passes the Work Ledger delta into a fresh session.
        let canResumeSession = existingThread != nil
            && existingThread?.backendKind == effectiveBackend
            && (existingThread?.machineID == nil || existingThread?.machineID == chosenMachineID)
        let resumedSessionID = canResumeSession ? existingThread?.nativeSessionID : nil
        let lastLedgerSeq = canResumeSession ? (existingThread?.lastSyncedLedgerSeq ?? 0) : 0

        // 2. Delta Work Ledger ("every agent knows what others worked on") + Unread Mailbox
        let ledgerDelta = (try? await database.listWorkLedger(
            projectID: project.id,
            afterSeq: lastLedgerSeq,
            limit: 15
        )) ?? []
        let teammateLedger = canResumeSession ? ledgerDelta.filter { $0.agentID != agent.id } : ledgerDelta
        let maxLedgerSeq = ledgerDelta.map(\.seq).max() ?? lastLedgerSeq

        let unreadMail = (try? await database.listUnreadMail(
            projectID: project.id,
            toAgentID: agent.id
        )) ?? []

        // 3. Build compact, high-signal prompt (delta only when resuming native session)
        var sections: [String] = []
        if !teammateLedger.isEmpty {
            let lines = teammateLedger.map { entry -> String in
                let filesNote = entry.touchedFiles.isEmpty ? "" : " [files: \(entry.touchedFiles.prefix(5).joined(separator: ", "))]"
                let branchNote = entry.branchName.map { " [branch: \($0)]" } ?? ""
                return "- \(entry.agentName) on \(entry.machineName): \(entry.summary)\(filesNote)\(branchNote)"
            }.joined(separator: "\n")
            sections.append("[Teammate Work Since Your Last Turn]\n\(lines)")
        }
        if !unreadMail.isEmpty {
            let mailLines = unreadMail.map { m in
                "- From \(m.fromAgentName): \(m.body)"
            }.joined(separator: "\n")
            sections.append("[Mailbox Messages For You]\n\(mailLines)")
        }
        sections.append("[Current Request]\n\(task.instructions)")
        let effectivePrompt = sections.joined(separator: "\n\n")

        let hubRunning: Bool
        let hubURL: String?
        if let hubServer {
            hubRunning = await hubServer.isRunning
            hubURL = hubRunning ? await hubServer.localBaseURL : nil
        } else {
            hubRunning = false
            hubURL = nil
        }

        let orchestratorSkill = NativeHarnessRunner.buildOrchestratorSkillPrompt(
            project: project,
            agent: agent,
            teammates: teammates,
            machines: machines,
            hasHub: hubRunning
        )

        // 4. Transactional Outbox + Fencing ID
        let dispatchID = UUID()
        try? await database.fenceActiveDispatches(taskID: task.id)

        // Remote execution when FleetScheduler selects an online remote Tailscale machine
        if decision.isRemote, let remoteMachine = decision.machine {
            let outcome = await executeOnRemoteMachine(
                machine: remoteMachine,
                backend: effectiveBackend,
                placementReason: decision.reason,
                channelKey: channelKey,
                project: project,
                agent: agent,
                task: task,
                dispatchID: dispatchID,
                prompt: effectivePrompt,
                systemPrompt: orchestratorSkill,
                resumedSessionID: resumedSessionID
            )
            if case .completed = outcome, !unreadMail.isEmpty {
                try? await database.markMailDelivered(ids: unreadMail.map(\.id))
            }
            return outcome
        }

        // Local execution on This Mac
        let payloadDict: [String: Any] = [
            "agent_name": agent.name,
            "backend": effectiveBackend.rawValue,
            "task_title": task.title,
            "machine_name": chosenMachineName,
            "placement_reason": decision.reason,
        ]
        let payloadJSON = (try? JSONSerialization.data(withJSONObject: payloadDict))
            .flatMap { String(data: $0, encoding: .utf8) } ?? "{}"
        let outboxItem = DispatchOutboxItem(
            dispatchID: dispatchID,
            projectID: project.id,
            taskID: task.id,
            agentID: agent.id,
            machineID: chosenMachineID,
            action: "run_native_session",
            payloadJSON: payloadJSON,
            status: .dispatched,
            attempt: task.attemptCount + 1
        )
        try? await database.enqueueDispatch(outboxItem)

        // Issue scoped per-session agent token (never permits hold approval)
        var extraEnv: [String: String] = [
            "HELM_PROJECT_ID": project.id.uuidString,
            "HELM_AGENT_ID": agent.id.uuidString,
            "HELM_AGENT_NAME": agent.name,
            "HELM_DISPATCH_ID": dispatchID.uuidString,
        ]
        var issuedToken: String?
        if let hubServer, let hubURL {
            let grant = await hubServer.tokenRegistry.issue(
                projectID: project.id,
                agentID: agent.id,
                agentName: agent.name,
                dispatchID: dispatchID
            )
            issuedToken = grant.token
            extraEnv["HELM_HUB_URL"] = hubURL
            extraEnv["HELM_SESSION_TOKEN"] = grant.token
        }
        defer {
            if let hubServer, let tok = issuedToken {
                Task { await hubServer.tokenRegistry.revoke(token: tok) }
            }
        }

        // Use an isolated git worktree when other tasks are actively running on the same repo
        let activeTasks = ((try? await database.listTasks(projectID: project.id)) ?? [])
            .filter { $0.status == .running && $0.id != task.id }
        let prepared = await WorktreeManager.prepareWorkspace(
            workspaceRoot: project.workspaceRoot,
            agentName: agent.name,
            taskID: task.id,
            isolate: !activeTasks.isEmpty
        )

        try? await database.insertAgentWorkEntry(AgentWorkEntry(
            projectID: project.id,
            agentID: agent.id,
            agentName: agent.name,
            taskID: task.id,
            taskTitle: task.title,
            stepNumber: 1,
            phase: .planning,
            summary: "\(decision.reason) · \(resumedSessionID != nil ? "Resuming" : "Starting") in \(prepared.workingDirectory.lastPathComponent)…",
            toolName: "\(chosenMachineName) · \(effectiveBackend.rawValue)"
        ))
        onLiveStep?(dispatchID, chosenMachineName, "\(decision.reason) · Starting \(effectiveBackend.rawValue)…")

        let stepTimeout = max(60, project.budgetPolicy.stepTimeoutSeconds)
        let idleTimeout = min(stepTimeout, 300)

        do {
            let result = try await NativeHarnessRunner.run(
                backend: effectiveBackend,
                model: agent.modelOverride,
                prompt: effectivePrompt,
                systemPrompt: orchestratorSkill,
                workingDirectory: prepared.workingDirectory,
                resumedSessionID: resumedSessionID,
                agentID: agent.id,
                extraEnv: extraEnv,
                timeoutSeconds: stepTimeout,
                idleTimeoutSeconds: idleTimeout,
                onLiveStep: { [database, onLiveStep, onProgress, chosenMachineName] step in
                    onProgress?()
                    onLiveStep?(dispatchID, chosenMachineName, step)
                    Task {
                        try? await database.insertAgentWorkEntry(AgentWorkEntry(
                            projectID: project.id,
                            agentID: agent.id,
                            agentName: agent.name,
                            taskID: task.id,
                            taskTitle: task.title,
                            stepNumber: 2,
                            phase: .toolCall,
                            summary: step
                        ))
                    }
                }
            )

            // Fenced completion check
            let accepted = (try? await database.completeDispatchFenced(dispatchID: dispatchID, status: .completed)) ?? false
            if !accepted {
                return .retryableError(toolName: "fenced", argumentsJSON: "{}", message: "Dispatch superseded by newer attempt.")
            }

            if !unreadMail.isEmpty {
                try? await database.markMailDelivered(ids: unreadMail.map(\.id))
            }

            // Record into shared Work Ledger so teammates immediately know what this agent did
            let shortSummary = Self.compactLedgerSummary(result.text)
            let savedEntry = try? await database.appendWorkLedger(WorkLedgerEntry(
                projectID: project.id,
                agentID: agent.id,
                agentName: agent.name,
                machineID: chosenMachineID,
                machineName: chosenMachineName,
                taskID: task.id,
                summary: shortSummary,
                touchedFiles: result.touchedFiles,
                branchName: prepared.branchName
            ))

            // Save/update ProviderThread for native session reuse on next turn
            if let sid = result.nativeSessionID, !sid.isEmpty {
                let latestSeq = max(maxLedgerSeq, savedEntry?.seq ?? 0)
                try? await database.upsertProviderThread(ProviderThreadRecord(
                    projectID: project.id,
                    channelKey: channelKey,
                    agentID: agent.id,
                    machineID: chosenMachineID,
                    backendKind: effectiveBackend,
                    nativeSessionID: sid,
                    lastSyncedMessageAt: Date(),
                    lastSyncedLedgerSeq: latestSeq,
                    updatedAt: Date()
                ))
            }

            try? await database.insertAgentWorkEntry(AgentWorkEntry(
                projectID: project.id,
                agentID: agent.id,
                agentName: agent.name,
                taskID: task.id,
                taskTitle: task.title,
                stepNumber: 3,
                phase: .completed,
                summary: shortSummary,
                toolName: "\(chosenMachineName) · \(effectiveBackend.rawValue)",
                touchedFiles: result.touchedFiles
            ))
            onLiveStep?(dispatchID, chosenMachineName, "Completed")
            try? await database.updateAgentState(id: agent.id, state: .completed)
            return .completed(summary: result.text, sharedWrites: [], artifactPaths: result.touchedFiles)
        } catch let err as LLMProviderError {
            _ = try? await database.completeDispatchFenced(dispatchID: dispatchID, status: .failed)
            // If resuming an expired/corrupted native session failed, clear the stored thread so next retry starts fresh
            if resumedSessionID != nil {
                try? await database.deleteProviderThread(projectID: project.id, channelKey: channelKey, agentID: agent.id)
            }
            if case .timeout(let sec) = err {
                let diag = "Phase: Native \(agent.backend.rawValue) session · Machine: This Mac · Silent/Elapsed: \(Int(sec))s · Agent '\(agent.name)' on '\(task.title)'"
                return .hold(
                    kind: .stall,
                    severity: .critical,
                    title: "Agent Step Timed Out",
                    summary: diag,
                    options: ["retry", "redirect", "abort"]
                )
            }
            let msg = err.localizedDescription
            if let authProvider = LLMAuthErrorDetector.detectRequiredAuthProvider(from: msg, backend: agent.backend) {
                return .hold(
                    kind: .providerFailure,
                    severity: .critical,
                    title: "\(authProvider.displayName) Sign-In Required",
                    summary: msg,
                    options: ["retry", "redirect", "abort"]
                )
            }
            return .hold(
                kind: .providerFailure,
                severity: .critical,
                title: "Native Harness Failed",
                summary: msg,
                options: ["retry", "redirect", "abort"]
            )
        } catch {
            _ = try? await database.completeDispatchFenced(dispatchID: dispatchID, status: .failed)
            return .hold(
                kind: .providerFailure,
                severity: .critical,
                title: "Native Harness Error",
                summary: error.localizedDescription,
                options: ["retry", "redirect", "abort"]
            )
        }
    }

    private func executeOnRemoteMachine(
        machine: MachineNode,
        backend: LLMBackendKind,
        placementReason: String,
        channelKey: String,
        project: Project,
        agent: AgentProfile,
        task: DelegatedTask,
        dispatchID: UUID,
        prompt: String,
        systemPrompt: String,
        resumedSessionID: String?
    ) async -> WorkerOutcome {
        // Never substitute this Mac's project path for a remote workspace
        // root the machine has not advertised: that path is meaningless (or
        // coincidentally wrong) on the remote. Fail before enqueueing.
        let remoteWorkspaceRoot = machine.defaultWorkspaceRoot?
            .trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        guard FleetScheduler.isValidRemoteWorkspaceRoot(remoteWorkspaceRoot) else {
            return .hold(
                kind: .providerFailure,
                severity: .critical,
                title: "Remote Workspace Missing (\(machine.name))",
                summary: "Machine '\(machine.name)' has no valid advertised workspace root, so repo '\(project.workspaceRoot.lastPathComponent)' cannot be resolved exactly there.",
                options: ["retry", "redirect", "abort"]
            )
        }
        let payloadDict: [String: Any] = [
            "agent_name": agent.name,
            "backend": backend.rawValue,
            "model": agent.modelOverride ?? "",
            "prompt": prompt,
            "system_prompt": systemPrompt,
            "working_directory": remoteWorkspaceRoot,
            "project_folder_name": project.workspaceRoot.lastPathComponent,
            "resumed_session_id": resumedSessionID ?? "",
            "task_title": task.title,
            "machine_name": machine.name,
            "placement_reason": placementReason,
            "channel_key": channelKey,
        ]
        let payloadJSON = (try? JSONSerialization.data(withJSONObject: payloadDict))
            .flatMap { String(data: $0, encoding: .utf8) } ?? "{}"
        let item = DispatchOutboxItem(
            dispatchID: dispatchID,
            projectID: project.id,
            taskID: task.id,
            agentID: agent.id,
            machineID: machine.id,
            action: "run_native_session",
            payloadJSON: payloadJSON,
            status: .pending,
            attempt: task.attemptCount + 1
        )
        do {
            try await database.enqueueDispatch(item)
        } catch {
            return .hold(kind: .providerFailure, severity: .critical, title: "Remote Dispatch Enqueue Failed", summary: error.localizedDescription, options: ["retry", "abort"])
        }

        onLiveStep?(dispatchID, machine.name, "\(placementReason) · Dispatched to \(machine.name)…")
        try? await database.insertAgentWorkEntry(AgentWorkEntry(
            projectID: project.id,
            agentID: agent.id,
            agentName: agent.name,
            taskID: task.id,
            taskTitle: task.title,
            stepNumber: 1,
            phase: .planning,
            summary: "\(placementReason) · Dispatched to \(machine.name) (\(machine.tailscaleIP ?? machine.hostname))…",
            toolName: "\(machine.name) · \(backend.rawValue)"
        ))

        let idleBudget = max(180, project.budgetPolicy.stepTimeoutSeconds)
        let hardDeadline = Date().addingTimeInterval(max(900, idleBudget * 3))
        while Date() < hardDeadline {
            if Task.isCancelled {
                _ = try? await database.completeDispatchFenced(dispatchID: dispatchID, status: .fenced)
                return .retryableError(toolName: "cancelled", argumentsJSON: "{}", message: "Remote dispatch cancelled.")
            }
            if let current = try? await database.fetchDispatch(dispatchID: dispatchID) {
                switch current.status {
                case .completed:
                    let ledger = (try? await database.listWorkLedger(projectID: project.id, afterSeq: 0, limit: 10)) ?? []
                    let latest = ledger.last(where: { $0.taskID == task.id })
                    return .completed(
                        summary: latest?.summary ?? "Completed on \(machine.name).",
                        sharedWrites: [],
                        artifactPaths: latest?.touchedFiles ?? []
                    )
                case .failed:
                    let ledger = (try? await database.listWorkLedger(projectID: project.id, afterSeq: 0, limit: 10)) ?? []
                    let errDetail = ledger.last(where: { $0.taskID == task.id })?.summary
                        ?? "Remote dispatch on '\(machine.name)' reported failure."
                    return .hold(
                        kind: .providerFailure,
                        severity: .critical,
                        title: "Remote Machine Task Failed (\(machine.name))",
                        summary: errDetail,
                        options: ["retry", "redirect", "abort"]
                    )
                case .fenced:
                    return .retryableError(toolName: "fenced", argumentsJSON: "{}", message: "Remote dispatch fenced.")
                case .pending, .dispatched:
                    if Date().timeIntervalSince(current.updatedAt) > idleBudget {
                        break
                    }
                }
                if (current.status == .pending || current.status == .dispatched),
                   Date().timeIntervalSince(current.updatedAt) > idleBudget {
                    break
                }
            }
            try? await Task.sleep(for: .seconds(1))
        }

        _ = try? await database.completeDispatchFenced(dispatchID: dispatchID, status: .fenced)
        return .hold(
            kind: .stall,
            severity: .critical,
            title: "Remote Machine Timed Out (\(machine.name))",
            summary: "Machine '\(machine.name)' did not complete dispatch \(dispatchID.uuidString.prefix(8)) before timeout.",
            options: ["retry", "redirect", "abort"]
        )
    }

    private static func compactLedgerSummary(_ text: String) -> String {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        let firstParagraph = trimmed.components(separatedBy: "\n\n").first ?? trimmed
        let singleLine = firstParagraph.replacingOccurrences(of: "\n", with: " ")
        if singleLine.count <= 260 { return singleLine }
        return String(singleLine.prefix(257)) + "…"
    }
}
