import SwiftUI

enum Destination: Hashable {
    case job(UUID, UUID)
    case decision(UUID, UUID)
    case goal(UUID, UUID)
}

struct JobStatus: View {
    let job: Job
    var showAction = false
    @Environment(\.dynamicTypeSize) private var textSize

    private var style: (String, String, Color) {
        switch job.status {
        case "running": ("Running", "play.circle.fill", .blue)
        case "needsHuman": ("Needs review", "hand.raised.fill", .orange)
        case "blocked": ("Blocked", "pause.circle.fill", .orange)
        case "failed": ("Failed", "xmark.circle.fill", .red)
        case "outcomeUnknown": ("Outcome unknown", "questionmark.circle.fill", .orange)
        case "done": (showAction ? "View result" : "Complete", "checkmark.circle.fill", .teal)
        case "cancelled": ("Cancelled", "minus.circle", .secondary)
        default: (job.status.capitalized, "clock", .secondary)
        }
    }

    var body: some View {
        let layout = textSize.isAccessibilitySize
            ? AnyLayout(VStackLayout(alignment: .leading, spacing: 4))
            : AnyLayout(HStackLayout())
        layout {
            Label { Text(style.0) } icon: { Image(systemName: style.1).foregroundStyle(style.2) }
                .layoutPriority(1)
            if !textSize.isAccessibilitySize { Spacer() }
            Text(job.updatedAt, format: .relative(presentation: .named, unitsStyle: .abbreviated))
        }.font(.subheadline).foregroundStyle(.secondary)
    }
}

struct DecisionLink: View {
    @Environment(RemoteStore.self) private var store
    let decision: Decision

    var body: some View {
        let task = store.fleet?.jobs(decision.projectID).first { $0.id == decision.taskID }
        NavigationLink(value: Destination.decision(decision.projectID, decision.id)) {
            Label {
                VStack(alignment: .leading, spacing: 5) {
                    RemoteMarkdown.inline(task?.title ?? decision.title, links: false).font(.headline)
                    if let task, task.title != decision.title {
                        RemoteMarkdown.inline(decision.title, links: false).font(.subheadline).foregroundStyle(.secondary)
                    } else if decision.summary != decision.title {
                        RemoteMarkdown.inline(decision.summary, links: false).font(.subheadline).foregroundStyle(.secondary).lineLimit(2)
                    }
                }
            } icon: {
                Image(systemName: "exclamationmark.circle.fill")
                    .foregroundStyle(decision.severity == "critical" ? Color.red : .orange)
            }.padding(.vertical, 5)
        }
    }
}

struct Detail: View {
    @Environment(RemoteStore.self) private var store
    @Environment(\.scenePhase) private var phase
    @State private var review: Review?
    let destination: Destination

    var body: some View {
        List {
            SyncStatus()
            if let fleet = store.fleet {
                switch destination {
                case let .job(project, id):
                    let current = fleet.jobs(project).first { $0.id == id }
                    if let job = current, job.status == "done",
                       let parent = fleet.projects.first(where: { $0.id == project }) {
                        TaskResult(job: job, project: parent, fleet: fleet)
                    } else if let job = current {
                        let jobs = fleet.jobs(project)
                        let blockers = jobs.filter { job.waitingOn?.contains($0.id) == true && $0.status != "done" }
                        let decisions = fleet.decisions(project).filter { decision in
                            decision.taskID == nil || decision.taskID == id || blockers.contains { $0.id == decision.taskID }
                        }
                        if !decisions.isEmpty {
                            Section("Needs your decision") {
                                ForEach(decisions) { DecisionLink(decision: $0) }
                            }
                        }
                        if let parent = fleet.projects.first(where: { $0.id == project }),
                           ["blocked", "queued"].contains(job.status) || parent.recovery?.retryIDs.contains(id) == true {
                            RecoverySection(project: parent, jobs: jobs)
                        }
                        let retryIDs = fleet.projects.first { $0.id == project }?.recovery?.retryIDs ?? []
                        let remaining = blockers.filter { !retryIDs.contains($0.id) }
                        if job.status == "blocked" && (!remaining.isEmpty || blockers.isEmpty) {
                            Section("Waiting for") {
                                ForEach(remaining) { prerequisite in
                                    NavigationLink(value: Destination.job(project, prerequisite.id)) {
                                        VStack(alignment: .leading, spacing: 6) {
                                            RemoteMarkdown.inline(prerequisite.title, links: false)
                                            JobStatus(job: prerequisite)
                                        }
                                    }
                                }
                                if blockers.isEmpty {
                                    Text("The Mac will recheck dependencies when the project runs.")
                                }
                            }
                        }
                        jobDetails(job, fleet)
                    } else {
                        ContentUnavailableView("Task unavailable", systemImage: "tray")
                    }
                case let .decision(project, id):
                    if let decision = fleet.decisions(project).first(where: { $0.id == id }),
                       let parent = fleet.projects.first(where: { $0.id == project }) {
                        decisionDetails(decision, parent, fleet)
                    } else {
                        Label("No longer pending", systemImage: "checkmark.circle")
                        if let parent = fleet.projects.first(where: { $0.id == project }) {
                            if !fleet.decisions(project).isEmpty {
                                Section("Remaining decisions") {
                                    ForEach(fleet.decisions(project)) { DecisionLink(decision: $0) }
                                }
                            } else {
                                RecoverySection(project: parent, jobs: fleet.jobs(project))
                            }
                        }
                    }
                case let .goal(project, id):
                    if let goal = store.goals?.goals(project).first(where: { $0.id == id }) {
                        GoalDetail(project: fleet.projects.first { $0.id == project }?.name ?? "Goal", goal: goal)
                    } else {
                        ContentUnavailableView("Goal unavailable", systemImage: "target")
                    }
                }
            }
        }
        .navigationTitle(title)
        .navigationBarTitleDisplayMode(.inline)
        .refreshable { await store.refresh() }
        .onChange(of: phase) { if phase != .active { review = nil } }
        .alert(item: $review) { item in
            let title = item.action.rawValue.capitalized
            let submit: () -> Void = { Task { await store.confirm(item) } }
            let count = item.jobs.count
            let scope = count > 1 ? "\n\n\(count) tasks affected." : ""
            let target = item.jobs.first { $0.id == item.decision.taskID }?.title ?? item.decision.title
            let message = "\(target)\n\n\(item.action.effect)\(scope)"
            return Alert(title: Text("\(title) in \(item.project.name)?"),
                         message: Text(store.demo ? "Offline demo. Nothing will be sent.\n\n\(message)" : message),
                         primaryButton: item.action == .abort
                            ? .destructive(Text(title), action: submit)
                            : .default(Text(title), action: submit),
                         secondaryButton: .cancel())
        }
    }

    private var title: String {
        switch destination {
        case let .job(project, id):
            store.fleet?.jobs(project).first { $0.id == id }?.status == "done" ? "Task result" : "Task"
        case .decision: "Decision"
        case .goal: "Automation"
        }
    }

    @ViewBuilder private func decisionDetails(_ decision: Decision, _ project: Fleet.Project, _ fleet: Fleet) -> some View {
        let affected = fleet.affected(by: decision)
        let target = affected.first { $0.id == decision.taskID }
        Section(project.name) {
            RemoteMarkdown.inline(target?.title ?? decision.title, links: false).font(.title3.bold())
            if let target, target.title != decision.title {
                RemoteMarkdown.inline(decision.title, links: false).font(.headline)
            }
            if decision.summary != decision.title { RemoteMarkdown(decision.summary).equatable().textSelection(.enabled) }
            if decision.diagnosticSummary != decision.summary {
                RemoteMarkdown(decision.diagnosticSummary).equatable().foregroundStyle(.secondary).textSelection(.enabled)
            }
            if let evidence = decision.evidenceJSON, !evidence.isEmpty {
                DisclosureGroup("Evidence") {
                    Text(evidence).font(.footnote.monospaced()).textSelection(.enabled)
                }
            }
        }
        Section("Decision") {
            ForEach(decision.actions, id: \.rawValue) { action in
                Button(action.rawValue.capitalized, role: action == .abort ? .destructive : nil) {
                    review = Review(project: project, decision: decision, jobs: affected, action: action)
                }
            }
            if decision.actions.isEmpty { Text("Resolve this decision on your Mac.") }
        }.disabled(store.busy || store.error != nil || (decision.taskID != nil && !affected.contains { $0.id == decision.taskID }))
        ForEach(affected) { job in jobDetails(job, fleet) }
    }

    @ViewBuilder private func jobDetails(_ job: Job, _ fleet: Fleet) -> some View {
        Section("Task") {
            RemoteMarkdown.inline(job.title, links: false).font(.headline)
            JobStatus(job: job)
            if job.hasExternalSideEffect {
                Label("May change data outside Helm", systemImage: "exclamationmark.triangle")
            }
            if let live = fleet.liveActivities.first(where: { $0.taskID == job.id && $0.isRunning }) {
                VStack(alignment: .leading, spacing: 5) {
                    Text("\(live.agentName) on \(live.machineName)").font(.subheadline).foregroundStyle(.secondary)
                    RemoteMarkdown(live.latestStep).equatable()
                }
            }
            LabeledContent("Attempts", value: "\(job.attemptCount) of \(job.maxAttempts)")
            if !job.instructions.isEmpty && job.instructions != job.title {
                DisclosureGroup("Instructions") { RemoteMarkdown(job.instructions).equatable().textSelection(.enabled) }
            }
            if let failure = job.errorSummary { RemoteMarkdown(failure).equatable().foregroundStyle(.red).textSelection(.enabled) }
            if let result = job.resultSummary { RemoteMarkdown(result).equatable().textSelection(.enabled) }
            if !job.artifactPaths.isEmpty {
                Text(job.artifactPaths.joined(separator: "\n")).font(.footnote.monospaced()).textSelection(.enabled)
            }
        }
    }
}

struct RecoverySection: View {
    @Environment(RemoteStore.self) private var store
    @Environment(\.scenePhase) private var phase
    let project: Fleet.Project
    let jobs: [Job]
    @State private var confirmation: Fleet.Project?

    var body: some View {
        if let plan = project.recovery {
            let retry = jobs.filter { plan.retryIDs.contains($0.id) }
            let action = retry.isEmpty ? "Resume project" : "Retry and resume"
            Section {
                ForEach(retry) { job in
                    VStack(alignment: .leading, spacing: 5) {
                        RemoteMarkdown.inline(job.title, links: false).font(.headline)
                        if let error = job.errorSummary {
                            RemoteMarkdown.inline(error, links: false).foregroundStyle(.secondary).font(.subheadline).lineLimit(3)
                        }
                    }
                }
                Button(action, systemImage: retry.isEmpty ? "play.fill" : "arrow.clockwise") {
                    confirmation = project
                }
                .disabled(store.busy || store.error != nil)
            } header: {
                Text(retry.isEmpty ? "Project stopped" : "Blocking this project")
            } footer: {
                Text("Ready tasks will run on the Mac. Blocked tasks wait until their prerequisites finish.")
            }
            .alert("Resume \(project.name)?", isPresented: Binding(
                get: { confirmation != nil }, set: { if !$0 { confirmation = nil } }
            ), presenting: confirmation) { selected in
                Button(action) { Task { await store.recover(selected) } }
                Button("Cancel", role: .cancel) {}
            } message: { _ in
                Text(retry.isEmpty ? "Continue ready work on \(store.name)." :
                    "Retry the listed work on \(store.name), then continue the project. This may repeat earlier work.")
            }
            .onChange(of: phase) { if phase != .active { confirmation = nil } }
            .onChange(of: project.recovery) { confirmation = nil }
        }
    }
}
