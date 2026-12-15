import AppKit
import HelmCore
import SwiftUI

/// Summarizes a Monitor's existing run history so repeated identical observations are not
/// presented as a fresh finding, while failures stay distinct from the finding they interrupted.
struct MonitorHistory: Equatable, Sendable {
    enum Kind: Equatable, Sendable {
        case finding
        case failure
        case running
        case none
    }

    struct Observation: Equatable, Sendable {
        let startedAt: Date
        let status: String
        let summary: String
        let receiptRelativePath: String?
    }

    let kind: Kind
    let latestStatus: String?
    /// When the latest check ran (not when the current finding first appeared).
    let checkedAt: Date?
    let summary: String?
    /// The oldest run in the current consecutive matching observation chain.
    let findingSince: Date?
    let isUnchanged: Bool
    /// The chain reached the oldest loaded run and the history limit may hide earlier matches.
    let isLowerBound: Bool
    /// The most recent earlier completed result with a different summary, when known.
    let priorChange: Observation?
    /// The latest successful observation, including while a newer check is running or failed.
    let lastFinding: Observation?

    static func resolve(
        routine: ProjectRoutine,
        runs: [RoutineRunRecord],
        historyLimit: Int = 20
    ) -> MonitorHistory {
        let limit = max(1, historyLimit)
        let ordered = runs.enumerated().sorted { lhs, rhs in
            if lhs.element.startedAt != rhs.element.startedAt {
                return lhs.element.startedAt > rhs.element.startedAt
            }
            return lhs.offset < rhs.offset
        }.map { $0.element }

        let routineStatus = routine.lastRunStatus?.trimmingCharacters(in: .whitespacesAndNewlines)
        let routineLastAt = routine.lastRunAt
        let routineSummary = routine.lastRunSummary ?? ""
        let latestRun = ordered.first
        let completedLastFinding = ordered.first {
            $0.status.lowercased() == "completed" && !$0.summary.isEmpty
        }.map(Self.observation)

        // The cache can lag the routine after a new claim or finish. Never date an older
        // cached observation as the latest check; fall back to the routine's latest metadata.
        var useRoutineLatest = latestRun == nil
        if let latestRun, let routineLastAt {
            if routineLastAt > latestRun.startedAt {
                useRoutineLatest = true
            } else if routineLastAt == latestRun.startedAt,
                      latestRun.status.lowercased() == "running",
                      let routineStatus, !routineStatus.isEmpty,
                      routineStatus.lowercased() != "running" {
                useRoutineLatest = true
            }
        }

        if useRoutineLatest {
            let status = routineStatus
            let kind = Self.kind(for: status)
            let summary: String? = routineSummary.isEmpty ? nil : routineSummary
            var priorChange: Observation?
            var lastFinding = completedLastFinding
            if kind == .finding {
                priorChange = ordered.first {
                    $0.status.lowercased() == "completed"
                        && !$0.summary.isEmpty
                        && $0.summary != routineSummary
                }.map(Self.observation)
                if let checkedAt = routineLastAt, let summary {
                    lastFinding = Observation(
                        startedAt: checkedAt,
                        status: "completed",
                        summary: summary,
                        receiptRelativePath: nil
                    )
                }
            }
            return MonitorHistory(
                kind: kind,
                latestStatus: status,
                checkedAt: routineLastAt,
                summary: summary,
                findingSince: nil,
                isUnchanged: false,
                isLowerBound: false,
                priorChange: priorChange,
                lastFinding: lastFinding
            )
        }

        let latest = latestRun!
        let status = latest.status
        let kind = Self.kind(for: status)
        let rawSummary = latest.summary.isEmpty
            ? (routineLastAt == latest.startedAt ? routineSummary : latest.summary)
            : latest.summary
        let summary: String? = rawSummary.isEmpty ? nil : rawSummary
        var findingSince: Date?
        var isUnchanged = false
        var isLowerBound = false
        var priorChange: Observation?
        var lastFinding = completedLastFinding

        if kind == .finding {
            if let summary {
                var lastMatchIndex = 0
                // A failure or a different finding ends the consecutive matching chain.
                if latest.summary == summary {
                    var index = 1
                    while index < ordered.count {
                        let run = ordered[index]
                        guard run.status.lowercased() == "completed", run.summary == summary else { break }
                        lastMatchIndex = index
                        index += 1
                    }
                }
                findingSince = ordered[lastMatchIndex].startedAt
                isUnchanged = lastMatchIndex > 0
                isLowerBound = isUnchanged
                    && lastMatchIndex == ordered.count - 1
                    && ordered.count >= limit
                if lastMatchIndex + 1 < ordered.count {
                    priorChange = ordered[(lastMatchIndex + 1)...].first {
                        $0.status.lowercased() == "completed"
                            && !$0.summary.isEmpty
                            && $0.summary != summary
                    }.map(Self.observation)
                }
                lastFinding = Observation(
                    startedAt: latest.startedAt,
                    status: latest.status,
                    summary: summary,
                    receiptRelativePath: latest.receiptRelativePath
                )
            } else {
                lastFinding = nil
            }
        }

        return MonitorHistory(
            kind: kind,
            latestStatus: status,
            checkedAt: latest.startedAt,
            summary: summary,
            findingSince: findingSince,
            isUnchanged: isUnchanged,
            isLowerBound: isLowerBound,
            priorChange: priorChange,
            lastFinding: lastFinding
        )
    }

    private static func kind(for status: String?) -> Kind {
        switch status?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() {
        case nil, "":
            return .none
        case "completed":
            return .finding
        case "running":
            return .running
        default:
            return .failure
        }
    }

    private static func observation(_ run: RoutineRunRecord) -> Observation {
        Observation(
            startedAt: run.startedAt,
            status: run.status,
            summary: run.summary,
            receiptRelativePath: run.receiptRelativePath
        )
    }
}

/// Automations canvas: recurring prompts and Monitor/Improve goals, their status, last result and run history.
public struct RoutinesCanvasView: View {
    @Bindable var store: HelmWorkspaceStore
    let project: Project

    @Environment(\.helmTextScale) private var textScale

    @State private var showChanges = false
    @State private var editorSeed: RoutineEditorSeed?
    @State private var expandedRoutineIDs: Set<UUID> = []
    @State private var expandedSummaryIDs: Set<UUID> = []
    @State private var expandedEarlierResultIDs: Set<UUID> = []
    @State private var runningRoutineIDs: Set<UUID> = []
    @State private var hoveredTrashRoutineID: UUID?
    @State private var routinePendingDelete: ProjectRoutine?
    @State private var actionError: String?

    private let focus: UUID?
    public init(store: HelmWorkspaceStore, project: Project, focus: UUID? = nil) {
        self.focus = focus
        self.store = store
        self.project = project
    }

    private var routines: [ProjectRoutine] {
        let source = store.isConnectedAsRemoteNode ? store.routinesByProject : store.controlPlane.routinesByProject
        let all = source[project.id] ?? []
        if let focus { return all.filter { $0.id == focus } }
        return all
    }

    public var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 20) {
                if focus == nil {
                HStack(alignment: .firstTextBaseline, spacing: 12) {
                    VStack(alignment: .leading, spacing: 4) {
                        Text("Goals & schedules")
                            .font(HelmType.display(textScale))
                            .foregroundStyle(HelmInk.primary)
                        Text("Monitor changes or prepare a local patch for review.")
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
                    .keyboardShortcut("n", modifiers: [.command, .shift])
                    .help("New Automation (⇧⌘N)")
                }

                examplesRow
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
                    if routines.isEmpty {
                        VStack(alignment: .leading, spacing: 6) {
                            Text("No automations yet")
                                .font(HelmType.heading(textScale))
                                .foregroundStyle(HelmInk.primary)
                            Text("New from template above, press New Automation, or choose “Schedule this prompt as an Automation…” from a reply’s ⋯ menu in Team Chat.")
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
            if let focus {
                expandedSummaryIDs.insert(focus)
                expandedRoutineIDs.insert(focus)
                await store.refreshRoutineRuns(routineID: focus)
            }
        }
        .sheet(isPresented: $showChanges) {
            WorkspaceChanges(root: project.workspaceRoot)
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

    // MARK: Examples

    private struct RoutineExample: Identifiable, Sendable {
        let id: String
        let title: String
        let detail: String
        let icon: String
        let makeSeed: @Sendable () -> RoutineEditorSeed
    }

    private static let examples: [RoutineExample] = [
        RoutineExample(
            id: "brief", title: "Review brief", detail: "Artifact · run manually", icon: "doc.richtext",
            makeSeed: {
                RoutineEditorSeed(title: "What changed and why",
                    prompt: "Review the latest committed changes. Lead with the decision and who it affects. Use short Markdown headings for evidence, a concrete example and open questions. Cite files or commit IDs. Separate observed behavior from assumptions. No boilerplate or footer.",
                    schedule: .manual, mode: .monitor)
            }
        ),
        RoutineExample(
            id: "research", title: "Competitor research", detail: "Monitor · Mondays 9 AM", icon: "text.magnifyingglass",
            makeSeed: {
                RoutineEditorSeed(
                    title: "Competitor research",
                    prompt: "Compare two public alternatives to this product. Cite dated primary sources for recent changes, then propose one feature with a measurable acceptance check. Use only public product names in searches.",
                    schedule: .weekly(weekday: 2, hour: 9, minute: 0), mode: .monitor, webSearch: true
                )
            }
        ),
        RoutineExample(
            id: "ci", title: "Watch CI", detail: "Monitor · every 6 hours", icon: "checkmark.shield",
            makeSeed: {
                RoutineEditorSeed(
                    title: "Keep main green",
                    prompt: "Review recent GitHub Actions runs and open issues. Report failing runs, relevant commit links and one next action. Flag missing coverage.",
                    schedule: .intervalHours(6),
                    mode: .monitor
                )
            }
        ),
        RoutineExample(
            id: "regression", title: "Fix a regression", detail: "Improve · run manually", icon: "wrench.and.screwdriver",
            makeSeed: {
                RoutineEditorSeed(
                    title: "Fix a regression",
                    prompt: "Reproduce the failing behavior, add a regression test that fails, fix the cause, and rerun the affected tests. The goal is met when the new test passes and nothing else regresses.",
                    schedule: .manual,
                    mode: .improve
                )
            }
        ),
    ]

    private var examplesRow: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text("New from template")
                .font(HelmType.label(textScale, weight: .semibold))
                .foregroundStyle(HelmInk.secondary)
            LazyVGrid(columns: [GridItem(.adaptive(minimum: 184), spacing: 10)], alignment: .leading, spacing: 10) {
                ForEach(Self.examples) { example in
                    Button {
                        editorSeed = example.makeSeed()
                    } label: {
                        HStack(spacing: 10) {
                            Image(systemName: example.icon)
                                .font(HelmType.label(textScale, weight: .medium))
                                .foregroundStyle(HelmAccent.primary)
                                .frame(width: 20)
                            VStack(alignment: .leading, spacing: 1) {
                                Text(example.title)
                                    .font(HelmType.label(textScale, weight: .semibold))
                                    .foregroundStyle(HelmInk.primary)
                                Text(example.detail)
                                    .font(HelmType.meta(textScale))
                                    .foregroundStyle(HelmInk.secondary)
                            }
                            Spacer(minLength: 0)
                        }
                        .padding(.horizontal, 12)
                        .padding(.vertical, 10)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .background(HelmSurface.elevated, in: RoundedRectangle(cornerRadius: HelmRadius.control, style: .continuous))
                        .overlay(RoundedRectangle(cornerRadius: HelmRadius.control, style: .continuous).strokeBorder(HelmSurface.line, lineWidth: 1))
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .help("Opens the editor prefilled. Nothing runs until you create it.")
                }
            }
        }
    }

    // MARK: Card

    private func routineCard(_ routine: ProjectRoutine) -> some View {
        let isExpanded = expandedRoutineIDs.contains(routine.id)
        let isRunning = runningRoutineIDs.contains(routine.id) || routine.lastRunStatus == "running"
        let isGoal = routine.mode != .chat
        let isLockedOnRemote = isGoal && store.isConnectedAsRemoteNode
        let targetAgents = routine.targetAgentIDs.compactMap { id in
            store.selectedProjectAgents.first(where: { $0.id == id })
        }
        let runs = store.routineRunsByRoutine[routine.id] ?? []
        let monitorHistory = routine.mode == .monitor ? MonitorHistory.resolve(routine: routine, runs: runs) : nil
        let status = Self.status(for: routine, isRunning: isRunning)

        return VStack(alignment: .leading, spacing: 10) {
            HStack(alignment: .firstTextBaseline, spacing: 10) {
                VStack(alignment: .leading, spacing: 3) {
                    HStack(alignment: .firstTextBaseline, spacing: 8) {
                        Text(routine.title)
                            .font(HelmType.heading(textScale))
                            .foregroundStyle(HelmInk.primary)
                            .lineLimit(1)
                        if isGoal {
                            Text(RoutineModeCopy.title(routine.mode))
                                .font(HelmType.meta(textScale, weight: .medium))
                                .foregroundStyle(HelmInk.secondary)
                        }
                    }
                    Text(Self.detailLine(routine, agents: targetAgents, machineName: routine.targetMachineID.flatMap { mid in
                        store.machines.first(where: { $0.id == mid })?.name
                    }))
                        .font(HelmType.meta(textScale))
                        .foregroundStyle(HelmInk.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
                Spacer(minLength: 8)
                statusLabel(status, isRunning: isRunning)
                Toggle(routine.isEnabled ? "Pause \(routine.title)" : "Resume \(routine.title)", isOn: Binding(
                        get: { routine.isEnabled },
                        set: { on in
                            var updated = routine
                            updated.isEnabled = on
                            Task {
                                do { _ = try await store.updateRoutine(updated) }
                                catch { actionError = error.localizedDescription }
                            }
                        }
                ))
                .toggleStyle(.switch)
                .controlSize(.small)
                .labelsHidden()
                .disabled(isRunning || isLockedOnRemote)
                .help(isLockedOnRemote
                      ? "Pause or resume this goal from Helm on the hub Mac"
                      : (routine.isEnabled ? "Pause" : "Resume"))
            }

            Text(routine.prompt)
                .font(HelmType.meta(textScale))
                .foregroundStyle(HelmInk.secondary)
                .lineLimit(2)
                .fixedSize(horizontal: false, vertical: true)
                .help(routine.prompt)

            if routine.triggerKind == .webhook && !store.isConnectedAsRemoteNode {
                let hookURL = "\(store.activeHubDisplayURL)/api/v1/hooks/\(routine.id.uuidString)"
                let curlCmd = "curl -X POST \(hookURL) -H \"Authorization: Bearer \(routine.webhookToken ?? "<token>")\" -H \"Content-Type: application/json\" -d '{\"message\":\"Run check\"}'"
                HStack(spacing: 8) {
                    Text(hookURL)
                        .font(HelmType.code(textScale))
                        .foregroundStyle(HelmInk.muted)
                        .lineLimit(1)
                        .truncationMode(.middle)
                        .textSelection(.enabled)
                    Button {
                        NSPasteboard.general.clearContents()
                        NSPasteboard.general.setString(curlCmd, forType: .string)
                    } label: {
                        Label("Copy curl", systemImage: "doc.on.doc")
                            .font(HelmType.meta(textScale, weight: .medium))
                    }
                    .buttonStyle(HelmSecondaryButtonStyle())
                    .help("Copies a curl command with the bearer token")
                }
            }

            if let monitorHistory {
                monitorResult(routine, history: monitorHistory)
            } else if let summary = routine.lastRunSummary, !summary.isEmpty {
                lastResult(routine, summary: summary)
            }

            HStack(spacing: 12) {
                if routine.lastRunStatus == "review" && !isLockedOnRemote {
                    Button("Review changes") { showChanges = true }
                        .buttonStyle(HelmTintedButtonStyle())
                }
                if !isRunning {
                    Button { runNow(routine) } label: {
                        Label(routine.lastRunStatus == "review" ? "Run again" : "Run", systemImage: "play.fill")
                    }
                    .buttonStyle(.plain)
                    .foregroundStyle(HelmAccent.primary)
                    .disabled(isLockedOnRemote)
                    .help("Run once now")
                }

                Button("Edit") {
                    editorSeed = RoutineEditorSeed(routine: routine)
                }
                .buttonStyle(.plain)
                .foregroundStyle(isLockedOnRemote ? HelmInk.muted : HelmAccent.primary)
                .disabled(isRunning || isLockedOnRemote)
                .help(isLockedOnRemote ? "Edit this goal from Helm on the hub Mac" : "Edit")

                if isGoal, routine.lastRunSummary != nil, !isLockedOnRemote,
                   let origin = HelmArtifact.origin, let link = URL(string: origin + "/a/" + routine.id.uuidString.lowercased()) {
                    Link("Open artifact", destination: link)
                }
                Button(isExpanded ? "Hide History" : "History") {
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
                .accessibilityLabel("Delete \(routine.title)")
                .disabled(isRunning || isLockedOnRemote)
                .help("Delete")
            }

            if isExpanded {
                VStack(alignment: .leading, spacing: 8) {
                    if runs.isEmpty {
                        Text("No runs yet. Press Run to create the first receipt.")
                            .font(HelmType.meta(textScale))
                            .foregroundStyle(HelmInk.secondary)
                    } else {
                        ForEach(runs) { run in
                            runRow(run)
                        }
                    }
                }
            }
        }
        .padding(14)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(HelmSurface.elevated, in: RoundedRectangle(cornerRadius: HelmRadius.panel, style: .continuous))
        .overlay(RoundedRectangle(cornerRadius: HelmRadius.panel, style: .continuous).strokeBorder(HelmSurface.line, lineWidth: 1))
        .task(id: routine) {
            guard !store.isConnectedAsRemoteNode, routine.mode == .monitor || isExpanded,
                  Self.needsHistoryRefresh(routine: routine, runs: store.routineRunsByRoutine[routine.id] ?? []) else { return }
            await store.refreshRoutineRuns(routineID: routine.id)
        }
    }

    // MARK: Monitor result

    @ViewBuilder
    private func monitorResult(_ routine: ProjectRoutine, history: MonitorHistory) -> some View {
        switch history.kind {
        case .finding:
            monitorFindingResult(routine, history: history)
        case .failure:
            monitorFailureResult(routine, history: history)
        case .running:
            monitorRunningResult(routine, history: history)
        case .none:
            if let summary = routine.lastRunSummary, !summary.isEmpty {
                lastResult(routine, summary: summary)
            }
        }
    }

    private func monitorFindingResult(_ routine: ProjectRoutine, history: MonitorHistory) -> some View {
        let summary = history.summary ?? ""
        let isLong = summary.count > 280 || summary.filter(\.isNewline).count >= 4
        let isShowingAll = expandedSummaryIDs.contains(routine.id)
        return VStack(alignment: .leading, spacing: 4) {
            HStack(spacing: 6) {
                Text("Finding")
                    .font(HelmType.meta(textScale, weight: .semibold))
                    .foregroundStyle(HelmInk.primary)
                if let checkedAt = history.checkedAt {
                    Text("Checked \(checkedAt.formatted(Self.dateFormat))")
                        .font(HelmType.meta(textScale))
                        .foregroundStyle(HelmInk.muted)
                }
                Spacer(minLength: 8)
                if isLong {
                    Button(isShowingAll ? "Show less" : "Show all") {
                        if isShowingAll { expandedSummaryIDs.remove(routine.id) } else { expandedSummaryIDs.insert(routine.id) }
                    }
                    .buttonStyle(.plain)
                    .font(HelmType.meta(textScale, weight: .medium))
                    .foregroundStyle(HelmAccent.primary)
                }
            }
            if history.isUnchanged, let since = history.findingSince {
                Text((history.isLowerBound ? "Unchanged since at least " : "Unchanged since ") + since.formatted(Self.dateFormat))
                    .font(HelmType.meta(textScale))
                    .foregroundStyle(HelmInk.secondary)
                    .help(history.isLowerBound ? "Only the latest loaded checks were compared; earlier checks are not loaded." : "This finding first appeared at that check and has repeated unchanged.")
            }
            if !summary.isEmpty {
                Text(summary)
                    .font(HelmType.meta(textScale))
                    .foregroundStyle(HelmInk.secondary)
                    .lineLimit(isShowingAll ? nil : 4)
                    .fixedSize(horizontal: false, vertical: true)
                    .textSelection(.enabled)
            }
            if let prior = history.priorChange {
                earlierResultDisclosure(routine, title: "previous change", result: prior)
            }
        }
        .padding(10)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(HelmSurface.well, in: RoundedRectangle(cornerRadius: HelmRadius.control, style: .continuous))
    }

    private func monitorFailureResult(_ routine: ProjectRoutine, history: MonitorHistory) -> some View {
        let status = Self.status(raw: history.latestStatus)
        let isFailed = history.latestStatus?.lowercased() == "failed"
        let summary = history.summary ?? ""
        return VStack(alignment: .leading, spacing: 4) {
            HStack(spacing: 6) {
                Image(systemName: status.symbol)
                    .font(HelmType.meta(textScale))
                    .foregroundStyle(status.color)
                Text(status.label)
                    .font(HelmType.meta(textScale, weight: .semibold))
                    .foregroundStyle(status.color)
                if let checkedAt = history.checkedAt {
                    Text(checkedAt.formatted(Self.dateFormat))
                        .font(HelmType.meta(textScale))
                        .foregroundStyle(HelmInk.muted)
                }
                Spacer(minLength: 8)
            }
            if !summary.isEmpty {
                Text(summary)
                    .font(HelmType.meta(textScale))
                    .foregroundStyle(HelmInk.secondary)
                    .fixedSize(horizontal: false, vertical: true)
                    .textSelection(.enabled)
            }
            if let lastFinding = history.lastFinding {
                earlierResultDisclosure(routine, title: "last finding", result: lastFinding)
            }
        }
        .padding(10)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(isFailed ? HelmSemantic.criticalSoft : HelmSemantic.attentionSoft, in: RoundedRectangle(cornerRadius: HelmRadius.control, style: .continuous))
    }

    private func monitorRunningResult(_ routine: ProjectRoutine, history: MonitorHistory) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            HStack(spacing: 6) {
                ProgressView().controlSize(.mini)
                Text("Checking")
                    .font(HelmType.meta(textScale, weight: .semibold))
                    .foregroundStyle(HelmInk.primary)
                if let checkedAt = history.checkedAt {
                    Text("started \(checkedAt.formatted(Self.dateFormat))")
                        .font(HelmType.meta(textScale))
                        .foregroundStyle(HelmInk.muted)
                }
                Spacer(minLength: 8)
            }
            if let lastFinding = history.lastFinding {
                earlierResultDisclosure(routine, title: "last finding", result: lastFinding)
            }
        }
        .padding(10)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(HelmSurface.well, in: RoundedRectangle(cornerRadius: HelmRadius.control, style: .continuous))
    }

    @ViewBuilder
    private func earlierResultDisclosure(_ routine: ProjectRoutine, title: String, result: MonitorHistory.Observation) -> some View {
        let isShowing = expandedEarlierResultIDs.contains(routine.id)
        Button(isShowing ? "Hide \(title)" : "Show \(title)") {
            if isShowing { expandedEarlierResultIDs.remove(routine.id) } else { expandedEarlierResultIDs.insert(routine.id) }
        }
        .buttonStyle(.plain)
        .font(HelmType.meta(textScale, weight: .medium))
        .foregroundStyle(HelmAccent.primary)
        if isShowing {
            VStack(alignment: .leading, spacing: 4) {
                HStack(spacing: 6) {
                    Text(result.startedAt.formatted(Self.dateFormat))
                        .font(HelmType.meta(textScale, weight: .medium))
                        .foregroundStyle(HelmInk.primary)
                    Spacer(minLength: 8)
                    if let receipt = result.receiptRelativePath {
                        receiptButton(receipt)
                    }
                }
                if !result.summary.isEmpty {
                    Text(result.summary)
                        .font(HelmType.meta(textScale))
                        .foregroundStyle(HelmInk.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                        .textSelection(.enabled)
                }
            }
            .padding(8)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(HelmSurface.elevated.opacity(0.55), in: RoundedRectangle(cornerRadius: HelmRadius.control, style: .continuous))
        }
    }

    private func receiptButton(_ receipt: String) -> some View {
        Button {
            let url = project.workspaceRoot.appendingPathComponent(receipt)
            NSWorkspace.shared.activateFileViewerSelecting([url])
        } label: {
            Label("Receipt", systemImage: "doc.text")
                .font(HelmType.meta(textScale, weight: .medium))
        }
        .buttonStyle(.plain)
        .foregroundStyle(HelmAccent.primary)
        .help("Show \(receipt) in Finder")
    }

    /// The latest result stays readable in full: collapsed to a few lines, one click to show everything.
    private func lastResult(_ routine: ProjectRoutine, summary: String) -> some View {
        let isLong = summary.count > 280 || summary.filter(\.isNewline).count >= 4
        let isShowingAll = expandedSummaryIDs.contains(routine.id)
        return VStack(alignment: .leading, spacing: 4) {
            HStack(spacing: 6) {
                Text("Last result")
                    .font(HelmType.meta(textScale, weight: .semibold))
                    .foregroundStyle(HelmInk.primary)
                if let last = routine.lastRunAt {
                    Text(last.formatted(Self.dateFormat))
                        .font(HelmType.meta(textScale))
                        .foregroundStyle(HelmInk.muted)
                }
                Spacer(minLength: 8)
                if isLong {
                    Button(isShowingAll ? "Show less" : "Show all") {
                        if isShowingAll { expandedSummaryIDs.remove(routine.id) } else { expandedSummaryIDs.insert(routine.id) }
                    }
                    .buttonStyle(.plain)
                    .font(HelmType.meta(textScale, weight: .medium))
                    .foregroundStyle(HelmAccent.primary)
                }
            }
            Text(summary)
                .font(HelmType.meta(textScale))
                .foregroundStyle(HelmInk.secondary)
                .lineLimit(isShowingAll ? nil : 4)
                .fixedSize(horizontal: false, vertical: true)
                .textSelection(.enabled)
        }
        .padding(10)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(HelmSurface.well, in: RoundedRectangle(cornerRadius: HelmRadius.control, style: .continuous))
    }

    /// History rows show the full summary so evidence (test output, check names) is never cut off.
    private func runRow(_ run: RoutineRunRecord) -> some View {
        let status = Self.status(raw: run.status)
        return VStack(alignment: .leading, spacing: 4) {
            HStack(spacing: 6) {
                Image(systemName: status.symbol)
                    .font(HelmType.meta(textScale))
                    .foregroundStyle(status.color)
                Text(status.label)
                    .font(HelmType.label(textScale, weight: .semibold))
                    .foregroundStyle(HelmInk.primary)
                Text(run.startedAt.formatted(Self.dateFormat))
                    .font(HelmType.meta(textScale))
                    .foregroundStyle(HelmInk.secondary)
                Spacer(minLength: 8)
                if let receipt = run.receiptRelativePath {
                    receiptButton(receipt)
                }
            }
            if !run.summary.isEmpty {
                Text(run.summary)
                    .font(HelmType.meta(textScale))
                    .foregroundStyle(HelmInk.secondary)
                    .fixedSize(horizontal: false, vertical: true)
                    .textSelection(.enabled)
            }
        }
        .padding(10)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(HelmSurface.well, in: RoundedRectangle(cornerRadius: HelmRadius.control, style: .continuous))
    }

    private func statusLabel(_ status: RoutineStatus, isRunning: Bool) -> some View {
        HStack(spacing: 5) {
            if isRunning {
                ProgressView().controlSize(.mini)
            } else {
                Image(systemName: status.symbol)
            }
            Text(status.label)
        }
        .font(HelmType.meta(textScale, weight: .medium))
        .foregroundStyle(status.color)
        .accessibilityElement(children: .combine)
        .accessibilityLabel("Status: \(status.label)")
    }

    // MARK: Status and schedule text

    struct RoutineStatus {
        let label: String
        let symbol: String
        let color: Color
    }

    private static let dateFormat = Date.FormatStyle.dateTime.month(.abbreviated).day().hour().minute()

    /// Load existing runs once when the cached history is missing or lags the routine's latest check.
    nonisolated static func needsHistoryRefresh(routine: ProjectRoutine, runs: [RoutineRunRecord]) -> Bool {
        guard let last = routine.lastRunAt else { return false }
        guard let latest = runs.max(by: { $0.startedAt < $1.startedAt }) else { return true }
        if last > latest.startedAt { return true }
        if last == latest.startedAt, latest.status.lowercased() == "running",
           let status = routine.lastRunStatus?.lowercased(), !status.isEmpty, status != "running" {
            return true
        }
        return false
    }

    /// Status for a raw run status. Goal states (met, blocked, review) come from Monitor/Improve runs.
    static func status(raw: String?) -> RoutineStatus {
        switch raw?.lowercased() {
        case "queued": return RoutineStatus(label: "Queued", symbol: "clock", color: HelmAccent.primary)
        case "running":
            return RoutineStatus(label: "Running", symbol: "arrow.triangle.2.circlepath", color: HelmAccent.primary)
        case "completed":
            return RoutineStatus(label: "Completed", symbol: "checkmark.circle.fill", color: HelmSemantic.steady)
        case "advanced":
            return RoutineStatus(label: "Branch updated", symbol: "arrow.triangle.branch", color: HelmSemantic.steady)
        case "met":
            return RoutineStatus(label: "Goal met", symbol: "checkmark.seal.fill", color: HelmSemantic.steady)
        case "blocked":
            return RoutineStatus(label: "Blocked", symbol: "hand.raised.fill", color: HelmSemantic.attention)
        case "review", "awaiting_review", "needs_review":
            return RoutineStatus(label: "Awaiting review", symbol: "eye.fill", color: HelmSemantic.attention)
        case "failed":
            return RoutineStatus(label: "Failed", symbol: "exclamationmark.circle.fill", color: HelmSemantic.critical)
        case "interrupted":
            return RoutineStatus(label: "Interrupted", symbol: "exclamationmark.triangle.fill", color: HelmSemantic.attention)
        case "paused":
            return RoutineStatus(label: "Paused", symbol: "pause.circle.fill", color: HelmInk.secondary)
        case nil, "":
            return RoutineStatus(label: "Not run yet", symbol: "circle", color: HelmInk.muted)
        case let other?:
            return RoutineStatus(label: other.capitalized, symbol: "circle.fill", color: HelmInk.secondary)
        }
    }

    /// Goal outcomes that auto-pause win over "Paused" so the user sees why it stopped.
    static func status(for routine: ProjectRoutine, isRunning: Bool) -> RoutineStatus {
        if isRunning { return status(raw: "running") }
        let raw = routine.lastRunStatus?.lowercased()
        if ["met", "blocked", "review", "awaiting_review", "needs_review"].contains(raw ?? "") {
            return status(raw: raw)
        }
        if !routine.isEnabled && raw != "interrupted" && raw != "failed" { return status(raw: "paused") }
        if routine.mode == .monitor && raw == "completed" {
            return RoutineStatus(label: "Checked", symbol: "clock", color: HelmInk.secondary)
        }
        return status(raw: raw)
    }

    /// e.g. "Every 6 hours · next Dec 12, 3:00 PM · Forge · acme/app · runs swift test"
    static func detailLine(_ routine: ProjectRoutine, agents: [AgentProfile], machineName: String?) -> String {
        var parts: [String] = []
        switch routine.triggerKind {
        case .webhook:
            parts.append("Webhook")
        case .manual:
            parts.append("Manual")
        case .schedule:
            parts.append(routine.scheduleLabel)
            if routine.isEnabled, let next = routine.nextRunAt {
                parts.append("next \(next.formatted(dateFormat))")
            }
        }
        if !routine.isEnabled {
            parts.append("paused")
        }
        parts.append(agents.isEmpty ? "coordinator" : agents.map(\.name).joined(separator: ", "))
        if let machineName { parts.append(machineName) }
        if let repo = routine.githubRepo, !repo.isEmpty { parts.append(repo) }
        if routine.mode == .improve || routine.mode == .continuous, let check = routine.deliveryCheck { parts.append("runs \(check.rawValue)") }
        return parts.joined(separator: " · ")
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
        }
    }
}

/// The working tree can change after a run, so never present it as an immutable receipt.
private struct WorkspaceChanges: View {
    let root: URL
    @Environment(\.dismiss) private var dismiss
    @State private var changes: String?

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("Current changes · " + root.lastPathComponent).font(.headline)
            Text("Compared with HEAD. New files are listed by name. Nothing has been published by Helm.")
                .foregroundStyle(.secondary)
            ScrollView([.horizontal, .vertical]) {
                if let changes {
                    Text(verbatim: changes).font(.system(.body, design: .monospaced)).textSelection(.enabled)
                } else { ProgressView() }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
            HStack {
                Button("Open checkout") { NSWorkspace.shared.open(root) }
                Spacer()
                Button("Done") { dismiss() }.keyboardShortcut(.defaultAction)
            }
        }
        .padding(20)
        .frame(width: 720, height: 480)
        .task {
            do {
                let status = try await git(["status", "--short", "--untracked-files=normal"])
                guard !status.isEmpty else { changes = "The checkout is clean."; return }
                let diff = try await git(["diff", "--no-ext-diff", "--no-textconv", "--no-color", "HEAD", "--"])
                changes = status + "\n" + String(diff.prefix(80000))
                    + (diff.count > 80000 ? "\n… Open the checkout for the full diff." : "")
            } catch { changes = error.localizedDescription }
        }
    }

    private func git(_ arguments: [String]) async throws -> String {
        let result = try await ProcessRunner.run(executableURL: URL(fileURLWithPath: "/usr/bin/git"),
            arguments: arguments, currentDirectoryURL: root, timeoutSeconds: 15)
        guard result.exitCode == 0 else { throw ControlPlaneError.invalidInput("Could not read the Git checkout.") }
        return result.stdout
    }
}
