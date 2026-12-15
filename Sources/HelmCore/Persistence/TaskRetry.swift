import Foundation
import SQLite3

/// A retry may release dependents, but must never launch unrelated queued work.
struct TaskRetry: Sendable {
    let taskID: UUID
    let machineID: UUID?
    let scope: Set<UUID>
}

extension HelmDatabase {
    func claimRetry(projectID: UUID, taskID: UUID, machineID: UUID?, expectedAlert: UUID? = nil) throws -> TaskRetry {
        try inTransaction {
            guard let project = try fetchProject(id: projectID), project.status != .running,
                  var task = try fetchTask(id: taskID), task.projectID == projectID,
                  task.taskKind != .delivery, [.needsHuman, .failed, .blocked].contains(task.status),
                  !task.hasExternalSideEffect else {
                throw ControlPlaneError.invalidInput("This task cannot be retried directly. Check its current status and decisions.")
            }
            let tasks = try listTasks(projectID: projectID)
            let done = Set(tasks.filter { $0.status == .done }.map(\.id))
            guard done.isSuperset(of: task.waitingOn) else {
                throw ControlPlaneError.invalidInput("Finish the prerequisite tasks first.")
            }
            guard !tasks.contains(where: { $0.status == .running }), try !hasRunningRoutine(projectID: projectID) else {
                throw ControlPlaneError.invalidInput("Work is still running. Wait for it to finish before retrying.")
            }
            let holds = try listExceptions(projectID: projectID, openOnly: true)
            guard holds.count <= 1, expectedAlert == nil || holds.first?.id == expectedAlert,
                  holds.allSatisfy({ $0.taskID == taskID && $0.suggestedOptions.contains("retry") }) else {
                throw ControlPlaneError.invalidInput("Review the project’s outstanding decisions first.")
            }
            if let hold = holds.first { _ = try resolveDurableException(id: hold.id, resolution: .retry) }
            let stmt = try prepare("SELECT machine_id FROM dispatch_outbox WHERE task_id = ? ORDER BY created_at DESC LIMIT 1")
            defer { sqlite3_finalize(stmt) }
            try bindText(stmt, index: 1, value: taskID.uuidString)
            let previous = sqlite3_step(stmt) == SQLITE_ROW ? columnText(stmt, index: 0).flatMap(UUID.init(uuidString:)) : nil
            var scope: Set<UUID> = [taskID]
            if task.taskKind == .goal {
                var downstream: [UUID: [UUID]] = [:]
                for item in tasks where item.taskKind == .goal && item.status == .blocked {
                    for dep in item.waitingOn { downstream[dep, default: []].append(item.id) }
                }
                var queue = [taskID]
                while let id = queue.popLast() {
                    for child in downstream[id] ?? [] where scope.insert(child).inserted { queue.append(child) }
                }
            }
            task.status = .queued
            task.attemptCount = 0
            task.startedAt = nil
            task.completedAt = nil
            task.errorSummary = nil
            task.resultSummary = nil
            task.updatedAt = Date()
            try updateTask(task)
            try updateAgentState(id: task.assignedAgentID, state: .idle)
            try updateProjectStatus(id: projectID, status: .running)
            try appendEvent(RunEvent(projectID: projectID, agentID: task.assignedAgentID, taskID: taskID,
                kind: .taskSelfCorrected, summary: "Operator retried the original task.", trustLevel: .humanAuthoritative))
            return TaskRetry(taskID: taskID, machineID: machineID ?? previous, scope: scope)
        }
    }
}
