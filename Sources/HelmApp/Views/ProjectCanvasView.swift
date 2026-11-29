import AppKit
import HelmCore
import SwiftUI

public struct ProjectCanvasView: View {
    @Bindable var store: HelmWorkspaceStore

    @Environment(\.accessibilityReduceMotion) private var systemReduceMotion
    @Environment(\.helmReduceMotion) private var forcedReduceMotion

    private struct Conversation: Hashable {
        let projectID: UUID
        let channel: ChatChannelKind
    }

    @State private var composerDrafts: [Conversation: String] = [:]
    @State private var expandedWorkTaskIDs: Set<UUID> = []
    @State private var isLiveWorkExpanded: Bool = false
    @State private var isShowingExceptions = false

    public init(store: HelmWorkspaceStore) {
        self.store = store
    }

    private var effectiveReduceMotion: Bool {
        systemReduceMotion || forcedReduceMotion
    }

    public var body: some View {
        Group {
            if let project = store.selectedProject {
                VStack(spacing: 0) {
                    slimHeaderBar(project: project)

                    Divider().overlay(HelmSurface.line)

                    if let err = store.bannerErrorMessage {
                        compactBannerStrip(message: err, isError: true) {
                            store.bannerErrorMessage = nil
                        }
                    }

                    if let firstAlert = store.selectedProjectOpenExceptions.first {
                        compactExceptionNotice(alert: firstAlert, extraCount: store.selectedProjectOpenExceptions.count - 1)
                    }

                    // Full-height, centered chat stream
                    chatFeedArea(project: project)
                        .frame(maxWidth: .infinity, maxHeight: .infinity)

                    Divider().overlay(HelmSurface.line)

                    // Sleek centered composer
                    chatComposerBar(project: project)
                }
                .frame(minWidth: 0, maxWidth: .infinity, maxHeight: .infinity)
                .background(HelmSurface.canvas)
            } else {
                emptyWorkspaceView
            }
        }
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
        let taskCount = store.selectedProjectTasks.count
        let isRunning = project.status == .running

        return HStack(spacing: 10) {
            if let agent = directAgent {
                AgentCharacterCanvas(
                    seed: agent.characterSeed,
                    state: agent.activityState,
                    size: 28,
                    showStageBacking: true,
                    interactive: false
                )
                Text(agent.name)
                    .font(.system(size: 15, weight: .semibold, design: .rounded))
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
                    .font(.system(size: 15, weight: .semibold, design: .rounded))
                    .foregroundStyle(HelmInk.primary)
                    .fixedSize(horizontal: true, vertical: false)
                if !store.isInspectorVisible {
                    Text(project.name)
                        .font(.callout)
                        .foregroundStyle(HelmInk.secondary)
                        .lineLimit(1)
                }
            }

            folderPill(project: project)

            Spacer(minLength: 8)

            // Calm Run / Stop action
            if isRunning {
                Button {
                    Task { await store.pauseSelectedProject() }
                } label: {
                    HStack(spacing: 5) {
                        ProgressView()
                            .controlSize(.mini)
                        Text("Stop")
                            .font(.caption.weight(.medium))
                    }
                    .fixedSize()
                }
                .buttonStyle(HelmSecondaryButtonStyle())
                .help("Pause active autonomous work (⌘.)")
            } else if !store.isSendingSelectedChat,
                      !project.goal.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
                      !store.selectedProjectAgents.isEmpty,
                      project.status != .held {
                Button {
                    Task { await store.startSelectedProject() }
                } label: {
                    Label("Run Goal", systemImage: "play.fill")
                        .font(.caption.weight(.medium))
                }
                .buttonStyle(HelmSecondaryButtonStyle())
                .help("Run project goal autonomously")
            }

            // Optional Tasks Drawer Toggle
            Button {
                withAnimation(effectiveReduceMotion ? HelmMotion.exit : HelmMotion.state) {
                    store.openDrawer(tab: .tasks)
                }
            } label: {
                HStack(spacing: 5) {
                    Image(systemName: "checklist")
                        .font(.system(size: 12, weight: .medium))
                    if taskCount > 0 {
                        Text("\(taskCount)")
                            .font(.caption.weight(.semibold))
                            .monospacedDigit()
                    }
                }
                .fixedSize()
                .foregroundStyle(
                    store.isInspectorVisible && store.inspectorTab == .tasks
                        ? HelmAccent.primary
                        : HelmInk.secondary
                )
            }
            .buttonStyle(HelmSecondaryButtonStyle())
            .accessibilityLabel("Tasks")
            .help("Toggle Tasks drawer")

            // Optional Agent Prompt / Settings Drawer Toggle
            Button {
                withAnimation(effectiveReduceMotion ? HelmMotion.exit : HelmMotion.state) {
                    if let agent = directAgent, store.selectedAgentID != agent.id {
                        store.inspectAgent(agent.id)
                    } else {
                        store.openDrawer(tab: .agent)
                    }
                }
            } label: {
                Image(systemName: "slider.horizontal.3")
                    .font(.system(size: 12, weight: .medium))
                    .foregroundStyle(
                        store.isInspectorVisible && store.inspectorTab == .agent
                            ? HelmAccent.primary
                            : HelmInk.secondary
                    )
            }
            .buttonStyle(HelmSecondaryButtonStyle())
            .accessibilityLabel("Agent Prompt")
            .help("Agent Prompt & Settings (⌥⌘I)")
        }
        .padding(.horizontal, 18)
        .padding(.vertical, 11)
        .background(HelmSurface.canvas)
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
                    .font(.caption2.weight(.medium))
                    .foregroundStyle(HelmInk.secondary)
                Image(systemName: "chevron.down")
                    .font(.system(size: 8, weight: .semibold))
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
                    .font(.system(size: 10))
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

    private func compactExceptionNotice(alert: ExceptionAlert, extraCount: Int) -> some View {
        let alertBackend = alert.agentID
            .flatMap { id in store.selectedProjectAgents.first(where: { $0.id == id })?.backend }
            ?? store.defaultBackend
        let requiredAuth = LLMAuthErrorDetector.detectRequiredAuthProvider(
            from: "\(alert.title) \(alert.diagnosticSummary)",
            backend: alertBackend
        )

        return HStack(spacing: 10) {
            Image(systemName: requiredAuth != nil ? "person.crop.circle.badge.exclamationmark" : "exclamationmark.triangle.fill")
                .font(.caption)
                .foregroundStyle(HelmSemantic.attention)

            VStack(alignment: .leading, spacing: 1) {
                HStack(spacing: 6) {
                    Text(alert.title)
                        .font(.caption.weight(.semibold))
                        .foregroundStyle(HelmInk.primary)
                        .lineLimit(1)
                    if extraCount > 0 {
                        Text("+\(extraCount)")
                            .font(.caption2.weight(.semibold))
                            .foregroundStyle(HelmSemantic.attention)
                    }
                }
                Text(alert.summary)
                    .font(.caption2)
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
            }

            Button("Review…") {
                isShowingExceptions = true
            }
            .buttonStyle(HelmSecondaryButtonStyle())
            .popover(isPresented: $isShowingExceptions, arrowEdge: .bottom) {
                ScrollView {
                    VStack(spacing: 10) {
                        ForEach(store.selectedProjectOpenExceptions) { openAlert in
                            ExceptionBannerView(
                                alert: openAlert,
                                offendingAgent: store.selectedProjectAgents.first { $0.id == openAlert.agentID },
                                onResolve: { resolution in
                                    isShowingExceptions = false
                                    Task { await store.resolveException(openAlert, resolution: resolution) }
                                },
                                onInspectAgent: { agentID in
                                    isShowingExceptions = false
                                    store.inspectAgent(agentID)
                                }
                            )
                        }
                    }
                    .padding(14)
                }
                .frame(width: 480, height: extraCount == 0 ? 240 : 420)
            }
        }
        .padding(.horizontal, 18)
        .padding(.vertical, 8)
        .background(HelmSemantic.attentionSoft.opacity(0.65))
        .overlay(alignment: .bottom) {
            Rectangle().fill(HelmSemantic.attention.opacity(0.25)).frame(height: 1)
        }
    }

    private func compactBannerStrip(message: String, isError: Bool, onDismiss: @escaping () -> Void) -> some View {
        HStack(spacing: 8) {
            Image(systemName: "exclamationmark.circle.fill")
                .font(.caption)
                .foregroundStyle(isError ? HelmSemantic.critical : HelmSemantic.attention)
            Text(message)
                .font(.caption)
                .foregroundStyle(HelmInk.primary)
                .lineLimit(2)
            Spacer()
            Button("Dismiss", action: onDismiss)
                .buttonStyle(.plain)
                .font(.caption.weight(.medium))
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

        return ScrollViewReader { proxy in
            ScrollView {
                LazyVStack(alignment: .leading, spacing: 14) {
                    if messages.isEmpty && liveEntries.isEmpty && !store.isSendingSelectedChat {
                        chatEmptyState(project: project, channel: channel)
                            .padding(.top, 48)
                    } else {
                        ForEach(messages) { message in
                            chatMessageRow(message: message, project: project)
                                .id(message.id)
                        }

                        // Live Working Bubble (when an agent is actively running tools in a loop)
                        if store.isSendingSelectedChat || !liveEntries.isEmpty {
                            liveWorkingBubble(entries: liveEntries, channel: channel)
                                .id("live-working")
                        }
                    }

                    Color.clear
                        .frame(height: 4)
                        .id("chat-bottom")
                }
                .frame(maxWidth: 820, alignment: .leading)
                .frame(maxWidth: .infinity)
                .padding(.horizontal, 24)
                .padding(.vertical, 20)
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

    private func chatMessageRow(message: ChatMessage, project: Project) -> some View {
        let isUser = message.senderKind == .user
        let senderAgent = message.senderAgentID.flatMap { id in
            store.selectedProjectAgents.first(where: { $0.id == id })
        }
        let linkedTask = message.relatedTaskID.flatMap { tid in
            store.selectedProjectTasks.first(where: { $0.id == tid })
        }
        let workSteps = message.relatedTaskID.map { store.workEntries(forTaskID: $0) } ?? []

        return HStack(alignment: .top, spacing: 10) {
            if isUser {
                Spacer(minLength: 40)
            } else {
                if let agent = senderAgent {
                    AgentCharacterCanvas(
                        seed: agent.characterSeed,
                        state: agent.activityState,
                        size: 26,
                        showStageBacking: true,
                        interactive: false
                    )
                    .padding(.top, 2)
                } else {
                    CompassHelmLogo(size: 24, style: .emblem)
                        .padding(.top, 2)
                }
            }

            VStack(alignment: isUser ? .trailing : .leading, spacing: 6) {
                // Sender + timestamp
                HStack(spacing: 6) {
                    Text(isUser ? "You" : message.senderName)
                        .font(.caption.weight(.semibold))
                        .foregroundStyle(HelmInk.primary)
                    if !isUser, let agent = senderAgent {
                        Text(agent.role.displayName)
                            .font(.caption2)
                            .foregroundStyle(HelmInk.muted)
                    }
                    Text(message.createdAt, format: .dateTime.hour().minute())
                        .font(.system(size: 10, design: .monospaced))
                        .foregroundStyle(HelmInk.muted)
                }

                // Message Bubble
                VStack(alignment: .leading, spacing: 8) {
                    Text(message.content)
                        .font(.body)
                        .foregroundStyle(HelmInk.primary)
                        .textSelection(.enabled)
                        .fixedSize(horizontal: false, vertical: true)

                    // Inline Collapsible Work Steps (replaces cramped right-hand raw JSON column!)
                    if !isUser, let taskID = message.relatedTaskID, !workSteps.isEmpty {
                        inlineCollapsibleWorkSteps(taskID: taskID, entries: workSteps)
                    }

                    // Referenced / touched files
                    if !message.referencedFiles.isEmpty {
                        ScrollView(.horizontal, showsIndicators: false) {
                            HStack(spacing: 6) {
                                ForEach(message.referencedFiles, id: \.self) { file in
                                    HStack(spacing: 4) {
                                        Image(systemName: "doc.text")
                                            .font(.system(size: 10))
                                            .foregroundStyle(HelmAccent.primary)
                                        Text(file)
                                            .font(.system(size: 11, design: .monospaced))
                                            .foregroundStyle(HelmInk.secondary)
                                            .lineLimit(1)
                                    }
                                    .padding(.horizontal, 7)
                                    .padding(.vertical, 3)
                                    .background(HelmSurface.well, in: RoundedRectangle(cornerRadius: 6, style: .continuous))
                                }
                            }
                        }
                    }

                    // Subtle clickable Task link
                    if let linkedTask {
                        Button {
                            withAnimation(effectiveReduceMotion ? HelmMotion.exit : HelmMotion.state) {
                                store.openTaskInWorkspace(linkedTask.id)
                            }
                        } label: {
                            HStack(spacing: 5) {
                                Image(systemName: linkedTask.status == .done ? "checkmark.circle.fill" : "checklist")
                                    .font(.system(size: 10))
                                    .foregroundStyle(linkedTask.status == .done ? HelmSemantic.steady : HelmAccent.primary)
                                Text(linkedTask.title)
                                    .font(.caption2.weight(.medium))
                                    .foregroundStyle(HelmInk.secondary)
                                    .lineLimit(1)
                            }
                            .padding(.horizontal, 8)
                            .padding(.vertical, 3)
                            .background(HelmSurface.well, in: Capsule())
                        }
                        .buttonStyle(.plain)
                    }
                }
                .padding(.horizontal, 14)
                .padding(.vertical, 10)
                .background(
                    RoundedRectangle(cornerRadius: 12, style: .continuous)
                        .fill(isUser ? HelmAccent.primarySoft : HelmSurface.elevated)
                )
                .overlay(
                    RoundedRectangle(cornerRadius: 12, style: .continuous)
                        .strokeBorder(
                            isUser ? HelmAccent.primary.opacity(0.28) : HelmSurface.line,
                            lineWidth: 0.75
                        )
                )
            }

            if !isUser {
                Spacer(minLength: 24)
            }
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
                        .font(.system(size: 9, weight: .semibold))
                        .foregroundStyle(HelmInk.muted)
                    Image(systemName: "wrench.and.screwdriver")
                        .font(.system(size: 10))
                        .foregroundStyle(HelmAccent.primary)
                    Text("Used \(labelCount) \(labelNoun)")
                        .font(.caption.weight(.medium))
                        .foregroundStyle(HelmInk.secondary)
                    if !isExpanded {
                        Text("· \(summaryPreview)")
                            .font(.caption)
                            .foregroundStyle(HelmInk.muted)
                            .lineLimit(1)
                            .truncationMode(.tail)
                    }
                    Spacer(minLength: 0)
                }
                .padding(.horizontal, 9)
                .padding(.vertical, 5)
                .background(HelmSurface.well, in: RoundedRectangle(cornerRadius: 8, style: .continuous))
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)

            if isExpanded {
                VStack(alignment: .leading, spacing: 6) {
                    ForEach(entries) { step in
                        VStack(alignment: .leading, spacing: 3) {
                            HStack(spacing: 6) {
                                Text(step.toolName ?? step.phase.rawValue.capitalized)
                                    .font(.system(size: 11, weight: .semibold, design: .monospaced))
                                    .foregroundStyle(HelmAccent.primary)
                                Spacer()
                                Text(step.createdAt, format: .dateTime.hour().minute().second())
                                    .font(.system(size: 10, design: .monospaced))
                                    .foregroundStyle(HelmInk.muted)
                            }
                            Text(step.summary)
                                .font(.caption)
                                .foregroundStyle(HelmInk.secondary)
                                .fixedSize(horizontal: false, vertical: true)
                            if let out = step.toolOutputSummary, !out.isEmpty {
                                Text(out)
                                    .font(.system(size: 10, design: .monospaced))
                                    .foregroundStyle(HelmInk.muted)
                                    .lineLimit(3)
                            }
                        }
                        .padding(8)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .background(HelmSurface.canvas.opacity(0.65), in: RoundedRectangle(cornerRadius: 6, style: .continuous))
                    }
                }
                .padding(.leading, 8)
            }
        }
    }

    private func liveWorkingBubble(entries: [AgentWorkEntry], channel: ChatChannelKind) -> some View {
        let latest = entries.last
        let agent: AgentProfile? = {
            if let aid = latest?.agentID {
                return store.selectedProjectAgents.first(where: { $0.id == aid })
            }
            if case .direct(let aid) = channel {
                return store.selectedProjectAgents.first(where: { $0.id == aid })
            }
            return store.selectedProjectAgents.first
        }()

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
                    Text("\(agent?.name ?? "Agent") is working…")
                        .font(.caption.weight(.semibold))
                        .foregroundStyle(HelmSemantic.steady)
                    Spacer(minLength: 0)
                    if !entries.isEmpty {
                        Button(isLiveWorkExpanded ? "Hide steps" : "Show \(entries.count) step\(entries.count == 1 ? "" : "s")") {
                            withAnimation(HelmMotion.micro) {
                                isLiveWorkExpanded.toggle()
                            }
                        }
                        .buttonStyle(.plain)
                        .font(.caption2.weight(.medium))
                        .foregroundStyle(HelmAccent.primary)
                    }
                }

                if let latest {
                    Text(latest.summary)
                        .font(.caption)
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
                                    .font(.system(size: 11, design: .monospaced))
                                    .foregroundStyle(HelmInk.secondary)
                                    .lineLimit(2)
                            }
                        }
                    }
                    .padding(.top, 4)
                }
            }
            .padding(.horizontal, 14)
            .padding(.vertical, 10)
            .background(HelmSurface.elevated, in: RoundedRectangle(cornerRadius: 12, style: .continuous))
            .overlay(
                RoundedRectangle(cornerRadius: 12, style: .continuous)
                    .strokeBorder(HelmSemantic.steady.opacity(0.30), lineWidth: 0.9)
            )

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
                    .font(.callout)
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
                                .font(.caption2)
                                .foregroundStyle(HelmAccent.primary)
                            Text(prompt)
                                .font(.callout)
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

        return VStack(spacing: 6) {
            if let chatErr = store.selectedChatError, !chatErr.isEmpty {
                HStack(spacing: 6) {
                    Image(systemName: "exclamationmark.triangle.fill")
                        .font(.caption)
                        .foregroundStyle(HelmSemantic.critical)
                    Text(chatErr)
                        .font(.caption)
                        .foregroundStyle(HelmSemantic.critical)
                        .lineLimit(2)
                    Spacer()
                    Button("Dismiss") {
                        store.chatErrorByProject[project.id] = nil
                    }
                    .buttonStyle(.plain)
                    .font(.caption2.weight(.medium))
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
                .font(.body)
                .padding(.horizontal, 12)
                .padding(.vertical, 9)
                .background(HelmSurface.well, in: RoundedRectangle(cornerRadius: 12, style: .continuous))
                .overlay(
                    RoundedRectangle(cornerRadius: 12, style: .continuous)
                        .strokeBorder(HelmSurface.line, lineWidth: 1)
                )
                .onSubmit {
                    submitComposer(conversation)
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
        .frame(maxWidth: 820)
        .frame(maxWidth: .infinity)
        .padding(.horizontal, 24)
        .padding(.vertical, 12)
        .background(HelmSurface.canvas)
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

    private var emptyWorkspaceView: some View {
        VStack(spacing: 16) {
            CompassHelmLogo(size: 56, style: .emblem)
            Text("Pick a folder to start")
                .font(.title2.weight(.semibold))
                .foregroundStyle(HelmInk.primary)
            Text("Attach a local repository or folder and chat directly with autonomous AI agents.")
                .font(.callout)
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
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(HelmSurface.canvas)
    }
}
