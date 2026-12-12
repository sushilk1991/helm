import HelmCore
import SwiftUI

/// Seed describing how the routine editor opens (new, edit, example, or Save-as-Routine prefill).
public struct RoutineEditorSeed: Identifiable, Sendable {
    public let id = UUID()
    public var existingRoutineID: UUID?
    public var title: String
    public var prompt: String
    public var targetAgentIDs: [UUID]
    public var targetMachineID: UUID?
    public var schedule: RoutineScheduleKind
    public var triggerKind: RoutineTriggerKind
    public var mode: RoutineMode
    public var githubRepo: String?
    public var deliveryCheck: DeliveryCheck?
    public var webSearch = false

    public init(
        existingRoutineID: UUID? = nil,
        title: String = "",
        prompt: String = "",
        targetAgentIDs: [UUID] = [],
        targetMachineID: UUID? = nil,
        schedule: RoutineScheduleKind = .daily(hour: 9, minute: 0),
        triggerKind: RoutineTriggerKind? = nil,
        mode: RoutineMode = .chat,
        githubRepo: String? = nil,
        deliveryCheck: DeliveryCheck? = nil,
        webSearch: Bool = false
    ) {
        self.existingRoutineID = existingRoutineID
        self.title = title
        self.prompt = prompt
        self.targetAgentIDs = targetAgentIDs
        self.targetMachineID = targetMachineID
        self.schedule = schedule
        self.triggerKind = triggerKind ?? (schedule == .manual ? .manual : .schedule)
        self.mode = mode
        self.githubRepo = githubRepo
        self.deliveryCheck = deliveryCheck
        self.webSearch = webSearch
    }

    public init(routine: ProjectRoutine) {
        self.existingRoutineID = routine.id
        self.title = routine.title
        self.prompt = routine.prompt
        self.targetAgentIDs = routine.targetAgentIDs
        self.targetMachineID = routine.targetMachineID
        self.schedule = routine.schedule
        self.triggerKind = routine.triggerKind
        self.mode = routine.mode
        self.githubRepo = routine.githubRepo
        self.deliveryCheck = routine.deliveryCheck
        self.webSearch = routine.webSearch == true
    }
}

/// Copy shared by the editor and the Automations list.
enum RoutineModeCopy {
    static func title(_ mode: RoutineMode) -> String {
        switch mode {
        case .chat: return "Prompt"
        case .monitor: return "Monitor"
        case .improve: return "Improve"
        case .continuous: return "Continuous"
        }
    }

    static func explanation(_ mode: RoutineMode) -> String {
        switch mode {
        case .chat:
            return "Send a prompt to Team Chat. Choose agents or let the coordinator route it."
        case .monitor:
            return "Codex inspects this checkout read-only and reports changes on each scheduled run."
        case .continuous:
            return "Each run tests one change on a separate local branch. Continues on schedule until done or blocked."
        case .improve:
            return "Codex plans one change in a clean checkout, tests it and requests a separate review. The schedule pauses after each run."
        }
    }
}

public struct RoutineEditorSheet: View {
    @Bindable var store: HelmWorkspaceStore
    let projectID: UUID
    let seed: RoutineEditorSeed

    @Environment(\.dismiss) private var dismiss
    @Environment(\.helmTextScale) private var textScale

    private enum ScheduleMode: String, CaseIterable, Identifiable {
        case daily = "Daily"
        case interval = "Every N Hours"
        case weekly = "Weekly"
        case webhook = "Webhook"
        case manual = "Manual"
        var id: String { rawValue }
    }

    @State private var title: String = ""
    @State private var prompt: String = ""
    @State private var mode: RoutineMode = .chat
    @State private var editBase: ProjectRoutine?
    private var openedAsGoal: Bool { editBase.map { $0.mode != .chat } ?? false }
    @State private var selectedAgentIDs: Set<UUID> = []
    @State private var codexAgentID: UUID?
    @State private var selectedMachineID: UUID? = nil
    @State private var webSearch = false
    @State private var githubRepo: String = ""
    @State private var deliveryCheck: DeliveryCheck?
    @State private var scheduleMode: ScheduleMode = .daily
    @State private var hour: Int = 9
    @State private var minute: Int = 0
    @State private var intervalHours: Int = 6
    @State private var weekday: Int = 2
    @State private var isSaving = false
    @State private var saveError: String?

    public init(store: HelmWorkspaceStore, projectID: UUID, seed: RoutineEditorSeed) {
        self.store = store
        self.projectID = projectID
        self.seed = seed
    }

    private var agents: [AgentProfile] {
        store.controlPlane.agentsByProject[projectID] ?? store.selectedProjectAgents
    }

    /// Goals run through the delivery path, which needs a local Codex agent that is not pinned to a machine.
    private var codexAgents: [AgentProfile] {
        agents.filter { $0.backend == .codexCLI && $0.preferredMachineID == nil }
    }

    private var isGoal: Bool { mode != .chat }

    /// Goals run only on the hub Mac; a connected remote can view them but not create or change them.
    private var isLockedOnRemote: Bool {
        store.isConnectedAsRemoteNode && (isGoal || openedAsGoal)
    }

    private var resolvedCodexAgentID: UUID? {
        if let codexAgentID, codexAgents.contains(where: { $0.id == codexAgentID }) { return codexAgentID }
        return codexAgents.first?.id
    }

    private var availableScheduleModes: [ScheduleMode] {
        ScheduleMode.allCases.filter { (!isGoal || $0 != .webhook) && (mode != .continuous || $0 != .manual) }
    }

    private var trimmedRepo: String {
        githubRepo.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private var isRepoValid: Bool {
        guard !trimmedRepo.isEmpty else { return true }
        let parts = trimmedRepo.split(separator: "/", omittingEmptySubsequences: false)
        let allowed = CharacterSet.alphanumerics.union(CharacterSet(charactersIn: "-_."))
        return parts.count == 2 && parts.allSatisfy { part in
            !part.isEmpty && part.unicodeScalars.allSatisfy(allowed.contains)
        }
    }

    private var resolvedSchedule: RoutineScheduleKind {
        switch scheduleMode {
        case .daily: return .daily(hour: hour, minute: minute)
        case .interval: return .intervalHours(max(1, intervalHours))
        case .weekly: return .weekly(weekday: weekday, hour: hour, minute: minute)
        case .webhook, .manual: return .manual
        }
    }

    private var resolvedTriggerKind: RoutineTriggerKind {
        switch scheduleMode {
        case .daily, .interval, .weekly: return .schedule
        case .webhook: return .webhook
        case .manual: return .manual
        }
    }

    /// Explains why Save is unavailable, beyond the obvious empty title or goal.
    private var blockingReason: String? {
        if isLockedOnRemote {
            return "Goals are managed on the hub Mac. Open Helm there to create or change this one."
        }
        guard isGoal else { return nil }
        if codexAgents.isEmpty {
            return "Add a Codex agent with Automatic machine selection first."
        }
        if mode == .continuous && deliveryCheck == nil { return "Choose a test suite for continuous work." }
        if !isRepoValid {
            return "Enter the GitHub repository as owner/repo, for example apple/swift."
        }
        return nil
    }

    private var canSave: Bool {
        !isSaving
            && !title.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            && !prompt.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            && blockingReason == nil
    }

    public var body: some View {
        VStack(spacing: 0) {
            header
            Divider().overlay(HelmSurface.line)

            ScrollView {
                VStack(alignment: .leading, spacing: 20) {
                    // Kept enabled for new routines on a remote so picking Monitor/Improve
                    // by mistake can be undone; an existing goal can't be converted there.
                    modeSection
                        .disabled(store.isConnectedAsRemoteNode && openedAsGoal)
                    Group {
                        if mode == .continuous { machineSection }
                        textSection
                        if isGoal { repositorySection }
                        agentSection
                        scheduleSection
                        if mode == .monitor {
                            Toggle("Allow live web search for public research", isOn: $webSearch)
                                .help("Only use public search terms. Queries leave this Mac.")
                        }
                        if mode == .improve || mode == .continuous {
                            deliverySection
                        }
                        if !isGoal {
                            machineSection
                        }
                    }
                    .disabled(isLockedOnRemote)
                }
                .padding(20)
                .frame(maxWidth: .infinity, alignment: .leading)
            }

            Rectangle().fill(HelmSurface.line).frame(height: 1)
            footer
        }
        .frame(width: 580, height: 660)
        .background(HelmSurface.canvas)
        .onAppear(perform: applySeed)
        .task(id: mode) {
            if mode == .continuous && !isLockedOnRemote && HelmArtifact.origin != nil {
                do { try await store.controlPlane.reloadMachines() }
                catch { saveError = error.localizedDescription }
            }
        }
        .onChange(of: mode) { _, newMode in
            if newMode == .continuous && (scheduleMode == .manual || scheduleMode == .webhook) {
                scheduleMode = .daily
            } else if newMode != .chat && scheduleMode == .webhook {
                scheduleMode = .manual
            }
        }
    }

    // MARK: Sections

    private var header: some View {
        HStack(spacing: 10) {
            VStack(alignment: .leading, spacing: 2) {
                Text(seed.existingRoutineID == nil ? "New Automation" : "Edit Automation")
                    .font(HelmType.display(textScale))
                    .foregroundStyle(HelmInk.primary)
                Text(headerSubtitle)
                    .font(HelmType.meta(textScale))
                    .foregroundStyle(HelmInk.secondary)
            }
            Spacer(minLength: 8)
            Button {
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
        }
        .padding(.horizontal, 20)
        .padding(.vertical, 14)
    }

    private var headerSubtitle: String {
        let when: String
        switch resolvedTriggerKind {
        case .webhook: when = "Runs when its webhook URL is called"
        case .manual: when = "Runs when you press Run"
        case .schedule: when = resolvedSchedule.humanDisplayString
        }
        return isGoal ? "\(RoutineModeCopy.title(mode)) goal · \(when)" : when
    }

    private var modeSection: some View {
        VStack(alignment: .leading, spacing: 8) {
            sectionLabel("Kind")
            Picker("Kind", selection: $mode) {
                ForEach(RoutineMode.allCases, id: \.self) { mode in
                    Text(RoutineModeCopy.title(mode)).tag(mode)
                }
            }
            .pickerStyle(.segmented)
            .labelsHidden()
            .frame(maxWidth: 430)
            Text(RoutineModeCopy.explanation(mode))
                .font(HelmType.meta(textScale))
                .foregroundStyle(HelmInk.secondary)
                .fixedSize(horizontal: false, vertical: true)
        }
    }

    private var textSection: some View {
        VStack(alignment: .leading, spacing: 12) {
            VStack(alignment: .leading, spacing: 6) {
                sectionLabel("Title")
                TextField(isGoal ? "e.g. Keep main green" : "e.g. Morning repo brief", text: $title)
                    .textFieldStyle(.roundedBorder)
                    .font(HelmType.body(textScale))
            }
            VStack(alignment: .leading, spacing: 6) {
                sectionLabel(isGoal ? "Goal" : "Prompt")
                TextEditor(text: $prompt)
                    .font(HelmType.body(textScale))
                    .scrollContentBackground(.hidden)
                    .padding(8)
                    .frame(minHeight: 84, maxHeight: 160)
                    .background(HelmSurface.well, in: RoundedRectangle(cornerRadius: HelmRadius.control, style: .continuous))
                    .overlay(alignment: .topLeading) {
                        if prompt.isEmpty {
                            Text(isGoal
                                 ? "Describe the outcome and how to tell it’s done, e.g. “All checks on main pass.”"
                                 : "What should run each time?")
                                .font(HelmType.body(textScale))
                                .foregroundStyle(HelmInk.muted)
                                .padding(.horizontal, 13)
                                .padding(.vertical, 8)
                                .allowsHitTesting(false)
                        }
                    }
                    .overlay(RoundedRectangle(cornerRadius: HelmRadius.control, style: .continuous).strokeBorder(HelmSurface.line, lineWidth: 1))
                    .accessibilityLabel(isGoal ? "Goal" : "Prompt")
            }
        }
    }

    @ViewBuilder
    private var agentSection: some View {
        VStack(alignment: .leading, spacing: 6) {
            sectionLabel(isGoal ? "Codex agent" : "Agents")
            if isGoal {
                if codexAgents.isEmpty {
                    Text("Goals need a Codex agent set to Automatic machine selection. Add one from the crew panel.")
                        .font(HelmType.meta(textScale))
                        .foregroundStyle(HelmSemantic.attention)
                        .fixedSize(horizontal: false, vertical: true)
                } else {
                    Picker("Codex agent", selection: Binding(get: { resolvedCodexAgentID }, set: { codexAgentID = $0 })) {
                        ForEach(codexAgents) { agent in
                            Text(agent.name).tag(Optional(agent.id))
                        }
                    }
                    .labelsHidden()
                    .fixedSize()
                    Text(mode == .continuous ? "Plans and reviews on this Mac." : "Runs on this Mac.")
                        .font(HelmType.meta(textScale))
                        .foregroundStyle(HelmInk.muted)
                }
            } else if agents.isEmpty {
                Text("No agents in this project yet. The coordinator will route the prompt.")
                    .font(HelmType.meta(textScale))
                    .foregroundStyle(HelmInk.secondary)
            } else {
                ForEach(agents) { agent in
                    Toggle(isOn: Binding(
                        get: { selectedAgentIDs.contains(agent.id) },
                        set: { on in
                            if on { selectedAgentIDs.insert(agent.id) } else { selectedAgentIDs.remove(agent.id) }
                        }
                    )) {
                        HStack(spacing: 8) {
                            AgentCharacterCanvas(seed: agent.characterSeed, state: agent.activityState, size: 20, showStageBacking: false, interactive: false)
                            Text(agent.name)
                                .font(HelmType.label(textScale, weight: .medium))
                                .foregroundStyle(HelmInk.primary)
                            Text(agent.role.displayName)
                                .font(HelmType.meta(textScale))
                                .foregroundStyle(HelmInk.secondary)
                        }
                    }
                    .toggleStyle(.checkbox)
                }
                Text("Leave all unchecked to let the coordinator choose.")
                    .font(HelmType.meta(textScale))
                    .foregroundStyle(HelmInk.muted)
            }
        }
    }

    private var scheduleSection: some View {
        VStack(alignment: .leading, spacing: 8) {
            sectionLabel("When")
            Picker("When", selection: $scheduleMode) {
                ForEach(availableScheduleModes) { mode in
                    Text(mode.rawValue).tag(mode)
                }
            }
            .pickerStyle(.segmented)
            .labelsHidden()

            switch scheduleMode {
            case .daily:
                timePickers
            case .weekly:
                HStack(spacing: 10) {
                    Picker("Weekday", selection: $weekday) {
                        ForEach(1...7, id: \.self) { day in
                            Text(RoutineScheduleKind.weekdayName(day)).tag(day)
                        }
                    }
                    .labelsHidden()
                    .frame(width: 150)
                    timePickers
                }
            case .interval:
                Stepper("Every \(intervalHours) hour\(intervalHours == 1 ? "" : "s")", value: $intervalHours, in: 1...168)
                    .font(HelmType.label(textScale, weight: .medium))
            case .webhook:
                Text("Creates a private Tailscale webhook URL with a bearer token, so GitHub, Shortcuts, Telegram or curl can run it.")
                    .font(HelmType.meta(textScale))
                    .foregroundStyle(HelmInk.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            case .manual:
                Text("Runs only when you press Run.")
                    .font(HelmType.meta(textScale))
                    .foregroundStyle(HelmInk.secondary)
            }

            if resolvedTriggerKind == .schedule, let next = resolvedSchedule.nextFireDate(after: Date()) {
                Text("Next run \(next.formatted(date: .abbreviated, time: .shortened))")
                    .font(HelmType.meta(textScale))
                    .foregroundStyle(HelmInk.secondary)
            }
        }
    }

    private var repositorySection: some View {
        VStack(alignment: .leading, spacing: 6) {
            sectionLabel("GitHub repository")
            TextField("owner/repo (optional)", text: $githubRepo)
                .textFieldStyle(.roundedBorder)
                .font(HelmType.code(textScale))
                .frame(maxWidth: 320)
                .accessibilityLabel("GitHub repository")
            Text(isRepoValid
                 ? "Enter a repository to include GitHub Actions runs and open issues."
                 : "Use owner/repo, for example apple/swift.")
                .font(HelmType.meta(textScale))
                .foregroundStyle(isRepoValid ? HelmInk.muted : HelmSemantic.critical)
                .fixedSize(horizontal: false, vertical: true)
        }
    }

    private var deliverySection: some View {
        VStack(alignment: .leading, spacing: 6) {
            sectionLabel("After each change")
            Picker("After each change", selection: $deliveryCheck) {
                Text(mode == .continuous ? "Choose a test suite" : "Read-only review and Git check").tag(DeliveryCheck?.none)
                ForEach(DeliveryCheck.allCases, id: \.self) { suite in
                    Text("Also run \(suite.rawValue)").tag(Optional(suite))
                }
            }
            .labelsHidden()
            .fixedSize()
            Text(mode == .continuous ? "Runs trusted tests on this Mac. Changes stay on a separate branch." : deliveryCheck == nil
                 ? "Works in this project’s folder. Use a clean Git checkout. Nothing is merged automatically."
                 : "Only for trusted repositories. Tests run on this Mac with your account’s permissions.")
                .font(HelmType.meta(textScale))
                .foregroundStyle(deliveryCheck == nil ? HelmInk.muted : HelmSemantic.attention)
                .fixedSize(horizontal: false, vertical: true)
        }
    }

    private var machineSection: some View {
        VStack(alignment: .leading, spacing: 6) {
            let remoteWriter = mode == .continuous
            let automatic = remoteWriter && editBase?.chatAction == .build
            let choices = store.machines.filter {
                !remoteWriter || (editBase?.chatAction != .local && (automatic ? $0.supportsSubscriptionPatches : $0.supportsGoalPatches))
            }
            sectionLabel(remoteWriter ? "Writer" : "Machine")
            Picker(remoteWriter ? "Writer" : "Machine", selection: $selectedMachineID) {
                Text(automatic ? "Auto · paired Macs" : remoteWriter ? "This Mac" : "Automatic").tag(Optional<UUID>.none)
                if let id = selectedMachineID, !choices.contains(where: { $0.id == id }) {
                    Text("Unavailable machine").tag(Optional(id))
                }
                ForEach(choices) { machine in
                    Text(remoteWriter ? machine.name + (machine.status == .online ? "" : " · Offline")
                         : "\(machine.name) (\(machine.osName))").tag(Optional(machine.id))
                }
            }
            .labelsHidden()
            .fixedSize()
            if remoteWriter {
                Text(automatic && selectedMachineID == nil ? "Under memory pressure a paired Mac can write. This Mac verifies." :
                     selectedMachineID == nil ? "The writer and reviewer run on this Mac." :
                    "The writer receives the committed files. This Mac tests and reviews the returned patch.")
                    .font(HelmType.meta(textScale)).foregroundStyle(HelmInk.secondary)
            }
        }
    }

    private var footer: some View {
        HStack(spacing: 8) {
            if let message = blockingReason ?? saveError {
                Text(message)
                    .font(HelmType.meta(textScale))
                    .foregroundStyle(saveError != nil && blockingReason == nil ? HelmSemantic.critical : HelmSemantic.attention)
                    .fixedSize(horizontal: false, vertical: true)
                    .frame(maxWidth: .infinity, alignment: .leading)
            } else {
                Spacer(minLength: 8)
            }
            Button("Cancel") { dismiss() }
                .buttonStyle(HelmSecondaryButtonStyle())
                .keyboardShortcut(.cancelAction)
            Button {
                save()
            } label: {
                Text(isSaving ? "Saving…" : (seed.existingRoutineID == nil ? "Create" : "Save"))
            }
            .buttonStyle(HelmPrimaryButtonStyle())
            .disabled(!canSave)
            .keyboardShortcut(.defaultAction)
        }
        .padding(.horizontal, 20)
        .padding(.vertical, 12)
        .background(HelmSurface.canvas)
    }

    private func sectionLabel(_ text: String) -> some View {
        Text(text)
            .font(HelmType.label(textScale, weight: .semibold))
            .foregroundStyle(HelmInk.primary)
    }

    private var timePickers: some View {
        HStack(spacing: 8) {
            Picker("Hour", selection: $hour) {
                ForEach(0..<24, id: \.self) { h in
                    Text(String(format: "%d", h)).tag(h)
                }
            }
            .labelsHidden()
            .frame(width: 76)
            Text(":")
                .foregroundStyle(HelmInk.secondary)
            Picker("Minute", selection: $minute) {
                ForEach(Array(stride(from: 0, to: 60, by: 5)), id: \.self) { m in
                    Text(String(format: "%02d", m)).tag(m)
                }
            }
            .labelsHidden()
            .frame(width: 76)
            Text(RoutineScheduleKind.formatTime(hour: hour, minute: minute))
                .font(HelmType.meta(textScale, weight: .medium))
                .foregroundStyle(HelmInk.secondary)
        }
    }

    // MARK: Load and save

    private func applySeed() {
        // When editing, prefer the persisted routine values over the seed snapshot.
        let existing = seed.existingRoutineID.flatMap { existingID in
            (store.routinesByProject[projectID] ?? store.controlPlane.routinesByProject[projectID] ?? []).first(where: { $0.id == existingID })
        }
        let source = existing.map(RoutineEditorSeed.init(routine:)) ?? seed
        title = source.title
        prompt = source.prompt
        mode = source.mode
        editBase = existing
        selectedAgentIDs = Set(source.targetAgentIDs)
        codexAgentID = source.targetAgentIDs.first
        selectedMachineID = source.targetMachineID
        githubRepo = source.githubRepo ?? ""
        deliveryCheck = source.deliveryCheck
        webSearch = source.webSearch
        if source.triggerKind == .webhook {
            scheduleMode = .webhook
        } else {
            switch source.schedule {
            case .daily(let h, let m): scheduleMode = .daily; hour = h; minute = m
            case .intervalHours(let n): scheduleMode = .interval; intervalHours = n
            case .weekly(let wd, let h, let m): scheduleMode = .weekly; weekday = wd; hour = h; minute = m
            case .manual: scheduleMode = .manual
            }
        }
    }

    private func save() {
        let trimmedTitle = title.trimmingCharacters(in: .whitespacesAndNewlines)
        let trimmedPrompt = prompt.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmedTitle.isEmpty, !trimmedPrompt.isEmpty else {
            saveError = "Title and prompt are required."
            return
        }
        guard blockingReason == nil else { return }
        // Only continuous goals can select an isolated remote writer.
        let agentIDs = isGoal
            ? (resolvedCodexAgentID.map { [$0] } ?? [])
            : agents.map(\.id).filter { selectedAgentIDs.contains($0) }
        let machineID = !isGoal || mode == .continuous ? selectedMachineID : nil
        let repo = isGoal && !trimmedRepo.isEmpty ? trimmedRepo : nil
        let check = mode == .improve || mode == .continuous ? deliveryCheck : nil
        let schedule = resolvedSchedule
        let trigger = resolvedTriggerKind
        let routineMode = mode
        isSaving = true
        saveError = nil
        Task {
            do {
                if seed.existingRoutineID != nil {
                    guard var existing = editBase else {
                        throw ControlPlaneError.invalidInput("This automation is no longer available. Reopen the list.")
                    }
                    existing.title = trimmedTitle
                    existing.prompt = trimmedPrompt
                    existing.targetAgentIDs = agentIDs
                    existing.targetMachineID = machineID
                    existing.schedule = schedule
                    existing.triggerKind = trigger
                    if trigger == .webhook && (existing.webhookToken?.isEmpty ?? true) {
                        existing.webhookToken = UUID().uuidString.replacingOccurrences(of: "-", with: "")
                    }
                    existing.isBot = trigger == .webhook
                    if trigger != .webhook { existing.webhookToken = nil }
                    existing.mode = routineMode
                    existing.githubRepo = repo
                    existing.deliveryCheck = check
                    existing.webSearch = routineMode == .monitor && webSearch ? true : nil
                    _ = try await store.updateRoutine(existing)
                } else {
                    var routine = ProjectRoutine(
                        projectID: projectID,
                        title: trimmedTitle,
                        prompt: trimmedPrompt,
                        targetAgentIDs: agentIDs,
                        targetMachineID: machineID,
                        schedule: schedule,
                        triggerKind: trigger,
                        isBot: trigger == .webhook,
                        isEnabled: true
                    )
                    routine.mode = routineMode
                    routine.githubRepo = repo
                    routine.deliveryCheck = check
                    routine.webSearch = routineMode == .monitor && webSearch ? true : nil
                    _ = try await store.createRoutine(routine)
                }
                isSaving = false
                dismiss()
            } catch {
                saveError = error.localizedDescription
                isSaving = false
            }
        }
    }
}
