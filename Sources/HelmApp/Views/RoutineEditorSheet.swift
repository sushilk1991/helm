import HelmCore
import SwiftUI

/// Seed describing how the routine editor opens (new, edit, or Save-as-Routine prefill).
public struct RoutineEditorSeed: Identifiable, Sendable {
    public let id = UUID()
    public var existingRoutineID: UUID?
    public var title: String
    public var prompt: String
    public var targetAgentIDs: [UUID]
    public var targetMachineID: UUID?
    public var schedule: RoutineScheduleKind
    public var triggerKind: RoutineTriggerKind

    public init(
        existingRoutineID: UUID? = nil,
        title: String = "",
        prompt: String = "",
        targetAgentIDs: [UUID] = [],
        targetMachineID: UUID? = nil,
        schedule: RoutineScheduleKind = .daily(hour: 9, minute: 0),
        triggerKind: RoutineTriggerKind? = nil
    ) {
        self.existingRoutineID = existingRoutineID
        self.title = title
        self.prompt = prompt
        self.targetAgentIDs = targetAgentIDs
        self.targetMachineID = targetMachineID
        self.schedule = schedule
        self.triggerKind = triggerKind ?? (schedule == .manual ? .manual : .schedule)
    }

    public init(routine: ProjectRoutine) {
        self.existingRoutineID = routine.id
        self.title = routine.title
        self.prompt = routine.prompt
        self.targetAgentIDs = routine.targetAgentIDs
        self.targetMachineID = routine.targetMachineID
        self.schedule = routine.schedule
        self.triggerKind = routine.triggerKind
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
        case webhook = "Webhook / Bot"
        case manual = "Manual"
        var id: String { rawValue }
    }

    @State private var title: String = ""
    @State private var prompt: String = ""
    @State private var selectedAgentIDs: Set<UUID> = []
    @State private var selectedMachineID: UUID? = nil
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

    public var body: some View {
        VStack(spacing: 0) {
            HStack(spacing: 10) {
                Image(systemName: "clock.arrow.circlepath")
                    .font(HelmType.label(textScale, weight: .semibold))
                    .foregroundStyle(HelmAccent.primary)
                    .frame(width: 30, height: 30)
                    .background(HelmAccent.primarySoft, in: RoundedRectangle(cornerRadius: 8, style: .continuous))
                VStack(alignment: .leading, spacing: 1) {
                    Text(seed.existingRoutineID == nil ? "New Automation" : "Edit Automation")
                        .font(HelmType.display(textScale))
                        .foregroundStyle(HelmInk.primary)
                    Text(scheduleMode == .webhook ? "Runs whenever its Tailscale webhook URL is called" : resolvedSchedule.humanDisplayString)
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

            Divider().overlay(HelmSurface.line)

            ScrollView {
                VStack(alignment: .leading, spacing: 16) {
                    VStack(alignment: .leading, spacing: 6) {
                        Text("Title")
                            .font(HelmType.label(textScale, weight: .semibold))
                            .foregroundStyle(HelmInk.primary)
                        TextField("e.g. Daily Growth & Star Audit", text: $title)
                            .textFieldStyle(.roundedBorder)
                            .font(HelmType.body(textScale))
                    }

                    VStack(alignment: .leading, spacing: 6) {
                        Text("Prompt")
                            .font(HelmType.label(textScale, weight: .semibold))
                            .foregroundStyle(HelmInk.primary)
                        TextEditor(text: $prompt)
                            .font(HelmType.body(textScale))
                            .scrollContentBackground(.hidden)
                            .padding(8)
                            .frame(minHeight: 110, maxHeight: 180)
                            .background(HelmSurface.well, in: RoundedRectangle(cornerRadius: HelmRadius.control, style: .continuous))
                            .overlay(RoundedRectangle(cornerRadius: HelmRadius.control, style: .continuous).strokeBorder(HelmSurface.line, lineWidth: 1))
                        Text("Sent to Team Chat on schedule. Tagged agents below answer directly; leave empty for coordinator routing.")
                            .font(HelmType.meta(textScale))
                            .foregroundStyle(HelmInk.muted)
                    }

                    VStack(alignment: .leading, spacing: 6) {
                        Text("Agents")
                            .font(HelmType.label(textScale, weight: .semibold))
                            .foregroundStyle(HelmInk.primary)
                        if agents.isEmpty {
                            Text("No agents in this project yet.")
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
                        }
                    }

                    VStack(alignment: .leading, spacing: 8) {
                        Text("Schedule")
                            .font(HelmType.label(textScale, weight: .semibold))
                            .foregroundStyle(HelmInk.primary)
                        Picker("Schedule", selection: $scheduleMode) {
                            ForEach(ScheduleMode.allCases) { mode in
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
                                .background(HelmSurface.elevated, in: RoundedRectangle(cornerRadius: HelmRadius.control, style: .continuous))
                                .overlay(RoundedRectangle(cornerRadius: HelmRadius.control, style: .continuous).strokeBorder(HelmSurface.lineStrong, lineWidth: 1))
                                timePickers
                            }
                        case .interval:
                            Stepper("Every \(intervalHours) hour\(intervalHours == 1 ? "" : "s")", value: $intervalHours, in: 1...168)
                                .font(HelmType.label(textScale, weight: .medium))
                        case .webhook:
                            Text("Generates a private Tailscale/local HTTP webhook endpoint with a bearer token so GitHub, Shortcuts, Telegram, or curl can fire this bot anytime.")
                                .font(HelmType.meta(textScale))
                                .foregroundStyle(HelmInk.secondary)
                                .fixedSize(horizontal: false, vertical: true)
                        case .manual:
                            Text("Runs only when you press Run Now.")
                                .font(HelmType.meta(textScale))
                                .foregroundStyle(HelmInk.secondary)
                        }

                        if resolvedTriggerKind == .schedule, let next = resolvedSchedule.nextFireDate(after: Date()) {
                            Text("Next run: \(next.formatted(date: .abbreviated, time: .shortened))")
                                .font(HelmType.meta(textScale))
                                .foregroundStyle(HelmInk.secondary)
                        }
                    }

                    VStack(alignment: .leading, spacing: 6) {
                        Text("Target Machine")
                            .font(HelmType.label(textScale, weight: .semibold))
                            .foregroundStyle(HelmInk.primary)
                        Picker("Target Machine", selection: $selectedMachineID) {
                            Text("Auto (Orchestrator decides)").tag(Optional<UUID>.none)
                            ForEach(store.machines) { machine in
                                Text("\(machine.name) (\(machine.osName))").tag(Optional(machine.id))
                            }
                        }
                        .labelsHidden()
                    }

                    if let saveError {
                        Text(saveError)
                            .font(HelmType.meta(textScale))
                            .foregroundStyle(HelmSemantic.critical)
                    }
                }
                .padding(20)
                .frame(maxWidth: .infinity, alignment: .leading)
            }

            Rectangle().fill(HelmSurface.line).frame(height: 1)
            HStack(spacing: 8) {
                Button("Cancel") { dismiss() }
                    .buttonStyle(HelmSecondaryButtonStyle())
                    .keyboardShortcut(.cancelAction)
                Spacer(minLength: 8)
                Button {
                    save()
                } label: {
                    Text(isSaving ? "Saving…" : (seed.existingRoutineID == nil ? "Create Routine" : "Save Routine"))
                }
                .buttonStyle(HelmPrimaryButtonStyle())
                .disabled(isSaving || title.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty || prompt.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                .keyboardShortcut(.defaultAction)
            }
            .padding(.horizontal, 20)
            .padding(.vertical, 12)
            .background(HelmSurface.canvas)
        }
        .frame(width: 560, height: 620)
        .background(HelmSurface.canvas)
        .onAppear(perform: applySeed)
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

    private func applySeed() {
        title = seed.title
        prompt = seed.prompt
        selectedAgentIDs = Set(seed.targetAgentIDs)
        selectedMachineID = seed.targetMachineID
        if seed.triggerKind == .webhook {
            scheduleMode = .webhook
        } else {
            switch seed.schedule {
            case .daily(let h, let m):
                scheduleMode = .daily; hour = h; minute = m
            case .intervalHours(let n):
                scheduleMode = .interval; intervalHours = n
            case .weekly(let wd, let h, let m):
                scheduleMode = .weekly; weekday = wd; hour = h; minute = m
            case .manual:
                scheduleMode = .manual
            }
        }
        // When editing, prefer the persisted routine values.
        if let existingID = seed.existingRoutineID,
           let existing = (store.routinesByProject[projectID] ?? store.controlPlane.routinesByProject[projectID] ?? []).first(where: { $0.id == existingID }) {
            title = existing.title
            prompt = existing.prompt
            selectedAgentIDs = Set(existing.targetAgentIDs)
            selectedMachineID = existing.targetMachineID
            if existing.triggerKind == .webhook {
                scheduleMode = .webhook
            } else {
                switch existing.schedule {
                case .daily(let h, let m): scheduleMode = .daily; hour = h; minute = m
                case .intervalHours(let n): scheduleMode = .interval; intervalHours = n
                case .weekly(let wd, let h, let m): scheduleMode = .weekly; weekday = wd; hour = h; minute = m
                case .manual: scheduleMode = .manual
                }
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
        isSaving = true
        saveError = nil
        Task {
            do {
                if let existingID = seed.existingRoutineID,
                   var existing = (store.routinesByProject[projectID] ?? store.controlPlane.routinesByProject[projectID] ?? []).first(where: { $0.id == existingID }) {
                    existing.title = trimmedTitle
                    existing.prompt = trimmedPrompt
                    existing.targetAgentIDs = agents.map(\.id).filter { selectedAgentIDs.contains($0) }
                    existing.targetMachineID = selectedMachineID
                    existing.schedule = resolvedSchedule
                    existing.triggerKind = resolvedTriggerKind
                    if resolvedTriggerKind == .webhook && (existing.webhookToken?.isEmpty ?? true) {
                        existing.webhookToken = UUID().uuidString.replacingOccurrences(of: "-", with: "")
                    }
                    existing.isBot = resolvedTriggerKind == .webhook || existing.isBot
                    _ = try await store.updateRoutine(existing)
                } else {
                    let routine = ProjectRoutine(
                        projectID: projectID,
                        title: trimmedTitle,
                        prompt: trimmedPrompt,
                        targetAgentIDs: agents.map(\.id).filter { selectedAgentIDs.contains($0) },
                        targetMachineID: selectedMachineID,
                        schedule: resolvedSchedule,
                        triggerKind: resolvedTriggerKind,
                        isBot: resolvedTriggerKind == .webhook,
                        isEnabled: true
                    )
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
