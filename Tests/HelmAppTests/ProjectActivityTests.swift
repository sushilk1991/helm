import Foundation
@testable import HelmAppCore
import HelmCore
import Testing

struct ProjectActivityTests {
    @Test @MainActor func waitingIsDistinctFromAnActionableDecision() {
        var task = DelegatedTask(projectID: UUID(), assignedAgentID: UUID(), title: "Read output",
                                 instructions: "Read", status: .blocked, waitingOn: [UUID()])
        #expect(ProjectActivity.task(task).filter == .waiting)
        #expect(!task.requiresDecision)
        #expect(!task.canRetryDirectly)
        task.status = .needsHuman
        #expect(ProjectActivity.task(task).filter == .needsAttention)
        #expect(task.requiresDecision)
        #expect(task.canRetryDirectly)
        task.status = .outcomeUnknown
        #expect(!task.canRetryDirectly)
    }
}
