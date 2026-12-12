import CryptoKit
import Foundation

/// The Mac chooses what may be retried. A phone can only confirm that exact plan.
struct ProjectRecovery: Encodable {
    let retryIDs: [UUID]
    let revision: String

    init?(_ project: Project, tasks: [DelegatedTask], holds: [ExceptionAlert]) {
        guard [.paused, .failed, .idle].contains(project.status), holds.isEmpty else { return nil }
        let pending = tasks.filter { ![.done, .cancelled, .failed].contains($0.status) }
        guard !pending.isEmpty, pending.allSatisfy({
            $0.taskKind == .goal && ($0.status == .blocked || $0.status == .queued)
        }) else { return nil }
        let prerequisites = Set(pending.flatMap(\.waitingOn))
        let retry = tasks.filter { prerequisites.contains($0.id) && [.failed, .cancelled].contains($0.status) }
        let done = Set(tasks.filter { $0.status == .done }.map(\.id))
        guard pending.allSatisfy({ $0.status != .queued || done.isSuperset(of: $0.waitingOn) }),
              retry.allSatisfy({ $0.taskKind == .goal && !$0.hasExternalSideEffect && done.isSuperset(of: $0.waitingOn) }),
              !retry.isEmpty || pending.contains(where: { done.isSuperset(of: $0.waitingOn) }),
              var data = try? HelmJSON.makeEncoder(prettyPrinted: false).encode(tasks),
              let context = try? HelmJSON.makeEncoder(prettyPrinted: false).encode(project) else { return nil }
        data.append(context)
        retryIDs = retry.map(\.id)
        revision = Data(SHA256.hash(data: data)).base64EncodedString()
    }
}

extension HelmDatabase {
    func claimRecovery(_ id: UUID, revision: String) throws -> Bool {
        try inTransaction {
            guard let project = try fetchProject(id: id) else { return false }
            let tasks = try listTasks(projectID: id)
            let holds = try listExceptions(projectID: id, openOnly: true)
            guard let plan = ProjectRecovery(project, tasks: tasks, holds: holds),
                  plan.revision == revision else { return false }
            let retry = Set(plan.retryIDs)
            for var task in tasks where retry.contains(task.id) {
                task.status = .queued
                task.attemptCount = 0
                task.startedAt = nil
                task.completedAt = nil
                task.errorSummary = nil
                task.resultSummary = nil
                task.updatedAt = .now
                try updateTask(task)
                try updateAgentState(id: task.assignedAgentID, state: .idle)
                try appendEvent(RunEvent(projectID: id, agentID: task.assignedAgentID, taskID: task.id,
                    kind: .taskSelfCorrected, summary: "Operator retried prerequisite from Helm Remote.",
                    trustLevel: .humanAuthoritative))
            }
            try updateProjectStatus(id: id, status: .running)
            return true
        }
    }
}
