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

        // A ledger summary cannot transfer a checkout. Keep dependent work on the writer's
        // machine, respecting explicit pins and holding if the workspaces disagree.
        var writer: WorkLedgerEntry?
        do {
            for id in task.waitingOn {
                guard let prior = try await database.listWorkLedger(projectID: project.id, taskID: id, limit: 1).first,
                      !prior.touchedFiles.isEmpty || prior.branchName != nil else { continue }
                guard prior.branchName == nil, writer == nil || writer?.machineID == prior.machineID else {
                    throw ControlPlaneError.invalidInput("Prerequisites ran in separate checkouts. Bring the changes together and rerun the prerequisites on one machine.")
                }
                writer = prior
            }
        } catch {
            return .hold(kind: .providerFailure, severity: .attention, title: "Check prerequisite files",
                         summary: error.localizedDescription, options: ["retry", "abort"])
        }
        let preferredWriter = agent.preferredMachineID == nil ? writer?.machineID : nil
        let decision = FleetScheduler.chooseTarget(
            project: project,
            agent: agent,
            explicitMachineOverrideID: machineOverrideID ?? preferredWriter,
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
        if let writer, writer.machineID != decision.machine?.id, writer.machineID != nil || decision.isRemote {
            return .hold(kind: .providerFailure, severity: .attention, title: "Prerequisite files are on another machine",
                         summary: "Retry on " + writer.machineName + " to use the existing changes.", options: ["retry", "abort"])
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
                resumedSessionID: resumedSessionID,
                onProgress: onProgress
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
        let prepared: WorktreeManager.PreparedWorkspace
        do {
            prepared = try await WorktreeManager.prepareWorkspace(workspaceRoot: project.workspaceRoot,
                agentName: agent.name, taskID: task.id, isolate: !activeTasks.isEmpty)
        } catch {
            _ = try? await database.completeDispatchFenced(dispatchID: dispatchID, status: .failed)
            return .hold(kind: .providerFailure, severity: .attention, title: "Workspace unavailable",
                         summary: error.localizedDescription, options: ["retry", "abort"])
        }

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

            // Fail closed when the harness exited cleanly but plainly reported that it
            // refused or only partly finished: such an answer is not a success.
            let verdict = NativeAnswerOutcome.classify(result.text)

            // Fenced completion check
            let accepted = (try? await database.completeDispatchFenced(
                dispatchID: dispatchID,
                status: verdict == .completed ? .completed : .failed
            )) ?? false
            if !accepted {
                return .retryableError(toolName: "fenced", argumentsJSON: "{}", message: "Dispatch superseded by newer attempt.")
            }

            if verdict == .completed, !unreadMail.isEmpty {
                try? await database.markMailDelivered(ids: unreadMail.map(\.id))
            }

            // Record into shared Work Ledger so teammates immediately know what this agent did.
            // A refusal/partial answer is not appended: nothing was actually done.
            let shortSummary = Self.compactLedgerSummary(result.text)
            var savedEntry: WorkLedgerEntry?
            if verdict == .completed {
                savedEntry = try? await database.appendWorkLedger(WorkLedgerEntry(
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
            }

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

            guard verdict == .completed else {
                try? await database.insertAgentWorkEntry(AgentWorkEntry(
                    projectID: project.id,
                    agentID: agent.id,
                    agentName: agent.name,
                    taskID: task.id,
                    taskTitle: task.title,
                    stepNumber: 3,
                    phase: .failed,
                    summary: Self.compactLedgerSummary("\(verdict.failureTitle) · \(shortSummary)"),
                    toolName: "\(chosenMachineName) · \(effectiveBackend.rawValue)"
                ))
                onLiveStep?(dispatchID, chosenMachineName, verdict.failureTitle)
                return .hold(
                    kind: .stall,
                    severity: .attention,
                    title: verdict.failureTitle,
                    summary: NativeAnswerOutcome.failureSummary(
                        verdict,
                        answer: result.text,
                        context: "\(agent.name) on \(chosenMachineName)"
                    ),
                    options: ["retry", "redirect", "abort"]
                )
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
        resumedSessionID: String?,
        onProgress: (@Sendable () -> Void)?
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
        let startedAt = Date()
        let hardDeadline = startedAt.addingTimeInterval(max(1800, idleBudget * 3))
        var lastActivity = item.createdAt
        while Date() < hardDeadline {
            if Task.isCancelled {
                _ = try? await database.completeDispatchFenced(dispatchID: dispatchID, status: .fenced)
                return .retryableError(toolName: "cancelled", argumentsJSON: "{}", message: "Remote dispatch cancelled.")
            }
            if let current = try? await database.fetchDispatch(dispatchID: dispatchID) {
                switch current.status {
                case .completed, .failed:
                    // Key by dispatch, never by the latest result of an earlier attempt at this task.
                    let final = try? await database.agentWorkEntry(id: dispatchID)
                    if current.status == .completed, let final, final.phase == .completed {
                        return .completed(summary: final.summary, sharedWrites: [], artifactPaths: final.touchedFiles)
                    }
                    let errDetail = RemoteMilestone.boundedFinalReason(final?.summary
                        ?? "No final result was saved for this dispatch on \(machine.name).")
                    let elapsed = max(0, Int(Date().timeIntervalSince(startedAt)))
                    let verdict = NativeAnswerOutcome.classify(errDetail)
                    if verdict != .completed {
                        return remoteVerdictHold(verdict, answer: errDetail, agent: agent, machine: machine, elapsed: elapsed)
                    }
                    return .hold(
                        kind: .providerFailure,
                        severity: .critical,
                        title: "Remote Machine Task Failed (\(machine.name))",
                        summary: "\(errDetail)\n\nElapsed: \(elapsed)s.",
                        options: ["retry", "redirect", "abort"]
                    )
                case .fenced:
                    return .retryableError(toolName: "fenced", argumentsJSON: "{}", message: "Remote dispatch fenced.")
                case .pending, .dispatched:
                    if current.updatedAt > lastActivity {
                        lastActivity = current.updatedAt
                        onProgress?()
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
        let elapsed = Int(Date().timeIntervalSince(startedAt))
        let lastStep = try? await database.agentWorkEntry(id: item.id)?.summary
        let contact = try? await database.fetchMachine(id: machine.id)?.lastSeenAt
        let contactNote = contact.map { date in
            Date().timeIntervalSince(date) < 60
                ? "Machine still online. Last contact " + date.formatted() + "."
                : "No recent heartbeat. Last contact " + date.formatted() + "."
        } ?? "No heartbeat was recorded."
        let lastStepNote = lastStep.map { " Last reported step: \($0)." } ?? " No step was ever reported."
        return .hold(
            kind: .stall,
            severity: .critical,
            title: "Remote Machine Timed Out (\(machine.name))",
            summary: "Machine '\(machine.name)' did not complete dispatch \(dispatchID.uuidString.prefix(8)) before timeout after \(elapsed)s (idle budget \(Int(idleBudget))s). \(contactNote)\(lastStepNote) No final result was reported.",
            options: ["retry", "redirect", "abort"]
        )
    }

    /// Hold for a remote completion whose answer plainly refused or only partly finished.
    private func remoteVerdictHold(
        _ verdict: NativeAnswerOutcome,
        answer: String,
        agent: AgentProfile,
        machine: MachineNode,
        elapsed: Int
    ) -> WorkerOutcome {
        .hold(
            kind: .stall,
            severity: .attention,
            title: verdict.failureTitle,
            summary: NativeAnswerOutcome.failureSummary(
                verdict,
                answer: answer,
                context: "\(agent.name) on \(machine.name)"
            ) + "\n\nElapsed: \(elapsed)s.",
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

// MARK: - Native Answer Verification

/// Verdict for a native harness answer.
///
/// Harnesses exit successfully even when they only report that they refused, could not do the
/// work, or produced a partial result. Recording that as `completed` silently hides an
/// unfinished task, so it fails closed to a human hold instead.
///
/// Classification is deliberately conservative and *anchored*: only the answer's opening
/// sentence is compared against a small set of ability/work phrases. Nothing else in the body
/// is scanned, so ordinary replies — including ones that mention a refusal further down — are
/// unaffected.
enum NativeAnswerOutcome: Equatable, Sendable {
    case completed
    case empty
    case refused
    case partial

    /// Subjects/ability negations that may open a refusal.
    private static let refusalLeads: [String] = [
        "i could not", "i couldn't", "i cannot", "i can't",
        "i was unable to", "i am unable to", "i'm unable to",
        "i was not able to", "i am not able to", "i'm not able to", "i wasn't able to",
        "i did not", "i didn't",
        "unable to", "not able to", "could not", "couldn't", "cannot", "can't", "did not", "didn't",
    ]

    /// Work a refusal lead must actually decline; a bare "I could not reproduce it" stays completed.
    private static let refusedWork: [String] = [
        "do the work", "complete the work", "finish the work",
        "do this", "do that", "complete", "finish", "perform", "deliver",
        "implement", "make the change", "make changes",
        "be completed", "be finished", "be done",
    ]

    /// Short standalone refusals that do not need a verb/object split.
    private static let standaloneRefusals: [String] = [
        "no work was done", "nothing was done",
        "i must decline", "i have to decline", "i'm declining",
    ]

    /// Opening markers that unambiguously report a partial result.
    private static let partialHeads: [String] = [
        "partial result", "partial completion", "partial work",
        "partially complete", "partially done", "only partially",
        "i only completed half", "only half of the work", "i only finished half",
    ]

    /// Markdown emphasis, quotes and list bullets an answer may open with.
    private static let leadingNoise: Set<Character> = [
        " ", "\t", "\n", "\r", "#", ">", "-", "*", "+", "_", "`", "\"", "'",
        "\u{2018}", "\u{2019}", "\u{201C}", "\u{201D}", "•",
    ]

    static let maxSummaryChars = 4_000
    private static let maxHeadChars = 200

    static func classify(_ answer: String) -> NativeAnswerOutcome {
        let head = leadingClause(answer)
        guard !answer.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return .empty }
        if partialHeads.contains(where: { head == $0 || head.hasPrefix($0 + " ") }) { return .partial }
        if standaloneRefusals.contains(where: { head == $0 || head.hasPrefix($0 + " ") }) { return .refused }
        for lead in refusalLeads where head == lead || head.hasPrefix(lead + " ") {
            let remainder = String(head.dropFirst(lead.count)).trimmingCharacters(in: .whitespaces)
            if refusedWork.contains(where: { remainder == $0 || remainder.hasPrefix($0 + " ") }) {
                return .refused
            }
        }
        return .completed
    }

    /// Lowercased, whitespace-collapsed opening clause with Markdown/quote noise removed.
    static func leadingClause(_ answer: String) -> String {
        let trimmed = answer.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let start = trimmed.firstIndex(where: { !leadingNoise.contains($0) }) else { return "" }
        let body = trimmed[start...]
        let clause = body.prefix { !".,;:!?\n\r".contains($0) }
        let normalized = clause
            .lowercased()
            .replacingOccurrences(of: "\u{2019}", with: "'")
            .replacingOccurrences(of: "\u{2018}", with: "'")
            .replacingOccurrences(of: "*", with: "")
            .replacingOccurrences(of: "_", with: "")
            .replacingOccurrences(of: "`", with: "")
            .replacingOccurrences(of: "~", with: "")
            .split(whereSeparator: { $0.isWhitespace })
            .joined(separator: " ")
        return normalized.count <= maxHeadChars ? normalized : String(normalized.prefix(maxHeadChars))
    }

    /// Exception title used when the answer is not a success.
    var failureTitle: String {
        switch self {
        case .empty: return "Agent Returned No Result"
        case .refused: return "Agent Reported No Work Completed"
        case .partial: return "Agent Returned a Partial Result"
        case .completed: return "Agent Completed"
        }
    }

    /// Compact reason merged into work-ledger and milestone summaries.
    var failureNote: String {
        switch self {
        case .empty: return "returned no result"
        case .refused: return "reported it could not do the work"
        case .partial: return "returned a partial result"
        case .completed: return "completed the work"
        }
    }

    /// Bounded readable answer text for holds and persisted reasons.
    static func boundedAnswer(_ raw: String) -> String {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard trimmed.count > maxSummaryChars else { return trimmed }
        let marker = "\n…[truncated]"
        return String(trimmed.prefix(maxSummaryChars - marker.count)) + marker
    }

    /// Hold summary: states why this is not a success, then keeps the harness's own answer
    /// readable (bounded so one giant transcript cannot bloat the alert).
    static func failureSummary(_ outcome: NativeAnswerOutcome, answer: String, context: String) -> String {
        let bounded = boundedAnswer(answer)
        return "\(context) \(outcome.failureNote).\n\n\(bounded)"
    }
}

/// Bounded helpers and tool tag for progress persisted from a remote machine.
enum RemoteMilestone {
    static let toolTag = "remote"
    static var toolSuffix: String { " · \(toolTag)" }
    static let maxProgressChars = 240
    static let maxTouchedFiles = 200
    static let maxTouchedFileChars = 500

    /// One-line, control-free, bounded progress text safe to persist and display.
    static func progress(_ raw: String) -> String {
        let noControls = raw.components(separatedBy: .controlCharacters).joined(separator: " ")
        let singleLine = noControls.split(whereSeparator: { $0.isWhitespace }).joined(separator: " ")
        guard !singleLine.isEmpty else { return "Working…" }
        guard singleLine.count > maxProgressChars else { return singleLine }
        return String(singleLine.prefix(maxProgressChars - 1)) + "…"
    }

    /// Bounded readable final completion/failure reason; drops stray control bytes but keeps line breaks.
    static func boundedFinalReason(_ raw: String) -> String {
        var disallowed = CharacterSet.controlCharacters
        disallowed.remove(charactersIn: "\n\r\t")
        let cleaned = raw.components(separatedBy: disallowed).joined()
        return NativeAnswerOutcome.boundedAnswer(cleaned)
    }

    /// Bounded list of touched paths reported by a remote machine.
    static func boundedFiles(_ files: [String]) -> [String] {
        files.prefix(maxTouchedFiles).map { file in
            let cleaned = file.components(separatedBy: .controlCharacters).joined(separator: " ")
            return String(cleaned.prefix(maxTouchedFileChars))
        }
    }
}
