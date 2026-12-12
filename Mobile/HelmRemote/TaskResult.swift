import SwiftUI

struct TaskResult: View {
    @Environment(RemoteStore.self) private var store
    let job: Job
    let project: Fleet.Project
    let fleet: Fleet
    @State private var showingInput = false

    private var output: String {
        job.resultSummary?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
    }

    private var request: String {
        // Crew chat instructions also include the roster and the previous conversation.
        if job.taskKind == "chat", let marker = job.instructions.range(of: "\nUserMessage: ", options: .backwards) {
            return String(job.instructions[marker.upperBound...])
        }
        return job.instructions.isEmpty ? job.title : job.instructions
    }

    var body: some View {
        let jobs = fleet.jobs(project.id)
        let next = jobs.filter { $0.waitingOn?.contains(job.id) == true && !["done", "cancelled"].contains($0.status) }
        let related = Set(next.map(\.id) + [job.id])
        let decisions = fleet.decisions(project.id).filter { $0.taskID.map(related.contains) ?? true }
        let pending = Set(decisions.compactMap(\.taskID))
        let otherWork = next.filter { !pending.contains($0.id) }
        Section {
            VStack(alignment: .leading, spacing: 8) {
                RemoteMarkdown.inline(job.title, links: false).font(.title3.bold())
                JobStatus(job: job)
                if job.hasExternalSideEffect {
                    Label("May have changed data outside Helm", systemImage: "exclamationmark.triangle")
                        .font(.subheadline)
                }
            }.padding(.vertical, 4)
            if store.error != nil {
                Text("Showing the last saved result. Refresh to check for new work.").foregroundStyle(.secondary)
            } else if !decisions.isEmpty {
                DisclosureGroup {
                    ForEach(decisions) { DecisionLink(decision: $0) }
                } label: {
                    Label("Review decisions (\(decisions.count))", systemImage: "hand.raised")
                }
            }
            if store.error == nil && project.recovery == nil {
                if otherWork.isEmpty && decisions.isEmpty {
                    Text("No approval needed for this task.").font(.subheadline).foregroundStyle(.secondary)
                } else if !otherWork.isEmpty {
                    DisclosureGroup {
                        ForEach(otherWork) { task in
                            NavigationLink(value: Destination.job(project.id, task.id)) {
                                VStack(alignment: .leading, spacing: 5) {
                                    RemoteMarkdown.inline(task.title, links: false)
                                    JobStatus(job: task)
                                }
                            }
                        }
                    } label: {
                        VStack(alignment: .leading, spacing: 4) {
                            Text("Follow-up tasks (\(otherWork.count))").font(.subheadline.weight(.semibold))
                            Text(nextStep(otherWork)).font(.subheadline).foregroundStyle(.secondary)
                        }
                    }
                }
            }
        }
        if store.error == nil, decisions.isEmpty {
            RecoverySection(project: project, jobs: jobs)
        }
        Section {
            Picker("Task content", selection: $showingInput) {
                Text("Result").tag(false)
                Text("Input").tag(true)
            }
            .pickerStyle(.segmented)
            .listRowSeparator(.hidden)
            .toolbar {
                let text = showingInput ? request : output
                if !text.isEmpty {
                    ShareLink(item: text, subject: Text(job.title)) {
                        Label(showingInput ? "Share input" : "Share result", systemImage: "square.and.arrow.up")
                    }
                }
            }
            if showingInput {
                RemoteMarkdown(request).equatable()
                if request != job.instructions && !job.instructions.isEmpty {
                    DisclosureGroup("Full agent instructions") {
                        RemoteMarkdown(job.instructions).equatable()
                    }
                }
            } else if !output.isEmpty {
                RemoteMarkdown(output).equatable()
            } else {
                Text("Helm marked this task complete without a written result.").foregroundStyle(.secondary)
            }
        }
        if !showingInput, !job.artifactPaths.isEmpty {
            Section {
                DisclosureGroup("Files on \(store.name) (\(job.artifactPaths.count))") {
                    ForEach(job.artifactPaths.indices, id: \.self) { index in
                        Text(verbatim: job.artifactPaths[index]).font(.footnote.monospaced()).textSelection(.enabled)
                    }
                }
            } footer: {
                Text("Open these paths in the project on your Mac.")
            }
        }
    }

    private func nextStep(_ tasks: [Job]) -> String {
        if tasks.contains(where: { ["failed", "needsHuman", "outcomeUnknown"].contains($0.status) }) {
            return "Check the tasks that need attention."
        }
        if tasks.contains(where: { $0.status == "running" }) { return "Helm is working on the next step." }
        if tasks.contains(where: { $0.status == "blocked" }) { return "Check what’s blocking the next task." }
        return "Queued on the Mac."
    }
}
