import Foundation
@testable import HelmAppCore
import HelmCore
import Testing

struct MonitorHistoryTests {
    private static let base = Date(timeIntervalSince1970: 1_800_000_000)
    private let projectID = UUID()
    private let routineID = UUID()

    private func at(_ seconds: TimeInterval) -> Date {
        Self.base.addingTimeInterval(seconds)
    }

    private func makeRoutine(
        lastRunAt: Date? = nil,
        status: String? = nil,
        summary: String? = nil
    ) -> ProjectRoutine {
        var routine = ProjectRoutine(
            projectID: projectID,
            title: "Watch CI",
            prompt: "Report changes since the last check.",
            schedule: .manual,
            lastRunAt: lastRunAt,
            lastRunStatus: status,
            lastRunSummary: summary
        )
        routine.mode = .monitor
        return routine
    }

    private func makeRun(
        _ seconds: TimeInterval,
        status: String = "completed",
        summary: String,
        receipt: String? = nil
    ) -> RoutineRunRecord {
        let startedAt = at(seconds)
        return RoutineRunRecord(
            routineID: routineID,
            projectID: projectID,
            startedAt: startedAt,
            completedAt: startedAt.addingTimeInterval(20),
            status: status,
            summary: summary,
            receiptRelativePath: receipt
        )
    }

    @Test("Unchanged checks keep the Checked date separate from the finding's first matching run")
    func unchangedFindingUsesFirstConsecutiveMatchingRun() {
        let runs = [
            makeRun(300, summary: "Build is green"),
            makeRun(200, summary: "Build is green"),
            makeRun(100, summary: "One new failing test", receipt: ".helm/routines/check.md"),
        ]
        let history = MonitorHistory.resolve(
            routine: makeRoutine(lastRunAt: at(300), status: "completed", summary: "Build is green"),
            runs: runs
        )

        #expect(history.kind == .finding)
        #expect(history.checkedAt == at(300))
        #expect(history.summary == "Build is green")
        #expect(history.isUnchanged)
        #expect(history.findingSince == at(200))
        #expect(!history.isLowerBound)
        #expect(history.priorChange?.startedAt == at(100))
        #expect(history.priorChange?.summary == "One new failing test")
        #expect(history.priorChange?.receiptRelativePath == ".helm/routines/check.md")
    }

    @Test("A changed finding is dated to its latest check and keeps the prior change")
    func changedFindingKeepsPriorChange() {
        let history = MonitorHistory.resolve(
            routine: makeRoutine(lastRunAt: at(200), status: "completed", summary: "Build is green"),
            runs: [
                makeRun(200, summary: "Build is green"),
                makeRun(100, summary: "One new failing test"),
            ]
        )

        #expect(history.kind == .finding)
        #expect(history.checkedAt == at(200))
        #expect(!history.isUnchanged)
        #expect(history.findingSince == at(200))
        #expect(history.priorChange?.startedAt == at(100))
        #expect(history.priorChange?.summary == "One new failing test")
    }

    @Test("A failure is distinct from the finding and keeps the last finding accessible")
    func failureIsDistinctFromFinding() {
        let history = MonitorHistory.resolve(
            routine: makeRoutine(lastRunAt: at(300), status: "failed", summary: "Timed out reading CI"),
            runs: [
                makeRun(300, status: "failed", summary: "Timed out reading CI"),
                makeRun(200, summary: "Build is green"),
                makeRun(100, summary: "Build is green"),
            ]
        )

        #expect(history.kind == .failure)
        #expect(history.latestStatus == "failed")
        #expect(history.checkedAt == at(300))
        #expect(history.summary == "Timed out reading CI")
        #expect(!history.isUnchanged)
        #expect(history.findingSince == nil)
        #expect(history.lastFinding?.startedAt == at(200))
        #expect(history.lastFinding?.summary == "Build is green")
    }

    @Test("A failure breaks the consecutive matching chain without becoming a finding")
    func failureBreaksConsecutiveChain() {
        let history = MonitorHistory.resolve(
            routine: makeRoutine(lastRunAt: at(300), status: "completed", summary: "Build is green"),
            runs: [
                makeRun(300, summary: "Build is green"),
                makeRun(200, status: "failed", summary: "Timed out reading CI"),
                makeRun(100, summary: "One new failing test"),
            ]
        )

        #expect(history.kind == .finding)
        #expect(history.checkedAt == at(300))
        #expect(!history.isUnchanged)
        #expect(history.findingSince == at(300))
        #expect(history.priorChange?.startedAt == at(100))
        #expect(history.priorChange?.summary == "One new failing test")
    }

    @Test("Full partial history reports an explicit lower bound only when the oldest loaded run matches")
    func partialHistoryReportsLowerBound() {
        let matchingRuns = [
            makeRun(300, summary: "Build is green"),
            makeRun(200, summary: "Build is green"),
            makeRun(100, summary: "Build is green"),
        ]
        let partial = MonitorHistory.resolve(
            routine: makeRoutine(lastRunAt: at(300), status: "completed", summary: "Build is green"),
            runs: matchingRuns,
            historyLimit: 3
        )
        #expect(partial.isUnchanged)
        #expect(partial.isLowerBound)
        #expect(partial.findingSince == at(100))
        #expect(partial.priorChange == nil)

        let complete = MonitorHistory.resolve(
            routine: makeRoutine(lastRunAt: at(300), status: "completed", summary: "Build is green"),
            runs: matchingRuns,
            historyLimit: 4
        )
        #expect(complete.isUnchanged)
        #expect(!complete.isLowerBound)
        #expect(complete.findingSince == at(100))

        let bounded = MonitorHistory.resolve(
            routine: makeRoutine(lastRunAt: at(300), status: "completed", summary: "Build is green"),
            runs: [
                makeRun(300, summary: "Build is green"),
                makeRun(200, summary: "Build is green"),
                makeRun(100, summary: "One new failing test"),
            ],
            historyLimit: 3
        )
        #expect(bounded.isUnchanged)
        #expect(!bounded.isLowerBound)
        #expect(bounded.findingSince == at(200))
        #expect(bounded.priorChange?.startedAt == at(100))
    }

    @Test("Stale cached runs never override the routine's newer Checked date")
    func staleCachedRunsFallBackToRoutineMetadata() {
        let history = MonitorHistory.resolve(
            routine: makeRoutine(lastRunAt: at(400), status: "completed", summary: "New finding"),
            runs: [makeRun(300, summary: "Old finding")]
        )

        #expect(history.kind == .finding)
        #expect(history.checkedAt == at(400))
        #expect(history.summary == "New finding")
        #expect(!history.isUnchanged)
        #expect(history.findingSince == nil)
        #expect(history.priorChange?.startedAt == at(300))
    }

    @Test("Routine metadata alone stays accurate without claiming unchanged history")
    func noRunsFallsBackToLatestMetadata() {
        let history = MonitorHistory.resolve(
            routine: makeRoutine(lastRunAt: at(100), status: "completed", summary: "Build is green"),
            runs: []
        )

        #expect(history.kind == .finding)
        #expect(history.checkedAt == at(100))
        #expect(history.summary == "Build is green")
        #expect(!history.isUnchanged)
        #expect(history.findingSince == nil)
        #expect(history.priorChange == nil)
    }

    @Test("Running checks show the started check time and keep the last finding")
    func runningCheckKeepsLastFinding() {
        let history = MonitorHistory.resolve(
            routine: makeRoutine(lastRunAt: at(200), status: "running"),
            runs: [
                makeRun(200, status: "running", summary: "Running Watch CI…"),
                makeRun(100, summary: "Build is green"),
            ]
        )

        #expect(history.kind == .running)
        #expect(history.checkedAt == at(200))
        #expect(history.lastFinding?.startedAt == at(100))
        #expect(history.lastFinding?.summary == "Build is green")
    }

    @Test("Runs are normalized to newest first before computing the matching chain")
    func unsortedRunsAreNormalized() {
        let history = MonitorHistory.resolve(
            routine: makeRoutine(lastRunAt: at(300), status: "completed", summary: "Build is green"),
            runs: [
                makeRun(100, summary: "Build is green"),
                makeRun(300, summary: "Build is green"),
                makeRun(200, summary: "Build is green"),
            ]
        )

        #expect(history.checkedAt == at(300))
        #expect(history.isUnchanged)
        #expect(history.findingSince == at(100))
    }

    @Test("History refresh only loads missing or stale runs for visible history")
    func refreshOnlyWhenCachedHistoryLags() {
        let routine = makeRoutine(lastRunAt: at(200), status: "completed", summary: "Build is green")
        #expect(RoutinesCanvasView.needsHistoryRefresh(routine: routine, runs: []))
        #expect(RoutinesCanvasView.needsHistoryRefresh(routine: routine, runs: [makeRun(100, summary: "Old")]))
        #expect(!RoutinesCanvasView.needsHistoryRefresh(routine: routine, runs: [makeRun(200, summary: "Build is green")]))

        let runningRoutine = makeRoutine(lastRunAt: at(200), status: "completed", summary: "Build is green")
        #expect(RoutinesCanvasView.needsHistoryRefresh(
            routine: runningRoutine,
            runs: [makeRun(200, status: "running", summary: "Running Watch CI…")]
        ))

        var chat = routine
        chat.mode = .chat
        #expect(RoutinesCanvasView.needsHistoryRefresh(routine: chat, runs: [makeRun(200, status: "running", summary: "")]))

        var noRun = routine
        noRun.lastRunAt = nil
        #expect(!RoutinesCanvasView.needsHistoryRefresh(routine: noRun, runs: []))
    }
}
