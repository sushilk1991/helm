import AppKit
import HelmCore
import SwiftUI

public struct ProjectSidebarView: View {
    @Bindable var store: HelmWorkspaceStore

    @Environment(\.accessibilityReduceMotion) private var systemReduceMotion
    @Environment(\.helmReduceMotion) private var forcedReduceMotion
    @Environment(\.helmTextScale) private var textScale

    @State private var isHoveringUpdateIcon: Bool = false
    @State private var hoveredAgentRowID: UUID?
    @State private var spinAngle: Double = 0

    public init(store: HelmWorkspaceStore) {
        self.store = store
    }

    private var effectiveReduceMotion: Bool {
        systemReduceMotion || forcedReduceMotion
    }

    private var updater: AppUpdateManager {
        store.updateManager
    }

    public var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            // Clean App Header + Update Icon
            HStack(spacing: HelmSpace.m) {
                CompassHelmLogo(
                    size: 26,
                    style: .emblem,
                    hasOpenException: store.totalOpenExceptionCount > 0,
                    settleTrigger: store.settleHelmCounter
                )
                Text("Helm")
                    .font(.system(size: 15 * textScale, weight: .bold, design: .rounded))
                    .foregroundStyle(HelmInk.primary)

                Spacer(minLength: 0)

                sidebarUpdateButton
            }
            .padding(.horizontal, 14)
            .padding(.vertical, 12)

            Divider().overlay(HelmSurface.line)

            WorkspaceLocation(store: store)
            // Projects + Nested Agents Tree (single source of truth — zero duplication)
            ScrollView {
                VStack(alignment: .leading, spacing: 4) {
                    HStack(spacing: 6) {
                        Text("Projects")
                            .font(HelmType.meta(textScale, weight: .semibold))
                            .foregroundStyle(HelmInk.secondary)
                            .textCase(.uppercase)
                            .tracking(0.5)

                        Spacer(minLength: 0)

                        Button {
                            store.showNewProjectSheet = true
                        } label: {
                            Image(systemName: "plus")
                                .font(.system(size: 11.5 * textScale, weight: .semibold))
                                .foregroundStyle(HelmInk.secondary)
                                .frame(width: 22, height: 22)
                                .background(HelmSurface.well.opacity(0.8), in: RoundedRectangle(cornerRadius: 6, style: .continuous))
                                .overlay(
                                    RoundedRectangle(cornerRadius: 6, style: .continuous)
                                        .strokeBorder(HelmSurface.line, lineWidth: 0.75)
                                )
                        }
                        .buttonStyle(.plain)
                        .accessibilityLabel("New Project")
                        .help("New Project (⌘N)")
                    }
                    .padding(.horizontal, 14)
                    .padding(.top, 12)
                    .padding(.bottom, 5)

                    if store.projects.isEmpty {
                        VStack(alignment: .leading, spacing: 8) {
                            Text("No projects yet")
                                .font(HelmType.label(textScale, weight: .medium))
                                .foregroundStyle(HelmInk.secondary)
                            Text("Add a local folder to start chatting with agents.")
                                .font(HelmType.meta(textScale))
                                .foregroundStyle(HelmInk.muted)
                            Button {
                                store.showNewProjectSheet = true
                            } label: {
                                Label("New Project", systemImage: "plus")
                                    .frame(maxWidth: .infinity)
                            }
                            .buttonStyle(HelmSecondaryButtonStyle())
                            .padding(.top, 2)
                        }
                        .padding(.horizontal, 14)
                        .padding(.vertical, 8)
                    } else {
                        ForEach(store.projects) { project in
                            projectTreeSection(project)
                        }
                    }
                }
                .padding(.bottom, 12)
            }

            // Inline Update Banner (appears only when an update is available / downloading / installing)
            if let release = updater.state.availableRelease {
                sidebarUpdateBanner(release: release)
                    .padding(.horizontal, 10)
                    .padding(.bottom, 8)
                    .transition(.move(edge: .bottom).combined(with: .opacity))
            }

            Divider().overlay(HelmSurface.line)

            // Bottom Dock: Fleet & Live Activity + This Mac Telemetry & Caffeinate + Utility Row
            VStack(alignment: .leading, spacing: 8) {
                sidebarFleetStatusCard
                sidebarSystemHealthDock
                sidebarUtilityFooterRow
            }
            .padding(.horizontal, 12)
            .padding(.vertical, 11)
        }
        .background(HelmSurface.sidebar)
        .animation(effectiveReduceMotion ? HelmMotion.exit : HelmMotion.state, value: updater.state)
    }

    // MARK: - Project Tree Section (Project -> Team Chat + Agents + Add Agent)

    private func projectTreeSection(_ project: Project) -> some View {
        let isSelected = store.selectedProject?.id == project.id
        let openCount = (store.controlPlane.openExceptionsByProject[project.id] ?? []).count
        let agents = store.controlPlane.agentsByProject[project.id] ?? []
        let activeChannel = store.selectedChatChannel
        let machineSub = store.projectMachineSubscript(for: project)

        return VStack(alignment: .leading, spacing: 2) {
            // Project Header Row with Machine Subscript & Folder Context Menu
            Button {
                store.selectProject(project.id)
            } label: {
                HStack(alignment: .top, spacing: 7) {
                    Image(systemName: isSelected ? "chevron.down" : "chevron.right")
                        .font(.system(size: 10 * textScale, weight: .semibold))
                        .foregroundStyle(HelmInk.muted)
                        .frame(width: 10)
                        .padding(.top, 5)

                    Image(systemName: isSelected ? "folder.fill" : "folder")
                        .font(HelmType.meta(textScale, weight: .medium))
                        .foregroundStyle(isSelected ? HelmAccent.primary : HelmInk.secondary)
                        .padding(.top, 2)

                    VStack(alignment: .leading, spacing: 2) {
                        HStack(spacing: 5) {
                            Text(project.name)
                                .font(.system(size: 13.5 * textScale, weight: isSelected ? .semibold : .medium))
                                .foregroundStyle(HelmInk.primary)
                                .lineLimit(1)
                                .truncationMode(.tail)

                            Spacer(minLength: 4)

                            if openCount > 0 {
                                Circle()
                                    .fill(HelmSemantic.attention)
                                    .frame(width: 7, height: 7)
                                    .help("\(openCount) item(s) need attention")
                            } else if project.status == .running || machineSub.isActiveRun {
                                Circle()
                                    .fill(HelmSemantic.steady)
                                    .frame(width: 7, height: 7)
                                    .help("Working")
                            }
                        }

                        // Quiet machine subscript showing where this project lives / runs
                        HStack(spacing: 4) {
                            Image(systemName: machineSymbolName(for: machineSub.label))
                                .font(.system(size: 9.5 * textScale, weight: .medium))
                                .foregroundStyle(machineSub.isActiveRun ? HelmSemantic.steady : HelmInk.muted)
                            Text(machineSub.isActiveRun ? "Running · \(machineSub.label)" : machineSub.label)
                                .font(.system(size: 11 * textScale, weight: machineSub.isActiveRun ? .semibold : .regular))
                                .foregroundStyle(machineSub.isActiveRun ? HelmSemantic.steady : HelmInk.muted)
                                .lineLimit(1)
                                .truncationMode(.tail)
                        }
                    }
                }
                .padding(.horizontal, 9)
                .padding(.vertical, 7)
                .background(
                    RoundedRectangle(cornerRadius: HelmRadius.control, style: .continuous)
                        .fill(isSelected ? HelmSurface.elevated.opacity(0.75) : Color.clear)
                )
                .overlay(
                    RoundedRectangle(cornerRadius: HelmRadius.control, style: .continuous)
                        .strokeBorder(isSelected ? HelmSurface.line : Color.clear, lineWidth: 0.75)
                )
                .padding(.horizontal, 8)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .help(machineSub.tooltip)
            .contextMenu {
                Text(project.workspaceRoot.path)
                Divider()
                Button {
                    NSWorkspace.shared.activateFileViewerSelecting([project.workspaceRoot])
                } label: {
                    Label("Reveal in Finder", systemImage: "folder")
                }
                Button {
                    NSPasteboard.general.clearContents()
                    NSPasteboard.general.setString(project.workspaceRoot.path, forType: .string)
                } label: {
                    Label("Copy Folder Path", systemImage: "doc.on.doc")
                }
                Divider()
                Menu("Workspace Access: \(project.sandboxTrustPolicy.displayName)") {
                    ForEach(SandboxTrustPolicy.allCases, id: \.self) { policy in
                        Button {
                            Task {
                                try? await store.updateProjectTrustPolicy(policy, projectID: project.id)
                            }
                        } label: {
                            if project.sandboxTrustPolicy == policy {
                                Label(policy.displayName, systemImage: "checkmark")
                            } else {
                                Text(policy.displayName)
                            }
                        }
                    }
                }
            }

            // Expanded Channels & Agents for Selected Project
            if isSelected {
                VStack(alignment: .leading, spacing: 2) {
                    // Project views: Team Chat / Tasks / Memory
                    sidebarProjectViewRow(
                        title: "Team Chat",
                        systemImage: "bubble.left.and.bubble.right",
                        isSelected: store.canvasMode == .chat && activeChannel == .crew,
                        badge: nil
                    ) {
                        store.selectChatChannel(.crew)
                    }

                    sidebarProjectViewRow(
                        title: "Automations",
                        systemImage: "bolt.horizontal.circle",
                        isSelected: store.canvasMode == .routines,
                        badge: (store.routinesByProject[project.id] ?? store.controlPlane.routinesByProject[project.id] ?? []).filter(\.isEnabled).count
                    ) {
                        store.showProjectCanvas(.routines)
                        Task { await store.refreshRoutines(projectID: project.id) }
                    }

                    sidebarProjectViewRow(
                        title: "Tasks",
                        systemImage: "checklist",
                        isSelected: store.canvasMode == .tasks,
                        badge: (store.controlPlane.tasksByProject[project.id] ?? []).count
                            + (store.routinesByProject[project.id] ?? store.controlPlane.routinesByProject[project.id] ?? [])
                                .filter(\.appearsInTasks).count
                    ) {
                        store.showProjectCanvas(.tasks)
                    }

                    sidebarProjectViewRow(
                        title: "Memory",
                        systemImage: "brain",
                        isSelected: store.canvasMode == .memory,
                        badge: nil
                    ) {
                        store.showProjectCanvas(.memory)
                    }

                    // Individual Agents (1-on-1 Chat)
                    ForEach(agents) { agent in
                        sidebarAgentRow(
                            agent,
                            isActive: store.canvasMode == .chat && activeChannel == .direct(agentID: agent.id)
                        )
                    }

                    // + Add Agent Row
                    Button {
                        store.showAddAgentSheet = true
                    } label: {
                        HStack(spacing: 8) {
                            Image(systemName: "plus")
                                .font(HelmType.meta(textScale, weight: .semibold))
                                .foregroundStyle(HelmInk.muted)
                                .frame(width: 20, height: 20)

                            Text("Add Agent")
                                .font(HelmType.label(textScale, weight: .medium))
                                .foregroundStyle(HelmInk.muted)

                            Spacer(minLength: 0)
                        }
                        .padding(.leading, 22)
                        .padding(.trailing, 10)
                        .padding(.vertical, 5)
                        .padding(.horizontal, 8)
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .help("Add an agent to \(project.name) (⇧⌘A)")
                }
                .padding(.top, 2)
                .padding(.bottom, 6)
            }
        }
    }

    private func sidebarProjectViewRow(
        title: String,
        systemImage: String,
        isSelected: Bool,
        badge: Int?,
        action: @escaping () -> Void
    ) -> some View {
        Button(action: action) {
            HStack(spacing: 8) {
                Image(systemName: systemImage)
                    .font(HelmType.meta(textScale, weight: .medium))
                    .foregroundStyle(isSelected ? HelmAccent.primary : HelmInk.secondary)
                    .frame(width: 20, height: 20)

                Text(title)
                    .font(HelmType.label(textScale, weight: isSelected ? .semibold : .medium))
                    .foregroundStyle(isSelected ? HelmInk.primary : HelmInk.secondary)
                    .lineLimit(1)

                Spacer(minLength: 0)

                if let badge, badge > 0 {
                    Text("\(badge)")
                        .font(HelmType.meta(textScale, weight: .semibold))
                        .monospacedDigit()
                        .foregroundStyle(isSelected ? HelmAccent.primary : HelmInk.secondary)
                        .padding(.horizontal, 7)
                        .padding(.vertical, 2)
                        .background(HelmSurface.well, in: Capsule())
                }
            }
            .padding(.leading, 22)
            .padding(.trailing, 10)
            .padding(.vertical, 6)
            .background(
                RoundedRectangle(cornerRadius: HelmRadius.control, style: .continuous)
                    .fill(isSelected ? HelmSurface.selectedWash : Color.clear)
            )
            .overlay { sidebarSelectionIndicator(isSelected) }
            .padding(.horizontal, 8)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
    }

    private func sidebarAgentRow(_ agent: AgentProfile, isActive: Bool) -> some View {
        let isWorking = agent.activityState == .thinking
            || agent.activityState == .executing
            || agent.activityState == .browsing
            || store.activeTask(for: agent.id) != nil
        let isHovered = hoveredAgentRowID == agent.id

        return HStack(spacing: 8) {
            Button {
                store.selectAgent(agent.id, openDirectChat: true, openInspector: false)
            } label: {
                HStack(spacing: 8) {
                    AgentCharacterCanvas(
                        seed: agent.characterSeed,
                        state: agent.activityState,
                        size: 20,
                        showStageBacking: false,
                        interactive: false
                    )

                    VStack(alignment: .leading, spacing: 1) {
                        Text(agent.name)
                            .font(HelmType.label(textScale, weight: isActive ? .semibold : .medium))
                            .foregroundStyle(isActive ? HelmInk.primary : HelmInk.secondary)
                            .lineLimit(1)
                        Text(agent.backend.displayName)
                            .font(HelmType.meta(textScale))
                            .foregroundStyle(HelmInk.muted)
                            .lineLimit(1)
                    }

                    Spacer(minLength: 4)

                    if isWorking {
                        Circle()
                            .fill(HelmSemantic.steady)
                            .frame(width: 7, height: 7)
                            .overlay(Circle().strokeBorder(HelmSemantic.steady.opacity(0.35), lineWidth: 2).scaleEffect(1.6))
                            .help("Working")
                    } else if agent.activityState == .exception {
                        Circle()
                            .fill(HelmSemantic.attention)
                            .frame(width: 6, height: 6)
                    }
                }
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)

            if isHovered || (store.showAgentConfigSheet && store.selectedAgent?.id == agent.id) {
                Button {
                    withAnimation(effectiveReduceMotion ? HelmMotion.exit : HelmMotion.state) {
                        store.inspectAgent(agent.id)
                    }
                } label: {
                    Image(systemName: "slider.horizontal.3")
                        .font(HelmType.meta(textScale, weight: .medium))
                        .foregroundStyle(HelmInk.secondary)
                        .frame(width: 20, height: 20)
                }
                .buttonStyle(.plain)
                .help("Edit \(agent.name)'s prompt & engine")
            }
        }
        .padding(.leading, 22)
        .padding(.trailing, 10)
        .padding(.vertical, 5)
        .background(
            RoundedRectangle(cornerRadius: HelmRadius.control, style: .continuous)
                .fill(isActive ? HelmSurface.selectedWash : (isHovered ? HelmSurface.elevated.opacity(0.45) : Color.clear))
        )
        .overlay { sidebarSelectionIndicator(isActive) }
        .padding(.horizontal, 8)
        .onHover { hovering in
            hoveredAgentRowID = hovering ? agent.id : (hoveredAgentRowID == agent.id ? nil : hoveredAgentRowID)
        }
    }

    @ViewBuilder
    private func sidebarSelectionIndicator(_ isSelected: Bool) -> some View {
        if isSelected {
            RoundedRectangle(cornerRadius: HelmRadius.control, style: .continuous)
                .strokeBorder(HelmAccent.primary.opacity(0.45), lineWidth: 1)
                .overlay(alignment: .leading) {
                    Capsule()
                        .fill(HelmAccent.primary)
                        .frame(width: 3, height: 18)
                        .padding(.leading, 4)
                }
                .allowsHitTesting(false)
        }
    }

    // MARK: - Left-Sidebar Update Icon & Popover

    private var sidebarUpdateButton: some View {
        let hasUpdate = updater.state.availableRelease != nil
        let isChecking: Bool = {
            if case .checking = updater.state { return true }
            return false
        }()
        let isUpToDate: Bool = {
            if case .upToDate = updater.state { return true }
            return false
        }()

        return Button {
            updater.showUpdatePopover.toggle()
            if case .idle = updater.state {
                Task { await updater.checkForUpdates(userInitiated: true) }
            }
        } label: {
            ZStack(alignment: .topTrailing) {
                Group {
                    if hasUpdate {
                        Image(systemName: "arrow.down.circle.fill")
                            .font(.system(size: 14, weight: .semibold))
                            .foregroundStyle(HelmAccent.primary)
                    } else if isChecking {
                        Image(systemName: "arrow.triangle.2.circlepath")
                            .font(HelmType.meta(textScale, weight: .semibold))
                            .foregroundStyle(HelmAccent.primary)
                            .rotationEffect(.degrees(effectiveReduceMotion ? 0 : spinAngle))
                    } else if isUpToDate {
                        Image(systemName: "checkmark.circle")
                            .font(.system(size: 13, weight: .medium))
                            .foregroundStyle(HelmSemantic.steady)
                    } else {
                        Image(systemName: "arrow.down.circle")
                            .font(.system(size: 13, weight: .medium))
                            .foregroundStyle(isHoveringUpdateIcon ? HelmInk.primary : HelmInk.muted)
                    }
                }
                .frame(width: 28, height: 28)
                .background(
                    RoundedRectangle(cornerRadius: HelmRadius.control, style: .continuous)
                        .fill(hasUpdate
                            ? HelmAccent.primarySoft
                            : (isHoveringUpdateIcon ? HelmSurface.elevated : Color.clear))
                )
                .overlay(
                    RoundedRectangle(cornerRadius: HelmRadius.control, style: .continuous)
                        .strokeBorder(
                            hasUpdate
                                ? HelmAccent.primary.opacity(0.35)
                                : (isHoveringUpdateIcon ? HelmSurface.line : Color.clear),
                            lineWidth: 1
                        )
                )

                if hasUpdate {
                    Circle()
                        .fill(HelmAccent.brass)
                        .frame(width: 7, height: 7)
                        .overlay(Circle().strokeBorder(HelmSurface.sidebar, lineWidth: 1.5))
                        .offset(x: 2, y: -2)
                }
            }
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel("App Updates")
        .onHover { hovering in
            withAnimation(HelmMotion.micro) {
                isHoveringUpdateIcon = hovering
            }
        }
        .onChange(of: isChecking) { _, active in
            if active && !effectiveReduceMotion {
                spinAngle = 0
                withAnimation(.linear(duration: 1.0).repeatForever(autoreverses: false)) {
                    spinAngle = 360
                }
            } else {
                withAnimation(.default) {
                    spinAngle = 0
                }
            }
        }
        .help(updateTooltip)
        .popover(
            isPresented: Binding(
                get: { updater.showUpdatePopover },
                set: { updater.showUpdatePopover = $0 }
            ),
            arrowEdge: .trailing
        ) {
            updatePopoverContent
        }
    }

    private var updateTooltip: String {
        switch updater.state {
        case .available(let release):
            return "Update v\(release.version.displayString) available"
        case .downloading(let progress, let release):
            return "Downloading v\(release.version.displayString) (\(Int(progress * 100))%)"
        case .waitingForIdle(let release):
            return "v\(release.version.displayString) ready — waiting for active agents to finish"
        case .installing(let release):
            return "Installing v\(release.version.displayString)…"
        case .checking:
            return "Checking for updates…"
        case .upToDate:
            return "Helm v\(updater.currentVersionString) is up to date"
        case .failed:
            return "Update check failed — click to retry"
        case .idle:
            return "Check for Updates (v\(updater.currentVersionString))"
        }
    }

    private var updatePopoverContent: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack(spacing: 10) {
                CompassHelmLogo(size: 26, style: .emblem)
                VStack(alignment: .leading, spacing: 1) {
                    Text("Helm Updates")
                        .font(HelmType.label(textScale, weight: .semibold))
                        .foregroundStyle(HelmInk.primary)
                    Text("Current version v\(updater.currentVersionString)")
                        .font(HelmType.meta(textScale))
                        .monospacedDigit()
                        .foregroundStyle(HelmInk.secondary)
                }
                Spacer()
            }

            Divider().overlay(HelmSurface.line)

            switch updater.state {
            case .idle:
                Text("Check GitHub Releases for signed & notarized updates.")
                    .font(HelmType.meta(textScale))
                    .foregroundStyle(HelmInk.secondary)

            case .checking:
                HStack(spacing: 8) {
                    ProgressView()
                        .controlSize(.small)
                    Text("Checking GitHub Releases…")
                        .font(HelmType.meta(textScale))
                        .foregroundStyle(HelmInk.secondary)
                }

            case .upToDate(let checkedAt):
                HStack(spacing: 8) {
                    Image(systemName: "checkmark.seal.fill")
                        .foregroundStyle(HelmSemantic.steady)
                    VStack(alignment: .leading, spacing: 2) {
                        Text("You're up to date")
                            .font(HelmType.label(textScale, weight: .medium))
                            .foregroundStyle(HelmInk.primary)
                        Text("Checked \(checkedAt, format: .dateTime.hour().minute())")
                            .font(HelmType.meta(textScale))
                            .foregroundStyle(HelmInk.muted)
                    }
                }

            case .available(let release):
                VStack(alignment: .leading, spacing: 8) {
                    HStack {
                        Text("Helm v\(release.version.displayString) Available")
                            .font(HelmType.label(textScale, weight: .semibold))
                            .foregroundStyle(HelmAccent.primary)
                        Spacer()
                        MetadataTag("Notarized")
                    }
                    if !release.notes.isEmpty {
                        ScrollView {
                            Text(release.notes)
                                .font(HelmType.meta(textScale))
                                .foregroundStyle(HelmInk.secondary)
                                .frame(maxWidth: .infinity, alignment: .leading)
                        }
                        .frame(maxHeight: 110)
                    }
                }

            case .downloading(let progress, let release):
                VStack(alignment: .leading, spacing: 6) {
                    HStack {
                        Text("Downloading v\(release.version.displayString)…")
                            .font(HelmType.label(textScale, weight: .semibold))
                            .foregroundStyle(HelmInk.primary)
                        Spacer()
                        Text("\(Int(progress * 100))%")
                            .font(HelmType.meta(textScale))
                            .monospacedDigit()
                            .foregroundStyle(HelmInk.secondary)
                    }
                    ProgressView(value: progress)
                        .progressViewStyle(.linear)
                }

            case .waitingForIdle(let release):
                VStack(alignment: .leading, spacing: 6) {
                    Label("v\(release.version.displayString) Downloaded & Verified", systemImage: "checkmark.shield.fill")
                        .font(HelmType.label(textScale, weight: .semibold))
                        .foregroundStyle(HelmSemantic.steady)
                    Text("Waiting for \(updater.activeRunningProjectCount) active project(s) to finish before restarting—no running agents will be interrupted.")
                        .font(HelmType.meta(textScale))
                        .foregroundStyle(HelmInk.secondary)
                }

            case .installing(let release):
                HStack(spacing: 8) {
                    ProgressView()
                        .controlSize(.small)
                    Text("Checkpointing active state & installing v\(release.version.displayString)…")
                        .font(HelmType.meta(textScale))
                        .foregroundStyle(HelmInk.secondary)
                }

            case .failed(let message):
                VStack(alignment: .leading, spacing: 4) {
                    Label("Update check failed", systemImage: "exclamationmark.triangle.fill")
                        .font(HelmType.label(textScale, weight: .semibold))
                        .foregroundStyle(HelmSemantic.attention)
                    Text(message)
                        .font(HelmType.meta(textScale))
                        .foregroundStyle(HelmInk.secondary)
                        .lineLimit(3)
                }
            }

            if case .available = updater.state, updater.activeRunningProjectCount > 0 {
                Text("\(updater.activeRunningProjectCount) project(s) currently running. Updating checkpoints state to SQLite and auto-resumes on relaunch, or waits until idle.")
                    .font(HelmType.meta(textScale))
                    .foregroundStyle(HelmInk.muted)
            }

            HStack(spacing: 8) {
                if case .available(let release) = updater.state {
                    if updater.activeRunningProjectCount > 0 {
                        Button("When Idle") {
                            Task { await updater.downloadAndInstall(release, deferUntilIdle: true) }
                        }
                        .buttonStyle(HelmSecondaryButtonStyle())

                        Button {
                            Task { await updater.downloadAndInstall(release, deferUntilIdle: false) }
                        } label: {
                            Text("Safe Update")
                                .frame(maxWidth: .infinity)
                        }
                        .buttonStyle(HelmPrimaryButtonStyle())
                    } else {
                        Button {
                            Task { await updater.downloadAndInstall(release, deferUntilIdle: false) }
                        } label: {
                            Label("Install & Restart", systemImage: "arrow.down.circle.fill")
                                .frame(maxWidth: .infinity)
                        }
                        .buttonStyle(HelmPrimaryButtonStyle())
                    }
                } else if case .waitingForIdle(let release) = updater.state {
                    Button("Cancel Wait") {
                        updater.cancelWaitingForIdle()
                    }
                    .buttonStyle(HelmSecondaryButtonStyle())

                    Button {
                        Task { await updater.downloadAndInstall(release, deferUntilIdle: false) }
                    } label: {
                        Text("Restart Now")
                            .frame(maxWidth: .infinity)
                    }
                    .buttonStyle(HelmPrimaryButtonStyle())
                } else {
                    Button {
                        Task { await updater.checkForUpdates(userInitiated: true) }
                    } label: {
                        Text("Check Now")
                            .frame(maxWidth: .infinity)
                    }
                    .buttonStyle(HelmSecondaryButtonStyle())
                    .disabled(updater.state.isBusy)
                }

                Button {
                    updater.openReleasesPage()
                } label: {
                    Image(systemName: "arrow.up.right.square")
                }
                .buttonStyle(HelmSecondaryButtonStyle())
                .help("Open Releases on GitHub")
            }
        }
        .padding(14)
        .frame(width: 280)
        .background(HelmSurface.elevated)
    }

    private func sidebarUpdateBanner(release: HelmReleaseInfo) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 8) {
                Image(systemName: "sparkles")
                    .font(HelmType.label(textScale, weight: .semibold))
                    .foregroundStyle(HelmAccent.primary)
                VStack(alignment: .leading, spacing: 1) {
                    Text("Update v\(release.version.displayString)")
                        .font(HelmType.label(textScale, weight: .semibold))
                        .foregroundStyle(HelmInk.primary)
                    Text(bannerSubtitle)
                        .font(HelmType.meta(textScale))
                        .foregroundStyle(HelmInk.secondary)
                }
                Spacer(minLength: 0)
            }

            switch updater.state {
            case .downloading(let progress, _):
                ProgressView(value: progress)
                    .progressViewStyle(.linear)
            case .waitingForIdle:
                HStack(spacing: 6) {
                    Button("Cancel") {
                        updater.cancelWaitingForIdle()
                    }
                    .buttonStyle(HelmSecondaryButtonStyle())
                    Button {
                        Task { await updater.downloadAndInstall(release, deferUntilIdle: false) }
                    } label: {
                        Text("Restart Now")
                            .font(HelmType.label(textScale, weight: .semibold))
                            .frame(maxWidth: .infinity)
                    }
                    .buttonStyle(HelmPrimaryButtonStyle())
                }
            case .installing:
                ProgressView()
                    .progressViewStyle(.linear)
            default:
                if updater.activeRunningProjectCount > 0 {
                    HStack(spacing: 6) {
                        Button("When Idle") {
                            Task { await updater.downloadAndInstall(release, deferUntilIdle: true) }
                        }
                        .buttonStyle(HelmSecondaryButtonStyle())
                        Button {
                            Task { await updater.downloadAndInstall(release, deferUntilIdle: false) }
                        } label: {
                            Text("Safe Update")
                                .font(HelmType.label(textScale, weight: .semibold))
                                .frame(maxWidth: .infinity)
                        }
                        .buttonStyle(HelmPrimaryButtonStyle())
                    }
                } else {
                    Button {
                        Task { await updater.downloadAndInstall(release, deferUntilIdle: false) }
                    } label: {
                        Label("Update & Restart", systemImage: "arrow.down.circle.fill")
                            .font(HelmType.label(textScale, weight: .semibold))
                            .frame(maxWidth: .infinity)
                    }
                    .buttonStyle(HelmPrimaryButtonStyle())
                }
            }
        }
        .padding(10)
        .helmCard(cornerRadius: HelmRadius.panel, accentBorder: HelmAccent.primary.opacity(0.35))
    }

    private var bannerSubtitle: String {
        switch updater.state {
        case .downloading(let progress, _):
            return "Downloading \(Int(progress * 100))%…"
        case .waitingForIdle:
            return "Staged · waiting for active agents"
        case .installing:
            return "Checkpointing & restarting…"
        default:
            return updater.activeRunningProjectCount > 0
                ? "Auto-pauses & resumes active agents"
                : "Signed & notarized release ready"
        }
    }

    // MARK: - Bottom Sidebar Dock (Fleet + This Mac Telemetry & Caffeinate + Utility Row)

    private var sidebarFleetStatusCard: some View {
        let running = store.activeLiveDispatches.filter(\.isRunning)
        let isSelected = store.canvasMode == .machines

        return Button {
            store.showProjectCanvas(.machines)
        } label: {
            VStack(alignment: .leading, spacing: 6) {
                HStack(spacing: 7) {
                    Image(systemName: "network")
                        .font(.system(size: 12 * textScale, weight: .semibold))
                        .foregroundStyle(isSelected ? HelmAccent.primary : HelmInk.secondary)
                        .frame(width: 16)

                    Text("Machines")
                        .font(HelmType.label(textScale, weight: isSelected ? .semibold : .medium))
                        .foregroundStyle(HelmInk.primary)
                        .lineLimit(1)

                    Spacer(minLength: 4)

                    HStack(spacing: 5) {
                        Circle()
                            .fill(running.isEmpty ? HelmSemantic.steady : HelmAccent.primary)
                            .frame(width: 6, height: 6)
                        Text(
                            running.isEmpty
                                ? "\(store.onlineMachineCount) online"
                                : "\(store.onlineMachineCount) · \(running.count) active"
                        )
                        .font(.system(size: 11.5 * textScale, weight: .medium))
                        .monospacedDigit()
                        .foregroundStyle(running.isEmpty ? HelmSemantic.steady : HelmAccent.primary)
                        .lineLimit(1)
                    }
                }

                // Live fleet activity lines (replaces the removed top-header "Advanced" strip)
                if !running.isEmpty {
                    VStack(alignment: .leading, spacing: 3) {
                        ForEach(Array(running.prefix(2))) { item in
                            HStack(spacing: 5) {
                                Circle()
                                    .fill(HelmSemantic.steady)
                                    .frame(width: 5, height: 5)
                                Text(item.agentName)
                                    .font(.system(size: 11 * textScale, weight: .semibold))
                                    .foregroundStyle(HelmInk.primary)
                                    .lineLimit(1)
                                Text("· \(HelmWorkspaceStore.compactMachineLabel(store.displayMachineName(item.machineName)))")
                                    .font(.system(size: 11 * textScale))
                                    .foregroundStyle(HelmInk.muted)
                                    .lineLimit(1)
                                    .truncationMode(.tail)
                                Spacer(minLength: 0)
                            }
                        }
                        if running.count > 2 {
                            Text("+\(running.count - 2) more running across fleet")
                                .font(.system(size: 10.5 * textScale))
                                .foregroundStyle(HelmInk.muted)
                                .padding(.leading, 10)
                        }
                    }
                    .padding(.top, 1)
                }
            }
            .padding(.horizontal, 10)
            .padding(.vertical, 8)
            .background(
                RoundedRectangle(cornerRadius: HelmRadius.control, style: .continuous)
                    .fill(isSelected ? HelmSurface.selectedWash : HelmSurface.elevated.opacity(0.65))
            )
            .overlay(
                RoundedRectangle(cornerRadius: HelmRadius.control, style: .continuous)
                    .strokeBorder(isSelected ? HelmAccent.primary.opacity(0.45) : HelmSurface.line, lineWidth: 0.9)
            )
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .help(
            store.isConnectedAsRemoteNode
                ? "Synced with \(store.connectedRemoteHubName ?? "Primary Hub") — click to inspect machines & live runs"
                : "View connected Tailscale machines & live fleet activity"
        )
    }

    private var sidebarSystemHealthDock: some View {
        let telemetry = store.localSystemTelemetry
        let cpuFraction = min(1.0, max(0.02, Double(telemetry.cpuLoadPercent) / 100.0))
        let memFraction = min(1.0, max(0.02, store.localMemoryUsedFraction))
        let cpuColor: Color = telemetry.cpuLoadPercent >= 85
            ? HelmSemantic.critical
            : (telemetry.cpuLoadPercent >= 60 ? HelmSemantic.attention : HelmAccent.primary)
        let memColor: Color = switch store.localMemoryPressureLevel {
        case .nominal: HelmSemantic.steady
        case .elevated: HelmSemantic.attention
        case .high: HelmSemantic.critical
        }
        let totalGB = max(1.0, telemetry.totalMemoryGB)
        let usedGB = max(0.0, totalGB - telemetry.freeMemoryGB)
        let memFreeLabel = telemetry.freeMemoryGB >= 10
            ? String(format: "%.0f GB free", telemetry.freeMemoryGB)
            : String(format: "%.1f GB free", telemetry.freeMemoryGB)
        let pressureWord: String = switch store.localMemoryPressureLevel {
        case .nominal: "Normal"
        case .elevated: "Elevated"
        case .high: "High"
        }

        return VStack(alignment: .leading, spacing: 8) {
            // Top Row: This Mac Name + Caffeinate Toggle
            HStack(spacing: 6) {
                Image(systemName: machineSymbolName(for: store.localMachineCompactName))
                    .font(.system(size: 11 * textScale, weight: .semibold))
                    .foregroundStyle(HelmInk.secondary)
                Text(store.localMachineCompactName)
                    .font(.system(size: 12 * textScale, weight: .semibold))
                    .foregroundStyle(HelmInk.primary)
                    .lineLimit(1)
                    .truncationMode(.tail)

                Spacer(minLength: 4)

                Button {
                    withAnimation(effectiveReduceMotion ? HelmMotion.exit : HelmMotion.micro) {
                        store.toggleKeepAwake()
                    }
                } label: {
                    HStack(spacing: 4) {
                        Image(systemName: store.isKeepAwakeEnabled ? "cup.and.saucer.fill" : "cup.and.saucer")
                            .font(.system(size: 10.5 * textScale, weight: .semibold))
                        Text("Awake")
                            .font(.system(size: 11 * textScale, weight: store.isKeepAwakeEnabled ? .semibold : .medium))
                            .lineLimit(1)
                    }
                    .foregroundStyle(store.isKeepAwakeEnabled ? HelmAccent.brass : HelmInk.secondary)
                    .padding(.horizontal, 7)
                    .padding(.vertical, 3)
                    .background(
                        store.isKeepAwakeEnabled ? HelmAccent.brassSoft : HelmSurface.well,
                        in: Capsule()
                    )
                    .overlay(
                        Capsule()
                            .strokeBorder(
                                store.isKeepAwakeEnabled ? HelmAccent.brass.opacity(0.42) : HelmSurface.line,
                                lineWidth: 0.75
                            )
                    )
                }
                .buttonStyle(.plain)
                .accessibilityLabel(store.isKeepAwakeEnabled ? "Keep Awake On" : "Keep Awake Off")
                .help(
                    store.isKeepAwakeEnabled
                        ? "Caffeinate ON — holding macOS power assertion to keep this Mac awake. Click to allow sleep."
                        : "Keep Awake (Caffeinate) — click to prevent this Mac from sleeping while agents work."
                )
            }

            // Live CPU & Memory Pressure Meters
            VStack(spacing: 6) {
                systemTelemetryMeterRow(
                    label: "CPU",
                    valueText: "\(telemetry.cpuLoadPercent)%",
                    fraction: cpuFraction,
                    tint: cpuColor
                )
                .help("\(telemetry.cpuLoadPercent)% load across \(telemetry.cpuCores) cores")

                systemTelemetryMeterRow(
                    label: "MEM",
                    valueText: memFreeLabel,
                    fraction: memFraction,
                    tint: memColor
                )
                .help(String(format: "%.1f / %.0f GB used (%.1f GB free) · Pressure: %@", usedGB, totalGB, telemetry.freeMemoryGB, pressureWord))
            }
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 9)
        .background(
            RoundedRectangle(cornerRadius: 10, style: .continuous)
                .fill(HelmSurface.elevated.opacity(0.75))
        )
        .overlay(
            RoundedRectangle(cornerRadius: 10, style: .continuous)
                .strokeBorder(HelmSurface.line, lineWidth: 0.9)
        )
    }

    private func systemTelemetryMeterRow(
        label: String,
        valueText: String,
        fraction: Double,
        tint: Color
    ) -> some View {
        VStack(alignment: .leading, spacing: 3) {
            HStack(spacing: 6) {
                Text(label)
                    .font(.system(size: 10 * textScale, weight: .semibold, design: .monospaced))
                    .foregroundStyle(HelmInk.muted)
                Spacer(minLength: 4)
                Text(valueText)
                    .font(.system(size: 11 * textScale, weight: .medium))
                    .monospacedDigit()
                    .foregroundStyle(HelmInk.secondary)
                    .lineLimit(1)
            }

            GeometryReader { geo in
                ZStack(alignment: .leading) {
                    Capsule()
                        .fill(HelmSurface.well)
                    Capsule()
                        .fill(tint)
                        .frame(width: max(4, geo.size.width * CGFloat(fraction)))
                }
            }
            .frame(height: 4.5)
        }
    }

    private var sidebarUtilityFooterRow: some View {
        HStack(spacing: 6) {
            HStack(spacing: 5) {
                Circle()
                    .fill(store.isConnectedAsRemoteNode ? HelmAccent.primary : HelmSemantic.steady)
                    .frame(width: 6, height: 6)
                Text(
                    store.isConnectedAsRemoteNode
                        ? "Synced"
                        : (store.tailscaleStatus.available ? "Tailscale" : "Local")
                )
                .font(.system(size: 11.5 * textScale, weight: .medium))
                .foregroundStyle(HelmInk.secondary)
                .lineLimit(1)
                .fixedSize(horizontal: true, vertical: false)
                Text("v\(updater.currentVersionString)")
                    .font(.system(size: 11 * textScale, design: .monospaced))
                    .foregroundStyle(HelmInk.muted)
                    .lineLimit(1)
                    .fixedSize()
            }

            Spacer(minLength: 4)

            Button {
                store.openSettings()
            } label: {
                HStack(spacing: 4) {
                    Image(systemName: "gearshape")
                        .font(.system(size: 12 * textScale, weight: .medium))
                    Text("Settings")
                        .font(.system(size: 12 * textScale, weight: .medium))
                        .lineLimit(1)
                }
                .foregroundStyle(HelmInk.secondary)
                .padding(.horizontal, 8)
                .padding(.vertical, 4)
                .background(HelmSurface.well.opacity(0.85), in: RoundedRectangle(cornerRadius: 6, style: .continuous))
                .overlay(
                    RoundedRectangle(cornerRadius: 6, style: .continuous)
                        .strokeBorder(HelmSurface.line, lineWidth: 0.75)
                )
            }
            .buttonStyle(.plain)
            .accessibilityLabel("Settings")
            .help("Settings, Text Size & AI CLIs (⌘,)")
        }
        .padding(.top, 1)
    }

    private func machineSymbolName(for label: String) -> String {
        let lower = label.lowercased()
        if lower.contains("book") || lower.contains("laptop") || lower.contains("air") {
            return "laptopcomputer"
        }
        if lower.contains("mini") || lower.contains("studio") {
            return "macmini"
        }
        return "desktopcomputer"
    }
}
