import AppKit
import HelmCore
import SwiftUI

/// First-class full-width Routines canvas: schedules, Run Now, receipts, recent runs.
public struct RoutinesCanvasView: View {
    @Bindable var store: HelmWorkspaceStore
    let project: Project

    @Environment(\.helmTextScale) private var textScale

    @State private var editorSeed: RoutineEditorSeed?
    @State private var expandedRoutineIDs: Set<UUID> = []
    @State private var runningRoutineIDs: Set<UUID> = []
    @State private var hoveredTrashRoutineID: UUID?
    @State private var routinePendingDelete: ProjectRoutine?
    @State private var actionError: String?

    public init(store: HelmWorkspaceStore, project: Project) {
        self.store = store
        self.project = project
    }

    private var routines: [ProjectRoutine] {
        store.routinesByProject[project.id] ?? store.controlPlane.routinesByProject[project.id] ?? []
    }

    public var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 16) {
                HStack(alignment: .top, spacing: 12) {
                    VStack(alignment: .leading, spacing: 4) {
                        Text("Automations")
                            .font(HelmType.display(textScale))
                            .foregroundStyle(HelmInk.primary)
                        Text("Run prompts automatically on a schedule (daily, hourly, weekly) or trigger bots externally over Tailscale webhooks for \(project.name).")
                            .font(HelmType.meta(textScale))
                            .foregroundStyle(HelmInk.secondary)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                    Spacer(minLength: 8)
                    Button {
                        editorSeed = RoutineEditorSeed(schedule: .daily(hour: 9, minute: 0))
                    } label: {
                        Label("New Automation", systemImage: "plus")
                    }
                    .buttonStyle(HelmPrimaryButtonStyle())
                }

                // 2-Column Responsive Starter Templates Grid (no horizontal clipping)
                VStack(alignment: .leading, spacing: 10) {
                    Text("Starter Templates")
                        .font(HelmType.label(textScale, weight: .semibold))
                        .foregroundStyle(HelmInk.secondary)
                    LazyVGrid(
                        columns: [GridItem(.adaptive(minimum: 320, maximum: 460), spacing: 12)],
                        alignment: .leading,
                        spacing: 12
                    ) {
                        ForEach(BotTemplate.builtIn) { template in
                            Button {
                                editorSeed = RoutineEditorSeed(
                                    title: template.title,
                                    prompt: template.prompt,
                                    schedule: template.schedule,
                                    triggerKind: template.triggerKind
                                )
                            } label: {
                                VStack(alignment: .leading, spacing: 8) {
                                    HStack(alignment: .center, spacing: 8) {
                                        Image(systemName: template.icon)
                                            .font(HelmType.label(textScale, weight: .semibold))
                                            .foregroundStyle(HelmAccent.primary)
                                            .frame(width: 26, height: 26)
                                            .background(HelmAccent.primarySoft, in: RoundedRectangle(cornerRadius: 7, style: .continuous))

                                        Text(template.title)
                                            .font(HelmType.label(textScale, weight: .semibold))
                                            .foregroundStyle(HelmInk.primary)
                                            .fixedSize(horizontal: false, vertical: true)

                                        Spacer(minLength: 4)

                                        Text(template.triggerKind == .webhook ? "Webhook" : template.schedule.humanDisplayString)
                                            .font(HelmType.meta(textScale, weight: .medium))
                                            .foregroundStyle(HelmAccent.primary)
                                            .padding(.horizontal, 7)
                                            .padding(.vertical, 2)
                                            .background(HelmAccent.primarySoft, in: Capsule())
                                    }

                                    Text(template.subtitle)
                                        .font(HelmType.meta(textScale))
                                        .foregroundStyle(HelmInk.secondary)
                                        .multilineTextAlignment(.leading)
                                        .fixedSize(horizontal: false, vertical: true)

                                    HStack {
                                        Spacer()
                                        Label("Use template", systemImage: "arrow.right")
                                            .font(HelmType.meta(textScale, weight: .semibold))
                                            .foregroundStyle(HelmAccent.primary)
                                    }
                                }
                                .padding(14)
                                .frame(maxWidth: .infinity, minHeight: 112, alignment: .topLeading)
                                .background(HelmSurface.elevated, in: RoundedRectangle(cornerRadius: HelmRadius.panel, style: .continuous))
                                .overlay(RoundedRectangle(cornerRadius: HelmRadius.panel, style: .continuous).strokeBorder(HelmSurface.line, lineWidth: 1))
                            }
                            .buttonStyle(.plain)
                        }
                    }
                }

                if let actionError {
                    HStack(spacing: 6) {
                        Image(systemName: "exclamationmark.triangle.fill")
                            .foregroundStyle(HelmSemantic.critical)
                        Text(actionError)
                            .font(HelmType.meta(textScale))
                            .foregroundStyle(HelmSemantic.critical)
                            .lineLimit(2)
                        Spacer()
                        Button("Dismiss") { self.actionError = nil }
                            .buttonStyle(.plain)
                            .font(HelmType.meta(textScale, weight: .medium))
                            .foregroundStyle(HelmInk.secondary)
                    }
                    .padding(10)
                    .background(HelmSemantic.criticalSoft, in: RoundedRectangle(cornerRadius: HelmRadius.control, style: .continuous))
                }

                VStack(alignment: .leading, spacing: 10) {
                    Text("Active Automations (\(routines.count))")
                        .font(HelmType.label(textScale, weight: .semibold))
                        .foregroundStyle(HelmInk.secondary)

                    if routines.isEmpty {
                        VStack(alignment: .leading, spacing: 6) {
                            Text("No automations configured yet")
                                .font(HelmType.heading(textScale))
                                .foregroundStyle(HelmInk.primary)
                            Text("Pick any starter template above, click New Automation, or choose “Schedule this prompt as an Automation…” from any reply’s ⋯ menu in Team Chat.")
                                .font(HelmType.body(textScale))
                                .lineSpacing(HelmType.bodyLineSpacing)
                                .foregroundStyle(HelmInk.secondary)
                                .fixedSize(horizontal: false, vertical: true)
                        }
                        .padding(16)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .background(HelmSurface.well.opacity(0.65), in: RoundedRectangle(cornerRadius: HelmRadius.panel, style: .continuous))
                        .overlay(RoundedRectangle(cornerRadius: HelmRadius.panel, style: .continuous).strokeBorder(HelmSurface.line, lineWidth: 1))
                    } else {
                        ForEach(routines) { routine in
                            routineCard(routine)
                        }
                    }
                }
            }
            .frame(maxWidth: 860, alignment: .leading)
            .frame(maxWidth: .infinity)
            .padding(.horizontal, 28)
            .padding(.vertical, 24)
        }
        .task {
            await store.refreshRoutines(projectID: project.id)
        }
        .sheet(item: $editorSeed) { seed in
            RoutineEditorSheet(store: store, projectID: project.id, seed: seed)
                .environment(\.helmTextScale, textScale)
        }
        .alert("Delete Automation?", isPresented: Binding(
            get: { routinePendingDelete != nil },
            set: { if !$0 { routinePendingDelete = nil } }
        ), presenting: routinePendingDelete) { routine in
            Button("Cancel", role: .cancel) {}
            Button("Delete", role: .destructive) {
                Task {
                    do { try await store.deleteRoutine(id: routine.id, projectID: routine.projectID) }
                    catch { actionError = error.localizedDescription }
                }
            }
        } message: { routine in
            Text("“\(routine.title)” will be permanently deleted.")
        }
    }

    private func routineCard(_ routine: ProjectRoutine) -> some View {
        let isExpanded = expandedRoutineIDs.contains(routine.id)
        let isRunning = runningRoutineIDs.contains(routine.id)
        let targetAgents = routine.targetAgentIDs.compactMap { id in
            store.selectedProjectAgents.first(where: { $0.id == id })
        }
        let runs = store.routineRunsByRoutine[routine.id] ?? []

        return VStack(alignment: .leading, spacing: 10) {
            HStack(alignment: .top, spacing: 10) {
                VStack(alignment: .leading, spacing: 5) {
                    HStack(spacing: 8) {
                        Text(routine.title)
                            .font(HelmType.heading(textScale))
                            .foregroundStyle(HelmInk.primary)
                            .lineLimit(1)
                        Label(
                            routine.triggerKind == .webhook ? "Webhook Bot" : routine.schedule.humanDisplayString,
                            systemImage: routine.triggerKind == .webhook ? "bolt.horizontal.circle" : "calendar"
                        )
                        .font(HelmType.meta(textScale, weight: .medium))
                        .foregroundStyle(HelmAccent.primary)
                        if let mid = routine.targetMachineID,
                           let machine = store.machines.first(where: { $0.id == mid }) {
                            Label(machine.name, systemImage: "network")
                                .font(HelmType.meta(textScale))
                                .foregroundStyle(HelmInk.secondary)
                        }
                    }
                    if routine.triggerKind == .webhook && !store.isConnectedAsRemoteNode {
                        let hookURL = "\(store.activeHubDisplayURL)/api/v1/hooks/\(routine.id.uuidString)"
                        let curlCmd = "curl -X POST \(hookURL) -H \"Authorization: Bearer \(routine.webhookToken ?? "<token>")\" -H \"Content-Type: application/json\" -d '{\"message\":\"Run check\"}'"
                        HStack(spacing: 8) {
                            Text(hookURL)
                                .font(HelmType.code(textScale))
                                .foregroundStyle(HelmInk.muted)
                                .lineLimit(1)
                                .truncationMode(.middle)
                            Button {
                                NSPasteboard.general.clearContents()
                                NSPasteboard.general.setString(curlCmd, forType: .string)
                            } label: {
                                Label("Copy Webhook curl", systemImage: "doc.on.doc")
                                    .font(HelmType.meta(textScale, weight: .medium))
                            }
                            .buttonStyle(HelmSecondaryButtonStyle())
                        }
                    }
                    Text(routine.prompt)
                        .font(HelmType.meta(textScale))
                        .foregroundStyle(HelmInk.secondary)
                        .lineLimit(2)
                        .fixedSize(horizontal: false, vertical: true)
                }
                Spacer(minLength: 8)
                HelmRoutineSwitch(
                    label: routine.title,
                    isOn: Binding(
                        get: { routine.isEnabled },
                        set: { on in
                            var updated = routine
                            updated.isEnabled = on
                            Task {
                                do { _ = try await store.updateRoutine(updated) }
                                catch { actionError = error.localizedDescription }
                            }
                        }
                    )
                )
                .help(routine.isEnabled ? "Disable routine" : "Enable routine")
            }

            HStack(spacing: 8) {
                if targetAgents.isEmpty {
                    Text("Team Chat · coordinator")
                        .font(HelmType.meta(textScale))
                        .foregroundStyle(HelmInk.secondary)
                } else {
                    HStack(spacing: -4) {
                        ForEach(targetAgents) { agent in
                            AgentCharacterCanvas(seed: agent.characterSeed, state: agent.activityState, size: 20, showStageBacking: true, interactive: false)
                        }
                    }
                    Text(targetAgents.map(\.name).joined(separator: ", "))
                        .font(HelmType.meta(textScale))
                        .foregroundStyle(HelmInk.secondary)
                        .lineLimit(1)
                }
                Spacer(minLength: 8)
                Text(Self.routineMetadataText(routine))
                    .font(HelmType.meta(textScale))
                    .foregroundStyle(routine.lastRunStatus == "failed" ? HelmSemantic.critical : HelmInk.secondary)
                    .lineLimit(1)
            }

            if let summary = routine.lastRunSummary, !summary.isEmpty {
                Text(summary)
                    .font(HelmType.meta(textScale))
                    .foregroundStyle(HelmInk.secondary)
                    .lineLimit(3)
                    .fixedSize(horizontal: false, vertical: true)
            }

            HStack(spacing: 8) {
                Button {
                    runNow(routine)
                } label: {
                    if isRunning {
                        HStack(spacing: 5) {
                            ProgressView().controlSize(.mini)
                            Text("Running…")
                        }
                    } else {
                        Label("Run Now", systemImage: "play.fill")
                    }
                }
                .buttonStyle(HelmTintedButtonStyle())
                .disabled(isRunning)

                Button("Edit") {
                    editorSeed = RoutineEditorSeed(routine: routine)
                }
                .buttonStyle(.plain)
                .foregroundStyle(HelmAccent.primary)

                Button(isExpanded ? "Hide Runs" : "Recent Runs") {
                    if isExpanded {
                        expandedRoutineIDs.remove(routine.id)
                    } else {
                        expandedRoutineIDs.insert(routine.id)
                        Task { await store.refreshRoutineRuns(routineID: routine.id) }
                    }
                }
                .buttonStyle(.plain)
                .foregroundStyle(HelmAccent.primary)

                Spacer(minLength: 8)

                Button {
                    routinePendingDelete = routine
                } label: {
                    Image(systemName: "trash")
                        .foregroundStyle(hoveredTrashRoutineID == routine.id ? HelmSemantic.critical : HelmInk.muted)
                        .frame(width: 26, height: 26)
                }
                .buttonStyle(.plain)
                .onHover { hoveredTrashRoutineID = $0 ? routine.id : nil }
                .accessibilityLabel("Delete routine")
                .help("Delete routine")
            }

            if isExpanded {
                VStack(alignment: .leading, spacing: 8) {
                    if runs.isEmpty {
                        Text("No runs recorded yet. Press Run Now to create the first receipt.")
                            .font(HelmType.meta(textScale))
                            .foregroundStyle(HelmInk.secondary)
                    } else {
                        ForEach(runs.prefix(5)) { run in
                            VStack(alignment: .leading, spacing: 3) {
                                HStack(spacing: 6) {
                                    Image(systemName: run.status == "completed" ? "checkmark.circle.fill" : (run.status == "failed" ? "exclamationmark.circle.fill" : "clock.fill"))
                                        .font(HelmType.meta(textScale))
                                        .foregroundStyle(run.status == "completed" ? HelmSemantic.steady : (run.status == "failed" ? HelmSemantic.critical : HelmSemantic.attention))
                                    Text(run.status.capitalized)
                                        .font(HelmType.label(textScale, weight: .semibold))
                                        .foregroundStyle(HelmInk.primary)
                                    Text(run.startedAt.formatted(date: .abbreviated, time: .shortened))
                                        .font(HelmType.meta(textScale))
                                        .foregroundStyle(HelmInk.secondary)
                                    Spacer(minLength: 8)
                                    if let receipt = run.receiptRelativePath {
                                        Button {
                                            let url = project.workspaceRoot.appendingPathComponent(receipt)
                                            NSWorkspace.shared.activateFileViewerSelecting([url])
                                        } label: {
                                            Label(receipt, systemImage: "doc.text")
                                                .font(HelmType.code(textScale))
                                        }
                                        .buttonStyle(.plain)
                                        .foregroundStyle(HelmAccent.primary)
                                    }
                                }
                                if !run.summary.isEmpty {
                                    Text(run.summary)
                                        .font(HelmType.meta(textScale))
                                        .foregroundStyle(HelmInk.secondary)
                                        .lineLimit(3)
                                        .fixedSize(horizontal: false, vertical: true)
                                }
                            }
                            .padding(9)
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .background(HelmSurface.well, in: RoundedRectangle(cornerRadius: HelmRadius.control, style: .continuous))
                            .overlay(RoundedRectangle(cornerRadius: HelmRadius.control, style: .continuous).strokeBorder(HelmSurface.line, lineWidth: 1))
                        }
                    }
                }
                .padding(.leading, 18)
            }
        }
        .padding(14)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(HelmSurface.elevated, in: RoundedRectangle(cornerRadius: HelmRadius.panel, style: .continuous))
        .overlay(RoundedRectangle(cornerRadius: HelmRadius.panel, style: .continuous).strokeBorder(HelmSurface.line, lineWidth: 1))
    }

    /// Structured schedule metadata, e.g. "Last run: Nov 26, 10:30 PM · Next: Nov 27, 9:00 AM"
    /// (or "Never run · Next: Dec 1, 8:30 AM" before the first run).
    static func routineMetadataText(_ routine: ProjectRoutine) -> String {
        let format = Date.FormatStyle.dateTime.month(.abbreviated).day().hour().minute()
        let lastPart = routine.lastRunAt.map { "Last run: \($0.formatted(format))" } ?? "Never run"
        let nextPart = (routine.isEnabled ? routine.nextRunAt : nil)
            .map { "Next: \($0.formatted(format))" }
        return [lastPart, nextPart].compactMap { $0 }.joined(separator: " · ")
    }

    private func runNow(_ routine: ProjectRoutine) {
        runningRoutineIDs.insert(routine.id)
        actionError = nil
        Task {
            do {
                _ = try await store.runRoutineNow(routineID: routine.id)
            } catch {
                actionError = error.localizedDescription
            }
            runningRoutineIDs.remove(routine.id)
            await store.refreshRoutineRuns(routineID: routine.id)
        }
    }
}

private struct HelmRoutineSwitch: View {
    let label: String
    @Binding var isOn: Bool

    var body: some View {
        Button {
            withAnimation(HelmMotion.micro) {
                isOn.toggle()
            }
        } label: {
            ZStack(alignment: isOn ? .trailing : .leading) {
                Capsule()
                    .fill(isOn ? HelmAccent.primary : HelmSurface.lineStrong)
                    .frame(width: 40, height: 22)
                Circle()
                    .fill(Color.white)
                    .shadow(color: Color.black.opacity(0.22), radius: 1.5, x: 0, y: 1)
                    .frame(width: 18, height: 18)
                    .padding(2)
            }
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel(label)
        .accessibilityAddTraits(.isToggle)
        .accessibilityValue(isOn ? "On" : "Off")
    }
}
