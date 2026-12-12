import Foundation
import SQLite3

// Keep the descriptor open through the final database write. A crash or a failed
// write releases it automatically. A reused process ID cannot retain a claim.
final class RoutineLease: Sendable {
    private let descriptor: Int32

    init?(database: String, projectID: UUID) throws {
        guard database != ":memory:" else { descriptor = -1; return }
        let file = database + ".\(projectID.uuidString).lock"
        let fd = open(file, O_RDWR | O_CREAT | O_CLOEXEC | O_NOFOLLOW, 0o600)
        guard fd >= 0 else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
        if flock(fd, LOCK_EX | LOCK_NB) != 0 {
            let error = errno
            close(fd)
            if error == EWOULDBLOCK { return nil }
            throw POSIXError(POSIXErrorCode(rawValue: error) ?? .EIO)
        }
        descriptor = fd
    }

    deinit { if descriptor >= 0 { close(descriptor) } }
}

typealias RoutineClaim = (ProjectRoutine, RoutineRunRecord, RoutineLease)

extension HelmDatabase {
    func saveRoutineEdit(_ routine: ProjectRoutine, previous: ProjectRoutine) throws {
        try inTransaction {
            guard let latest = try fetchRoutine(id: routine.id), latest.lastRunStatus != "running",
                  latest.updatedAt == previous.updatedAt, latest.lastRunAt == previous.lastRunAt else {
                throw ControlPlaneError.invalidInput("This automation is running or changed. Refresh before editing.")
            }
            try updateRoutine(routine)
        }
    }

    func hasRunningRoutine(projectID: UUID) throws -> Bool {
        let stmt = try prepare("SELECT 1 FROM routine_runs WHERE project_id = ? AND status = 'running' LIMIT 1")
        defer { sqlite3_finalize(stmt) }
        try bindText(stmt, index: 1, value: projectID.uuidString)
        switch sqlite3_step(stmt) {
        case SQLITE_ROW: return true
        case SQLITE_DONE: return false
        default: throw HelmDatabaseError.invalidData("Could not check running automations.")
        }
    }

    // The app and a background tick can both see the same deadline. Re-read and
    // claim under BEGIN IMMEDIATE, before starting any subprocess.
    func claimRoutine(id: UUID, dueAt: Date?, webhook: Bool, modes: Set<RoutineMode>) throws -> RoutineClaim? {
        try inTransaction {
            guard var routine = try fetchRoutine(id: id) else {
                throw HelmDatabaseError.notFound("Routine \(id)")
            }
            if !modes.contains(routine.mode) { return nil }
            if let dueAt {
                guard routine.isEnabled, routine.triggerKind == .schedule,
                      let deadline = routine.nextRunAt, deadline <= dueAt else { return nil }
            }
            if webhook && (!routine.isEnabled || routine.triggerKind != .webhook || routine.mode != .chat) {
                throw ControlPlaneError.invalidInput("This automation cannot receive webhooks.")
            }
            let projectID = routine.projectID
            guard let project = try fetchProject(id: projectID) else { throw ControlPlaneError.projectNotFound(projectID) }
            guard try !hasRunningRoutine(projectID: projectID),
                  let lease = try RoutineLease(database: path, projectID: projectID) else { return nil }
            // A monitor can diagnose a blocked project. A continuous job only reads its committed tree.
            if routine.mode == .chat || routine.mode == .improve {
                guard project.status != .running,
                      try listExceptions(projectID: projectID, openOnly: true).isEmpty,
                      try listTasks(projectID: projectID, status: .running).isEmpty else { return nil }
                do { try requireNoPendingDelivery(projectID: projectID) }
                catch ControlPlaneError.invalidInput { return nil }
            }
            let run = RoutineRunRecord(routineID: id, projectID: projectID, summary: "Running \(routine.title)…")
            try insertRoutineRun(run)
            let input = routine // A claim must not erase the previous observation supplied to the planner.
            routine.lastRunAt = run.startedAt
            routine.lastRunStatus = run.status
            routine.nextRunAt = nil
            try updateRoutine(routine)
            return (input, run, lease)
        }
    }

    func finishRoutine(_ run: RoutineRunRecord, pause: Bool, preserveDeadline: Date? = nil) throws {
        try inTransaction {
            guard var latest = try fetchRoutine(id: run.routineID) else { return }
            try clearGoalPatches(projectID: run.projectID)
            try updateRoutineRun(run)
            if latest.chatAction != nil && (run.status != "completed" || latest.lastRunSummary != run.summary) {
                let label = run.status == "advanced" ? "Patch verified" : run.status.capitalized
                try insertChatMessage(ChatMessage(projectID: run.projectID, channelKind: .crew,
                    senderKind: .system, senderName: latest.title,
                    content: "\(label) · \(latest.title)\n\n" + String(run.summary.prefix(4000))))
            }
            latest.lastRunAt = run.startedAt
            latest.lastRunStatus = run.status
            latest.lastRunSummary = String(run.summary.prefix(4000))
            if pause { latest.isEnabled = false }
            latest.nextRunAt = latest.isEnabled && latest.triggerKind == .schedule
                ? (preserveDeadline ?? latest.schedule.nextFireDate(after: run.completedAt ?? Date())) : nil
            latest.updatedAt = Date()
            try updateRoutine(latest)
            // Saving an optional presentation must never undo the authoritative execution receipt.
            do { try publishGoal(latest) }
            catch {
                FileHandle.standardError.write(Data("Could not publish the goal artifact. The run is saved in History.\n".utf8))
            }
        }
    }

    // A dead process may have written files. Never silently replay that run.
    func recoverInterruptedRoutines() throws {
        guard path != ":memory:" else { return }
        try inTransaction {
            let stmt = try prepare("""
                SELECT id, routine_id, project_id, started_at, completed_at, status, summary, receipt_relative_path
                FROM routine_runs WHERE status = 'running'
                """)
            defer { sqlite3_finalize(stmt) }
            var interrupted: [RoutineRunRecord] = []
            while sqlite3_step(stmt) == SQLITE_ROW { interrupted.append(try decodeRoutineRunRow(stmt)) }
            for var run in interrupted {
                guard let lease = try RoutineLease(database: path, projectID: run.projectID) else { continue }
                defer { withExtendedLifetime(lease) {} }
                run.completedAt = Date()
                run.status = "interrupted"
                run.summary = "The runner stopped unexpectedly. Inspect the workspace before resuming."
                try finishRoutine(run, pause: true)
            }
        }
    }
}
