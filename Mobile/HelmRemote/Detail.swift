import SwiftUI

enum Destination: Hashable {
    case job(UUID, UUID)
    case decision(UUID, UUID)
    case goal(UUID, UUID)
}

struct JobStatus: View {
    let job: Job

    private var style: (String, String, Color) {
        switch job.status {
        case "running": ("Running", "play.circle.fill", .blue)
        case "needsHuman": ("Needs review", "hand.raised.fill", .orange)
        case "blocked": ("Blocked", "pause.circle.fill", .orange)
        case "failed": ("Failed", "xmark.circle.fill", .red)
        case "outcomeUnknown": ("Outcome unknown", "questionmark.circle.fill", .orange)
        case "done": ("Complete", "checkmark.circle.fill", .teal)
        case "cancelled": ("Cancelled", "minus.circle", .secondary)
        default: (job.status.capitalized, "clock", .secondary)
        }
    }

    var body: some View {
        HStack {
            Label { Text(style.0) } icon: { Image(systemName: style.1).foregroundStyle(style.2) }
            Spacer()
            Text(job.updatedAt, style: .relative)
        }.font(.subheadline).foregroundStyle(.secondary)
    }
}

struct DecisionLink: View {
    let decision: Decision

    var body: some View {
        NavigationLink(value: Destination.decision(decision.projectID, decision.id)) {
            Label {
                VStack(alignment: .leading, spacing: 5) {
                    Text(decision.title).font(.headline)
                    if decision.summary != decision.title {
                        Text(decision.summary).font(.subheadline).foregroundStyle(.secondary).lineLimit(2)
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
                    if let job = fleet.jobs(project).first(where: { $0.id == id }) {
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
                                            Text(prerequisite.title)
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
                        ContentUnavailableView("No longer pending", systemImage: "checkmark.circle")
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
        .navigationTitle("Details")
        .navigationBarTitleDisplayMode(.inline)
        .refreshable { await store.refresh() }
        .onChange(of: phase) { if phase != .active { review = nil } }
        .alert(item: $review) { item in
            let title = item.action.rawValue.capitalized
            let submit: () -> Void = { Task { await store.confirm(item) } }
            let count = item.jobs.count
            let scope = count > 1 ? "\n\n\(count) tasks affected." : ""
            let message = "\(item.decision.title)\n\n\(item.action.effect)\(scope)"
            return Alert(title: Text("\(title) in \(item.project.name)?"),
                         message: Text(store.demo ? "Offline demo. Nothing will be sent.\n\n\(message)" : message),
                         primaryButton: item.action == .abort
                            ? .destructive(Text(title), action: submit)
                            : .default(Text(title), action: submit),
                         secondaryButton: .cancel())
        }
    }

    @ViewBuilder private func decisionDetails(_ decision: Decision, _ project: Fleet.Project, _ fleet: Fleet) -> some View {
        let affected = fleet.affected(by: decision)
        Section(project.name) {
            Text(decision.title).font(.title3.bold())
            if decision.summary != decision.title { Text(decision.summary).textSelection(.enabled) }
            if decision.diagnosticSummary != decision.summary {
                Text(decision.diagnosticSummary).foregroundStyle(.secondary).textSelection(.enabled)
            }
            if let evidence = decision.evidenceJSON, !evidence.isEmpty {
                DisclosureGroup("Evidence") {
                    Text(evidence).font(.footnote.monospaced()).textSelection(.enabled)
                }
            }
        }
        ForEach(affected) { job in jobDetails(job, fleet) }
        Section("Decision") {
            ForEach(decision.actions, id: \.rawValue) { action in
                Button(action.rawValue.capitalized, role: action == .abort ? .destructive : nil) {
                    review = Review(project: project, decision: decision, jobs: affected, action: action)
                }
            }
            if decision.actions.isEmpty { Text("Resolve this decision on your Mac.") }
        }.disabled(store.busy || store.error != nil || (decision.taskID != nil && !affected.contains { $0.id == decision.taskID }))
    }

    @ViewBuilder private func jobDetails(_ job: Job, _ fleet: Fleet) -> some View {
        Section("Task") {
            Text(job.title).font(.headline)
            JobStatus(job: job)
            if job.hasExternalSideEffect {
                Label("May change data outside Helm", systemImage: "exclamationmark.triangle")
            }
            if let live = fleet.liveActivities.first(where: { $0.taskID == job.id && $0.isRunning }) {
                VStack(alignment: .leading, spacing: 5) {
                    Text("\(live.agentName) on \(live.machineName)").font(.subheadline).foregroundStyle(.secondary)
                    Text(live.latestStep)
                }
            }
            LabeledContent("Attempts", value: "\(job.attemptCount) of \(job.maxAttempts)")
            if !job.instructions.isEmpty && job.instructions != job.title {
                DisclosureGroup("Instructions") { Text(job.instructions).textSelection(.enabled) }
            }
            if let failure = job.errorSummary { Text(failure).foregroundStyle(.red).textSelection(.enabled) }
            if let result = job.resultSummary { Text(result).textSelection(.enabled) }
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
                        Text(job.title).font(.headline)
                        if let error = job.errorSummary {
                            Text(error).foregroundStyle(.secondary).font(.subheadline).lineLimit(3)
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
