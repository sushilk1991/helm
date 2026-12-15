import Foundation
import SQLite3

// Recurring goals for paired clients (Helm Remote). Clients read sanitized summaries and may only
// run, pause or resume an existing Monitor goal. They never send prompts or edit configuration:
// each action flips schedule state the hub Mac already owns, and the hub's own scheduler starts
// the run, so a phone never executes anything itself.

/// A refused goal action, reported as 409 with a message safe to show on the phone.
private struct ClientGoalRefusal: Error {
    let message: String
}

enum ClientGoalAction: String, Sendable {
    case run, pause, resume
}

/// What a client may see of a goal: no prompt, agents, machines, repository or tokens.
struct ClientGoal: Encodable, Sendable {
    /// The board carries a short preview plus the run UUID. The phone fetches the whole
    /// result only when someone opens that run, so the board payload stays small.
    struct Run: Encodable, Sendable {
        let id: UUID
        let startedAt: Date
        let completedAt: Date?
        let status: String
        let summary: String
    }

    let id: UUID
    let title: String
    let mode: String
    let schedule: String
    /// One of `running`, `paused`, `manual`, `due` (waiting for the hub to start it) or `scheduled`.
    let state: String
    let isEnabled: Bool
    let nextRunAt: Date?
    let lastRunAt: Date?
    let lastRunStatus: String?
    let lastRunSummary: String?
    let recentRuns: [Run]
    let artifactURL: String?
    /// The `ClientGoalAction` raw values this goal accepts right now.
    let actions: [String]

    init(_ routine: ProjectRoutine, runs: [RoutineRunRecord], now: Date) {
        let running = routine.lastRunStatus == "running"
        let due = routine.nextRunAt.map { $0 <= now } ?? false
        id = routine.id
        title = routine.title
        mode = routine.mode.rawValue
        schedule = routine.triggerKind == .schedule ? routine.schedule.humanDisplayString : "Manual"
        state = running ? "running"
            : !routine.isEnabled ? "paused"
            : routine.triggerKind != .schedule ? "manual"
            : due ? "due" : "scheduled"
        isEnabled = routine.isEnabled
        nextRunAt = routine.isEnabled ? routine.nextRunAt : nil
        lastRunAt = routine.lastRunAt
        lastRunStatus = routine.lastRunStatus
        lastRunSummary = routine.lastRunSummary.flatMap { Self.preview($0, 600) }
        recentRuns = runs.map {
            Run(id: $0.id, startedAt: $0.startedAt, completedAt: $0.completedAt, status: $0.status,
                summary: Self.preview($0.summary, 280) ?? "")
        }
        artifactURL = HelmArtifact.origin.map { $0 + "/a/" + routine.id.uuidString.lowercased() }
        var actions: [ClientGoalAction] = []
        if routine.mode == .monitor {
            if routine.isEnabled, routine.triggerKind == .schedule, !running, !due { actions.append(.run) }
            actions.append(routine.isEnabled ? .pause : .resume)
        }
        self.actions = actions.map(\.rawValue)
    }

    private static func preview(_ text: String, _ limit: Int) -> String? {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }
        return trimmed.count > limit ? String(trimmed.prefix(limit - 1)) + "…" : trimmed
    }
}

/// One run's complete result. Deliberately narrower than `RoutineRunRecord`: no prompt, agent,
/// machine, workspace, receipt path or project, so a phone can never read anything beyond the
/// result text it was already shown a preview of.
struct ClientGoalRun: Encodable, Sendable {
    let id: UUID
    let startedAt: Date
    let completedAt: Date?
    let status: String
    let summary: String

    init(_ run: RoutineRunRecord) {
        id = run.id
        startedAt = run.startedAt
        completedAt = run.completedAt
        status = run.status
        summary = run.summary
    }
}

extension HelmHubServer {

    /// `GET /api/v1/client/goals`, `GET /api/v1/client/goals/<goal>/runs/<run>` and
    /// `POST /api/v1/client/goals/<id>/(run|pause|resume)`.
    /// The caller has already authenticated the paired client.
    internal func handleClientGoalsRoute(_ req: HTTPRequest, path: String) async -> HTTPResponse {
        let encoder = HelmJSON.makeEncoder(prettyPrinted: false)
        if req.method == "GET", path == "/api/v1/client/goals" {
            struct Board: Encodable {
                struct Group: Encodable { let id: UUID; let name: String; let goals: [ClientGoal] }
                let generatedAt: Date
                let projects: [Group]
            }
            do {
                let now = Date()
                var groups: [Board.Group] = []
                for project in try await database.listProjects() {
                    var goals: [ClientGoal] = []
                    for routine in try await database.listRoutines(projectID: project.id) where routine.mode != .chat {
                        let runs = try await database.listRoutineRuns(routineID: routine.id, limit: 5)
                        goals.append(ClientGoal(routine, runs: runs, now: now))
                    }
                    if !goals.isEmpty { groups.append(.init(id: project.id, name: project.name, goals: goals)) }
                }
                return .jsonData(200, try encoder.encode(Board(generatedAt: now, projects: groups)))
            } catch {
                return .json(503, ["error": "Goals unavailable."])
            }
        }

        let parts = path.split(separator: "/").map(String.init)

        // Exact run by UUID, scoped to its own non-chat goal. Unknown goals, chat goals, missing
        // runs and runs that belong to another goal all answer the same 404, so a client cannot
        // probe for other goals or runs.
        if req.method == "GET", parts.count == 7, parts[3] == "goals", parts[5] == "runs",
           let goalID = UUID(uuidString: parts[4]), let runID = UUID(uuidString: parts[6]) {
            do {
                guard let routine = try await database.fetchRoutine(id: goalID), routine.mode != .chat,
                      let run = try await database.fetchClientRoutineRun(id: runID, routineID: goalID) else {
                    return .json(404, ["error": "Run not found. Refresh to see the latest runs."])
                }
                return .jsonData(200, try encoder.encode(ClientGoalRun(run)))
            } catch {
                return .json(503, ["error": "Couldn’t load this result. Refresh and try again."])
            }
        }

        guard req.method == "POST", parts.count == 6, parts[3] == "goals",
              let id = UUID(uuidString: parts[4]),
              let action = ClientGoalAction(rawValue: parts[5]) else {
            return .json(404, ["error": "Not found: \(path)"])
        }
        do {
            let now = Date()
            let routine = try await database.applyClientGoalAction(id: id, action: action, now: now)
            let runs = try await database.listRoutineRuns(routineID: id, limit: 5)
            return .jsonData(200, try encoder.encode(ClientGoal(routine, runs: runs, now: now)))
        } catch let refusal as ClientGoalRefusal {
            return .json(409, ["error": refusal.message])
        } catch HelmDatabaseError.notFound {
            return .json(404, ["error": "Goal not found."])
        } catch {
            return .json(500, ["error": "Couldn’t update the goal. Refresh and try again."])
        }
    }
}

extension HelmDatabase {
    /// Applies a client goal action under BEGIN IMMEDIATE so it cannot overwrite a concurrent claim
    /// or finish. Every action is idempotent: retrying after a lost response changes nothing.
    /// `run` only marks a scheduled goal due; the hub's scheduler claims it on its next tick and
    /// keeps it due while the project is busy, exactly like a missed schedule.
    func applyClientGoalAction(id: UUID, action: ClientGoalAction, now: Date) throws -> ProjectRoutine {
        try inTransaction {
            guard var routine = try fetchRoutine(id: id), routine.mode != .chat else {
                throw HelmDatabaseError.notFound("Goal \(id.uuidString)")
            }
            guard routine.mode == .monitor else {
                throw ClientGoalRefusal(message: "Only Monitor goals can be controlled from your phone.")
            }
            let running = routine.lastRunStatus == "running"
            switch action {
            case .pause:
                guard routine.isEnabled else { return routine }
                routine.isEnabled = false
                routine.nextRunAt = nil
            case .resume:
                guard !routine.isEnabled else { return routine }
                routine.isEnabled = true
                // A running claim already cleared nextRunAt; finishing it reschedules from the latest row.
                routine.nextRunAt = routine.triggerKind == .schedule && !running
                    ? routine.schedule.nextFireDate(after: now) : nil
            case .run:
                if running { return routine }
                guard routine.isEnabled else {
                    throw ClientGoalRefusal(message: "Resume this goal to run it.")
                }
                guard routine.triggerKind == .schedule else {
                    throw ClientGoalRefusal(message: "Run this goal from Helm on your Mac.")
                }
                if let next = routine.nextRunAt, next <= now { return routine }
                routine.nextRunAt = now
            }
            routine.updatedAt = now
            try updateRoutine(routine)
            return routine
        }
    }

    /// One run, but only when it belongs to the named routine. A read-only lookup: the hub writes
    /// nothing, and the run UUID alone never reaches a run of another goal.
    func fetchClientRoutineRun(id: UUID, routineID: UUID) throws -> RoutineRunRecord? {
        let stmt = try prepare("""
            SELECT id, routine_id, project_id, started_at, completed_at, status, summary, receipt_relative_path
            FROM routine_runs WHERE id = ? AND routine_id = ? LIMIT 1;
            """)
        defer { sqlite3_finalize(stmt) }
        try bindText(stmt, index: 1, value: id.uuidString)
        try bindText(stmt, index: 2, value: routineID.uuidString)
        switch sqlite3_step(stmt) {
        case SQLITE_ROW: return try decodeRoutineRunRow(stmt)
        case SQLITE_DONE: return nil
        default: throw HelmDatabaseError.invalidData("Could not read the run.")
        }
    }
}
