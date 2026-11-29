import HelmCore
import SwiftUI

public struct DetailInspectorView: View {
    @Bindable var store: HelmWorkspaceStore
    @Environment(\.accessibilityReduceMotion) private var systemReduceMotion
    @Environment(\.helmReduceMotion) private var forcedReduceMotion

    @State private var draftAgentID: UUID?
    @State private var draftGoal: String = ""
    @State private var draftPersonality: AgentPersonality = .calmCommander
    @State private var draftSystemPrompt: String = ""
    @State private var draftBackend: LLMBackendKind = .claudeCLI
    @State private var isSaving: Bool = false
    @State private var justSaved: Bool = false
    @State private var saveError: String?

    public init(store: HelmWorkspaceStore) {
        self.store = store
    }

    private var drawerTitle: String {
        switch store.inspectorTab {
        case .agent:
            return store.selectedAgent?.name ?? "Agent"
        case .tasks:
            return "Tasks"
        case .activity:
            return "Memory & Logs"
        }
    }

    public var body: some View {
        VStack(spacing: 0) {
            // Drawer Header
            VStack(spacing: 10) {
                HStack {
                    Text(drawerTitle)
                        .font(.callout.weight(.semibold))
                        .foregroundStyle(HelmInk.primary)
                        .lineLimit(1)
                    Spacer()
                    Button {
                        withAnimation(systemReduceMotion || forcedReduceMotion ? HelmMotion.exit : HelmMotion.state) {
                            store.isInspectorVisible = false
                        }
                    } label: {
                        Image(systemName: "xmark")
                            .font(.system(size: 10, weight: .bold))
                            .foregroundStyle(HelmInk.secondary)
                            .frame(width: 22, height: 22)
                            .background(HelmSurface.well, in: RoundedRectangle(cornerRadius: 6, style: .continuous))
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel("Close drawer")
                    .help("Close drawer (⌥⌘I)")
                }

                Picker("", selection: $store.inspectorTab) {
                    ForEach(InspectorTab.allCases) { tab in
                        Text(tab.rawValue).tag(tab)
                    }
                }
                .pickerStyle(.segmented)
                .labelsHidden()
            }
            .padding(.horizontal, 16)
            .padding(.top, 14)
            .padding(.bottom, 12)

            Divider().overlay(HelmSurface.line)

            ScrollViewReader { proxy in
                ScrollView {
                    VStack(alignment: .leading, spacing: 14) {
                        switch store.inspectorTab {
                        case .agent:
                            agentTabContent
                        case .tasks:
                            tasksTabContent
                                .onChange(of: store.selectedTaskID, initial: true) { _, taskID in
                                    if let taskID { proxy.scrollTo(taskID) }
                                }
                        case .activity:
                            memoryAndLogsTabContent
                        }
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(16)
                }
            }
        }
        .background(HelmSurface.sidebar)
        .overlay(alignment: .leading) {
            Rectangle()
                .fill(HelmSurface.line)
                .frame(width: 1)
        }
        .onAppear {
            syncDraftIfNeeded(force: true)
        }
        .onChange(of: store.selectedAgent?.id) { _, _ in
            syncDraftIfNeeded(force: true)
        }
    }

    private func syncDraftIfNeeded(force: Bool) {
        guard let agent = store.selectedAgent else {
            draftAgentID = nil
            return
        }
        if force || draftAgentID != agent.id {
            draftAgentID = agent.id
            draftGoal = agent.goal
            draftPersonality = agent.personality
            draftSystemPrompt = agent.systemPrompt
            draftBackend = agent.backend
            saveError = nil
            justSaved = false
        }
    }

    private func hasUnsavedChanges(for agent: AgentProfile) -> Bool {
        draftAgentID == agent.id && (
            draftGoal.trimmingCharacters(in: .whitespacesAndNewlines) != agent.goal ||
            draftPersonality != agent.personality ||
            draftSystemPrompt.trimmingCharacters(in: .whitespacesAndNewlines) != agent.systemPrompt ||
            draftBackend != agent.backend
        )
    }

    // MARK: - Tab 1: Agent Settings & Full Editable System Prompt

    @ViewBuilder
    private var agentTabContent: some View {
        if let agent = store.selectedAgent {
            let dirty = hasUnsavedChanges(for: agent)

            VStack(spacing: 14) {
                HStack(spacing: 10) {
                    AgentCharacterCanvas(
                        seed: agent.characterSeed,
                        state: agent.activityState,
                        size: 36,
                        showStageBacking: true,
                        interactive: true
                    )

                    Text("\(agent.role.displayName) · \(draftBackend.displayName)")
                        .font(.caption)
                        .foregroundStyle(HelmInk.secondary)
                        .lineLimit(1)

                    Spacer(minLength: 0)
                    AgentStatusBadge(state: agent.activityState)
                }

                // Engine, Personality & Full Editable System Prompt
                VStack(alignment: .leading, spacing: 12) {
                    HStack {
                        Label("AI Engine", systemImage: "cpu")
                            .font(.caption.weight(.semibold))
                            .foregroundStyle(HelmInk.primary)
                        Spacer()
                        Picker("AI Engine", selection: $draftBackend) {
                            ForEach(LLMBackendKind.allCases, id: \.self) { kind in
                                Text(kind.displayName).tag(kind)
                            }
                        }
                        .labelsHidden()
                        .frame(width: 170)
                    }

                    Divider().overlay(HelmSurface.line)

                    VStack(alignment: .leading, spacing: 6) {
                        HStack {
                            Label("Personality", systemImage: draftPersonality.symbolName)
                                .font(.caption.weight(.semibold))
                                .foregroundStyle(HelmInk.primary)
                            Spacer()
                            Picker("Personality", selection: $draftPersonality) {
                                ForEach(AgentPersonality.allCases, id: \.self) { p in
                                    Text(p.displayName).tag(p)
                                }
                            }
                            .labelsHidden()
                            .frame(width: 170)
                        }

                        Text(draftPersonality.tagline)
                            .font(.caption)
                            .foregroundStyle(HelmInk.secondary)
                            .fixedSize(horizontal: false, vertical: true)
                    }

                    Divider().overlay(HelmSurface.line)

                    VStack(alignment: .leading, spacing: 5) {
                        Text("Role Summary")
                            .font(.caption.weight(.semibold))
                            .foregroundStyle(HelmInk.primary)
                        TextField("Brief responsibility summary…", text: $draftGoal, axis: .vertical)
                            .font(.caption)
                            .lineLimit(2...3)
                            .textFieldStyle(.roundedBorder)
                    }

                    Divider().overlay(HelmSurface.line)

                    VStack(alignment: .leading, spacing: 8) {
                        HStack(alignment: .center) {
                            Text("System Prompt")
                                .font(.caption.weight(.semibold))
                                .foregroundStyle(HelmInk.primary)
                            Spacer()
                            Button {
                                draftSystemPrompt = AgentProfile.buildSystemPromptTemplate(
                                    role: agent.role,
                                    personality: draftPersonality,
                                    goal: draftGoal,
                                    notes: ""
                                )
                                justSaved = false
                            } label: {
                                Label("Apply Preset Template", systemImage: "wand.and.stars")
                                    .font(.caption2.weight(.semibold))
                                    .fixedSize(horizontal: true, vertical: false)
                            }
                            .buttonStyle(HelmSecondaryButtonStyle())
                            .help("Populate a template from the selected personality without locking edits")
                        }

                        TextEditor(text: $draftSystemPrompt)
                            .font(.system(size: 12, design: .monospaced))
                            .scrollContentBackground(.hidden)
                            .padding(8)
                            .frame(minHeight: 170, maxHeight: 260)
                            .background(HelmSurface.well, in: RoundedRectangle(cornerRadius: HelmRadius.control, style: .continuous))
                            .overlay(
                                RoundedRectangle(cornerRadius: HelmRadius.control, style: .continuous)
                                    .strokeBorder(HelmSurface.line, lineWidth: 1)
                            )

                        Text("Edits apply directly to future turns. Changing Personality never overwrites your prompt unless you click Apply Preset Template.")
                            .font(.system(size: 10))
                            .foregroundStyle(HelmInk.muted)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(14)
                .helmCard(cornerRadius: HelmRadius.panel)

                // Save bar
                if dirty || justSaved || saveError != nil {
                    VStack(alignment: .leading, spacing: 6) {
                        if let saveError {
                            Text(saveError)
                                .font(.caption)
                                .foregroundStyle(HelmSemantic.critical)
                        }
                        HStack(spacing: 8) {
                            if dirty {
                                Button("Reset") {
                                    syncDraftIfNeeded(force: true)
                                }
                                .buttonStyle(HelmSecondaryButtonStyle())

                                Button {
                                    saveAgentChanges(agent)
                                } label: {
                                    Text(isSaving ? "Saving…" : "Save Changes")
                                        .frame(maxWidth: .infinity)
                                }
                                .buttonStyle(HelmPrimaryButtonStyle())
                                .disabled(isSaving)
                            } else if justSaved {
                                Label("Saved to workspace", systemImage: "checkmark.circle.fill")
                                    .font(.caption.weight(.medium))
                                    .foregroundStyle(HelmSemantic.steady)
                                Spacer()
                            }
                        }
                    }
                }

                // Project-Level Workspace Access
                if let project = store.selectedProject {
                    VStack(alignment: .leading, spacing: 8) {
                        Label("Project Folder Access", systemImage: "folder.badge.gearshape")
                            .font(.caption.weight(.semibold))
                            .foregroundStyle(HelmInk.primary)

                        Picker(
                            "Sandbox Policy",
                            selection: Binding(
                                get: { project.sandboxTrustPolicy },
                                set: { newPolicy in
                                    Task {
                                        do {
                                            try await store.updateProjectTrustPolicy(newPolicy, projectID: project.id)
                                        } catch {
                                            saveError = error.localizedDescription
                                        }
                                    }
                                }
                            )
                        ) {
                            ForEach(SandboxTrustPolicy.allCases, id: \.self) { policy in
                                Text(policy.displayName).tag(policy)
                            }
                        }
                        .pickerStyle(.menu)

                        Text(project.sandboxTrustPolicy.summary)
                            .font(.caption)
                            .foregroundStyle(HelmInk.secondary)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(14)
                    .helmCard(cornerRadius: HelmRadius.panel)
                }

                // Private Notes
                if !store.selectedAgentPrivateMemory.isEmpty {
                    VStack(alignment: .leading, spacing: 8) {
                        Text("Agent Notes")
                            .font(.caption.weight(.semibold))
                            .foregroundStyle(HelmInk.secondary)

                        ForEach(store.selectedAgentPrivateMemory.prefix(5)) { mem in
                            VStack(alignment: .leading, spacing: 3) {
                                Text(mem.title.isEmpty ? mem.key : mem.title)
                                    .font(.caption.weight(.semibold))
                                    .foregroundStyle(HelmInk.primary)
                                Text(mem.content)
                                    .font(.caption)
                                    .foregroundStyle(HelmInk.secondary)
                                    .lineLimit(3)
                            }
                            .padding(.vertical, 2)
                        }
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(14)
                    .helmCard(cornerRadius: HelmRadius.panel)
                }
            }
        } else {
            VStack(spacing: 8) {
                Text("No agent selected")
                    .font(.callout.weight(.semibold))
                    .foregroundStyle(HelmInk.primary)
                Text("Select an agent in the sidebar to edit its system prompt and CLI engine.")
                    .font(.caption)
                    .foregroundStyle(HelmInk.secondary)
                    .multilineTextAlignment(.center)
            }
            .frame(maxWidth: .infinity)
            .padding(24)
        }
    }

    private func saveAgentChanges(_ agent: AgentProfile) {
        let trimmedGoal = draftGoal.trimmingCharacters(in: .whitespacesAndNewlines)
        let trimmedPrompt = draftSystemPrompt.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmedGoal.isEmpty else {
            saveError = "Role summary cannot be empty."
            return
        }
        guard !trimmedPrompt.isEmpty else {
            saveError = "System prompt cannot be empty."
            return
        }

        isSaving = true
        saveError = nil
        Task {
            do {
                try await store.updateAgent(
                    agentID: agent.id,
                    goal: trimmedGoal,
                    backend: draftBackend,
                    personality: draftPersonality,
                    systemPrompt: trimmedPrompt
                )
                isSaving = false
                justSaved = true
            } catch {
                saveError = error.localizedDescription
                isSaving = false
            }
        }
    }

    // MARK: - Tab 2: Clean Navigable Tasks Drawer

    private var tasksTabContent: some View {
        let tasks = store.selectedProjectTasks
        let tasksByID = Dictionary(uniqueKeysWithValues: tasks.map { ($0.id, $0) })
        let agentsByID = Dictionary(uniqueKeysWithValues: store.selectedProjectAgents.map { ($0.id, $0) })

        return VStack(alignment: .leading, spacing: 10) {
            if tasks.isEmpty {
                Text("No tasks yet. Message an agent in chat or run a project goal to track tasks here.")
                    .font(.caption)
                    .foregroundStyle(HelmInk.muted)
                    .padding(14)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .helmCard(cornerRadius: HelmRadius.panel)
            } else {
                ForEach(tasks) { task in
                    let isSelected = store.selectedTaskID == task.id
                    let agent = agentsByID[task.assignedAgentID]
                    let unblocks = tasks.filter { $0.waitingOn.contains(task.id) }

                    VStack(alignment: .leading, spacing: 6) {
                        HStack(alignment: .top, spacing: 8) {
                            Text(task.title)
                                .font(.callout.weight(.semibold))
                                .foregroundStyle(HelmInk.primary)
                                .fixedSize(horizontal: false, vertical: true)
                            Spacer(minLength: 4)
                            TaskStatusBadge(status: task.status)
                        }

                        if let agent {
                            HStack(spacing: 5) {
                                AgentCharacterCanvas(
                                    seed: agent.characterSeed,
                                    state: agent.activityState,
                                    size: 14,
                                    showStageBacking: false,
                                    interactive: false
                                )
                                Text("\(agent.name) · \(agent.backend.displayName)")
                                    .font(.caption2)
                                    .foregroundStyle(HelmInk.secondary)
                            }
                        }

                        if let summary = task.resultSummary, !summary.isEmpty {
                            Text(summary)
                                .font(.caption)
                                .foregroundStyle(HelmInk.secondary)
                                .lineLimit(isSelected ? 8 : 3)
                        } else if let err = task.errorSummary, !err.isEmpty {
                            Text(err)
                                .font(.caption)
                                .foregroundStyle(HelmSemantic.attention)
                                .lineLimit(3)
                        }

                        // Clickable Dependencies
                        if !task.waitingOn.isEmpty {
                            VStack(alignment: .leading, spacing: 4) {
                                Text("Waiting on")
                                    .font(.system(size: 10, weight: .semibold))
                                    .foregroundStyle(HelmInk.muted)
                                ForEach(task.waitingOn, id: \.self) { depID in
                                    if let dep = tasksByID[depID] {
                                        Button {
                                            store.selectTask(dep.id)
                                        } label: {
                                            Label(dep.title, systemImage: "arrow.turn.down.right")
                                                .font(.caption2)
                                                .foregroundStyle(HelmAccent.primary)
                                                .lineLimit(1)
                                        }
                                        .buttonStyle(.plain)
                                    }
                                }
                            }
                        }

                        if !unblocks.isEmpty {
                            VStack(alignment: .leading, spacing: 4) {
                                Text("Unblocks")
                                    .font(.system(size: 10, weight: .semibold))
                                    .foregroundStyle(HelmInk.muted)
                                ForEach(unblocks) { downstream in
                                    Button {
                                        store.selectTask(downstream.id)
                                    } label: {
                                        Label(downstream.title, systemImage: "arrow.right")
                                            .font(.caption2)
                                            .foregroundStyle(HelmAccent.primary)
                                            .lineLimit(1)
                                    }
                                    .buttonStyle(.plain)
                                }
                            }
                        }
                    }
                    .padding(12)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .helmCard(cornerRadius: HelmRadius.panel, isSelected: isSelected)
                    .onTapGesture {
                        store.selectTask(isSelected ? nil : task.id)
                    }
                    .id(task.id)
                }
            }
        }
    }

    // MARK: - Tab 3: Shared Memory & Diagnostics

    private var memoryAndLogsTabContent: some View {
        let memory = store.selectedProjectSharedState
        let exec = store.selectedLatestExecutionResult
        let obs = store.selectedLatestBrowserObservation

        return VStack(alignment: .leading, spacing: 14) {
            VStack(alignment: .leading, spacing: 8) {
                Label("Shared Memory (\(memory.count))", systemImage: "brain")
                    .font(.callout.weight(.semibold))
                    .foregroundStyle(HelmInk.primary)

                if memory.isEmpty {
                    Text("No shared memory notes yet. Verified facts and project rules captured by your agents appear here.")
                        .font(.caption)
                        .foregroundStyle(HelmInk.muted)
                        .padding(12)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .helmCard(cornerRadius: HelmRadius.panel)
                } else {
                    ForEach(memory, id: \.id) { item in
                        VStack(alignment: .leading, spacing: 4) {
                            HStack {
                                Text(item.title.isEmpty ? item.key : item.title)
                                    .font(.caption.weight(.semibold))
                                    .foregroundStyle(HelmInk.primary)
                                    .lineLimit(1)
                                Spacer()
                                TrustLevelBadge(trustLevel: item.trustLevel)
                            }
                            Text(item.content)
                                .font(.caption)
                                .foregroundStyle(HelmInk.secondary)
                                .fixedSize(horizontal: false, vertical: true)
                        }
                        .padding(10)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .helmCard(cornerRadius: HelmRadius.panel)
                    }
                }
            }

            if let exec {
                VStack(alignment: .leading, spacing: 6) {
                    Label("Latest Sandbox Output", systemImage: "terminal")
                        .font(.caption.weight(.semibold))
                        .foregroundStyle(HelmInk.primary)
                    Text(exec.stdout.isEmpty ? (exec.stderr.isEmpty ? "(no output)" : exec.stderr) : exec.stdout)
                        .font(.system(size: 11, design: .monospaced))
                        .foregroundStyle(HelmInk.secondary)
                        .lineLimit(8)
                        .padding(10)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .background(HelmSurface.well, in: RoundedRectangle(cornerRadius: HelmRadius.control, style: .continuous))
                }
            }

            if let obs {
                VStack(alignment: .leading, spacing: 6) {
                    Label("Latest Browser Read", systemImage: "globe")
                        .font(.caption.weight(.semibold))
                        .foregroundStyle(HelmInk.primary)
                    Text(obs.url)
                        .font(.system(size: 11, design: .monospaced))
                        .foregroundStyle(HelmAccent.primary)
                        .lineLimit(1)
                    if !obs.ocrLines.isEmpty {
                        Text(obs.ocrLines.prefix(4).map(\.text).joined(separator: "\n"))
                            .font(.system(size: 11, design: .monospaced))
                            .foregroundStyle(HelmInk.secondary)
                            .lineLimit(4)
                    }
                }
                .padding(10)
                .frame(maxWidth: .infinity, alignment: .leading)
                .helmCard(cornerRadius: HelmRadius.panel)
            }
        }
    }
}
