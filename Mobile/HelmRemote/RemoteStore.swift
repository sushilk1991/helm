import Foundation
import Observation

struct Review: Identifiable {
    let id = UUID()
    let project: Fleet.Project
    let decision: Decision
    let jobs: [Job]
    let action: Resolution
}

@MainActor @Observable
final class RemoteStore: Identifiable {
    let id: String
    private let hub: Hub
    var name: String {
        fleet?.hubName ?? origin.flatMap { URL(string: $0)?.host?.split(separator: ".").first.map(String.init) } ?? "Mac"
    }
    private var revision = 0
    private(set) var demo = false
    private(set) var ready = false
    private(set) var busy = false
    private(set) var refreshing = false
    private(set) var origin: String?
    private(set) var fleet: Fleet?
    private(set) var goals: GoalBoard?
    private(set) var error: HubError?
    private(set) var notice: String?

    init(id: String = "hub", new: Bool = false) {
        self.id = id
        hub = Hub(account: id)
        ready = new
        #if DEBUG
        if ProcessInfo.processInfo.arguments.contains("--demo") {
            demo = true
            ready = true
            let sample = ProcessInfo.processInfo.arguments.contains("--blocked") ? Fleet.blockedSample : Fleet.sample
            fleet = sample
            goals = sample.projects.first.map(GoalBoard.sample)
        }
        #endif
    }

    func monitor() async {
        guard !demo else { return }
        if !ready {
            error = nil
            do {
                origin = try await hub.restore()
                ready = true
            } catch {
                self.error = .keychain
                return
            }
        }
        while !Task.isCancelled {
            await refresh()
            do { try await Task.sleep(for: .seconds(15)) } catch { return }
        }
    }

    func pair(_ address: String, code: String) async {
        guard ready, !demo, !busy, origin == nil else { return }
        busy = true
        error = nil
        do { origin = try await hub.pair(address: address, code: code) }
        catch { self.error = error as? HubError ?? .unavailable }
        busy = false
        await refresh()
    }

    func disconnect() async {
        guard !busy, !demo else { return }
        busy = true
        revision += 1
        refreshing = false
        defer { busy = false }
        do {
            try await hub.disconnect()
            origin = nil
            fleet = nil
            goals = nil
            notice = nil
            error = nil
            ready = true
        } catch { self.error = .keychain }
    }

    func refresh() async {
        guard origin != nil, !refreshing, !busy else { return }
        refreshing = true
        let current = revision
        defer { if current == revision { refreshing = false } }
        do {
            let snapshot = try await hub.snapshot()
            // Goals are optional: an older hub without them must not turn into a pairing error.
            let board = try? await hub.goals()
            guard current == revision, !Task.isCancelled else { return }
            fleet = snapshot
            goals = board
            error = nil
        } catch {
            guard current == revision, !Task.isCancelled else { return }
            self.error = error as? HubError ?? .unavailable
        }
    }

    func recover(_ project: Fleet.Project) async {
        guard let plan = project.recovery, !busy, error == nil else { return }
        guard !demo else { notice = "Demo only. Nothing was sent."; return }
        busy = true
        revision += 1
        refreshing = false
        notice = nil
        do {
            try await hub.recover(project: project.id, revision: plan.revision)
            notice = "The Mac accepted the request to resume this project."
        } catch HubError.refused {
            notice = "The project changed. Review the updated tasks."
        } catch {
            notice = "Couldn’t confirm the restart. Check the project before retrying."
        }
        busy = false
        await refresh()
    }

    func control(_ goal: Goal, _ action: GoalAction) async {
        guard !demo else {
            notice = "Demo only. Nothing was sent."
            return
        }
        guard origin != nil, !busy, error == nil, goal.controls.contains(action) else { return }
        busy = true
        revision += 1  // Ignore an older background refresh, even if it finishes after the POST.
        refreshing = false
        notice = nil
        defer { busy = false }
        do {
            let updated = try await hub.control(goal.id, action)
            goals = goals?.replacing(updated)
            notice = action.receipt(updated)
        } catch HubError.unauthorized {
            error = .unauthorized
        } catch {
            notice = (error as? HubError ?? .unavailable).rawValue
        }
        if let board = try? await hub.goals() { goals = board }
    }

    /// One run's complete result, fetched on demand so the goal board stays small.
    func result(goal: UUID, run: UUID) async throws -> String {
        guard origin != nil else { throw HubError.unauthorized }
        return try await hub.result(goal: goal, run: run)
    }

    func confirm(_ review: Review) async {
        guard !demo else {
            notice = "Demo only. Nothing was sent."
            return
        }
        guard origin != nil, !busy, error == nil else { return }
        busy = true
        revision += 1  // Ignore an older background refresh, even if it finishes after the POST.
        refreshing = false
        notice = nil
        defer { busy = false }
        let decision = review.decision
        do {
            let fresh = try await hub.snapshot()
            fleet = fresh
            guard fresh.projects.contains(where: { $0.id == review.project.id && $0.name == review.project.name }),
                  fresh.decisions(review.project.id).contains(decision),
                  decision.actions.contains(review.action),
                  fresh.affected(by: decision) == review.jobs else {
                notice = HubError.changed.rawValue
                return
            }
            do {
                try await hub.resolve(decision, action: review.action)
                notice = "Hub confirmed “\(review.action.rawValue.capitalized)” for \(decision.title)"
            } catch {
                notice = HubError.uncertain.rawValue
            }
            fleet = try await hub.snapshot()
        } catch { self.error = error as? HubError ?? .unavailable }
    }
}
