import SwiftUI

// Recurring goals as the hub reports them. The phone shows sanitized summaries and can only run,
// pause or resume a Monitor goal the hub already allows; it never sends prompts or settings.
struct GoalBoard: Decodable, Sendable {
    let generatedAt: Date
    let projects: [Group]

    struct Group: Decodable, Identifiable, Sendable {
        let id: UUID
        let name: String
        let goals: [Goal]
    }

    func goals(_ project: UUID) -> [Goal] {
        projects.first { $0.id == project }?.goals ?? []
    }

    func replacing(_ goal: Goal) -> GoalBoard {
        GoalBoard(generatedAt: generatedAt, projects: projects.map { group in
            Group(id: group.id, name: group.name, goals: group.goals.map { $0.id == goal.id ? goal : $0 })
        })
    }
}

struct Goal: Decodable, Identifiable, Equatable, Sendable {
    struct Run: Decodable, Hashable, Sendable {
        /// Absent from hubs that predate per-run results; the phone then keeps the board excerpt.
        let id: UUID?
        let startedAt: Date
        let completedAt: Date?
        let status, summary: String
    }

    let id: UUID
    let title, mode, schedule, state: String
    let isEnabled: Bool
    let nextRunAt, lastRunAt: Date?
    let lastRunStatus, lastRunSummary, artifactURL: String?
    let recentRuns: [Run]
    let actions: [String]

    var controls: [GoalAction] { actions.compactMap(GoalAction.init(rawValue:)) }

    var kind: String {
        switch mode {
        case "monitor": "Monitor"
        case "improve": "Improve"
        case "continuous": "Continuous"
        default: mode.capitalized
        }
    }

    // Only open HTTPS links from the paired hub.
    var artifact: URL? {
        guard let artifactURL, let url = URL(string: artifactURL), url.scheme == "https" else { return nil }
        return url
    }
}

enum GoalAction: String, Sendable {
    case run, pause, resume

    var title: String {
        switch self {
        case .run: "Run now"
        case .pause: "Pause"
        case .resume: "Resume"
        }
    }

    var icon: String {
        switch self {
        case .run: "play"
        case .pause: "pause"
        case .resume: "arrow.clockwise"
        }
    }

    func receipt(_ goal: Goal) -> String {
        switch self {
        case .run: "“\(goal.title)” is queued. Helm on your Mac starts it when the project is free."
        case .pause: "Paused “\(goal.title)”."
        case .resume: "Resumed “\(goal.title)”."
        }
    }
}

struct GoalStatus: View {
    let goal: Goal

    private var style: (String, String, Color) {
        switch goal.state {
        case "running": ("Running", "play.circle.fill", .blue)
        case "due": ("Starting soon", "clock.fill", .blue)
        case "paused" where !["failed", "blocked", "interrupted", "met", "review"].contains(goal.lastRunStatus ?? ""): ("Paused", "pause.circle", .secondary)
        default:
            switch goal.lastRunStatus {
            case "failed": ("Last check failed", "xmark.circle.fill", .red)
            case "blocked", "interrupted": ("Needs attention", "exclamationmark.circle.fill", .orange)
            case "review": ("Ready for review", "eye.circle.fill", .orange)
            case "met": ("Goal met", "checkmark.circle.fill", .teal)
            case nil: (goal.state == "manual" ? "Manual" : "Not run yet", "circle.dashed", .secondary)
            case "advanced": ("Branch updated", "arrow.triangle.branch", .teal)
            default: ("Checked", "clock", .secondary)
            }
        }
    }

    var body: some View {
        HStack {
            Label { Text(style.0) } icon: { Image(systemName: style.1).foregroundStyle(style.2) }
            Spacer()
            if let next = goal.nextRunAt, goal.state == "scheduled" {
                Text("Next \(next, format: .relative(presentation: .named))")
            } else if let last = goal.lastRunAt {
                Text(last, format: .relative(presentation: .named))
            }
        }.font(.subheadline).foregroundStyle(.secondary)
    }
}

struct Automations: View {
    let stores: [RemoteStore]
    let addMac: () -> Void

    var body: some View {
        NavigationStack {
            List {
                ForEach(stores.sorted { ($0.goals?.projects.isEmpty == false) && ($1.goals?.projects.isEmpty != false) }) { mac in
                    if let board = mac.goals, mac.error == nil {
                        ForEach(board.projects) { group in
                            Section {
                                ForEach(group.goals) { goal in
                                    GoalLink(project: group.id, goal: goal).environment(mac)
                                }
                            } header: {
                                Text("\(group.name) · \(mac.name)")
                            }
                        }
                        if board.projects.isEmpty {
                            Section(mac.name) {
                                Label("No automations", systemImage: "clock")
                                Text("Create one in Automations on this Mac or pair the Mac that runs your schedules.")
                                    .foregroundStyle(.secondary)
                            }
                        }
                    } else if mac.refreshing || mac.fleet == nil && mac.error == nil {
                        ProgressView("Loading \(mac.name)…")
                    } else {
                        Section(mac.name) {
                            Label(mac.error?.rawValue ?? "Couldn’t load automations.", systemImage: "wifi.exclamationmark")
                            Button("Try again") { Task { await mac.refresh() } }
                        }
                    }
                }
            }
            .navigationTitle("Automations")
            .toolbar {
                if stores.first?.demo == false {
                    Button("Pair another Mac", systemImage: "plus", action: addMac)
                }
            }
            .refreshable {
                await withTaskGroup(of: Void.self) { group in
                    for store in stores { group.addTask { await store.refresh() } }
                }
            }
        }
    }
}

struct GoalLink: View {
    @Environment(RemoteStore.self) private var store
    let project: UUID
    let goal: Goal

    var body: some View {
        NavigationLink {
            Detail(destination: .goal(project, goal.id)).environment(store)
        } label: {
            VStack(alignment: .leading, spacing: 6) {
                RemoteMarkdown.inline(goal.title, links: false).font(.body.weight(.medium)).lineLimit(2)
                GoalStatus(goal: goal)
            }.padding(.vertical, 4)
        }
    }
}

struct GoalDetail: View {
    @Environment(RemoteStore.self) private var store
    let project: String
    let goal: Goal

    var body: some View {
        Section(project) {
            RemoteMarkdown.inline(goal.title, links: false).font(.title3.bold())
            GoalStatus(goal: goal)
            LabeledContent("Type", value: goal.kind)
            LabeledContent("Schedule", value: goal.schedule)
            if let next = goal.nextRunAt {
                LabeledContent("Next check") { Text(next, format: .dateTime.weekday().hour().minute()) }
            }
        }
        Section {
            ForEach(goal.controls, id: \.self) { action in
                Button(action.title, systemImage: action.icon) { Task { await store.control(goal, action) } }
            }
        } footer: {
            if goal.controls.isEmpty {
                Text("Change this goal in Helm on your Mac.")
            } else {
                Text("Checks run on your Mac with the goal’s saved settings.")
            }
        }
        .disabled(store.busy || store.error != nil)
        // The board lists runs newest first, so its first run is the latest result. Its UUID makes
        // the complete text readable on demand; hubs without UUIDs keep the board excerpt.
        if let latest = goal.recentRuns.first {
            let excerpt = latest.status == "running" ? latest.summary : (goal.lastRunSummary ?? latest.summary)
            Section {
                RunTimes(run: latest)
                GoalRunResult(goalID: goal.id, run: latest, excerpt: excerpt)
            } header: {
                if let last = goal.lastRunAt { Text("Latest result · \(last, format: .relative(presentation: .named))") }
                else { Text("Latest result") }
            }
        } else if let summary = goal.lastRunSummary {
            Section {
                RemoteMarkdown(summary).equatable()
            } header: {
                if let last = goal.lastRunAt { Text("Latest result · \(last, format: .relative(presentation: .named))") }
                else { Text("Latest result") }
            }
        }
        if let artifact = goal.artifact {
            Section {
                Link(destination: artifact) { Label("Open report", systemImage: "doc.text") }
            } footer: {
                Text("Opens in Safari over your tailnet.")
            }
        }
        if goal.recentRuns.count > 1 {
            Section("Earlier runs") {
                ForEach(goal.recentRuns.dropFirst(), id: \.self) { run in
                    GoalRunRow(goalID: goal.id, run: run)
                }
            }
        }
    }
}

private struct RunTimes: View {
    let run: Goal.Run

    var body: some View {
        LabeledContent("Started") { Text(run.startedAt, format: .dateTime.month().day().hour().minute()) }
        if let completed = run.completedAt {
            LabeledContent("Finished") { Text(completed, format: .dateTime.month().day().hour().minute()) }
        }
    }
}

private struct GoalRunRow: View {
    let goalID: UUID
    let run: Goal.Run
    @State private var open = false

    var body: some View {
        DisclosureGroup(isExpanded: $open) {
            if open {
                RunTimes(run: run)
                GoalRunResult(goalID: goalID, run: run, excerpt: run.summary)
            }
        } label: {
            VStack(alignment: .leading, spacing: 4) {
                HStack {
                    Text(run.status.capitalized).font(.subheadline.weight(.medium))
                    Spacer()
                    Text(run.startedAt, format: .dateTime.month().day().hour().minute())
                        .font(.subheadline).foregroundStyle(.secondary)
                }
                if !run.summary.isEmpty {
                    RemoteMarkdown.inline(run.summary, links: false)
                        .font(.subheadline).foregroundStyle(.secondary).lineLimit(1)
                }
            }
        }.padding(.vertical, 2)
    }
}

/// The complete result of one run, fetched by UUID only once the row is opened, so the goal board
/// stays small. Until it arrives, or when the hub is older, unreachable or no longer has the run,
/// the board's excerpt stays readable and it says why it stayed an excerpt.
private struct GoalRunResult: View {
    @Environment(RemoteStore.self) private var store
    let goalID: UUID
    let run: Goal.Run
    let excerpt: String
    @State private var text: String?
    @State private var failure: String?
    @State private var loading = false

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            if let text, !text.isEmpty {
                RemoteMarkdown(text).equatable()
            } else if !excerpt.isEmpty {
                RemoteMarkdown(excerpt).equatable()
            } else if !loading {
                Text(run.status == "running" ? "This check is still running." : "No result was recorded for this run.")
                    .foregroundStyle(.secondary)
            }
            if loading {
                HStack(spacing: 6) {
                    ProgressView().controlSize(.small)
                    Text("Loading the full result…").font(.footnote).foregroundStyle(.secondary)
                }
            }
            if run.id == nil && !store.demo {
                Text("Preview only. Update the hub to read the full result.").font(.footnote).foregroundStyle(.secondary)
            }
            if let failure {
                Text(failure).font(.footnote).foregroundStyle(.secondary)
                Button("Try again") { Task { await load() } }.disabled(loading)
            }
        }
        .task(id: run) { await load() }
    }

    private func load() async {
        // Demo data carries no run UUID, and an older hub sends none either.
        text = nil
        failure = nil
        loading = false
        guard let id = run.id, !store.demo, run.status != "running" else { return }
        loading = true
        defer { if !Task.isCancelled { loading = false } }
        do {
            let result = try await store.result(goal: goalID, run: id)
            if !Task.isCancelled { text = result }
        } catch {
            guard !Task.isCancelled else { return }
            failure = (error as? HubError ?? .unavailable).rawValue
        }
    }
}

#if DEBUG
extension GoalBoard {
    static func sample(_ project: Fleet.Project) -> GoalBoard {
        func run(_ hours: Double, _ status: String, _ summary: String) -> Goal.Run {
            let start = Date.now.addingTimeInterval(-hours * 3600)
            return .init(id: UUID(), startedAt: start, completedAt: start.addingTimeInterval(140),
                         status: status, summary: summary)
        }
        let crashes = Goal(
            id: UUID(), title: "Crash-free sessions stay above 99.5%", mode: "monitor",
            schedule: "Every 6 hours", state: "scheduled", isEnabled: true,
            nextRunAt: .now.addingTimeInterval(2 * 3600), lastRunAt: .now.addingTimeInterval(-4 * 3600),
            lastRunStatus: "completed",
            lastRunSummary: "**99.71% crash-free** across 3,214 sessions.\n\n- No new crash signatures.\n- [Review the report](https://example.com/reports).",
            artifactURL: "https://studio.tailnet.ts.net/a/\(UUID().uuidString.lowercased())",
            recentRuns: [run(4, "completed", "99.71% crash-free. No new signatures."),
                         run(10, "completed", "99.64% crash-free. One known signature in map tiles.")],
            actions: ["run", "pause"])
        let size = Goal(
            id: UUID(), title: "App download stays under 60 MB", mode: "monitor",
            schedule: "Daily at 9:00 AM", state: "paused", isEnabled: false, nextRunAt: nil,
            lastRunAt: .now.addingTimeInterval(-30 * 3600), lastRunStatus: "completed",
            lastRunSummary: "Build 41 is 57.2 MB.", artifactURL: nil,
            recentRuns: [run(30, "completed", "Build 41 is 57.2 MB.")], actions: ["resume"])
        let tests = Goal(
            id: UUID(), title: "Keep UI tests green", mode: "continuous",
            schedule: "Every hour", state: "running", isEnabled: true, nextRunAt: nil,
            lastRunAt: .now.addingTimeInterval(-120), lastRunStatus: "running",
            lastRunSummary: nil, artifactURL: nil, recentRuns: [], actions: [])
        return GoalBoard(generatedAt: .now, projects: [.init(id: project.id, name: project.name,
                                                             goals: [crashes, tests, size])])
    }
}
#endif
