import Foundation

// Decode only the fields the phone uses. In particular, never adopt the hubURL
// advertised in a snapshot in place of the HTTPS origin the user paired with.
struct Fleet: Decodable, Sendable {
    let hubName: String
    let generatedAt: Date
    let projects: [Project]
    let tasksByProject: [String: [Job]]
    let openExceptionsByProject: [String: [Decision]]
    let liveActivities: [Activity]

    struct Project: Decodable, Identifiable, Sendable {
        let id: UUID
        let name: String
        var recovery: Recovery? = nil
    }

    struct Recovery: Decodable, Equatable, Sendable {
        let retryIDs: [UUID]
        let revision: String
    }

    struct Activity: Decodable, Sendable {
        let taskID: UUID?
        let agentName, machineName, latestStep: String
        let isRunning: Bool
    }

    func jobs(_ project: UUID) -> [Job] {
        tasksByProject[project.uuidString] ?? []
    }

    func decisions(_ project: UUID) -> [Decision] {
        (openExceptionsByProject[project.uuidString] ?? []).filter {
            $0.status == "open" && $0.projectID == project
        }
    }

    // The last outstanding decision can also apply to other held tasks.
    func affected(by decision: Decision) -> [Job] {
        let others = decisions(decision.projectID).filter { $0.id != decision.id }
        let held = Set(others.compactMap(\.taskID))
        let tasks = jobs(decision.projectID)
        let batch = tasks.first { $0.id == decision.taskID && $0.taskKind == "delivery" }.map { $0.parentTaskID ?? $0.id }
        return tasks.filter {
            if let batch, $0.taskKind == "delivery", ($0.parentTaskID ?? $0.id) == batch,
               !["done", "failed", "cancelled"].contains($0.status) { return true }
            return $0.id == decision.taskID || ((decision.taskID == nil || others.isEmpty)
                && !held.contains($0.id) && ["needsHuman", "outcomeUnknown"].contains($0.status))
        }.sorted { $0.id.uuidString < $1.id.uuidString }
    }
}

struct Job: Decodable, Identifiable, Equatable, Sendable {
    let id: UUID
    var waitingOn: [UUID]? = nil
    var taskKind: String? = nil
    var parentTaskID: UUID? = nil
    let title, instructions, status: String
    let updatedAt: Date
    let attemptCount, maxAttempts: Int
    let hasExternalSideEffect: Bool
    let resultSummary, errorSummary: String?
    let artifactPaths: [String]
}

struct Decision: Decodable, Identifiable, Equatable, Sendable {
    let id, projectID: UUID
    let taskID, agentID: UUID?
    let status, title, severity, summary, diagnosticSummary: String
    let evidenceJSON: String?
    let suggestedOptions: [String]

    var actions: [Resolution] {
        suggestedOptions.isEmpty ? Resolution.allCases : suggestedOptions.compactMap(Resolution.init(rawValue:))
    }
}

enum Resolution: String, CaseIterable, Sendable {
    case approve, retry, abort

    var effect: String {
        switch self {
        case .approve: "This clears the hold and may grant requested capabilities to the agent."
        case .retry: "This resets the attempt count and can repeat work that already took effect."
        case .abort: "This cancels affected tasks, including remaining checklist items, and pauses the project. Changes stay on disk."
        }
    }
}

#if DEBUG
extension Fleet {
    static var blockedSample: Fleet {
        let first = Job(id: UUID(), taskKind: "goal", title: "Audit the existing release workflow",
                        instructions: "", status: "cancelled", updatedAt: .now, attemptCount: 1,
                        maxAttempts: 3, hasExternalSideEffect: false, resultSummary: nil,
                        errorSummary: "The browser timed out.", artifactPaths: [])
        let next = Job(id: UUID(), waitingOn: [first.id], taskKind: "goal", title: "Prepare the launch checklist",
                       instructions: "", status: "blocked", updatedAt: .now, attemptCount: 0,
                       maxAttempts: 3, hasExternalSideEffect: false, resultSummary: nil,
                       errorSummary: nil, artifactPaths: [])
        let project = Project(id: UUID(), name: "Atlas for iOS", recovery: .init(retryIDs: [first.id], revision: "demo"))
        return Fleet(hubName: "Studio", generatedAt: .now, projects: [project],
                     tasksByProject: [project.id.uuidString: [next, first]], openExceptionsByProject: [:], liveActivities: [])
    }

    static var sample: Fleet {
        let project = Project(id: UUID(), name: "Atlas for iOS")
        let key = project.id.uuidString
        func job(_ title: String, _ status: String, _ minutes: Int, _ summary: String? = nil) -> Job {
            Job(id: UUID(), title: title, instructions: title, status: status,
                updatedAt: Date.now.addingTimeInterval(-Double(minutes * 60)),
                attemptCount: status == "queued" ? 0 : 1, maxAttempts: 3,
                hasExternalSideEffect: status == "needsHuman", resultSummary: summary,
                errorSummary: nil, artifactPaths: status == "done" ? ["Reports/verification.md"] : [])
        }
        let previews = Job(id: UUID(), title: "Fix route previews in dark mode", instructions: """
            ## Check contrast
            Compare **day and night** themes for the map and the route card.

            - Verify the route line stays visible.
            - Keep the existing `RouteCard` layout.
            """, status: "done", updatedAt: .now.addingTimeInterval(-660), attemptCount: 1,
            maxAttempts: 3, hasExternalSideEffect: false, resultSummary: """
            ## Visual checks
            All **16 snapshots** matched. The route line now uses `routeAccent` in dark mode.

            | Screen | Day | Night |
            | --- | --- | --- |
            | Map | 4 passed | 4 passed |
            | Route card | 4 passed | 4 passed |

            ### Verification
            - [x] Check contrast on both themes
            - [x] Compare the saved [reference images](https://example.com/previews)

            ```sh
            swift test --filter RoutePreviewTests
            ```
            """, errorSummary: nil, artifactPaths: ["Reports/verification.md"])
        var release = job("Distribute the beta build", "needsHuman", 3)
        release.waitingOn = [previews.id]
        var tests = job("Verify offline map downloads", "running", 1)
        tests.waitingOn = [previews.id]
        let decision = Decision(
            id: UUID(), projectID: project.id, taskID: release.id, agentID: nil,
            status: "open", title: "Send build 42 to TestFlight?", severity: "attention",
            summary: "All 86 checks passed. The internal group has 12 testers.",
            diagnosticSummary: "Atlas 1.8.0 was signed and validated on Studio.",
            evidenceJSON: #"{"build":42,"group":"Internal","checksPassed":86}"#,
            suggestedOptions: ["approve", "retry", "abort"])
        return Fleet(hubName: "Studio", generatedAt: .now, projects: [project],
                     tasksByProject: [key: [
                        tests, release, job("Draft release notes", "queued", 4),
                        previews,
                        job("Migrate saved places", "done", 18, "All 240 fixtures migrated.")
                     ]], openExceptionsByProject: [key: [decision]],
                     liveActivities: [.init(taskID: tests.id, agentName: "Mira", machineName: "Studio",
                                            latestStep: "Testing resumes after a lost connection", isRunning: true)])
    }
}
#endif
