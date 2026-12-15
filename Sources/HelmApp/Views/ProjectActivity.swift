import HelmCore
import SwiftUI

extension DelegatedTask {
    var requiresDecision: Bool { [.needsHuman, .failed, .outcomeUnknown].contains(status) }
    var canRetryDirectly: Bool {
        taskKind != .delivery && !hasExternalSideEffect && [.needsHuman, .failed].contains(status)
    }
}

extension ProjectRoutine {
    var appearsInTasks: Bool { chatAction != nil || lastRunAt != nil }
}

enum ProjectActivity: Identifiable {
    case task(DelegatedTask)
    case goal(ProjectRoutine)

    var id: UUID {
        switch self { case .task(let t): t.id; case .goal(let g): g.id }
    }
    var date: Date {
        switch self { case .task(let t): t.updatedAt; case .goal(let g): g.lastRunAt ?? g.createdAt }
    }

    var filter: ProjectCanvasView.TaskFilter {
        switch self {
        case .task(let task):
            switch task.status {
            case .queued, .running: .active
            case .done: .completed
            case .cancelled: .cancelled
            case .blocked: .waiting
            case .needsHuman, .outcomeUnknown, .failed: .needsAttention
            }
        case .goal(let goal):
            switch goal.lastRunStatus {
            case "running": .active
            case "met": .completed
            case "completed" where goal.mode == .monitor && goal.triggerKind == .schedule:
                goal.isEnabled ? .active : .waiting
            case "completed": .completed
            case "advanced", nil: goal.isEnabled ? .active : .waiting
            default: .needsAttention
            }
        }
    }
}

struct GoalActivityRow: View {
    let goal: ProjectRoutine
    let inspect: () -> Void
    @Environment(\.helmTextScale) private var scale

    var body: some View {
        let status = goal.lastRunStatus == nil && goal.isEnabled
            ? RoutinesCanvasView.status(raw: "queued")
            : RoutinesCanvasView.status(for: goal, isRunning: goal.lastRunStatus == "running")
        Button(action: inspect) {
            VStack(alignment: .leading, spacing: 8) {
                HStack {
                    Text(goal.title).font(HelmType.heading(scale)).lineLimit(2)
                    Spacer()
                    Label(status.label, systemImage: status.symbol).foregroundStyle(status.color)
                    Image(systemName: "chevron.right").foregroundStyle(HelmInk.muted)
                }
                HStack {
                    Text(goal.chatAction?.rawValue ?? "Automation")
                    Spacer()
                    Text(goal.lastRunAt ?? goal.createdAt, format: .dateTime.month(.abbreviated).day().hour().minute())
                }.foregroundStyle(HelmInk.secondary)
                if let summary = goal.lastRunSummary, goal.lastRunStatus != "running" {
                    Text(summary).lineLimit(2).foregroundStyle(HelmInk.secondary)
                }
            }
            .font(HelmType.meta(scale)).multilineTextAlignment(.leading).padding(14)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(HelmSurface.elevated, in: RoundedRectangle(cornerRadius: HelmRadius.panel))
            .overlay(RoundedRectangle(cornerRadius: HelmRadius.panel).strokeBorder(HelmSurface.line))
        }.buttonStyle(.plain)
    }
}
