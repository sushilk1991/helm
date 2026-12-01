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

            // Projects + Nested Agents Tree (single source of truth — zero duplication)
            ScrollView {
                VStack(alignment: .leading, spacing: 4) {
                    Text("Projects")
                        .font(HelmType.label(textScale, weight: .semibold))
                        .foregroundStyle(HelmInk.secondary)
                        .padding(.horizontal, 14)
                        .padding(.top, 14)
                        .padding(.bottom, 5)

                    if store.projects.isEmpty {
                        VStack(alignment: .leading, spacing: 6) {
                            Text("No projects yet")
                                .font(HelmType.label(textScale, weight: .medium))
                                .foregroundStyle(HelmInk.secondary)
                            Text("Add a local folder to start chatting with agents.")
                                .font(HelmType.meta(textScale))
                                .foregroundStyle(HelmInk.muted)
                        }
                        .padding(.horizontal, 14)
                        .padding(.vertical, 8)
                    } else {
                        ForEach(store.projects) { project in
                            projectTreeSection(project)
                        }
                    }
                }
                .padding(.bottom, 16)
            }

            // Inline Update Banner (appears only when an update is available / downloading / installing)
            if let release = updater.state.availableRelease {
                sidebarUpdateBanner(release: release)
                    .padding(.horizontal, 10)
                    .padding(.bottom, 10)
                    .transition(.move(edge: .bottom).combined(with: .opacity))
            }

            Divider().overlay(HelmSurface.line)

            // Footer actions + Machines entry + subtle Tailscale/version strip
            VStack(alignment: .leading, spacing: 10) {
                Button {
                    store.showProjectCanvas(.machines)
                } label: {
                    HStack(spacing: 8) {
                        Image(systemName: "network")
                            .font(HelmType.meta(textScale, weight: .semibold))
                            .foregroundStyle(store.canvasMode == .machines ? HelmAccent.primary : HelmInk.secondary)
                            .frame(width: 18)
                        Text("Machines")
                            .font(HelmType.label(textScale, weight: store.canvasMode == .machines ? .semibold : .medium))
                            .foregroundStyle(HelmInk.primary)
                        Spacer(minLength: 4)
                        Text("\(store.onlineMachineCount) online")
                            .font(HelmType.meta(textScale))
                            .foregroundStyle(HelmSemantic.steady)
                    }
                    .padding(.horizontal, 10)
                    .padding(.vertical, 6)
                    .background(
                        RoundedRectangle(cornerRadius: HelmRadius.control, style: .continuous)
                            .fill(store.canvasMode == .machines ? HelmAccent.primarySoft : HelmSurface.well.opacity(0.6))
                    )
                }
                .buttonStyle(.plain)
                .help("Connect & manage Tailscale machines")

                HStack(spacing: 8) {
                    Button {
                        store.showNewProjectSheet = true
                    } label: {
                        Label("New Project", systemImage: "plus")
                            .lineLimit(1)
                            .minimumScaleFactor(0.85)
                            .frame(maxWidth: .infinity, alignment: .center)
                    }
                    .buttonStyle(HelmSecondaryButtonStyle())

                    Button {
                        store.openSettings()
                    } label: {
                        Image(systemName: "gearshape")
                            .foregroundStyle(HelmInk.secondary)
                    }
                    .buttonStyle(HelmSecondaryButtonStyle())
                    .accessibilityLabel("Settings")
                    .help("Settings & AI CLIs (⌘,)")
                }

                HStack(spacing: 6) {
                    Circle()
                        .fill(HelmSemantic.steady)
                        .frame(width: 6, height: 6)
                    Text(store.tailscaleStatus.available ? "Tailscale Ready" : "Native Hub Ready")
                        .font(HelmType.meta(textScale))
                        .foregroundStyle(HelmInk.secondary)
                        .lineLimit(1)
                        .minimumScaleFactor(0.85)
                    Spacer(minLength: 4)
                    Text("v\(updater.currentVersionString)")
                        .font(HelmType.code(textScale))
                        .foregroundStyle(HelmInk.muted)
                        .lineLimit(1)
                        .fixedSize()
                }
            }
            .padding(14)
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

        return VStack(alignment: .leading, spacing: 2) {
            // Project Header Row
            Button {
                store.selectProject(project.id)
            } label: {
                HStack(spacing: 8) {
                    Image(systemName: isSelected ? "chevron.down" : "chevron.right")
                        .font(HelmType.meta(textScale, weight: .semibold))
                        .foregroundStyle(HelmInk.muted)
                        .frame(width: 10)

                    Image(systemName: isSelected ? "folder.fill" : "folder")
                        .font(HelmType.meta(textScale, weight: .medium))
                        .foregroundStyle(isSelected ? HelmAccent.primary : HelmInk.secondary)

                    Text(project.name)
                        .font(.callout.weight(isSelected ? .semibold : .medium))
                        .foregroundStyle(HelmInk.primary)
                        .lineLimit(1)
                        .truncationMode(.tail)

                    Spacer(minLength: 4)

                    if openCount > 0 {
                        Circle()
                            .fill(HelmSemantic.attention)
                            .frame(width: 7, height: 7)
                            .help("\(openCount) item(s) need attention")
                    } else if project.status == .running {
                        Circle()
                            .fill(HelmSemantic.steady)
                            .frame(width: 7, height: 7)
                            .help("Working")
                    }
                }
                .padding(.horizontal, 10)
                .padding(.vertical, 7)
                .background(
                    RoundedRectangle(cornerRadius: HelmRadius.control, style: .continuous)
                        .fill(isSelected ? HelmSurface.elevated.opacity(0.65) : Color.clear)
                )
                .padding(.horizontal, 8)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .help("\(project.name) — \(project.workspaceRoot.path)")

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
}
