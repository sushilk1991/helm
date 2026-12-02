import AppKit
import HelmCore
import SwiftUI

public struct ProjectCanvasView: View {
    @Bindable var store: HelmWorkspaceStore

    @Environment(\.accessibilityReduceMotion) private var systemReduceMotion
    @Environment(\.helmReduceMotion) private var forcedReduceMotion
    @Environment(\.helmTextScale) private var textScale
    @Environment(\.colorScheme) private var colorScheme

    private struct Conversation: Hashable {
        let projectID: UUID
        let channel: ChatChannelKind
    }

    private enum TaskFilter: String, CaseIterable, Identifiable {
        case all = "All"
        case needsAttention = "Needs Attention"
        case active = "Active"
        case completed = "Completed"
        var id: String { rawValue }
    }

    @State private var composerDrafts: [Conversation: String] = [:]
    @State private var expandedWorkTaskIDs: Set<UUID> = []
    @State private var isLiveWorkExpanded: Bool = false
    @State private var dismissedExceptionIDs: Set<UUID> = []
    @State private var saveAsRoutineSeed: RoutineEditorSeed?
    @State private var taskFilter: TaskFilter = .all
    @State private var showTaskDetailDrawer: Bool = false
    @State private var showAddMemoryComposer: Bool = false
    @State private var newMemoryTitle: String = ""
    @State private var newMemoryContent: String = ""
    @State private var newMemoryIsRule: Bool = true
    @State private var memorySaveError: String?

    public init(store: HelmWorkspaceStore) {
        self.store = store
    }

    private var effectiveReduceMotion: Bool {
        systemReduceMotion || forcedReduceMotion
    }

    public var body: some View {
        Group {
            if store.canvasMode == .machines {
                MachinesCanvasView(store: store)
                    .frame(minWidth: 0, maxWidth: .infinity, maxHeight: .infinity)
            } else if let project = store.selectedProject {
                VStack(spacing: 0) {
                    slimHeaderBar(project: project)

                    Divider().overlay(HelmSurface.line)

                    if let err = store.bannerErrorMessage {
                        compactBannerStrip(message: err, isError: true) {
                            store.bannerErrorMessage = nil
                        }
                    }

                    let visibleExceptions = store.selectedProjectOpenExceptions.filter { !dismissedExceptionIDs.contains($0.id) }
                    if let firstAlert = visibleExceptions.first, !store.showExceptionsDrawer {
                        compactExceptionNotice(alert: firstAlert, extraCount: visibleExceptions.count - 1)
                    }

                    if store.showAdvancedActivity {
                        advancedFleetActivityStrip(project: project)
                        Divider().overlay(HelmSurface.line)
                    }

                    switch store.canvasMode {
                    case .chat:
                        chatFeedArea(project: project)
                            .frame(maxWidth: .infinity, maxHeight: .infinity)

                        Divider().overlay(HelmSurface.line)

                        chatComposerBar(project: project)
                    case .routines:
                        RoutinesCanvasView(store: store, project: project)
                            .frame(maxWidth: .infinity, maxHeight: .infinity)
                    case .tasks:
                        tasksCanvasView(project: project)
                            .frame(maxWidth: .infinity, maxHeight: .infinity)
                    case .memory:
                        memoryCanvasView(project: project)
                            .frame(maxWidth: .infinity, maxHeight: .infinity)
                    case .machines:
                        MachinesCanvasView(store: store)
                            .frame(maxWidth: .infinity, maxHeight: .infinity)
                    }
                }
                .frame(minWidth: 0, maxWidth: .infinity, maxHeight: .infinity)
                .background(HelmSurface.canvas)
                .accessibilityHidden(store.showExceptionsDrawer)
                .overlay {
                    if store.showExceptionsDrawer {
                        exceptionsOverlayDrawer(project: project)
                    } else if showTaskDetailDrawer,
                              let selID = store.selectedTaskID,
                              let selectedTask = store.selectedProjectTasks.first(where: { $0.id == selID }) {
                        taskDetailOverlayDrawer(project: project, task: selectedTask)
                    }
                }
                .animation(effectiveReduceMotion ? nil : .easeOut(duration: 0.2), value: store.showExceptionsDrawer)
                .animation(effectiveReduceMotion ? nil : .easeOut(duration: 0.2), value: showTaskDetailDrawer)
                .onChange(of: store.selectedProjectID) { _, _ in
                    showTaskDetailDrawer = false
                }
                .onChange(of: store.canvasMode) { _, mode in
                    if mode != .tasks { showTaskDetailDrawer = false }
                }
                .onChange(of: store.selectedProjectOpenExceptions.count) { _, newCount in
                    if newCount == 0 && store.showExceptionsDrawer {
                        store.showExceptionsDrawer = false
                    }
                }
                .sheet(item: $saveAsRoutineSeed) { seed in
                    RoutineEditorSheet(store: store, projectID: project.id, seed: seed)
                        .environment(\.helmTextScale, textScale)
                }
            } else {
                emptyWorkspaceView
            }
        }
    }

    // MARK: - Advanced Fleet Activity Strip (Hidden by Default — T3-Style Calm Default)

    private func advancedFleetActivityStrip(project: Project) -> some View {
        let live = store.activeLiveDispatches.filter { $0.projectID == project.id }.prefix(4)
        let ledger = store.selectedProjectWorkLedger.suffix(4).reversed()
        let mail = store.selectedProjectMail.suffix(3).reversed()

        return VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 8) {
                Label("Fleet Activity & Shared Work Ledger", systemImage: "waveform.path.ecg")
                    .font(HelmType.label(textScale, weight: .semibold))
                    .foregroundStyle(HelmInk.primary)
                Spacer()
                Button {
                    store.showProjectCanvas(.machines)
                } label: {
                    Label("\(store.onlineMachineCount) Machine\(store.onlineMachineCount == 1 ? "" : "s") Online", systemImage: "network")
                        .font(HelmType.meta(textScale, weight: .medium))
                        .foregroundStyle(HelmAccent.primary)
                }
                .buttonStyle(.plain)
            }

            if live.isEmpty && ledger.isEmpty && mail.isEmpty {
                Text("No live sessions or teammate work recorded yet. Send a message in Team Chat or delegate across machines to see live progress here.")
                    .font(HelmType.meta(textScale))
                    .foregroundStyle(HelmInk.muted)
            } else {
                VStack(alignment: .leading, spacing: 5) {
                    ForEach(Array(live)) { item in
                        HStack(spacing: 8) {
                            Circle()
                                .fill(item.isRunning ? HelmSemantic.steady : HelmInk.muted)
                                .frame(width: 6, height: 6)
                            Text(item.machineName)
                                .font(HelmType.code(textScale))
                                .foregroundStyle(HelmAccent.primary)
                                .padding(.horizontal, 6)
                                .padding(.vertical, 1)
                                .background(HelmAccent.primarySoft, in: Capsule())
                            Text(item.agentName)
                                .font(HelmType.meta(textScale, weight: .semibold))
                                .foregroundStyle(HelmInk.primary)
                            Text(item.latestStep)
                                .font(HelmType.meta(textScale))
                                .foregroundStyle(HelmInk.secondary)
                                .lineLimit(1)
                            Spacer(minLength: 0)
                        }
                    }

                    ForEach(Array(ledger)) { entry in
                        HStack(spacing: 8) {
                            Image(systemName: "checkmark.circle")
                                .font(HelmType.meta(textScale))
                                .foregroundStyle(HelmSemantic.steady)
                            Text("\(entry.agentName) · \(store.displayMachineName(entry.machineName))")
                                .font(HelmType.meta(textScale, weight: .semibold))
                                .foregroundStyle(HelmInk.primary)
                            Text(entry.summary)
                                .font(HelmType.meta(textScale))
                                .foregroundStyle(HelmInk.secondary)
                                .lineLimit(1)
                            Spacer(minLength: 0)
                        }
                    }

                    ForEach(Array(mail)) { msg in
                        HStack(spacing: 8) {
                            Image(systemName: "envelope")
                                .font(HelmType.meta(textScale))
                                .foregroundStyle(HelmAccent.primary)
                            Text("\(msg.fromAgentName) → \(msg.toAgentName):")
                                .font(HelmType.meta(textScale, weight: .semibold))
                                .foregroundStyle(HelmInk.primary)
                            Text(msg.body)
                                .font(HelmType.meta(textScale))
                                .foregroundStyle(HelmInk.secondary)
                                .lineLimit(1)
                            Spacer(minLength: 0)
                        }
                    }
                }
            }
        }
        .padding(.horizontal, 18)
        .padding(.vertical, 10)
        .background(HelmSurface.well.opacity(0.65))
    }

    // MARK: - Slim 1-Row Header

    private func slimHeaderBar(project: Project) -> some View {
        let channel = store.selectedChatChannel
        let directAgent: AgentProfile? = {
            if case .direct(let id) = channel {
                return store.selectedProjectAgents.first(where: { $0.id == id })
            }
            return nil
        }()
        let isRunning = project.status == .running

        return HStack(spacing: 10) {
            if store.canvasMode == .routines {
                Image(systemName: "bolt.horizontal.circle")
                    .font(HelmType.label(textScale, weight: .semibold))
                    .foregroundStyle(HelmAccent.primary)
                    .frame(width: 28, height: 28)
                    .background(HelmAccent.primarySoft, in: RoundedRectangle(cornerRadius: 8, style: .continuous))
                Text("Automations & Bots")
                    .font(.system(size: 15 * textScale, weight: .semibold, design: .rounded))
                    .foregroundStyle(HelmInk.primary)
                Text(project.name)
                    .font(HelmType.meta(textScale))
                    .foregroundStyle(HelmInk.secondary)
                    .lineLimit(1)
            } else if store.canvasMode == .tasks {
                Image(systemName: "checklist")
                    .font(HelmType.label(textScale, weight: .semibold))
                    .foregroundStyle(HelmAccent.primary)
                    .frame(width: 28, height: 28)
                    .background(HelmAccent.primarySoft, in: RoundedRectangle(cornerRadius: 8, style: .continuous))
                Text("Tasks")
                    .font(.system(size: 15 * textScale, weight: .semibold, design: .rounded))
                    .foregroundStyle(HelmInk.primary)
                Text(project.name)
                    .font(HelmType.meta(textScale))
                    .foregroundStyle(HelmInk.secondary)
                    .lineLimit(1)
            } else if store.canvasMode == .memory {
                Image(systemName: "brain")
                    .font(HelmType.label(textScale, weight: .semibold))
                    .foregroundStyle(HelmAccent.primary)
                    .frame(width: 28, height: 28)
                    .background(HelmAccent.primarySoft, in: RoundedRectangle(cornerRadius: 8, style: .continuous))
                Text("Memory")
                    .font(.system(size: 15 * textScale, weight: .semibold, design: .rounded))
                    .foregroundStyle(HelmInk.primary)
                Text(project.name)
                    .font(HelmType.meta(textScale))
                    .foregroundStyle(HelmInk.secondary)
                    .lineLimit(1)
            } else if let agent = directAgent {
                AgentCharacterCanvas(
                    seed: agent.characterSeed,
                    state: agent.activityState,
                    size: 28,
                    showStageBacking: true,
                    interactive: false
                )
                Text(agent.name)
                    .font(.system(size: 15 * textScale, weight: .semibold, design: .rounded))
                    .foregroundStyle(HelmInk.primary)
                    .lineLimit(1)
                    .layoutPriority(1)
                    .help(agent.name)

                inlineEnginePicker(agent: agent)
            } else {
                Image(systemName: "bubble.left.and.bubble.right.fill")
                    .font(.system(size: 14, weight: .semibold))
                    .foregroundStyle(HelmAccent.primary)
                    .frame(width: 28, height: 28)
                    .background(HelmAccent.primarySoft, in: RoundedRectangle(cornerRadius: 8, style: .continuous))

                Text("Team Chat")
                    .font(.system(size: 15 * textScale, weight: .semibold, design: .rounded))
                    .foregroundStyle(HelmInk.primary)
                    .fixedSize(horizontal: true, vertical: false)
                Text(project.name)
                    .font(HelmType.meta(textScale))
                    .foregroundStyle(HelmInk.secondary)
                    .lineLimit(1)
            }

            folderPill(project: project)

            Spacer(minLength: 8)

            // Restore pill if open alerts were hidden so exceptions can never become unreachable
            let allOpenAlerts = store.selectedProjectOpenExceptions
            let visibleAlerts = allOpenAlerts.filter { !dismissedExceptionIDs.contains($0.id) }
            if visibleAlerts.isEmpty && !allOpenAlerts.isEmpty {
                Button {
                    dismissedExceptionIDs.removeAll()
                    openExceptionsDrawer()
                } label: {
                    HStack(spacing: 5) {
                        Image(systemName: "exclamationmark.triangle.fill")
                            .font(HelmType.meta(textScale, weight: .semibold))
                        Text("\(allOpenAlerts.count) Alert\(allOpenAlerts.count == 1 ? "" : "s")")
                            .font(HelmType.label(textScale, weight: .semibold))
                    }
                    .foregroundStyle(HelmSemantic.attention)
                    .fixedSize()
                }
                .buttonStyle(HelmSecondaryButtonStyle())
                .help("Open alerts review panel")
            }

            // Stop (only while running) — Tasks / Memory / Routines live in the sidebar.
            if isRunning {
                Button {
                    Task { await store.pauseSelectedProject() }
                } label: {
                    HStack(spacing: 5) {
                        Image(systemName: "stop.fill")
                            .font(HelmType.meta(textScale, weight: .semibold))
                        Text("Stop")
                            .font(HelmType.label(textScale, weight: .medium))
                    }
                    .fixedSize()
                }
                .buttonStyle(HelmSecondaryButtonStyle())
                .help("Pause active autonomous work (⌘.)")
            }

            // Compact Live Fleet Pill (always visible — shows synced Hub & online machines)
            let runningCount = store.activeLiveDispatches.filter(\.isRunning).count
            Button {
                store.showProjectCanvas(.machines)
            } label: {
                HStack(spacing: 5) {
                    Circle()
                        .fill(runningCount > 0 ? HelmSemantic.steady : (store.isConnectedAsRemoteNode ? HelmAccent.primary : HelmSemantic.steady.opacity(0.75)))
                        .frame(width: 6, height: 6)
                    Text(
                        store.isConnectedAsRemoteNode
                            ? "Synced · \(store.onlineMachineCount) online"
                            : (runningCount > 0
                                ? "\(store.onlineMachineCount) online · \(runningCount) active"
                                : "\(store.onlineMachineCount) machine\(store.onlineMachineCount == 1 ? "" : "s")")
                    )
                    .font(HelmType.meta(textScale, weight: .medium))
                    .foregroundStyle(HelmInk.secondary)
                }
                .padding(.horizontal, 8)
                .padding(.vertical, 4)
                .background(HelmSurface.well, in: Capsule())
            }
            .buttonStyle(.plain)
            .help(store.isConnectedAsRemoteNode ? "Synced with \(store.connectedRemoteHubName ?? "Primary Hub") — click to manage fleet" : "Open Machines & Fleet")

            Button {
                withAnimation(effectiveReduceMotion ? nil : .easeOut(duration: 0.16)) {
                    store.showAdvancedActivity.toggle()
                }
            } label: {
                HStack(spacing: 4) {
                    Image(systemName: store.showAdvancedActivity ? "waveform.circle.fill" : "waveform.circle")
                        .font(HelmType.meta(textScale, weight: .semibold))
                    Text("Advanced")
                        .font(HelmType.meta(textScale, weight: .medium))
                }
                .foregroundStyle(store.showAdvancedActivity ? HelmAccent.primary : HelmInk.secondary)
                .padding(.horizontal, 8)
                .padding(.vertical, 4)
                .background(
                    (store.showAdvancedActivity ? HelmAccent.primarySoft : HelmSurface.well),
                    in: Capsule()
                )
            }
            .buttonStyle(.plain)
            .help("Toggle Advanced view: live machine tasks, shared Work Ledger & agent mailbox")

            textSizeMenu

            if let configureAgent = directAgent {
                Button {
                    store.inspectAgent(configureAgent.id)
                } label: {
                    HStack(spacing: 5) {
                        Image(systemName: "slider.horizontal.3")
                            .font(HelmType.meta(textScale, weight: .medium))
                        Text("Edit Agent")
                            .font(HelmType.label(textScale, weight: .medium))
                    }
                    .fixedSize()
                    .foregroundStyle(HelmInk.secondary)
                }
                .buttonStyle(HelmSecondaryButtonStyle())
                .accessibilityLabel("Edit Agent")
                .help("Edit \(configureAgent.name) (⌥⌘I)")
            }
        }
        .padding(.horizontal, 18)
        .padding(.vertical, 11)
        .background(HelmSurface.canvas)
    }

    private var textSizeMenu: some View {
        Menu {
            Button("Smaller") { store.decreaseTextScale() }
                .keyboardShortcut("-", modifiers: .command)
            Button("Default") { store.resetTextScale() }
                .keyboardShortcut("0", modifiers: .command)
            Button("Larger") { store.increaseTextScale() }
                .keyboardShortcut("+", modifiers: .command)
        } label: {
            Text("A")
                .font(.system(size: 13 * textScale, weight: .bold, design: .rounded))
                .foregroundStyle(HelmInk.secondary)
                .frame(width: 26, height: 22)
        }
        .menuStyle(.borderlessButton)
        .menuIndicator(.hidden)
        .fixedSize(horizontal: true, vertical: false)
        .accessibilityLabel("Text Size")
        .help("Text size (Smaller ⌘- · Default ⌘0 · Larger ⌘+)")
    }

    private func inlineEnginePicker(agent: AgentProfile) -> some View {
        Menu {
            ForEach(LLMBackendKind.allCases, id: \.self) { kind in
                Button {
                    Task {
                        try? await store.updateAgent(
                            agentID: agent.id,
                            goal: agent.goal,
                            backend: kind,
                            personality: agent.personality,
                            systemPrompt: agent.systemPrompt
                        )
                    }
                } label: {
                    if agent.backend == kind {
                        Label(kind.displayName, systemImage: "checkmark")
                    } else {
                        Text(kind.displayName)
                    }
                }
            }
        } label: {
            HStack(spacing: 3) {
                Text(agent.backend.displayName)
                    .font(HelmType.meta(textScale, weight: .medium))
                    .foregroundStyle(HelmInk.secondary)
                Image(systemName: "chevron.down")
                    .font(HelmType.meta(textScale, weight: .semibold))
                    .foregroundStyle(HelmInk.muted)
            }
            .padding(.horizontal, 7)
            .padding(.vertical, 2)
            .background(HelmSurface.well, in: Capsule())
            .overlay(Capsule().strokeBorder(HelmSurface.line, lineWidth: 0.75))
        }
        .menuStyle(.borderlessButton)
        .menuIndicator(.hidden)
        .fixedSize(horizontal: true, vertical: false)
        .help("Switch CLI / AI engine for \(agent.name)")
    }

    private func folderPill(project: Project) -> some View {
        Menu {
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
        } label: {
            HStack(spacing: 4) {
                Image(systemName: "folder.fill")
                    .font(HelmType.meta(textScale))
                    .foregroundStyle(HelmAccent.primary)
            }
            .padding(.horizontal, 8)
            .padding(.vertical, 3)
            .background(HelmSurface.well, in: Capsule())
            .overlay(Capsule().strokeBorder(HelmSurface.line, lineWidth: 0.75))
        }
        .menuStyle(.borderlessButton)
        .menuIndicator(.hidden)
        .fixedSize(horizontal: true, vertical: false)
        .accessibilityLabel("Project Folder")
        .help("Folder: \(project.workspaceRoot.path)")
    }

    // MARK: - Compact Inline Notice (Replaces Giant Red Mission-Control Wall)

    /// Only genuine provider failures can warrant a CLI "Sign In…" CTA; capability/drift holds
    /// (such as "Unauthorized Capability Request") must always keep "Review…" as the primary action.
    static func requiredAuthProvider(
        for alert: ExceptionAlert,
        backend: LLMBackendKind
    ) -> CLIAuthProviderKind? {
        guard alert.kind == .providerFailure else { return nil }
        return LLMAuthErrorDetector.detectRequiredAuthProvider(
            from: alert.diagnosticSummary,
            backend: backend
        )
    }

    private func compactExceptionNotice(alert: ExceptionAlert, extraCount: Int) -> some View {
        let alertBackend = alert.agentID
            .flatMap { id in store.selectedProjectAgents.first(where: { $0.id == id })?.backend }
            ?? store.defaultBackend
        let requiredAuth = Self.requiredAuthProvider(for: alert, backend: alertBackend)

        return HStack(spacing: 10) {
            Image(systemName: requiredAuth != nil ? "person.crop.circle.badge.exclamationmark" : "exclamationmark.triangle.fill")
                .font(HelmType.meta(textScale))
                .foregroundStyle(HelmSemantic.attention)

            VStack(alignment: .leading, spacing: 1) {
                HStack(spacing: 6) {
                    Text(alert.title)
                        .font(HelmType.label(textScale, weight: .semibold))
                        .foregroundStyle(HelmInk.primary)
                        .lineLimit(1)
                    if extraCount > 0 {
                        Button {
                            openExceptionsDrawer()
                        } label: {
                            Text("+\(extraCount)")
                                .font(HelmType.meta(textScale, weight: .semibold))
                                .foregroundStyle(HelmSemantic.attention)
                        }
                        .buttonStyle(.plain)
                        .help("Review all \(extraCount + 1) open alerts")
                    }
                }
                Text(alert.summary)
                    .font(HelmType.meta(textScale))
                    .foregroundStyle(HelmInk.secondary)
                    .lineLimit(1)
                    .truncationMode(.tail)
            }

            Spacer(minLength: 8)

            if let authProvider = requiredAuth {
                Button("Sign In…") {
                    store.openSettingsToAuth(highlighting: authProvider)
                }
                .buttonStyle(HelmPrimaryButtonStyle())

                Button("Review…") {
                    openExceptionsDrawer()
                }
                .buttonStyle(HelmSecondaryButtonStyle())
            } else {
                Button("Review…") {
                    openExceptionsDrawer()
                }
                .buttonStyle(HelmPrimaryButtonStyle())
            }

            Button {
                dismissedExceptionIDs.insert(alert.id)
            } label: {
                Image(systemName: "xmark")
                    .font(HelmType.meta(textScale, weight: .medium))
                    .foregroundStyle(HelmInk.muted)
                    .frame(width: 20, height: 20)
            }
            .buttonStyle(.plain)
            .accessibilityLabel("Hide alert banner")
            .help("Hide this alert banner (reopen anytime from the header)")
        }
        .padding(.horizontal, 18)
        .padding(.vertical, 8)
        .background(HelmSemantic.attentionSoft)
        .overlay(alignment: .bottom) {
            Rectangle().fill(HelmSemantic.attention.opacity(0.25)).frame(height: 1)
        }
    }

    private func openExceptionsDrawer() {
        store.showExceptionsDrawer = true
    }

    private func closeExceptionsDrawer() {
        store.showExceptionsDrawer = false
    }

    /// Right-hand slide-over overlay panel contained inside the workspace canvas — replaces
    /// the floating macOS popover that overflowed the window edge.
    private func exceptionsOverlayDrawer(project: Project) -> some View {
        let openAlerts = store.selectedProjectOpenExceptions
        return GeometryReader { geo in
            let panelWidth = min(440, max(350, geo.size.width * 0.46))

            ZStack(alignment: .trailing) {
                Color.black
                    .opacity(colorScheme == .dark ? 0.38 : 0.16)
                    .ignoresSafeArea()
                    .contentShape(Rectangle())
                    .onTapGesture {
                        closeExceptionsDrawer()
                    }
                    .accessibilityAddTraits(.isButton)
                    .accessibilityLabel("Dismiss Needs Review panel")

                VStack(spacing: 0) {
                    // Pinned Drawer Header
                    HStack(alignment: .center, spacing: 10) {
                        Image(systemName: "exclamationmark.triangle.fill")
                            .font(HelmType.label(textScale, weight: .semibold))
                            .foregroundStyle(HelmSemantic.attention)

                        VStack(alignment: .leading, spacing: 2) {
                            HStack(spacing: 7) {
                                Text("Needs Review")
                                    .font(HelmType.heading(textScale))
                                    .foregroundStyle(HelmInk.primary)
                                if !openAlerts.isEmpty {
                                    Text("\(openAlerts.count)")
                                        .font(HelmType.meta(textScale, weight: .semibold))
                                        .monospacedDigit()
                                        .foregroundStyle(HelmSemantic.attention)
                                        .padding(.horizontal, 7)
                                        .padding(.vertical, 2)
                                        .background(HelmSemantic.attentionSoft, in: Capsule())
                                }
                            }
                            Text(project.name)
                                .font(HelmType.meta(textScale))
                                .foregroundStyle(HelmInk.secondary)
                                .lineLimit(1)
                                .help(project.name)
                        }

                        Spacer(minLength: 8)

                        Button {
                            closeExceptionsDrawer()
                        } label: {
                            Image(systemName: "xmark")
                                .font(HelmType.meta(textScale, weight: .semibold))
                                .foregroundStyle(HelmInk.secondary)
                                .frame(width: 28, height: 28)
                                .background(HelmSurface.elevated, in: RoundedRectangle(cornerRadius: HelmRadius.control, style: .continuous))
                                .overlay(
                                    RoundedRectangle(cornerRadius: HelmRadius.control, style: .continuous)
                                        .strokeBorder(HelmSurface.line, lineWidth: 1)
                                )
                        }
                        .buttonStyle(.plain)
                        .keyboardShortcut(.escape, modifiers: [])
                        .accessibilityLabel("Close Needs Review panel")
                        .help("Close (Esc)")
                    }
                    .padding(.horizontal, 18)
                    .padding(.vertical, 14)
                    .background(HelmSurface.sidebar)

                    Divider().overlay(HelmSurface.line)

                    if openAlerts.isEmpty {
                        VStack(spacing: 10) {
                            Image(systemName: "checkmark.circle.fill")
                                .font(.system(size: 28))
                                .foregroundStyle(HelmSemantic.steady)
                            Text("All clear")
                                .font(HelmType.heading(textScale))
                                .foregroundStyle(HelmInk.primary)
                            Text("No alerts are waiting for your review.")
                                .font(HelmType.meta(textScale))
                                .foregroundStyle(HelmInk.secondary)
                        }
                        .frame(maxWidth: .infinity, maxHeight: .infinity)
                        .padding(24)
                    } else {
                        ScrollView {
                            VStack(spacing: 12) {
                                ForEach(openAlerts) { openAlert in
                                    let offendingAgent = store.selectedProjectAgents.first { $0.id == openAlert.agentID }
                                    let alertBackend = offendingAgent?.backend ?? store.defaultBackend
                                    let requiredAuth = Self.requiredAuthProvider(for: openAlert, backend: alertBackend)

                                    ExceptionBannerView(
                                        alert: openAlert,
                                        offendingAgent: offendingAgent,
                                        requiredAuthProvider: requiredAuth,
                                        onResolve: { resolution in
                                            dismissedExceptionIDs.remove(openAlert.id)
                                            Task {
                                                await store.resolveException(openAlert, resolution: resolution)
                                            }
                                        },
                                        onInspectAgent: { agentID in
                                            closeExceptionsDrawer()
                                            store.inspectAgent(agentID)
                                        },
                                        onSignIn: { authProvider in
                                            closeExceptionsDrawer()
                                            store.openSettingsToAuth(highlighting: authProvider)
                                        }
                                    )
                                }
                            }
                            .padding(16)
                        }
                    }
                }
                .frame(width: panelWidth)
                .frame(maxHeight: .infinity)
                .background(HelmSurface.sidebar)
                .overlay(alignment: .leading) {
                    Rectangle()
                        .fill(HelmSurface.lineStrong)
                        .frame(width: 1)
                }
                .shadow(
                    color: Color.black.opacity(colorScheme == .dark ? 0.45 : 0.14),
                    radius: 24,
                    x: -8,
                    y: 0
                )
                .transition(effectiveReduceMotion ? .opacity : .move(edge: .trailing).combined(with: .opacity))
            }
            .frame(width: geo.size.width, height: geo.size.height)
        }
    }

    private func compactBannerStrip(message: String, isError: Bool, onDismiss: @escaping () -> Void) -> some View {
        HStack(spacing: 8) {
            Image(systemName: "exclamationmark.circle.fill")
                .font(HelmType.meta(textScale))
                .foregroundStyle(isError ? HelmSemantic.critical : HelmSemantic.attention)
            Text(message)
                .font(HelmType.meta(textScale))
                .foregroundStyle(HelmInk.primary)
                .lineLimit(2)
            Spacer()
            Button("Dismiss", action: onDismiss)
                .buttonStyle(.plain)
                .font(HelmType.label(textScale, weight: .medium))
                .foregroundStyle(HelmInk.secondary)
        }
        .padding(.horizontal, 18)
        .padding(.vertical, 7)
        .background(isError ? HelmSemantic.criticalSoft : HelmSemantic.attentionSoft)
    }

    // MARK: - Full-Height Centered Chat Feed

    private func chatFeedArea(project: Project) -> some View {
        let messages = store.selectedChatMessages
        let channel = store.selectedChatChannel
        let liveEntries = store.activeWorkEntriesForSelectedChannel
        let liveDispatch = store.liveActivity(forProjectID: project.id, channel: channel)

        return ScrollViewReader { proxy in
            ScrollView {
                LazyVStack(alignment: .leading, spacing: 14) {
                    if messages.isEmpty && liveEntries.isEmpty && !store.isSendingSelectedChat && liveDispatch == nil {
                        chatEmptyState(project: project, channel: channel)
                            .padding(.top, 48)
                    } else {
                        ForEach(messages) { message in
                            chatMessageRow(message: message, project: project)
                                .id(message.id)
                        }

                        // Live Working Bubble (shows exact machine, placement reason, live step & 1-click machine switcher)
                        if store.isSendingSelectedChat || !liveEntries.isEmpty || liveDispatch != nil {
                            liveWorkingBubble(entries: liveEntries, liveDispatch: liveDispatch, channel: channel, project: project)
                                .id("live-working")
                        }
                    }

                    Color.clear
                        .frame(height: 4)
                        .id("chat-bottom")
                }
                .frame(maxWidth: 860, alignment: .leading)
                .frame(maxWidth: .infinity)
                .padding(.horizontal, 28)
                .padding(.vertical, 20)
            }
            .overlay(alignment: .top) {
                // Top fade mask so scrolled glyphs never slice abruptly against the header divider.
                LinearGradient(
                    colors: [HelmSurface.canvas, HelmSurface.canvas.opacity(0)],
                    startPoint: .top,
                    endPoint: .bottom
                )
                .frame(height: 14)
                .allowsHitTesting(false)
            }
            .defaultScrollAnchor(.bottom, for: .initialOffset)
            .onChange(of: messages.count) { _, _ in
                proxy.scrollTo("chat-bottom", anchor: .bottom)
            }
            .onChange(of: channel) { _, _ in
                proxy.scrollTo("chat-bottom", anchor: .bottom)
            }
        }
    }

    @ViewBuilder
    private func chatMessageRow(message: ChatMessage, project: Project) -> some View {
        let isUser = message.senderKind == .user
        let senderAgent = message.senderAgentID.flatMap { id in
            store.selectedProjectAgents.first(where: { $0.id == id })
        }
        let linkedTask = message.relatedTaskID.flatMap { tid in
            store.selectedProjectTasks.first(where: { $0.id == tid })
        }
        let workSteps = message.relatedTaskID.map { store.workEntries(forTaskID: $0) } ?? []

        if isUser {
            HStack(alignment: .top, spacing: 0) {
                Spacer(minLength: 56)
                VStack(alignment: .trailing, spacing: 6) {
                    HStack(spacing: 6) {
                        Text("You")
                            .font(HelmType.label(textScale, weight: .semibold))
                            .foregroundStyle(HelmInk.primary)
                        Text(message.createdAt, format: .dateTime.hour().minute())
                            .font(HelmType.meta(textScale))
                            .foregroundStyle(HelmInk.secondary)
                    }
                    VStack(alignment: .leading, spacing: 8) {
                        Text(mentionHighlightedText(message.content))
                            .font(HelmType.body(textScale))
                            .lineSpacing(HelmType.bodyLineSpacing)
                            .foregroundStyle(HelmInk.primary)
                            .textSelection(.enabled)
                            .fixedSize(horizontal: false, vertical: true)
                        taggedAgentChips(message: message, isUser: true)
                        messageAttachments(message: message, linkedTask: linkedTask, workSteps: workSteps, isUser: true)
                    }
                    .padding(.horizontal, 16)
                    .padding(.vertical, 12)
                    .background(HelmAccent.primarySoft, in: RoundedRectangle(cornerRadius: 16, style: .continuous))
                }
            }
        } else {
            let ledger = message.relatedTaskID.flatMap { store.ledgerEntry(forTaskID: $0) }
            // Editorial prose directly on the canvas — no outer bordered cage.
            VStack(alignment: .leading, spacing: 10) {
                HStack(spacing: 8) {
                    if let agent = senderAgent {
                        AgentCharacterCanvas(
                            seed: agent.characterSeed,
                            state: agent.activityState,
                            size: 28,
                            showStageBacking: true,
                            interactive: false
                        )
                    } else {
                        CompassHelmLogo(size: 26, style: .emblem)
                    }
                    Text(message.senderName)
                        .font(HelmType.label(textScale, weight: .semibold))
                        .foregroundStyle(HelmInk.primary)
                    if let ledger {
                        Text("· \(store.displayMachineName(ledger.machineName))")
                            .font(HelmType.meta(textScale, weight: .medium))
                            .foregroundStyle(HelmInk.secondary)
                            .lineLimit(1)
                    } else if let agent = senderAgent {
                        Text("· \(agent.role.displayName)")
                            .font(HelmType.meta(textScale))
                            .foregroundStyle(HelmInk.secondary)
                    }
                    Text("·")
                        .foregroundStyle(HelmInk.muted)
                    Text(message.createdAt, format: .dateTime.hour().minute())
                        .font(HelmType.meta(textScale))
                        .foregroundStyle(HelmInk.muted)
                    Spacer(minLength: 8)
                    messageOverflowMenu(message: message, project: project)
                }

                HelmMarkdownView(message.content, highlightedMentions: store.selectedProjectAgents.map(\.name))

                taggedAgentChips(message: message, isUser: false)

                messageAttachments(message: message, linkedTask: linkedTask, workSteps: workSteps, isUser: false)
            }
            .padding(.vertical, 4)
            .frame(maxWidth: .infinity, alignment: .leading)
        }
    }

    private func mentionHighlightedText(_ content: String) -> AttributedString {
        var result = AttributedString(content)
        result.font = HelmType.body(textScale)
        result.foregroundColor = HelmInk.primary
        let names = store.selectedProjectAgents.map(\.name) + ["all", "everyone"]
        for name in names {
            let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmed.isEmpty else { continue }
            let firstWord = trimmed.split(separator: " ").first.map(String.init) ?? trimmed
            for needle in Array(Set(["@" + trimmed, "@" + firstWord])) {
                var searchStart = content.startIndex
                while let r = content.range(of: needle, options: .caseInsensitive, range: searchStart..<content.endIndex) {
                    if let attrRange = Range(r, in: result) {
                        result[attrRange].foregroundColor = HelmAccent.primary
                        result[attrRange].backgroundColor = HelmAccent.primarySoft
                        result[attrRange].font = HelmType.body(textScale)
                    }
                    searchStart = r.upperBound
                }
            }
        }
        return result
    }

    /// True when "@Name" (full or first word, case-insensitive) already appears inline in the text.
    private func hasInlineMention(of agentName: String, in content: String) -> Bool {
        let trimmed = agentName.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return false }
        let firstWord = trimmed.split(separator: " ").first.map(String.init) ?? trimmed
        return Set(["@" + trimmed, "@" + firstWord]).contains { needle in
            content.range(of: needle, options: .caseInsensitive) != nil
        }
    }

    @ViewBuilder
    private func taggedAgentChips(message: ChatMessage, isUser: Bool) -> some View {
        let mentioned = message.mentionedAgentIDs.compactMap { id in
            store.selectedProjectAgents.first(where: { $0.id == id })
        }
        // Never duplicate a mention the user already highlighted inline in the bubble text.
        let tagged = isUser
            ? mentioned.filter { !hasInlineMention(of: $0.name, in: message.content) }
            : mentioned
        if !tagged.isEmpty {
            HStack(spacing: 6) {
                ForEach(tagged) { agent in
                    HStack(spacing: 4) {
                        AgentCharacterCanvas(seed: agent.characterSeed, state: agent.activityState, size: 14, showStageBacking: false, interactive: false)
                        Text("@\(agent.name)")
                            .font(HelmType.meta(textScale, weight: .semibold))
                            .foregroundStyle(HelmAccent.primary)
                            .lineLimit(1)
                    }
                    .padding(.horizontal, 7)
                    .padding(.vertical, 3)
                    .background(HelmAccent.primarySoft, in: Capsule())
                    .overlay(Capsule().strokeBorder(HelmAccent.primary.opacity(0.25), lineWidth: 1))
                }
            }
        }
    }

    @ViewBuilder
    private func messageOverflowMenu(message: ChatMessage, project: Project) -> some View {
        if message.senderKind == .agent || message.senderKind == .orchestrator {
            let online = store.onlineMachines
            Menu {
                Button {
                    NSPasteboard.general.clearContents()
                    NSPasteboard.general.setString(message.content, forType: .string)
                } label: {
                    Label("Copy reply", systemImage: "doc.on.doc")
                }

                if online.count > 1 {
                    Menu {
                        Button {
                            let msgs = store.selectedChatMessages
                            let idx = msgs.firstIndex(where: { $0.id == message.id }) ?? msgs.count
                            let originPrompt = msgs.prefix(idx).last(where: { $0.senderKind == .user })?.content
                            Task {
                                await store.rerouteTaskToMachine(
                                    projectID: project.id,
                                    taskID: message.relatedTaskID,
                                    targetMachineID: nil,
                                    promptOverride: originPrompt,
                                    channel: message.channelKind,
                                    agentID: message.senderAgentID
                                )
                            }
                        } label: {
                            Label("Auto (Smart Compute)", systemImage: "sparkles")
                        }
                        Divider()
                        ForEach(online) { machine in
                            Button {
                                let msgs = store.selectedChatMessages
                                let idx = msgs.firstIndex(where: { $0.id == message.id }) ?? msgs.count
                                let originPrompt = msgs.prefix(idx).last(where: { $0.senderKind == .user })?.content
                                Task {
                                    await store.rerouteTaskToMachine(
                                        projectID: project.id,
                                        taskID: message.relatedTaskID,
                                        targetMachineID: machine.id,
                                        promptOverride: originPrompt,
                                        channel: message.channelKind,
                                        agentID: message.senderAgentID
                                    )
                                }
                            } label: {
                                Text("\(machine.name) · \(machine.compactLoadSummary)")
                            }
                        }
                    } label: {
                        Label("Re-run this prompt on…", systemImage: "arrow.triangle.2.circlepath")
                    }
                }

                Divider()

                Button {
                    let messages = store.selectedChatMessages
                    let index = messages.firstIndex(where: { $0.id == message.id }) ?? messages.count
                    let originPrompt = messages.prefix(index).last(where: { $0.senderKind == .user })?.content
                        ?? String(message.content.prefix(280))
                    let agentIDs: [UUID] = message.senderAgentID.map { [$0] }
                        ?? (messages.prefix(index).last(where: { $0.senderKind == .user })?.mentionedAgentIDs ?? [])
                    let suggestedTitle = String(originPrompt.split(separator: "\n").first.map(String.init) ?? "Scheduled Automation").prefix(48)
                    saveAsRoutineSeed = RoutineEditorSeed(
                        title: String(suggestedTitle),
                        prompt: originPrompt,
                        targetAgentIDs: agentIDs,
                        schedule: .daily(hour: 9, minute: 0)
                    )
                } label: {
                    Label("Schedule this prompt as an Automation…", systemImage: "clock.arrow.circlepath")
                }
            } label: {
                Image(systemName: "ellipsis")
                    .font(HelmType.meta(textScale, weight: .semibold))
                    .foregroundStyle(HelmInk.muted)
                    .frame(width: 24, height: 22)
                    .contentShape(Rectangle())
            }
            .menuStyle(.borderlessButton)
            .menuIndicator(.hidden)
            .fixedSize()
            .help("Reply actions: copy, re-run on another machine, or automate this prompt")
        }
    }

    @ViewBuilder
    private func messageAttachments(
        message: ChatMessage,
        linkedTask: DelegatedTask?,
        workSteps: [AgentWorkEntry],
        isUser: Bool
    ) -> some View {
        if !isUser, let taskID = message.relatedTaskID, !workSteps.isEmpty {
            inlineCollapsibleWorkSteps(taskID: taskID, entries: workSteps)
        }

        if !message.referencedFiles.isEmpty {
            ScrollView(.horizontal, showsIndicators: false) {
                HStack(spacing: 6) {
                    ForEach(message.referencedFiles, id: \.self) { file in
                        HStack(spacing: 5) {
                            Image(systemName: "doc.text")
                                .font(HelmType.meta(textScale))
                                .foregroundStyle(HelmAccent.primary)
                            Text(file)
                                .font(HelmType.code(textScale))
                                .foregroundStyle(HelmInk.secondary)
                                .lineLimit(1)
                        }
                        .padding(.horizontal, 8)
                        .padding(.vertical, 4)
                        .background(HelmSurface.well, in: RoundedRectangle(cornerRadius: 7, style: .continuous))
                        .overlay(RoundedRectangle(cornerRadius: 7, style: .continuous).strokeBorder(HelmSurface.line, lineWidth: 1))
                    }
                }
            }
        }

        if let linkedTask {
            Button {
                withAnimation(effectiveReduceMotion ? HelmMotion.exit : HelmMotion.state) {
                    store.openTaskInWorkspace(linkedTask.id)
                }
            } label: {
                HStack(spacing: 5) {
                    Image(systemName: linkedTask.status == .done ? "checkmark.circle.fill" : "checklist")
                        .font(HelmType.meta(textScale))
                        .foregroundStyle(linkedTask.status == .done ? HelmSemantic.steady : HelmAccent.primary)
                    Text(linkedTask.title)
                        .font(HelmType.meta(textScale, weight: .medium))
                        .foregroundStyle(HelmInk.secondary)
                        .lineLimit(1)
                }
                .padding(.horizontal, 9)
                .padding(.vertical, 4)
                .background(HelmSurface.well, in: Capsule())
                .overlay(Capsule().strokeBorder(HelmSurface.line, lineWidth: 1))
            }
            .buttonStyle(.plain)
        }
    }

    private func inlineCollapsibleWorkSteps(taskID: UUID, entries: [AgentWorkEntry]) -> some View {
        let isExpanded = expandedWorkTaskIDs.contains(taskID)
        let toolSteps = entries.filter { $0.toolName != nil && !($0.toolName?.isEmpty ?? true) }
        let labelCount = toolSteps.isEmpty ? entries.count : toolSteps.count
        let labelNoun = toolSteps.isEmpty ? (labelCount == 1 ? "step" : "steps") : (labelCount == 1 ? "tool" : "tools")
        let summaryPreview = entries.last?.summary ?? "Completed work"

        return VStack(alignment: .leading, spacing: 6) {
            Button {
                withAnimation(effectiveReduceMotion ? HelmMotion.exit : HelmMotion.micro) {
                    if isExpanded {
                        expandedWorkTaskIDs.remove(taskID)
                    } else {
                        expandedWorkTaskIDs.insert(taskID)
                    }
                }
            } label: {
                HStack(spacing: 6) {
                    Image(systemName: isExpanded ? "chevron.down" : "chevron.right")
                        .font(HelmType.meta(textScale, weight: .semibold))
                        .foregroundStyle(HelmInk.muted)
                    Image(systemName: "wrench.and.screwdriver")
                        .font(HelmType.meta(textScale))
                        .foregroundStyle(HelmAccent.primary)
                    Text("Used \(labelCount) \(labelNoun)")
                        .font(HelmType.label(textScale, weight: .medium))
                        .foregroundStyle(HelmInk.secondary)
                    if !isExpanded {
                        Text("· \(summaryPreview)")
                            .font(HelmType.meta(textScale))
                            .foregroundStyle(HelmInk.muted)
                            .lineLimit(1)
                            .truncationMode(.tail)
                    }
                    Spacer(minLength: 0)
                }
                .padding(.vertical, 6)
                .overlay(alignment: .top) {
                    Rectangle().fill(HelmSurface.line).frame(height: 1)
                }
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)

            if isExpanded {
                VStack(alignment: .leading, spacing: 6) {
                    ForEach(entries) { step in
                        VStack(alignment: .leading, spacing: 3) {
                            HStack(spacing: 6) {
                                Text(step.toolName ?? step.phase.rawValue.capitalized)
                                    .font(HelmType.code(textScale, weight: .semibold))
                                    .foregroundStyle(HelmAccent.primary)
                                Spacer()
                                Text(step.createdAt, format: .dateTime.hour().minute().second())
                                    .font(HelmType.code(textScale))
                                    .foregroundStyle(HelmInk.muted)
                            }
                            Text(step.summary)
                                .font(HelmType.meta(textScale))
                                .foregroundStyle(HelmInk.secondary)
                                .fixedSize(horizontal: false, vertical: true)
                            if let out = step.toolOutputSummary, !out.isEmpty {
                                Text(out)
                                    .font(HelmType.code(textScale))
                                    .foregroundStyle(HelmInk.muted)
                                    .lineLimit(3)
                            }
                        }
                        .padding(8)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .background(HelmSurface.canvas.opacity(0.65), in: RoundedRectangle(cornerRadius: 6, style: .continuous))
                        .overlay(RoundedRectangle(cornerRadius: 6, style: .continuous).strokeBorder(HelmSurface.line, lineWidth: 1))
                    }
                }
                .padding(.leading, 22)
            }
        }
    }

    private func liveWorkingBubble(
        entries: [AgentWorkEntry],
        liveDispatch: LiveDispatchActivity?,
        channel: ChatChannelKind,
        project: Project
    ) -> some View {
        let latest = entries.last
        let agent: AgentProfile? = {
            if let aid = liveDispatch?.agentID {
                if let matched = store.selectedProjectAgents.first(where: { $0.id == aid }) { return matched }
            }
            if let aid = latest?.agentID {
                return store.selectedProjectAgents.first(where: { $0.id == aid })
            }
            if case .direct(let aid) = channel {
                return store.selectedProjectAgents.first(where: { $0.id == aid })
            }
            return store.selectedProjectAgents.first
        }()
        let online = store.onlineMachines
        let runningMachineName = store.displayMachineName(liveDispatch?.machineName ?? "This Mac")
        let placementDetail = liveDispatch?.placementReason ?? "Auto"
        let backendTag = liveDispatch?.backendName ?? agent?.backend.rawValue ?? "claude"
        let liveStepText = liveDispatch?.latestStep ?? latest?.summary

        return HStack(alignment: .top, spacing: 10) {
            if let agent {
                AgentCharacterCanvas(
                    seed: agent.characterSeed,
                    state: .executing,
                    size: 26,
                    showStageBacking: true,
                    interactive: false
                )
                .padding(.top, 2)
            } else {
                ProgressView()
                    .controlSize(.small)
                    .padding(.top, 4)
            }

            VStack(alignment: .leading, spacing: 6) {
                HStack(spacing: 8) {
                    ProgressView()
                        .controlSize(.mini)
                    Text("\(liveDispatch?.agentName ?? agent?.name ?? "Agent") is working…")
                        .font(HelmType.label(textScale, weight: .semibold))
                        .foregroundStyle(HelmSemantic.steady)
                    Spacer(minLength: 0)
                    if !entries.isEmpty {
                        Button(isLiveWorkExpanded ? "Hide steps" : "Show \(entries.count) step\(entries.count == 1 ? "" : "s")") {
                            withAnimation(HelmMotion.micro) {
                                isLiveWorkExpanded.toggle()
                            }
                        }
                        .buttonStyle(.plain)
                        .font(HelmType.meta(textScale, weight: .medium))
                        .foregroundStyle(HelmAccent.primary)
                    }
                }

                // Always-visible inline execution pill showing WHERE it is running + 1-click machine switcher
                HStack(spacing: 6) {
                    HStack(spacing: 4) {
                        Circle()
                            .fill(HelmSemantic.steady)
                            .frame(width: 6, height: 6)
                        Text("Running on \(runningMachineName)")
                            .font(HelmType.meta(textScale, weight: .semibold))
                            .foregroundStyle(HelmInk.primary)
                    }
                    .padding(.horizontal, 8)
                    .padding(.vertical, 3)
                    .background(HelmSemantic.steadySoft, in: Capsule())

                    Text("\(backendTag) · \(placementDetail)")
                        .font(HelmType.meta(textScale))
                        .foregroundStyle(HelmInk.secondary)
                        .lineLimit(1)

                    Spacer(minLength: 0)

                    if online.count > 1 {
                        Menu {
                            ForEach(online.filter { $0.id != liveDispatch?.machineID }) { target in
                                Button {
                                    Task {
                                        await store.rerouteTaskToMachine(
                                            projectID: project.id,
                                            taskID: liveDispatch?.taskID ?? latest?.taskID,
                                            targetMachineID: target.id,
                                            channel: channel,
                                            agentID: liveDispatch?.agentID ?? agent?.id
                                        )
                                    }
                                } label: {
                                    Text("Move to \(target.name) (\(target.compactLoadSummary))")
                                }
                            }
                        } label: {
                            Label("Switch machine", systemImage: "arrow.left.arrow.right")
                                .font(HelmType.meta(textScale, weight: .medium))
                                .foregroundStyle(HelmAccent.primary)
                        }
                        .menuStyle(.borderlessButton)
                        .fixedSize()
                    }
                }

                if let liveStepText, !liveStepText.isEmpty {
                    Text(liveStepText)
                        .font(HelmType.code(textScale))
                        .foregroundStyle(HelmInk.secondary)
                        .lineLimit(2)
                }

                if isLiveWorkExpanded && !entries.isEmpty {
                    VStack(alignment: .leading, spacing: 4) {
                        ForEach(entries.suffix(6)) { step in
                            HStack(alignment: .top, spacing: 6) {
                                Text("•")
                                    .foregroundStyle(HelmAccent.primary)
                                Text(step.toolName.map { "\($0): \(step.summary)" } ?? step.summary)
                                    .font(HelmType.code(textScale))
                                    .foregroundStyle(HelmInk.secondary)
                                    .lineLimit(2)
                            }
                        }
                    }
                    .padding(.top, 4)
                }
            }
            .padding(.vertical, 2)

            Spacer(minLength: 24)
        }
    }

    // MARK: - Clean Empty State

    private func chatEmptyState(project: Project, channel: ChatChannelKind) -> some View {
        let directAgent: AgentProfile? = {
            if case .direct(let id) = channel {
                return store.selectedProjectAgents.first(where: { $0.id == id })
            }
            return nil
        }()
        let folderName = project.workspaceRoot.lastPathComponent
        let conversation = Conversation(projectID: project.id, channel: channel)
        let suggestions: [String] = [
            "Inspect \(folderName) and summarize how it's structured.",
            "Run the test suite in \(folderName) and fix any failures.",
            "Review open priorities in \(folderName) and start working through them."
        ]

        return VStack(spacing: 18) {
            if let agent = directAgent {
                AgentCharacterCanvas(
                    seed: agent.characterSeed,
                    state: agent.activityState,
                    size: 56,
                    showStageBacking: true,
                    interactive: true
                )
            } else {
                CompassHelmLogo(size: 48, style: .emblem)
            }

            VStack(spacing: 4) {
                Text(directAgent.map { "Chat with \($0.name)" } ?? "\(project.name) · Team Chat")
                    .font(.title3.weight(.semibold))
                    .foregroundStyle(HelmInk.primary)
                Text("Attached to \(folderName) — agents inspect files, run tools, and loop autonomously until done.")
                    .font(HelmType.body(textScale))
                    .foregroundStyle(HelmInk.secondary)
                    .multilineTextAlignment(.center)
                    .frame(maxWidth: 460)
            }

            VStack(spacing: 8) {
                ForEach(suggestions, id: \.self) { prompt in
                    Button {
                        composerDrafts[conversation] = prompt
                    } label: {
                        HStack(spacing: 8) {
                            Image(systemName: "arrow.turn.down.right")
                                .font(HelmType.meta(textScale))
                                .foregroundStyle(HelmAccent.primary)
                            Text(prompt)
                                .font(HelmType.body(textScale))
                                .foregroundStyle(HelmInk.primary)
                                .multilineTextAlignment(.leading)
                            Spacer(minLength: 0)
                        }
                        .padding(.horizontal, 12)
                        .padding(.vertical, 9)
                        .frame(maxWidth: 460, alignment: .leading)
                        .background(HelmSurface.elevated, in: RoundedRectangle(cornerRadius: 10, style: .continuous))
                        .overlay(
                            RoundedRectangle(cornerRadius: 10, style: .continuous)
                                .strokeBorder(HelmSurface.line, lineWidth: 0.75)
                        )
                    }
                    .buttonStyle(.plain)
                }
            }
        }
        .frame(maxWidth: .infinity)
    }

    // MARK: - Centered Chat Composer

    private func chatComposerBar(project: Project) -> some View {
        let channel = store.selectedChatChannel
        let conversation = Conversation(projectID: project.id, channel: channel)
        let composerText = Binding(
            get: { composerDrafts[conversation, default: ""] },
            set: { composerDrafts[conversation] = $0.isEmpty ? nil : $0 }
        )
        let targetName: String = {
            if case .direct(let id) = channel,
               let agent = store.selectedProjectAgents.first(where: { $0.id == id }) {
                return agent.name
            }
            return "Team Chat"
        }()

        let draftText = composerText.wrappedValue
        let mentionToken: String? = {
            guard channel == .crew, let at = draftText.lastIndex(of: "@") else { return nil }
            let tail = draftText[draftText.index(after: at)...]
            if tail.contains("\n") { return nil }
            // A trailing space after a completed mention closes the token unless
            // it could still be the middle of a multi-word agent name.
            let tailString = String(tail)
            if tailString.hasSuffix(" ") {
                let candidate = tailString.trimmingCharacters(in: .whitespaces)
                let isNamePrefix = store.selectedProjectAgents.contains {
                    $0.name.lowercased().hasPrefix(candidate.lowercased()) && $0.name.count > candidate.count
                }
                if !isNamePrefix { return nil }
            }
            return tailString
        }()
        let mentionMatches: [AgentProfile] = mentionToken.map { token in
            let t = token.lowercased()
            return store.selectedProjectAgents.filter { agent in
                if t.isEmpty { return true }
                let first = agent.name.split(separator: " ").first.map(String.init) ?? agent.name
                return agent.name.lowercased().hasPrefix(t) || first.lowercased().hasPrefix(t)
            }
        } ?? []
        let showAllMention: Bool = mentionToken.map { $0.isEmpty || "all".hasPrefix($0.lowercased()) } ?? false
        let mentionListVisible = mentionToken != nil && (!mentionMatches.isEmpty || showAllMention)

        return VStack(spacing: 6) {
            if mentionListVisible {
                mentionAutocompleteList(matches: mentionMatches, showAll: showAllMention, conversation: conversation)
            }

            if let chatErr = store.selectedChatError, !chatErr.isEmpty {
                HStack(spacing: 6) {
                    Image(systemName: "exclamationmark.triangle.fill")
                        .font(HelmType.meta(textScale))
                        .foregroundStyle(HelmSemantic.critical)
                    Text(chatErr)
                        .font(HelmType.meta(textScale))
                        .foregroundStyle(HelmSemantic.critical)
                        .lineLimit(2)
                    Spacer()
                    Button("Dismiss") {
                        store.chatErrorByProject[project.id] = nil
                    }
                    .buttonStyle(.plain)
                    .font(HelmType.meta(textScale, weight: .medium))
                    .foregroundStyle(HelmInk.secondary)
                }
                .padding(.horizontal, 10)
                .padding(.vertical, 5)
                .background(HelmSemantic.criticalSoft, in: RoundedRectangle(cornerRadius: 8, style: .continuous))
            }

            HStack(alignment: .bottom, spacing: 10) {
                TextField(
                    "Message \(targetName)…",
                    text: composerText,
                    axis: .vertical
                )
                .lineLimit(1...6)
                .textFieldStyle(.plain)
                .font(HelmType.body(textScale))
                .padding(.horizontal, 12)
                .padding(.vertical, 9)
                .background(HelmSurface.well, in: RoundedRectangle(cornerRadius: 12, style: .continuous))
                .overlay(
                    RoundedRectangle(cornerRadius: 12, style: .continuous)
                        .strokeBorder(HelmSurface.line, lineWidth: 1)
                )
                .onSubmit {
                    if mentionListVisible, let first = mentionMatches.first {
                        insertMention(first.name, into: conversation)
                    } else if mentionListVisible, showAllMention {
                        insertMention("all", into: conversation)
                    } else {
                        submitComposer(conversation)
                    }
                }
                .onKeyPress(.tab) {
                    guard mentionListVisible else { return .ignored }
                    if let first = mentionMatches.first {
                        insertMention(first.name, into: conversation)
                        return .handled
                    }
                    if showAllMention {
                        insertMention("all", into: conversation)
                        return .handled
                    }
                    return .ignored
                }

                let online = store.onlineMachines
                if !online.isEmpty {
                    let chosenID = store.selectedTargetMachineByProject[project.id] ?? nil
                    let chosenName = chosenID.flatMap { id in online.first(where: { $0.id == id })?.name }
                    Menu {
                        Button {
                            store.selectedTargetMachineByProject[project.id] = nil
                        } label: {
                            Label(
                                chosenID == nil ? "✓ Auto (Smart Compute)" : "Auto (Smart Compute)",
                                systemImage: "sparkles"
                            )
                        }
                        Divider()
                        ForEach(online) { machine in
                            Button {
                                store.selectedTargetMachineByProject[project.id] = machine.id
                            } label: {
                                Text("\(chosenID == machine.id ? "✓ " : "")\(machine.name) · \(machine.compactLoadSummary)")
                            }
                        }
                    } label: {
                        HStack(spacing: 4) {
                            Image(systemName: chosenID == nil ? "sparkles" : "desktopcomputer")
                                .font(HelmType.meta(textScale, weight: .semibold))
                            Text(chosenName ?? "Auto")
                                .font(HelmType.meta(textScale, weight: .medium))
                                .lineLimit(1)
                        }
                        .foregroundStyle(chosenID == nil ? HelmInk.secondary : HelmAccent.primary)
                        .padding(.horizontal, 9)
                        .padding(.vertical, 6)
                        .background(
                            chosenID == nil ? HelmSurface.well : HelmAccent.primarySoft,
                            in: RoundedRectangle(cornerRadius: 9, style: .continuous)
                        )
                        .overlay(
                            RoundedRectangle(cornerRadius: 9, style: .continuous)
                                .strokeBorder(chosenID == nil ? HelmSurface.line : HelmAccent.primary.opacity(0.3), lineWidth: 1)
                        )
                    }
                    .menuStyle(.borderlessButton)
                    .fixedSize()
                    .help("Choose which machine runs this message (Auto picks the best idle machine)")
                }

                Button {
                    submitComposer(conversation)
                } label: {
                    Image(systemName: "arrow.up")
                        .font(.system(size: 13, weight: .bold))
                        .frame(width: 28, height: 28)
                }
                .buttonStyle(HelmPrimaryButtonStyle())
                .disabled(composerText.wrappedValue.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty || store.isSendingSelectedChat)
                .keyboardShortcut(.return, modifiers: .command)
                .accessibilityLabel("Send message")
                .help("Send (⌘↩)")
            }
        }
        .frame(maxWidth: 860)
        .frame(maxWidth: .infinity)
        .padding(.horizontal, 28)
        .padding(.vertical, 12)
        .background(HelmSurface.canvas)
    }

    private func mentionAutocompleteList(matches: [AgentProfile], showAll: Bool, conversation: Conversation) -> some View {
        VStack(alignment: .leading, spacing: 2) {
            if showAll {
                Button {
                    insertMention("all", into: conversation)
                } label: {
                    HStack(spacing: 8) {
                        Image(systemName: "person.3.fill")
                            .font(HelmType.meta(textScale))
                            .foregroundStyle(HelmAccent.primary)
                            .frame(width: 20, height: 20)
                        Text("@all")
                            .font(HelmType.label(textScale, weight: .semibold))
                            .foregroundStyle(HelmInk.primary)
                        Text("Everyone on the crew")
                            .font(HelmType.meta(textScale))
                            .foregroundStyle(HelmInk.secondary)
                        Spacer(minLength: 0)
                    }
                    .padding(.horizontal, 10)
                    .padding(.vertical, 6)
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
            }
            ForEach(matches) { agent in
                Button {
                    insertMention(agent.name, into: conversation)
                } label: {
                    HStack(spacing: 8) {
                        AgentCharacterCanvas(seed: agent.characterSeed, state: agent.activityState, size: 20, showStageBacking: false, interactive: false)
                        Text(agent.name)
                            .font(HelmType.label(textScale, weight: .semibold))
                            .foregroundStyle(HelmInk.primary)
                        Text(agent.role.displayName)
                            .font(HelmType.meta(textScale))
                            .foregroundStyle(HelmInk.secondary)
                        Spacer(minLength: 8)
                        Text(agent.backend.displayName)
                            .font(HelmType.meta(textScale))
                            .foregroundStyle(HelmInk.muted)
                    }
                    .padding(.horizontal, 10)
                    .padding(.vertical, 6)
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
            }
        }
        .padding(6)
        .background(HelmSurface.elevated, in: RoundedRectangle(cornerRadius: HelmRadius.panel, style: .continuous))
        .overlay(RoundedRectangle(cornerRadius: HelmRadius.panel, style: .continuous).strokeBorder(HelmSurface.lineStrong, lineWidth: 1))
        .shadow(color: HelmSurface.cardShadow, radius: 10, x: 0, y: 4)
    }

    private func insertMention(_ name: String, into conversation: Conversation) {
        var draft = composerDrafts[conversation, default: ""]
        guard let at = draft.lastIndex(of: "@") else { return }
        draft.replaceSubrange(at..<draft.endIndex, with: "@\(name) ")
        composerDrafts[conversation] = draft
    }

    private func submitComposer(_ conversation: Conversation) {
        let rawDraft = composerDrafts[conversation, default: ""]
        let draft = rawDraft.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !draft.isEmpty, !store.isSendingSelectedChat else { return }
        composerDrafts[conversation] = nil
        Task {
            let outcome = await store.sendChatMessageWithOutcome(
                content: draft,
                to: conversation.channel,
                projectID: conversation.projectID
            )
            if outcome.shouldRestoreDraft,
               composerDrafts[conversation] == nil {
                composerDrafts[conversation] = rawDraft
            }
        }
    }

    // MARK: - Full-Width Tasks Canvas (Actionable, Filtered, Click-to-Inspect)

    private func tasksCanvasView(project: Project) -> some View {
        let allTasks = store.selectedProjectTasks.sorted { $0.updatedAt > $1.updatedAt }
        let attentionCount = allTasks.filter { $0.status == .needsHuman || $0.status == .failed || $0.status == .blocked }.count
        let activeCount = allTasks.filter { $0.status == .running || $0.status == .queued }.count
        let completedCount = allTasks.filter { $0.status == .done || $0.status == .cancelled }.count
        let filteredTasks: [DelegatedTask] = allTasks.filter { task in
            switch taskFilter {
            case .all: return true
            case .needsAttention: return task.status == .needsHuman || task.status == .failed || task.status == .blocked
            case .active: return task.status == .running || task.status == .queued
            case .completed: return task.status == .done || task.status == .cancelled
            }
        }
        let tasksByID = Dictionary(uniqueKeysWithValues: allTasks.map { ($0.id, $0) })
        let agentsByID = Dictionary(uniqueKeysWithValues: store.selectedProjectAgents.map { ($0.id, $0) })

        return ScrollViewReader { proxy in
            ScrollView {
                VStack(alignment: .leading, spacing: 14) {
                    VStack(alignment: .leading, spacing: 4) {
                        Text("Tasks")
                            .font(HelmType.display(textScale))
                            .foregroundStyle(HelmInk.primary)
                        Text("Click any task to inspect its full prompt, tool steps, and output — or retry, move to another machine, or dismiss holds.")
                            .font(HelmType.meta(textScale))
                            .foregroundStyle(HelmInk.secondary)
                    }

                    // Filter Pills
                    HStack(spacing: 8) {
                        taskFilterPill(.all, count: allTasks.count)
                        taskFilterPill(.needsAttention, count: attentionCount, tint: attentionCount > 0 ? HelmSemantic.attention : nil)
                        taskFilterPill(.active, count: activeCount, tint: activeCount > 0 ? HelmSemantic.steady : nil)
                        taskFilterPill(.completed, count: completedCount)
                        Spacer(minLength: 0)
                    }

                    if filteredTasks.isEmpty {
                        VStack(alignment: .leading, spacing: 6) {
                            Text(allTasks.isEmpty ? "No tasks yet" : "No tasks in \(taskFilter.rawValue)")
                                .font(HelmType.heading(textScale))
                                .foregroundStyle(HelmInk.primary)
                            Text(allTasks.isEmpty ? "Send a message in Team Chat or run an Automation to track work here." : "Switch filter above to view other tasks.")
                                .font(HelmType.body(textScale))
                                .foregroundStyle(HelmInk.secondary)
                        }
                        .padding(.vertical, 16)
                    } else {
                        ForEach(filteredTasks) { task in
                            let isSelected = store.selectedTaskID == task.id && showTaskDetailDrawer
                            let agent = agentsByID[task.assignedAgentID]
                            let ledger = store.ledgerEntry(forTaskID: task.id)
                            let unblocks = allTasks.filter { $0.waitingOn.contains(task.id) }
                            let needsAction = task.status == .needsHuman || task.status == .failed || task.status == .blocked

                            VStack(alignment: .leading, spacing: 8) {
                                HStack(alignment: .top, spacing: 10) {
                                    Text(task.title)
                                        .font(HelmType.heading(textScale))
                                        .foregroundStyle(HelmInk.primary)
                                        .fixedSize(horizontal: false, vertical: true)
                                    Spacer(minLength: 8)
                                    TaskStatusBadge(status: task.status)
                                    Image(systemName: "chevron.right")
                                        .font(HelmType.meta(textScale, weight: .semibold))
                                        .foregroundStyle(HelmInk.muted)
                                        .padding(.top, 3)
                                }

                                HStack(spacing: 8) {
                                    if let agent {
                                        AgentCharacterCanvas(
                                            seed: agent.characterSeed,
                                            state: agent.activityState,
                                            size: 20,
                                            showStageBacking: false,
                                            interactive: false
                                        )
                                        Text("\(agent.name) · \(agent.backend.displayName)")
                                            .font(HelmType.meta(textScale))
                                            .foregroundStyle(HelmInk.secondary)
                                    }
                                    if let ledger {
                                        Text("· \(store.displayMachineName(ledger.machineName))")
                                            .font(HelmType.meta(textScale, weight: .medium))
                                            .foregroundStyle(HelmInk.secondary)
                                    }
                                    Spacer(minLength: 0)
                                    Text(task.updatedAt, format: .dateTime.month(.abbreviated).day().hour().minute())
                                        .font(HelmType.meta(textScale))
                                        .foregroundStyle(HelmInk.muted)
                                }

                                if let err = task.errorSummary, !err.isEmpty, needsAction {
                                    Text(err)
                                        .font(HelmType.meta(textScale))
                                        .foregroundStyle(HelmSemantic.attention)
                                        .lineLimit(2)
                                } else if let summary = task.resultSummary, !summary.isEmpty {
                                    Text(summary)
                                        .font(HelmType.meta(textScale))
                                        .foregroundStyle(HelmInk.secondary)
                                        .lineLimit(2)
                                }

                                if needsAction {
                                    HStack(spacing: 8) {
                                        Button {
                                            store.selectTask(task.id)
                                            showTaskDetailDrawer = true
                                        } label: {
                                            Label("Inspect", systemImage: "doc.text.magnifyingglass")
                                        }
                                        .buttonStyle(HelmSecondaryButtonStyle())

                                        Button {
                                            Task {
                                                await store.rerouteTaskToMachine(
                                                    projectID: project.id,
                                                    taskID: task.id,
                                                    targetMachineID: nil,
                                                    channel: task.conversationChannel,
                                                    agentID: task.assignedAgentID
                                                )
                                            }
                                        } label: {
                                            Label("Retry", systemImage: "arrow.clockwise")
                                        }
                                        .buttonStyle(HelmTintedButtonStyle())

                                        Button {
                                            Task { await store.cancelOrDismissTask(taskID: task.id) }
                                        } label: {
                                            Text("Dismiss")
                                                .font(HelmType.meta(textScale, weight: .medium))
                                                .foregroundStyle(HelmInk.secondary)
                                        }
                                        .buttonStyle(.plain)
                                    }
                                    .padding(.top, 2)
                                }

                                if !task.waitingOn.isEmpty {
                                    dependencyLinks(title: "Waiting On", tasks: task.waitingOn.compactMap { tasksByID[$0] })
                                }
                                if !unblocks.isEmpty {
                                    dependencyLinks(title: "Unblocks", tasks: unblocks)
                                }
                            }
                            .padding(14)
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .background(
                                RoundedRectangle(cornerRadius: HelmRadius.panel, style: .continuous)
                                    .fill(isSelected ? HelmSurface.selectedWash : HelmSurface.elevated)
                            )
                            .overlay(
                                RoundedRectangle(cornerRadius: HelmRadius.panel, style: .continuous)
                                    .strokeBorder(isSelected ? HelmAccent.primary.opacity(0.45) : HelmSurface.line, lineWidth: 1)
                            )
                            .contentShape(RoundedRectangle(cornerRadius: HelmRadius.panel, style: .continuous))
                            .onTapGesture {
                                store.selectTask(task.id)
                                showTaskDetailDrawer = true
                            }
                            .id(task.id)
                        }
                    }
                }
                .frame(maxWidth: 860, alignment: .leading)
                .frame(maxWidth: .infinity)
                .padding(.horizontal, 28)
                .padding(.vertical, 24)
            }
            .onChange(of: store.selectedTaskID) { _, taskID in
                if let taskID { proxy.scrollTo(taskID, anchor: .top) }
            }
        }
    }

    private func taskFilterPill(_ filter: TaskFilter, count: Int, tint: Color? = nil) -> some View {
        let active = taskFilter == filter
        return Button {
            taskFilter = filter
        } label: {
            HStack(spacing: 5) {
                Text(filter.rawValue)
                    .font(HelmType.meta(textScale, weight: active ? .semibold : .medium))
                Text("\(count)")
                    .font(HelmType.meta(textScale, weight: .semibold))
                    .monospacedDigit()
                    .foregroundStyle(active ? HelmAccent.primary : (tint ?? HelmInk.muted))
            }
            .foregroundStyle(active ? HelmAccent.primary : HelmInk.secondary)
            .padding(.horizontal, 10)
            .padding(.vertical, 5)
            .background(active ? HelmAccent.primarySoft : HelmSurface.well, in: Capsule())
            .overlay(Capsule().strokeBorder(active ? HelmAccent.primary.opacity(0.35) : HelmSurface.line, lineWidth: 1))
        }
        .buttonStyle(.plain)
    }

    private func taskDetailOverlayDrawer(project: Project, task: DelegatedTask) -> some View {
        let agent = store.selectedProjectAgents.first(where: { $0.id == task.assignedAgentID })
        let ledger = store.ledgerEntry(forTaskID: task.id)
        let steps = store.workEntries(forTaskID: task.id)
        let linkedAlert = store.selectedProjectOpenExceptions.first(where: { $0.taskID == task.id })
        let online = store.onlineMachines
        let needsAction = task.status == .needsHuman || task.status == .failed || task.status == .blocked

        return GeometryReader { geo in
            let panelWidth = min(560, max(400, geo.size.width * 0.54))

            ZStack(alignment: .trailing) {
                Color.black
                    .opacity(colorScheme == .dark ? 0.38 : 0.16)
                    .ignoresSafeArea()
                    .contentShape(Rectangle())
                    .onTapGesture {
                        showTaskDetailDrawer = false
                    }

                VStack(spacing: 0) {
                    // Drawer Header
                    HStack(alignment: .top, spacing: 10) {
                        VStack(alignment: .leading, spacing: 4) {
                            HStack(spacing: 8) {
                                TaskStatusBadge(status: task.status)
                                if let ledger {
                                    Text(store.displayMachineName(ledger.machineName))
                                        .font(HelmType.meta(textScale, weight: .medium))
                                        .foregroundStyle(HelmInk.secondary)
                                }
                            }
                            Text(task.title)
                                .font(HelmType.heading(textScale))
                                .foregroundStyle(HelmInk.primary)
                                .fixedSize(horizontal: false, vertical: true)
                            if let agent {
                                Text("\(agent.name) · \(agent.backend.displayName) · Updated \(task.updatedAt.formatted(date: .abbreviated, time: .shortened))")
                                    .font(HelmType.meta(textScale))
                                    .foregroundStyle(HelmInk.secondary)
                            }
                        }

                        Spacer(minLength: 8)

                        Button {
                            showTaskDetailDrawer = false
                        } label: {
                            Image(systemName: "xmark")
                                .font(HelmType.meta(textScale, weight: .semibold))
                                .foregroundStyle(HelmInk.secondary)
                                .frame(width: 28, height: 28)
                                .background(HelmSurface.elevated, in: RoundedRectangle(cornerRadius: HelmRadius.control, style: .continuous))
                                .overlay(RoundedRectangle(cornerRadius: HelmRadius.control, style: .continuous).strokeBorder(HelmSurface.line, lineWidth: 1))
                        }
                        .buttonStyle(.plain)
                        .keyboardShortcut(.escape, modifiers: [])
                    }
                    .padding(.horizontal, 18)
                    .padding(.vertical, 14)
                    .background(HelmSurface.sidebar)

                    Divider().overlay(HelmSurface.line)

                    // Action Bar
                    HStack(spacing: 8) {
                        if linkedAlert != nil {
                            Button {
                                showTaskDetailDrawer = false
                                store.showExceptionsDrawer = true
                            } label: {
                                Label("Review Hold", systemImage: "exclamationmark.triangle.fill")
                            }
                            .buttonStyle(HelmPrimaryButtonStyle())
                        }

                        Button {
                            showTaskDetailDrawer = false
                            store.selectChatChannel(task.conversationChannel)
                        } label: {
                            Label("Open in Chat", systemImage: "bubble.left.and.bubble.right")
                        }
                        .buttonStyle(HelmSecondaryButtonStyle())

                        Menu {
                            Button {
                                showTaskDetailDrawer = false
                                Task {
                                    await store.rerouteTaskToMachine(
                                        projectID: project.id,
                                        taskID: task.id,
                                        targetMachineID: nil,
                                        channel: task.conversationChannel,
                                        agentID: task.assignedAgentID
                                    )
                                }
                            } label: {
                                Label("Auto (Smart Compute)", systemImage: "sparkles")
                            }
                            Divider()
                            ForEach(online) { machine in
                                Button {
                                    showTaskDetailDrawer = false
                                    Task {
                                        await store.rerouteTaskToMachine(
                                            projectID: project.id,
                                            taskID: task.id,
                                            targetMachineID: machine.id,
                                            channel: task.conversationChannel,
                                            agentID: task.assignedAgentID
                                        )
                                    }
                                } label: {
                                    Text("\(machine.name) · \(machine.compactLoadSummary)")
                                }
                            }
                        } label: {
                            Label(needsAction ? "Retry on…" : "Re-run on…", systemImage: "arrow.clockwise")
                                .font(HelmType.label(textScale, weight: .medium))
                        }
                        .menuStyle(.borderlessButton)
                        .padding(.horizontal, 10)
                        .padding(.vertical, 6)
                        .background(HelmSurface.elevated, in: RoundedRectangle(cornerRadius: HelmRadius.control, style: .continuous))
                        .overlay(RoundedRectangle(cornerRadius: HelmRadius.control, style: .continuous).strokeBorder(HelmSurface.line, lineWidth: 1))
                        .fixedSize()

                        Spacer(minLength: 4)

                        if needsAction || task.status == .running || task.status == .queued {
                            Button {
                                showTaskDetailDrawer = false
                                Task { await store.cancelOrDismissTask(taskID: task.id) }
                            } label: {
                                Text("Dismiss")
                                    .font(HelmType.meta(textScale, weight: .semibold))
                                    .foregroundStyle(HelmSemantic.critical)
                            }
                            .buttonStyle(.plain)
                        }
                    }
                    .padding(.horizontal, 18)
                    .padding(.vertical, 10)
                    .background(HelmSurface.well.opacity(0.55))

                    Divider().overlay(HelmSurface.line)

                    // Scrollable Details
                    ScrollView {
                        VStack(alignment: .leading, spacing: 18) {
                            if let err = task.errorSummary, !err.isEmpty {
                                VStack(alignment: .leading, spacing: 6) {
                                    Label("What Blocked This Task", systemImage: "exclamationmark.triangle.fill")
                                        .font(HelmType.label(textScale, weight: .semibold))
                                        .foregroundStyle(HelmSemantic.attention)
                                    Text(err)
                                        .font(HelmType.body(textScale))
                                        .foregroundStyle(HelmInk.primary)
                                        .textSelection(.enabled)
                                        .fixedSize(horizontal: false, vertical: true)
                                }
                                .padding(12)
                                .frame(maxWidth: .infinity, alignment: .leading)
                                .background(HelmSemantic.attentionSoft, in: RoundedRectangle(cornerRadius: HelmRadius.control, style: .continuous))
                            }

                            if let summary = task.resultSummary, !summary.isEmpty {
                                VStack(alignment: .leading, spacing: 8) {
                                    Text("Result")
                                        .font(HelmType.label(textScale, weight: .semibold))
                                        .foregroundStyle(HelmInk.secondary)
                                    HelmMarkdownView(summary, highlightedMentions: store.selectedProjectAgents.map(\.name))
                                }
                            }

                            if !steps.isEmpty {
                                VStack(alignment: .leading, spacing: 8) {
                                    Text("Execution Steps (\(steps.count))")
                                        .font(HelmType.label(textScale, weight: .semibold))
                                        .foregroundStyle(HelmInk.secondary)
                                    ForEach(steps) { step in
                                        VStack(alignment: .leading, spacing: 3) {
                                            HStack {
                                                Text(step.toolName ?? step.phase.rawValue.capitalized)
                                                    .font(HelmType.code(textScale, weight: .semibold))
                                                    .foregroundStyle(HelmAccent.primary)
                                                Spacer()
                                                Text(step.createdAt, format: .dateTime.hour().minute().second())
                                                    .font(HelmType.code(textScale))
                                                    .foregroundStyle(HelmInk.muted)
                                            }
                                            Text(step.summary)
                                                .font(HelmType.meta(textScale))
                                                .foregroundStyle(HelmInk.secondary)
                                                .fixedSize(horizontal: false, vertical: true)
                                        }
                                        .padding(9)
                                        .frame(maxWidth: .infinity, alignment: .leading)
                                        .background(HelmSurface.elevated, in: RoundedRectangle(cornerRadius: 7, style: .continuous))
                                        .overlay(RoundedRectangle(cornerRadius: 7, style: .continuous).strokeBorder(HelmSurface.line, lineWidth: 1))
                                    }
                                }
                            }

                            VStack(alignment: .leading, spacing: 6) {
                                Text("Task Instructions")
                                    .font(HelmType.label(textScale, weight: .semibold))
                                    .foregroundStyle(HelmInk.secondary)
                                Text(task.instructions)
                                    .font(HelmType.code(textScale))
                                    .foregroundStyle(HelmInk.secondary)
                                    .textSelection(.enabled)
                                    .fixedSize(horizontal: false, vertical: true)
                                    .padding(10)
                                    .frame(maxWidth: .infinity, alignment: .leading)
                                    .background(HelmSurface.well, in: RoundedRectangle(cornerRadius: HelmRadius.control, style: .continuous))
                            }
                        }
                        .padding(18)
                    }
                }
                .frame(width: panelWidth)
                .frame(maxHeight: .infinity)
                .background(HelmSurface.sidebar)
                .overlay(alignment: .leading) {
                    Rectangle().fill(HelmSurface.lineStrong).frame(width: 1)
                }
                .shadow(color: Color.black.opacity(colorScheme == .dark ? 0.45 : 0.14), radius: 24, x: -8, y: 0)
                .transition(effectiveReduceMotion ? .opacity : .move(edge: .trailing).combined(with: .opacity))
            }
            .frame(width: geo.size.width, height: geo.size.height)
        }
    }

    private func dependencyLinks(title: String, tasks: [DelegatedTask]) -> some View {
        VStack(alignment: .leading, spacing: 5) {
            Text(title)
                .font(HelmType.label(textScale, weight: .semibold))
                .foregroundStyle(HelmInk.secondary)
            ForEach(tasks) { dep in
                Button {
                    store.selectTask(dep.id)
                } label: {
                    Label(dep.title, systemImage: "arrow.right")
                        .font(HelmType.meta(textScale, weight: .medium))
                        .foregroundStyle(HelmAccent.primary)
                        .lineLimit(1)
                }
                .buttonStyle(.plain)
            }
        }
    }

    // MARK: - Full-Width Memory Canvas (Team Work Ledger + Project Rules & Notes)

    private func memoryCanvasView(project: Project) -> some View {
        let memory = store.selectedProjectSharedState
        let ledger = Array(store.selectedProjectWorkLedger.reversed())
        let exec = store.selectedLatestExecutionResult
        let obs = store.selectedLatestBrowserObservation

        return ScrollView {
            VStack(alignment: .leading, spacing: 24) {
                HStack(alignment: .top, spacing: 12) {
                    VStack(alignment: .leading, spacing: 4) {
                        Text("Memory")
                            .font(HelmType.display(textScale))
                            .foregroundStyle(HelmInk.primary)
                        Text("Shared context every agent reads automatically — what teammates finished across machines and rules you’ve pinned for \(project.name).")
                            .font(HelmType.meta(textScale))
                            .foregroundStyle(HelmInk.secondary)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                    Spacer(minLength: 8)
                    Button {
                        withAnimation(HelmMotion.micro) {
                            showAddMemoryComposer.toggle()
                            memorySaveError = nil
                        }
                    } label: {
                        Label(showAddMemoryComposer ? "Close" : "Add Rule / Note", systemImage: showAddMemoryComposer ? "xmark" : "plus")
                    }
                    .buttonStyle(HelmPrimaryButtonStyle())
                }

                if showAddMemoryComposer {
                    VStack(alignment: .leading, spacing: 10) {
                        Text("Pin a Rule or Note for All Agents")
                            .font(HelmType.heading(textScale))
                            .foregroundStyle(HelmInk.primary)
                        TextField("Title (e.g. Never commit secrets, Preferred coding style)", text: $newMemoryTitle)
                            .textFieldStyle(.roundedBorder)
                            .font(HelmType.body(textScale))
                        TextEditor(text: $newMemoryContent)
                            .font(HelmType.body(textScale))
                            .scrollContentBackground(.hidden)
                            .padding(8)
                            .frame(minHeight: 80, maxHeight: 140)
                            .background(HelmSurface.canvas, in: RoundedRectangle(cornerRadius: HelmRadius.control, style: .continuous))
                            .overlay(RoundedRectangle(cornerRadius: HelmRadius.control, style: .continuous).strokeBorder(HelmSurface.line, lineWidth: 1))
                        HStack {
                            Toggle("Pin as authoritative project rule", isOn: $newMemoryIsRule)
                                .toggleStyle(.checkbox)
                                .font(HelmType.meta(textScale))
                            Spacer()
                            Button("Save") {
                                Task {
                                    do {
                                        try await store.addMemoryNote(
                                            projectID: project.id,
                                            title: newMemoryTitle,
                                            content: newMemoryContent,
                                            isRule: newMemoryIsRule
                                        )
                                        newMemoryTitle = ""
                                        newMemoryContent = ""
                                        memorySaveError = nil
                                        showAddMemoryComposer = false
                                    } catch {
                                        memorySaveError = error.localizedDescription
                                    }
                                }
                            }
                            .buttonStyle(HelmPrimaryButtonStyle())
                            .disabled(newMemoryTitle.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty || newMemoryContent.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                        }
                        if let memorySaveError {
                            Text(memorySaveError)
                                .font(HelmType.meta(textScale))
                                .foregroundStyle(HelmSemantic.critical)
                        }
                    }
                    .padding(16)
                    .background(HelmSurface.elevated, in: RoundedRectangle(cornerRadius: HelmRadius.panel, style: .continuous))
                    .overlay(RoundedRectangle(cornerRadius: HelmRadius.panel, style: .continuous).strokeBorder(HelmAccent.primary.opacity(0.3), lineWidth: 1))
                }

                // Section 1: Team Work Ledger (cross-machine completed agent work)
                VStack(alignment: .leading, spacing: 10) {
                    Label("Team Work Ledger (\(ledger.count))", systemImage: "list.bullet.rectangle.portrait")
                        .font(HelmType.heading(textScale))
                        .foregroundStyle(HelmInk.primary)

                    if ledger.isEmpty {
                        Text("No completed cross-machine work recorded yet. As agents finish work, concise summaries and touched files appear here so every teammate stays in sync.")
                            .font(HelmType.body(textScale))
                            .lineSpacing(HelmType.bodyLineSpacing)
                            .foregroundStyle(HelmInk.secondary)
                            .padding(14)
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .background(HelmSurface.well.opacity(0.6), in: RoundedRectangle(cornerRadius: HelmRadius.panel, style: .continuous))
                    } else {
                        ForEach(ledger.prefix(25)) { entry in
                            VStack(alignment: .leading, spacing: 8) {
                                HStack(spacing: 8) {
                                    Text(entry.agentName)
                                        .font(HelmType.label(textScale, weight: .semibold))
                                        .foregroundStyle(HelmInk.primary)
                                    Text(store.displayMachineName(entry.machineName))
                                        .font(HelmType.meta(textScale, weight: .medium))
                                        .foregroundStyle(HelmAccent.primary)
                                        .padding(.horizontal, 7)
                                        .padding(.vertical, 2)
                                        .background(HelmAccent.primarySoft, in: Capsule())
                                    Spacer(minLength: 8)
                                    Text(entry.createdAt, format: .dateTime.month(.abbreviated).day().hour().minute())
                                        .font(HelmType.meta(textScale))
                                        .foregroundStyle(HelmInk.muted)
                                }
                                HelmMarkdownView(entry.summary)
                                if !entry.touchedFiles.isEmpty {
                                    ScrollView(.horizontal, showsIndicators: false) {
                                        HStack(spacing: 6) {
                                            ForEach(entry.touchedFiles.prefix(8), id: \.self) { file in
                                                Text(file)
                                                    .font(HelmType.code(textScale))
                                                    .foregroundStyle(HelmInk.secondary)
                                                    .padding(.horizontal, 7)
                                                    .padding(.vertical, 3)
                                                    .background(HelmSurface.well, in: RoundedRectangle(cornerRadius: 6, style: .continuous))
                                            }
                                        }
                                    }
                                }
                            }
                            .padding(14)
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .background(HelmSurface.elevated, in: RoundedRectangle(cornerRadius: HelmRadius.panel, style: .continuous))
                            .overlay(RoundedRectangle(cornerRadius: HelmRadius.panel, style: .continuous).strokeBorder(HelmSurface.line, lineWidth: 1))
                        }
                    }
                }

                // Section 2: Pinned Project Rules & Verified Facts
                VStack(alignment: .leading, spacing: 10) {
                    Label("Project Rules & Notes (\(memory.count))", systemImage: "brain")
                        .font(HelmType.heading(textScale))
                        .foregroundStyle(HelmInk.primary)

                    if memory.isEmpty {
                        Text("No pinned rules or notes yet. Click “Add Rule / Note” above to save guidelines every agent in \(project.name) should follow.")
                            .font(HelmType.body(textScale))
                            .lineSpacing(HelmType.bodyLineSpacing)
                            .foregroundStyle(HelmInk.secondary)
                            .padding(14)
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .background(HelmSurface.well.opacity(0.6), in: RoundedRectangle(cornerRadius: HelmRadius.panel, style: .continuous))
                    } else {
                        ForEach(memory, id: \.id) { item in
                            VStack(alignment: .leading, spacing: 6) {
                                HStack(spacing: 8) {
                                    Text(item.title.isEmpty ? item.key : item.title)
                                        .font(HelmType.label(textScale, weight: .semibold))
                                        .foregroundStyle(HelmInk.primary)
                                        .lineLimit(1)
                                    Spacer(minLength: 8)
                                    TrustLevelBadge(trustLevel: item.trustLevel)
                                }
                                HelmMarkdownView(item.content)
                            }
                            .padding(14)
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .background(HelmSurface.elevated, in: RoundedRectangle(cornerRadius: HelmRadius.panel, style: .continuous))
                            .overlay(RoundedRectangle(cornerRadius: HelmRadius.panel, style: .continuous).strokeBorder(HelmSurface.line, lineWidth: 1))
                        }
                    }
                }

                if let exec {
                    VStack(alignment: .leading, spacing: 8) {
                        Label("Latest Sandbox Output", systemImage: "terminal")
                            .font(HelmType.heading(textScale))
                            .foregroundStyle(HelmInk.primary)
                        ScrollView(.horizontal, showsIndicators: false) {
                            Text(exec.stdout.isEmpty ? (exec.stderr.isEmpty ? "(no output)" : exec.stderr) : exec.stdout)
                                .font(HelmType.code(textScale))
                                .foregroundStyle(HelmInk.secondary)
                                .textSelection(.enabled)
                                .padding(12)
                        }
                        .background(HelmSurface.well, in: RoundedRectangle(cornerRadius: HelmRadius.panel, style: .continuous))
                        .overlay(
                            RoundedRectangle(cornerRadius: HelmRadius.panel, style: .continuous)
                                .strokeBorder(HelmSurface.line, lineWidth: 1)
                        )
                    }
                }

                if let obs {
                    VStack(alignment: .leading, spacing: 8) {
                        Label("Latest Browser Read", systemImage: "globe")
                            .font(HelmType.heading(textScale))
                            .foregroundStyle(HelmInk.primary)
                        Text(obs.url)
                            .font(HelmType.code(textScale))
                            .foregroundStyle(HelmAccent.primary)
                            .textSelection(.enabled)
                        if !obs.ocrLines.isEmpty {
                            Text(obs.ocrLines.prefix(6).map(\.text).joined(separator: "\n"))
                                .font(HelmType.code(textScale))
                                .foregroundStyle(HelmInk.secondary)
                                .textSelection(.enabled)
                        }
                    }
                }
            }
            .frame(maxWidth: 860, alignment: .leading)
            .frame(maxWidth: .infinity)
            .padding(.horizontal, 28)
            .padding(.vertical, 24)
        }
    }

    private var emptyWorkspaceView: some View {
        VStack(spacing: 16) {
            CompassHelmLogo(size: 56, style: .emblem)
            if let hub = store.discoveredTailscaleHubs.first, !store.isConnectedAsRemoteNode {
                Text("Found Helm Hub on \(hub.hubName)")
                    .font(.title2.weight(.semibold))
                    .foregroundStyle(HelmInk.primary)
                Text("Sync with your existing fleet over Tailscale to see all live projects, chats, and streaming tasks in one unified view.")
                    .font(HelmType.body(textScale))
                    .foregroundStyle(HelmInk.secondary)
                    .multilineTextAlignment(.center)
                    .frame(maxWidth: 420)
                HStack(spacing: 10) {
                    Button {
                        Task {
                            try? await store.quickConnectToDiscoveredHub(hub)
                        }
                    } label: {
                        Label("Sync with \(hub.hubName)", systemImage: "arrow.triangle.2.circlepath")
                    }
                    .buttonStyle(HelmPrimaryButtonStyle())

                    Button {
                        store.showNewProjectSheet = true
                    } label: {
                        Label("Start Fresh Here", systemImage: "plus")
                    }
                    .buttonStyle(HelmSecondaryButtonStyle())
                }
            } else {
                Text("Pick a folder to start")
                    .font(.title2.weight(.semibold))
                    .foregroundStyle(HelmInk.primary)
                Text("Attach a local repository or folder and chat directly with autonomous AI agents.")
                    .font(HelmType.body(textScale))
                    .foregroundStyle(HelmInk.secondary)
                    .multilineTextAlignment(.center)
                    .frame(maxWidth: 380)
                Button {
                    store.showNewProjectSheet = true
                } label: {
                    Label("New Project", systemImage: "plus")
                }
                .buttonStyle(HelmPrimaryButtonStyle())
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(HelmSurface.canvas)
    }
}
