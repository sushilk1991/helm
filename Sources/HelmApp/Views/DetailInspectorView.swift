import HelmCore
import SwiftUI

/// Focused Agent Configuration sheet (560x660). Presented via `store.showAgentConfigSheet`;
/// Tasks and Memory now live as full-width canvas views, not in a right-hand drawer.
public struct DetailInspectorView: View {
    @Bindable var store: HelmWorkspaceStore
    @Environment(\.dismiss) private var dismiss
    @Environment(\.accessibilityReduceMotion) private var systemReduceMotion
    @Environment(\.helmReduceMotion) private var forcedReduceMotion
    @Environment(\.helmTextScale) private var textScale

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

    public var body: some View {
        VStack(spacing: 0) {
            HStack(spacing: 12) {
                if let agent = store.selectedAgent {
                    AgentCharacterCanvas(
                        seed: agent.characterSeed,
                        state: agent.activityState,
                        size: 34,
                        showStageBacking: true,
                        interactive: false
                    )
                    VStack(alignment: .leading, spacing: 1) {
                        Text(agent.name)
                            .font(HelmType.display(textScale))
                            .foregroundStyle(HelmInk.primary)
                            .lineLimit(1)
                        Text("Agent Configuration")
                            .font(HelmType.meta(textScale))
                            .foregroundStyle(HelmInk.secondary)
                    }
                } else {
                    Text("Agent Configuration")
                        .font(HelmType.display(textScale))
                        .foregroundStyle(HelmInk.primary)
                }
                Spacer(minLength: 8)
                Button {
                    store.showAgentConfigSheet = false
                    store.isInspectorVisible = false
                    dismiss()
                } label: {
                    Image(systemName: "xmark")
                        .font(HelmType.meta(textScale, weight: .bold))
                        .foregroundStyle(HelmInk.secondary)
                        .frame(width: 26, height: 26)
                        .background(HelmSurface.well, in: RoundedRectangle(cornerRadius: 7, style: .continuous))
                }
                .buttonStyle(.plain)
                .accessibilityLabel("Close")
                .help("Close (⌥⌘I)")
                .keyboardShortcut(.cancelAction)
            }
            .padding(.horizontal, 20)
            .padding(.vertical, 16)

            Divider().overlay(HelmSurface.line)

            ScrollView {
                agentTabContent
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(20)
                    .padding(.bottom, 32)
            }
            .overlay(alignment: .bottom) {
                // Bottom fade scrim so scrollability reads at a glance above the pinned footer.
                LinearGradient(
                    colors: [HelmSurface.canvas.opacity(0), HelmSurface.canvas],
                    startPoint: .top,
                    endPoint: .bottom
                )
                .frame(height: 32)
                .allowsHitTesting(false)
            }

            // Pinned footer — commit/close actions are always visible, never clipped.
            Rectangle().fill(HelmSurface.line).frame(height: 1)
            HStack(spacing: 8) {
                if let agent = store.selectedAgent, hasUnsavedChanges(for: agent) {
                    Button("Cancel") {
                        syncDraftIfNeeded(force: true)
                        store.showAgentConfigSheet = false
                        store.isInspectorVisible = false
                        dismiss()
                    }
                    .buttonStyle(HelmSecondaryButtonStyle())
                    .keyboardShortcut(.cancelAction)

                    Button("Reset") {
                        syncDraftIfNeeded(force: true)
                    }
                    .buttonStyle(HelmSecondaryButtonStyle())
                } else {
                    Button("Cancel") {
                        store.showAgentConfigSheet = false
                        store.isInspectorVisible = false
                        dismiss()
                    }
                    .buttonStyle(HelmSecondaryButtonStyle())
                    .keyboardShortcut(.cancelAction)
                }

                if let saveError {
                    Text(saveError)
                        .font(HelmType.meta(textScale))
                        .foregroundStyle(HelmSemantic.critical)
                        .lineLimit(1)
                } else if justSaved {
                    Label("Saved", systemImage: "checkmark.circle.fill")
                        .font(HelmType.meta(textScale, weight: .medium))
                        .foregroundStyle(HelmSemantic.steady)
                }

                Spacer(minLength: 8)

                if let agent = store.selectedAgent, hasUnsavedChanges(for: agent) {
                    Button {
                        saveAgentChanges(agent)
                    } label: {
                        Text(isSaving ? "Saving…" : "Save Changes")
                    }
                    .buttonStyle(HelmPrimaryButtonStyle())
                    .disabled(isSaving)
                    .keyboardShortcut(.defaultAction)
                } else {
                    Button("Done") {
                        store.showAgentConfigSheet = false
                        store.isInspectorVisible = false
                        dismiss()
                    }
                    .buttonStyle(HelmPrimaryButtonStyle())
                    .keyboardShortcut(.defaultAction)
                }
            }
            .padding(.horizontal, 20)
            .padding(.vertical, 12)
            .background(HelmSurface.canvas)
        }
        .frame(width: 560, height: 660)
        .tint(HelmAccent.primary)
        .background(HelmSurface.canvas)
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
            draftBackend = agent.backend == .mock ? .claudeCLI : agent.backend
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
                        .font(HelmType.meta(textScale))
                        .foregroundStyle(HelmInk.secondary)
                        .lineLimit(1)

                    Spacer(minLength: 0)
                    AgentStatusBadge(state: agent.activityState)
                }

                // Engine, Personality & Full Editable System Prompt
                VStack(alignment: .leading, spacing: 8) {
                    HStack {
                        Text("AI Engine")
                            .font(HelmType.label(textScale, weight: .semibold))
                            .foregroundStyle(HelmInk.primary)
                        Spacer()
                        Menu {
                            ForEach(LLMBackendKind.userSelectableCases, id: \.self) { kind in
                                Button {
                                    draftBackend = kind
                                } label: {
                                    if draftBackend == kind {
                                        Label(kind.displayName, systemImage: "checkmark")
                                    } else {
                                        Text(kind.displayName)
                                    }
                                }
                            }
                        } label: {
                            HStack(spacing: 6) {
                                Text(draftBackend.displayName)
                                    .font(HelmType.meta(textScale, weight: .medium))
                                    .foregroundStyle(HelmInk.primary)
                                    .lineLimit(1)
                                Spacer(minLength: 4)
                                Image(systemName: "chevron.up.chevron.down")
                                    .font(.system(size: 10, weight: .semibold))
                                    .foregroundStyle(HelmInk.secondary)
                            }
                            .padding(.horizontal, 10)
                            .padding(.vertical, 6)
                            .frame(width: 190)
                            .background(HelmSurface.elevated, in: RoundedRectangle(cornerRadius: HelmRadius.control, style: .continuous))
                            .overlay(RoundedRectangle(cornerRadius: HelmRadius.control, style: .continuous).strokeBorder(HelmSurface.lineStrong, lineWidth: 1))
                        }
                        .menuStyle(.borderlessButton)
                        .menuIndicator(.hidden)
                    }

                    Divider().overlay(HelmSurface.line)

                    VStack(alignment: .leading, spacing: 6) {
                        HStack {
                            Text("Personality")
                                .font(HelmType.label(textScale, weight: .semibold))
                                .foregroundStyle(HelmInk.primary)
                            Spacer()
                            Menu {
                                ForEach(AgentPersonality.allCases, id: \.self) { p in
                                    Button {
                                        draftPersonality = p
                                    } label: {
                                        if draftPersonality == p {
                                            Label(p.displayName, systemImage: "checkmark")
                                        } else {
                                            Text(p.displayName)
                                        }
                                    }
                                }
                            } label: {
                                HStack(spacing: 6) {
                                    Text(draftPersonality.displayName)
                                        .font(HelmType.meta(textScale, weight: .medium))
                                        .foregroundStyle(HelmInk.primary)
                                        .lineLimit(1)
                                    Spacer(minLength: 4)
                                    Image(systemName: "chevron.up.chevron.down")
                                        .font(.system(size: 10, weight: .semibold))
                                        .foregroundStyle(HelmInk.secondary)
                                }
                                .padding(.horizontal, 10)
                                .padding(.vertical, 6)
                                .frame(width: 190)
                                .background(HelmSurface.elevated, in: RoundedRectangle(cornerRadius: HelmRadius.control, style: .continuous))
                                .overlay(RoundedRectangle(cornerRadius: HelmRadius.control, style: .continuous).strokeBorder(HelmSurface.lineStrong, lineWidth: 1))
                            }
                            .menuStyle(.borderlessButton)
                            .menuIndicator(.hidden)
                        }

                        Text(draftPersonality.tagline)
                            .font(HelmType.meta(textScale))
                            .foregroundStyle(HelmInk.secondary)
                            .fixedSize(horizontal: false, vertical: true)
                    }

                    Divider().overlay(HelmSurface.line)

                    VStack(alignment: .leading, spacing: 6) {
                        Text("Role Summary")
                            .font(HelmType.label(textScale, weight: .semibold))
                            .foregroundStyle(HelmInk.primary)
                        TextField("Brief responsibility summary…", text: $draftGoal, axis: .vertical)
                            .font(HelmType.meta(textScale))
                            .lineLimit(2...3)
                            .textFieldStyle(.roundedBorder)
                    }

                    Divider().overlay(HelmSurface.line)

                    VStack(alignment: .leading, spacing: 6) {
                        HStack(alignment: .center) {
                            Text("System Prompt")
                                .font(HelmType.label(textScale, weight: .semibold))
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
                                Label("Apply Template", systemImage: "wand.and.stars")
                                    .font(HelmType.meta(textScale, weight: .semibold))
                                    .fixedSize(horizontal: true, vertical: false)
                            }
                            .buttonStyle(HelmSecondaryButtonStyle())
                            .help("Populate a template from the selected personality without locking edits")
                        }

                        TextEditor(text: $draftSystemPrompt)
                            .font(HelmType.code(textScale))
                            .scrollContentBackground(.hidden)
                            .padding([.top, .horizontal], 8)
                            .padding(.bottom, 16)
                            .frame(minHeight: 105, maxHeight: 145)
                            .background(HelmSurface.well, in: RoundedRectangle(cornerRadius: HelmRadius.control, style: .continuous))
                            .overlay(
                                RoundedRectangle(cornerRadius: HelmRadius.control, style: .continuous)
                                    .strokeBorder(HelmSurface.line, lineWidth: 1)
                            )

                        Text("Edits apply to future turns. Changing Personality never overwrites your prompt unless you click Apply Template.")
                            .font(HelmType.meta(textScale))
                            .foregroundStyle(HelmInk.muted)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(14)
                .helmCard(cornerRadius: HelmRadius.panel)

                // Project-Level Workspace Access
                if let project = store.selectedProject {
                    VStack(alignment: .leading, spacing: 8) {
                        Text("Project Folder Access")
                            .font(HelmType.label(textScale, weight: .semibold))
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
                        .frame(width: 190, alignment: .trailing)
                        .frame(maxWidth: .infinity, alignment: .trailing)
                        .background(HelmSurface.elevated, in: RoundedRectangle(cornerRadius: HelmRadius.control, style: .continuous))
                        .overlay(RoundedRectangle(cornerRadius: HelmRadius.control, style: .continuous).strokeBorder(HelmSurface.lineStrong, lineWidth: 1))

                        Text(project.sandboxTrustPolicy.summary)
                            .font(HelmType.meta(textScale))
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
                            .font(HelmType.label(textScale, weight: .semibold))
                            .foregroundStyle(HelmInk.secondary)

                        ForEach(store.selectedAgentPrivateMemory.prefix(5)) { mem in
                            VStack(alignment: .leading, spacing: 3) {
                                Text(mem.title.isEmpty ? mem.key : mem.title)
                                    .font(HelmType.label(textScale, weight: .semibold))
                                    .foregroundStyle(HelmInk.primary)
                                Text(mem.content)
                                    .font(HelmType.meta(textScale))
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
                    .font(HelmType.label(textScale, weight: .semibold))
                    .foregroundStyle(HelmInk.primary)
                Text("Select an agent in the sidebar to edit its system prompt and CLI engine.")
                    .font(HelmType.meta(textScale))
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
}
