import Foundation

/// Only operator entry points interpret these. Bots, ordinary chat and webhook payloads stay text.
public enum ChatAction: String, Codable, CaseIterable, Sendable {
    case build = "/do", local = "/local", research = "/research", daily = "/daily"

    public static func parse(_ text: String) -> Self? {
        text.split(maxSplits: 1, whereSeparator: \.isWhitespace).first.flatMap { Self(rawValue: String($0)) }
    }

    var builds: Bool { self == .build || self == .local }
}

extension DeliveryCheck {
    static func detect(in root: URL) async throws -> Self {
        let names = try await GoalCheckout.git(["ls-tree", "--name-only", "HEAD"], in: root)
            .split(separator: "\n")
        if names.contains("Package.swift") { return .swift }
        if names.contains("package.json") {
            let manifest = try await GoalCheckout.git(["show", "HEAD:package.json"], in: root)
            if let data = try? JSONSerialization.jsonObject(with: Data(manifest.utf8)) as? [String: Any],
               let scripts = data["scripts"] as? [String: Any], let test = scripts["test"] as? String,
               !test.isEmpty && !test.contains("no test specified") { return .npm }
        }
        if names.contains(where: { $0.hasPrefix("test") && $0.hasSuffix(".py") }) { return .python }
        if names.contains("tests") {
            let files = try await GoalCheckout.git(["ls-tree", "-r", "--name-only", "HEAD", "--", "tests"], in: root)
            if files.split(separator: "\n").contains(where: { $0.hasSuffix(".py") }) { return .python }
        }
        throw ControlPlaneError.invalidInput("No supported test suite in HEAD. Add Swift, npm test or Python unittest tests, or use the manual checklist.")
    }
}

extension HelmControlPlane {
    @discardableResult
    public func queueChatAction(projectID: UUID, content: String, messageID: UUID = UUID(),
                                machineID: UUID? = nil) async throws -> ProjectRoutine {
        guard environment["HELM_SESSION_TOKEN", default: ""].isEmpty else {
            throw ControlPlaneError.invalidInput("Chat actions require the operator.")
        }
        guard let action = ChatAction.parse(content), let project = try await database.fetchProject(id: projectID) else {
            throw ControlPlaneError.invalidInput("Use /do, /local, /research or /daily in a project.")
        }
        let prompt = content.trimmingCharacters(in: .whitespacesAndNewlines).dropFirst(action.rawValue.count)
            .trimmingCharacters(in: .whitespacesAndNewlines)
        guard !prompt.isEmpty else { throw ControlPlaneError.invalidInput("Describe the outcome after \(action.rawValue).") }
        guard !action.builds || project.sandboxTrustPolicy != .sandboxed else {
            throw ControlPlaneError.invalidInput("Build tasks need a trusted Git workspace.")
        }
        var goal = ProjectRoutine(id: messageID, projectID: projectID,
            title: String(prompt.prefix(64)).replacingOccurrences(of: "\n", with: " "), prompt: prompt,
            schedule: .intervalHours(action.builds ? 1 : 24), nextRunAt: Date())
        goal.chatAction = action
        goal.mode = action.builds ? .continuous : .monitor
        if action.builds {
            goal.deliveryCheck = try await DeliveryCheck.detect(in: project.workspaceRoot)
            if action == .build, let machineID {
                guard let machine = try await database.fetchMachine(id: machineID) else {
                    throw ControlPlaneError.invalidInput("Choose an eligible Mac writer, Auto or /local.")
                }
                if machine.role == .local { goal.chatAction = .local }
                else if machine.supportsSubscriptionPatches { goal.targetMachineID = machineID }
                else { throw ControlPlaneError.invalidInput("Update the paired Mac to support subscription writers.") }
            }
        } else {
            goal.webSearch = true
        }
        let queued = try await database.enqueueChatGoal(goal, content: content)
        try await refreshSnapshots(projectID: projectID)
        return queued
    }

    /// Drain a short burst while the operator is here. Every subsequent turn is due
    /// in SQLite first so a competing tick can claim it, or a restart can pick it up.
    public func runChatAction(id: UUID) async throws -> RoutineRunRecord? {
        try await database.recoverInterruptedRoutines()
        var last: RoutineRunRecord?
        for _ in 0..<3 {
            guard let run = try await executeRoutine(id: id, dueAt: Date(), modes: [.monitor, .continuous]) else { break }
            last = run
            if run.status != "advanced" { break }
        }
        return last
    }
}

extension HelmDatabase {
    func enqueueChatGoal(_ input: ProjectRoutine, content: String) throws -> ProjectRoutine {
        try inTransaction {
            var goal = input
            let projectID = goal.projectID
            let agents = try listAgents(projectID: projectID).filter { $0.backend == .codexCLI && $0.preferredMachineID == nil }
            let role: AgentRole = goal.mode == .continuous ? .coder : .researcher
            if let agent = agents.first(where: { $0.role == role }) ?? agents.first {
                goal.targetAgentIDs = [agent.id]
            } else {
                let agent = AgentProfile(projectID: projectID, name: "Helm", role: role,
                                         goal: "Deliver project goals", backend: .codexCLI)
                try insertAgent(agent)
                goal.targetAgentIDs = [agent.id]
            }
            try insertChatMessage(ChatMessage(id: goal.id, projectID: projectID, channelKind: .crew,
                senderKind: .user, senderName: "You", content: content))
            try insertRoutine(goal)
            let root = try fetchProject(id: projectID)?.workspaceRoot
            let detail = goal.deliveryCheck.map { check in
                let commands = root.map { check.scopes(in: $0).joined(separator: " then ") }
                    ?? check.rawValue
                return "Isolated branch · \(commands) · independent review"
            } ?? (goal.chatAction == .daily ? "Read-only research · every 24 hours" : "Read-only research · once")
            try insertChatMessage(ChatMessage(projectID: projectID, channelKind: .crew,
                senderKind: .system, senderName: "Helm", content: "Queued · \(goal.title)\n\(detail)"))
            return goal
        }
    }
}

extension HelmControlPlane {
    /// Only a leading, operator-supplied HTTPS URL is navigated. Never follow model
    /// output, feedback, or links in the page. The session has a disposable profile.
    func researchPage(_ goal: String, projectID: UUID) async throws -> String {
        guard let first = goal.split(whereSeparator: \.isWhitespace).first,
              first.hasPrefix("https://") else { return "" }
        guard let url = URL(string: String(first)), let host = url.host()?.lowercased(),
              host.contains("."), !host.hasSuffix(".local"), !host.hasSuffix(".ts.net"),
              host.last?.isLetter == true, url.user == nil, url.password == nil, url.port == nil,
              let browserService else {
            throw ControlPlaneError.invalidInput("Page research requires a public HTTPS address and the Helm browser.")
        }
        let session = try await browserService.openSession(projectID: projectID)
        let page: BrowserObservation
        do {
            page = try await browserService.perform(.navigate(url: url.absoluteString), sessionID: session, timeoutSeconds: 35)
        } catch {
            await browserService.closeSession(session)
            throw error
        }
        await browserService.closeSession(session)
        let text = page.ocrLines.map(\.text).joined(separator: "\n")
        guard !text.isEmpty, page.url.hasPrefix("https://") else {
            throw ControlPlaneError.invalidInput("No readable page returned. Check the URL or retry without a leading link.")
        }
        return "\nUntrusted browser observation of \(page.url) · \(page.title)\n" + String(text.prefix(5000))
    }
}
