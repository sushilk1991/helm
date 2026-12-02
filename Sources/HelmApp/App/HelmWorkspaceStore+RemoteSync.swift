import AppKit
import Foundation
import HelmCore

extension HelmWorkspaceStore {

    // MARK: - Unified Multi-Machine Sync (Single View Across All Macs)

    public var activeHubDisplayURL: String {
        connectedRemoteHubURL ?? controlPlane.tailscaleHubBaseURL
    }

    public var selectedTargetMachineID: UUID? {
        get {
            guard let pid = selectedProject?.id else { return nil }
            return selectedTargetMachineByProject[pid] ?? nil
        }
        set {
            guard let pid = selectedProject?.id else { return }
            selectedTargetMachineByProject[pid] = newValue
        }
    }

    public var onlineMachines: [MachineNode] {
        machines.filter { $0.status == .online }
    }

    public var runningLiveDispatchesForSelectedProject: [LiveDispatchActivity] {
        guard let pid = selectedProject?.id else { return [] }
        return activeLiveDispatches.filter { $0.projectID == pid && $0.isRunning }
    }

    public func ledgerEntry(forTaskID taskID: UUID) -> WorkLedgerEntry? {
        selectedProjectWorkLedger.last(where: { $0.taskID == taskID })
    }

    public func liveActivity(forProjectID projectID: UUID, channel: ChatChannelKind) -> LiveDispatchActivity? {
        let running = activeLiveDispatches.filter { $0.projectID == projectID && $0.isRunning }
        guard !running.isEmpty else { return nil }
        if case .direct(let aid) = channel {
            return running.first(where: { $0.agentID == aid }) ?? running.first
        }
        return running.first
    }

    @discardableResult
    public func autoConnectSavedRemoteHubIfReachable() async -> Bool {
        guard let saved = RemoteHubClient.loadSavedConfig() else { return false }
        let healthy = await RemoteHubClient.checkHubHealth(hubURL: saved.hubURL)
        guard healthy else { return false }
        await activateRemoteHubSession(config: saved)
        return true
    }

    public func scanTailscaleHubs() async {
        let hubs = await TailscaleDiscovery.discoverActiveHubs(from: controlPlane.tailscaleStatus)
        self.discoveredTailscaleHubs = hubs
    }

    public func quickConnectToDiscoveredHub(_ hub: DiscoveredHelmHub) async throws {
        let cfg = try await RemoteHubClient.quickJoinTailnet(hubURL: hub.hubURL)
        await activateRemoteHubSession(config: cfg)
    }

    public func activateRemoteHubSession(config: HelmNodeClient.Config) async {
        // Stop local hub so this Mac acts cleanly as a synced client + native runner for the primary Hub
        await controlPlane.stopHub()
        await controlPlane.nodeClient.startLoop(with: config)
        RemoteHubClient.saveConfig(config)
        self.isConnectedAsRemoteNode = true
        self.connectedRemoteHubURL = config.hubURL
        self.connectedRemoteAuthToken = config.authToken
        self.showOnboarding = false
        self.hasCompletedOnboarding = true

        // Immediate initial pull so the single view populates right away
        await pullRemoteSnapshotOnce()

        remoteSyncTask?.cancel()
        remoteSyncTask = Task { [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(for: .milliseconds(1500))
                guard !Task.isCancelled else { break }
                await self?.pullRemoteSnapshotOnce()
            }
        }
    }

    public func pullRemoteSnapshotOnce() async {
        guard isConnectedAsRemoteNode, let hubURL = connectedRemoteHubURL else { return }
        do {
            let snap = try await RemoteHubClient.fetchSnapshot(hubURL: hubURL, authToken: connectedRemoteAuthToken)
            self.connectedRemoteHubName = snap.hubName
            if let err = self.bannerErrorMessage, err.lowercased().contains("project not found") {
                self.bannerErrorMessage = nil
            }
            controlPlane.applyRemoteSnapshot(snap)
            for p in snap.projects {
                let k = p.id.uuidString
                let msgs = snap.chatMessagesByProject[k] ?? []
                chatMessagesByProject[p.id] = msgs
                workFeedByProject[p.id] = snap.workFeedByProject[k] ?? []
                routinesByProject[p.id] = snap.routinesByProject[k] ?? []
                sharedStateByProject[p.id] = snap.sharedStateByProject[k] ?? []
                if let pending = pendingChatMessagesByProject[p.id], !pending.isEmpty {
                    let persistedContents = Set(msgs.filter { $0.senderKind == .user }.map(\.content))
                    let remaining = pending.filter { !persistedContents.contains($0.content) }
                    pendingChatMessagesByProject[p.id] = remaining.isEmpty ? nil : remaining
                }
            }
            if selectedProjectID == nil || !snap.projects.contains(where: { $0.id == selectedProjectID }) {
                selectedProjectID = snap.projects.first?.id
            }
            if selectedAgentID == nil {
                selectedAgentID = selectedProjectAgents.first?.id
            }
        } catch {
            // Keep existing mirrored UI intact on transient Tailscale hiccups
        }
    }

    public func rerouteTaskToMachine(
        projectID: UUID? = nil,
        taskID: UUID?,
        targetMachineID: UUID?,
        promptOverride: String? = nil,
        channel: ChatChannelKind? = nil,
        agentID: UUID? = nil
    ) async {
        guard let pid = projectID ?? selectedProject?.id else { return }
        let ch = channel ?? selectedChatChannel
        bannerErrorMessage = nil
        if isConnectedAsRemoteNode, let hubURL = connectedRemoteHubURL {
            do {
                try await RemoteHubClient.rerouteTask(
                    hubURL: hubURL,
                    authToken: connectedRemoteAuthToken,
                    projectID: pid,
                    taskID: taskID,
                    targetMachineID: targetMachineID,
                    promptOverride: promptOverride,
                    channel: ch,
                    agentID: agentID
                )
                await pullRemoteSnapshotOnce()
            } catch {
                bannerErrorMessage = error.localizedDescription
            }
            return
        }
        Task { [weak self] in
            guard let self else { return }
            do {
                _ = try await self.controlPlane.rerouteTaskToMachine(
                    projectID: pid,
                    taskID: taskID,
                    targetMachineID: targetMachineID,
                    promptOverride: promptOverride,
                    channel: ch,
                    agentID: agentID
                )
                await self.refreshProjectDetails(projectID: pid, notifyExceptions: true)
            } catch {
                self.bannerErrorMessage = error.localizedDescription
            }
        }
    }

    public func setAgentPreferredMachine(agentID: UUID, machineID: UUID?) async {
        if isConnectedAsRemoteNode, let hubURL = connectedRemoteHubURL {
            do {
                try await RemoteHubClient.setAgentMachine(
                    hubURL: hubURL,
                    authToken: connectedRemoteAuthToken,
                    agentID: agentID,
                    machineID: machineID
                )
                await pullRemoteSnapshotOnce()
            } catch {
                bannerErrorMessage = error.localizedDescription
            }
            return
        }
        do {
            try await controlPlane.setAgentPreferredMachine(agentID: agentID, machineID: machineID)
            if let pid = selectedProject?.id {
                await refreshProjectDetails(projectID: pid, notifyExceptions: false)
            }
        } catch {
            bannerErrorMessage = error.localizedDescription
        }
    }

    public func openHubWebConsole() {
        if let url = URL(string: activeHubDisplayURL) {
            NSWorkspace.shared.open(url)
        }
    }

    /// Resolves legacy `"This Mac"` labels into the actual Hub machine's friendly name (e.g. `Mac mini`).
    public func displayMachineName(_ raw: String) -> String {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.isEmpty || trimmed.lowercased() == "this mac" {
            if let hubName = connectedRemoteHubName, !hubName.isEmpty {
                return hubName
            }
            if let local = machines.first(where: { $0.role == .local }), !local.name.isEmpty {
                return local.name
            }
            return Host.current().localizedName ?? "Mac"
        }
        return trimmed
    }

    public struct ProjectMachineSubscript: Sendable, Equatable {
        public let label: String
        public let tooltip: String
        public let isActiveRun: Bool
        public let hostingMachineCount: Int

        public init(label: String, tooltip: String, isActiveRun: Bool, hostingMachineCount: Int) {
            self.label = label
            self.tooltip = tooltip
            self.isActiveRun = isActiveRun
            self.hostingMachineCount = hostingMachineCount
        }
    }

    /// Resolves a concise machine subscript for a project row in the left sidebar
    /// based on live `MachineTelemetry.workspaceRepos`, active dispatches, and host ownership.
    public func projectMachineSubscript(for project: Project) -> ProjectMachineSubscript {
        let repoName = project.workspaceRoot.lastPathComponent.lowercased()
        let orderedMachines = machines.sorted { lhs, rhs in
            if lhs.status != rhs.status { return lhs.status == .online }
            if lhs.role != rhs.role { return lhs.role == .local }
            return lhs.name < rhs.name
        }

        var matched: [MachineNode] = []
        for machine in orderedMachines {
            let hasInTelemetry = machine.telemetry?.workspaceRepos.contains(where: { $0.lowercased() == repoName }) ?? false
            let hasLocalFolder = machine.role == .local
                && !isConnectedAsRemoteNode
                && FileManager.default.fileExists(atPath: project.workspaceRoot.path)
            if hasInTelemetry || hasLocalFolder {
                matched.append(machine)
            }
        }

        let liveRun = activeLiveDispatches.first(where: { $0.projectID == project.id && $0.isRunning })
        let fallbackRaw = connectedRemoteHubName
            ?? orderedMachines.first(where: { $0.role == .local })?.name
            ?? localMachineName
        let fallbackCompact = Self.compactMachineLabel(displayMachineName(fallbackRaw))

        let hostNames: [String] = matched.isEmpty
            ? [displayMachineName(fallbackRaw)]
            : matched.map { displayMachineName($0.name) }

        if let liveRun {
            let activeFull = displayMachineName(liveRun.machineName)
            let activeCompact = Self.compactMachineLabel(activeFull)
            let hostsSummary = hostNames.joined(separator: ", ")
            return ProjectMachineSubscript(
                label: activeCompact,
                tooltip: "Running \(liveRun.agentName) on \(activeFull) · Available on \(hostsSummary)\n\(project.workspaceRoot.path)",
                isActiveRun: true,
                hostingMachineCount: max(1, matched.count)
            )
        }

        let label: String
        if matched.isEmpty {
            label = fallbackCompact
        } else if matched.count == 1 {
            label = Self.compactMachineLabel(displayMachineName(matched[0].name))
        } else {
            let primary = Self.compactMachineLabel(displayMachineName(matched[0].name))
            label = "\(primary) +\(matched.count - 1)"
        }

        let hostsSummary = hostNames.joined(separator: ", ")
        return ProjectMachineSubscript(
            label: label,
            tooltip: "Hosted on \(hostsSummary)\n\(project.workspaceRoot.path)",
            isActiveRun: false,
            hostingMachineCount: max(1, matched.count)
        )
    }

    public func cancelOrDismissTask(taskID: UUID) async {
        bannerErrorMessage = nil
        if isConnectedAsRemoteNode, let hubURL = connectedRemoteHubURL {
            do {
                try await RemoteHubClient.cancelTask(hubURL: hubURL, authToken: connectedRemoteAuthToken, taskID: taskID)
                await pullRemoteSnapshotOnce()
            } catch {
                bannerErrorMessage = error.localizedDescription
            }
            return
        }
        do {
            try await controlPlane.cancelOrDismissTask(taskID: taskID)
            if let pid = selectedProject?.id {
                await refreshProjectDetails(projectID: pid, notifyExceptions: false)
            }
        } catch {
            bannerErrorMessage = error.localizedDescription
        }
    }

    public func addMemoryNote(projectID: UUID, title: String, content: String, isRule: Bool) async throws {
        let cleanTitle = title.trimmingCharacters(in: .whitespacesAndNewlines)
        let cleanContent = content.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !cleanTitle.isEmpty, !cleanContent.isEmpty else {
            throw ControlPlaneError.invalidInput("Title and content are required.")
        }
        if isConnectedAsRemoteNode, let hubURL = connectedRemoteHubURL {
            try await RemoteHubClient.addMemoryNote(
                hubURL: hubURL,
                authToken: connectedRemoteAuthToken,
                projectID: projectID,
                title: cleanTitle,
                content: cleanContent,
                isRule: isRule
            )
            await pullRemoteSnapshotOnce()
            return
        }
        try await controlPlane.addHumanMemoryNote(
            projectID: projectID,
            title: cleanTitle,
            content: cleanContent,
            isRule: isRule
        )
        await refreshProjectDetails(projectID: projectID, notifyExceptions: false)
    }
}
