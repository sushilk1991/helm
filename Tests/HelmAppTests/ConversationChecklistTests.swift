import Foundation
@testable import HelmAppCore
import HelmCore
import Testing

struct ConversationChecklistTests {
    @MainActor @Test func keepsAllTenItemsWithoutMixingDirectMessagesOrOlderBatches() {
        let project = UUID(), agent = UUID(), batch = UUID()
        var items: [DelegatedTask] = []
        for index in 0..<10 {
            let parent: UUID? = index == 0 ? nil : batch
            let id = index == 0 ? batch : UUID()
            items.append(DelegatedTask(id: id, projectID: project,
                parentTaskID: parent, assignedAgentID: agent,
                title: "Item \(index)", instructions: "", status: index < 7 ? .done : .blocked,
                createdAt: Date(timeIntervalSince1970: Double(index)), taskKind: .delivery))
        }
        let direct = DelegatedTask(projectID: project, assignedAgentID: agent,
            title: "Private", instructions: "", status: .running, taskKind: .chat)
        let older = DelegatedTask(projectID: project, assignedAgentID: agent, title: "Earlier", instructions: "",
            status: .done, taskKind: .delivery)
        let cancelled = DelegatedTask(projectID: project, assignedAgentID: agent, title: "Cancelled",
            instructions: "", status: .cancelled)
        items[7].status = .outcomeUnknown
        let history = [direct, cancelled, older] + items.reversed()
        #expect(ConversationChecklist.items(history, channel: .crew) == items)
        #expect(ConversationChecklist.items(history, channel: .direct(agentID: agent)) == [direct])
    }
}
