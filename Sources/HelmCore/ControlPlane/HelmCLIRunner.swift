import Foundation

public struct CLIExecutionOutput: Sendable, Equatable {
    public let exitCode: Int32
    public let stdout: String
    public let stderr: String

    public init(exitCode: Int32, stdout: String, stderr: String) {
        self.exitCode = exitCode
        self.stdout = stdout
        self.stderr = stderr
    }
}

public enum HelmCLIRunner {
    public static func run(
        arguments: [String],
        environment: [String: String] = ProcessInfo.processInfo.environment,
        sandboxExecutorFactory: (@Sendable () -> (any SandboxExecutor)?)? = nil,
        browserServiceFactory: (@Sendable () -> (any BrowserOCRService)?)? = nil
    ) async -> CLIExecutionOutput {
        do {
            return try await dispatch(
                arguments: arguments,
                environment: environment,
                sandboxExecutorFactory: sandboxExecutorFactory,
                browserServiceFactory: browserServiceFactory
            )
        } catch {
            return CLIExecutionOutput(
                exitCode: 1,
                stdout: "",
                stderr: encodeErrorJSON(error.localizedDescription)
            )
        }
    }

    private static func dispatch(
        arguments: [String],
        environment: [String: String],
        sandboxExecutorFactory: (@Sendable () -> (any SandboxExecutor)?)?,
        browserServiceFactory: (@Sendable () -> (any BrowserOCRService)?)?
    ) async throws -> CLIExecutionOutput {
        guard !arguments.isEmpty else {
            return CLIExecutionOutput(exitCode: 2, stdout: "", stderr: encodeErrorJSON(usageText()))
        }

        if arguments.first == "--help" || arguments.first == "-h" || arguments.first == "help" {
            return CLIExecutionOutput(exitCode: 0, stdout: "{\"help\":true}", stderr: usageText())
        }

        let (dbPath, rest) = extractDBPath(from: arguments, environment: environment)
        guard let group = rest.first else {
            return CLIExecutionOutput(exitCode: 2, stdout: "", stderr: encodeErrorJSON("Missing subcommand.\n\(usageText())"))
        }

        let tail = Array(rest.dropFirst())
        // Security gate: scoped agent sessions (HELM_SESSION_TOKEN present) must NEVER
        // be able to approve their own human holds or alter project trust policy.
        let isScopedAgentCaller = !(environment["HELM_SESSION_TOKEN"]?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ?? true)
        if isScopedAgentCaller {
            if (group == "exceptions" && tail.first == "resolve")
                || (group == "project" && tail.first == "update-trust") {
                return CLIExecutionOutput(
                    exitCode: 1,
                    stdout: "",
                    stderr: encodeErrorJSON("Forbidden: scoped agent sessions cannot approve human holds or modify project trust policy.")
                )
            }
        }

        if group == "artifact" {
            guard !isScopedAgentCaller else { throw ControlPlaneError.invalidInput("Use the operator CLI for private artifacts.") }
            return try await handleArtifact(args: tail, dbPath: dbPath, browser: browserServiceFactory?())
        }
        if group == "loop" {
            guard !isScopedAgentCaller else { throw ControlPlaneError.invalidInput("Goal loops require the operator CLI.") }
            return try await handleLoop(args: tail, dbPath: dbPath, browser: browserServiceFactory?())
        }

        switch group {
        case "project":
            return try await handleProject(args: tail, dbPath: dbPath)
        case "agent":
            return try await handleAgent(args: tail, dbPath: dbPath)
        case "state":
            return try await handleState(args: tail, dbPath: dbPath)
        case "run":
            return try await handleRun(
                args: tail,
                dbPath: dbPath,
                environment: environment,
                sandboxExecutorFactory: sandboxExecutorFactory,
                browserServiceFactory: browserServiceFactory
            )
        case "exceptions":
            return try await handleExceptions(args: tail, dbPath: dbPath)
        case "chat":
            return try await handleChat(
                args: tail,
                dbPath: dbPath,
                environment: environment,
                sandboxExecutorFactory: sandboxExecutorFactory,
                browserServiceFactory: browserServiceFactory
            )
        case "work-feed":
            return try await handleWorkFeed(args: tail, dbPath: dbPath)
        case "tasks":
            return try await handleTasks(args: tail, dbPath: dbPath)
        case "sandbox", "browser":
            // The executable routes these commands to their linked modules before entering HelmCore.
            return CLIExecutionOutput(exitCode: 69, stdout: "{\"status\":\"not_implemented\"}",
                                      stderr: "Run this command through the helmctl executable.\n")
        default:
            return CLIExecutionOutput(exitCode: 2, stdout: "", stderr: encodeErrorJSON("Unknown command '\(group)'."))
        }
    }

    private static func artifactOwner(origin: String) async throws -> String {
        // A service can pin the owner's login at installation. The GUI Tailscale binary
        // is not guaranteed to run as a CLI from a background LaunchAgent.
        if let owner = ProcessInfo.processInfo.environment["HELM_ARTIFACT_OWNER"], !owner.isEmpty {
            return owner
        }
        guard let cli = TailscaleDiscovery.resolveCLIPath() else {
            throw ControlPlaneError.invalidInput("Install Tailscale or configure HELM_ARTIFACT_OWNER.")
        }
        let out = try await ProcessRunner.run(executableURL: URL(fileURLWithPath: cli), arguments: ["status", "--json"], timeoutSeconds: 10)
        guard let info = try JSONSerialization.jsonObject(with: Data(out.stdout.utf8)) as? [String: Any],
              let node = info["Self"] as? [String: Any], let owner = node["UserID"] as? NSNumber,
              let dns = node["DNSName"] as? String, URL(string: origin)?.host == dns.trimmingCharacters(in: CharacterSet(charactersIn: ".")),
              let users = info["User"] as? [String: [String: Any]], let login = users[owner.stringValue]?["LoginName"] as? String,
              !login.isEmpty else { throw ControlPlaneError.invalidInput("No matching Tailscale owner or hostname.") }
        return login
    }

    @MainActor
    private static func handleArtifact(args: [String], dbPath: String, browser: (any BrowserOCRService)?) async throws -> CLIExecutionOutput {
        guard let command = args.first else { throw ControlPlaneError.invalidInput("Choose list, show, publish or serve.") }
        let flags = try parseFlags(Array(args.dropFirst()))
        let db = try HelmDatabase(path: dbPath)
        func output<T: Encodable>(_ value: T) throws -> CLIExecutionOutput {
            CLIExecutionOutput(exitCode: 0, stdout: try encodeJSON(value), stderr: "")
        }
        let id = flags.values["id"].flatMap(UUID.init(uuidString:))
        if flags.values["id"] != nil && id == nil { throw ControlPlaneError.invalidInput("Invalid document ID.") }
        switch command {
        case "list": return try output(try await db.documentLibrary())
        case "show":
            let version = flags.values["version"].flatMap(Int.init)
            guard flags.values["version"] == nil || version != nil, let id,
                  let doc = try await db.document(id, version: version) else {
                throw ControlPlaneError.invalidInput("Unknown artifact or revision.")
            }
            return try output(doc)
        case "publish":
            let source = URL(fileURLWithPath: try requireFlag("file", in: flags))
            let data = try Data(contentsOf: source)
            let draft = source.pathExtension.lowercased() == "md"
                ? HelmArtifact.Draft.markdown(String(decoding: data, as: UTF8.self))
                : try HelmJSON.makeDecoder().decode(HelmArtifact.Draft.self, from: data)
            let monitor = flags.values["monitor"].flatMap(UUID.init(uuidString:))
            guard flags.values["monitor"] == nil || monitor != nil else { throw ControlPlaneError.invalidInput("Invalid monitor ID.") }
            let doc = try await db.publishDocument(draft, id: id ?? UUID(), monitorID: monitor)
            return try output(["id": doc.id, "version": String(doc.version), "url": (HelmArtifact.origin ?? "") + "/a/" + doc.id])
        case "serve":
            guard let origin = HelmArtifact.origin, let port = UInt16(flags.values["port"] ?? "17428") else {
                throw ControlPlaneError.invalidInput("Set HELM_ARTIFACT_ORIGIN to the Tailscale Serve HTTPS origin on this Mac.")
            }
            let login = try await artifactOwner(origin: origin)
            let cp = try HelmControlPlane(databasePath: dbPath, browserService: browser)
            for project in try await db.listProjects() {
                for goal in try await db.listRoutines(projectID: project.id) {
                    if try await db.document(goal.id) == nil { try await db.publishGoal(goal) }
                }
            }
            let server = cp.hubServer
            await server.setDelegate(cp.makeHubDelegate())
            try await db.recoverInterruptedRoutines()
            try await server.startArtifactProxy(login: login, port: port) { [weak cp] claim, note in
                guard let cp else { throw ControlPlaneError.invalidInput("Hub unavailable.") }
                _ = try await cp.runClaim(claim, feedback: note)
            }
            try await Task.sleep(for: .seconds(1))
            if await server.isRunning { try await server.resumeDiscussion() }
            while await server.isRunning {
                try await Task.sleep(for: .seconds(5))
                withExtendedLifetime(cp) {}
            }
            throw ControlPlaneError.invalidInput("The local artifact proxy stopped. Check port availability.")
        default: throw ControlPlaneError.invalidInput("Unknown artifact command.")
        }
    }


    @MainActor
    private static func handleLoop(args: [String], dbPath: String, browser: (any BrowserOCRService)?) async throws -> CLIExecutionOutput {
        guard let sub = args.first else { throw ControlPlaneError.invalidInput("Choose add, writers, list, run, tick, history, pause or resume.") }
        let flags = try parseFlags(Array(args.dropFirst()))
        let cp = try HelmControlPlane(databasePath: dbPath, browserService: browser)
        func id(_ name: String) throws -> UUID {
            guard let value = UUID(uuidString: try requireFlag(name, in: flags)) else {
                throw ControlPlaneError.invalidInput("Invalid --\(name) UUID.")
            }
            return value
        }
        func output<T: Encodable>(_ item: T, failed: Bool = false) throws -> CLIExecutionOutput {
            CLIExecutionOutput(exitCode: failed ? 1 : 0, stdout: try encodeJSON(item), stderr: "")
        }
        switch sub {
        case "add":
            guard let mode = RoutineMode(rawValue: try requireFlag("mode", in: flags)), mode != .chat else {
                throw ControlPlaneError.invalidInput("Choose monitor, improve or continuous.")
            }
            var schedule = RoutineScheduleKind.manual
            if let raw = flags.values["hours"] {
                guard let hours = Int(raw), (1...8760).contains(hours) else {
                    throw ControlPlaneError.invalidInput("Use an interval of 1 to 8760 hours.")
                }
                schedule = .intervalHours(hours)
            }
            var loop = ProjectRoutine(projectID: try id("project"), title: try requireFlag("title", in: flags),
                prompt: try requireFlag("goal", in: flags), targetAgentIDs: [try id("agent")], schedule: schedule)
            loop.mode = mode
            if flags.values["machine"] != nil {
                guard mode == .continuous else { throw ControlPlaneError.invalidInput("Remote writers require continuous mode.") }
                loop.targetMachineID = try id("machine")
            }
            loop.githubRepo = flags.values["github"]
            if flags.booleans.contains("web-search") {
                guard mode == .monitor else { throw ControlPlaneError.invalidInput("Web search is for monitors only.") }
                loop.webSearch = true
            }
            if let name = flags.values["suite"] {
                let suites: [String: DeliveryCheck] = ["swift": .swift, "python": .python, "npm": .npm]
                guard mode == .improve || mode == .continuous, let suite = suites[name] else {
                    throw ControlPlaneError.invalidInput("Select swift, python or npm for an improve or continuous loop.")
                }
                loop.deliveryCheck = suite
            }
            return try output(try await cp.createRoutine(loop))
        case "writers":
            try await cp.reloadMachines()
            return try output(try await cp.database.listMachines().filter(\.supportsGoalPatches).map {
                ["id": $0.id.uuidString, "name": $0.name, "status": $0.status.rawValue]
            })
        case "list":
            var loops: [ProjectRoutine] = []
            for project in try await cp.listProjects() {
                loops += try await cp.listRoutines(projectID: project.id).filter { $0.mode != .chat }
            }
            return try output(loops)
        case "tick":
            guard flags.values.isEmpty, flags.booleans.isSubset(of: ["monitors-only"]) else {
                throw ControlPlaneError.invalidInput("Use loop tick with optional --monitors-only.")
            }
            let runs = try await cp.runDueRoutines(modes: flags.booleans.contains("monitors-only") ? [.monitor] : [.monitor, .improve, .continuous])
            return try output(runs, failed: runs.contains { $0.status == "failed" })
        case "candidate":
            let destination = URL(fileURLWithPath: try requireFlag("out", in: flags))
            return try output(try await cp.prepareCandidate(id: id("id"), commit: requireFlag("commit", in: flags), destination: destination))
        case "run", "history", "pause", "resume":
            guard var loop = try await cp.database.fetchRoutine(id: try id("id")), loop.mode != .chat else {
                throw ControlPlaneError.invalidInput("Unknown goal loop.")
            }
            if sub == "history" { return try output(try await cp.listRoutineRuns(routineID: loop.id)) }
            if sub == "run" { return try output(try await cp.runRoutineNow(routineID: loop.id)) }
            loop.isEnabled = sub == "resume"
            return try output(try await cp.updateRoutine(loop))
        default: throw ControlPlaneError.invalidInput("Unknown loop command.")
        }
    }

    private static func handleProject(args: [String], dbPath: String) async throws -> CLIExecutionOutput {
        guard let sub = args.first else {
            return CLIExecutionOutput(exitCode: 2, stdout: "", stderr: encodeErrorJSON("Missing project subcommand (create|list|show|update-trust)."))
        }
        let flags = try parseFlags(Array(args.dropFirst()))
        let cp = try await MainActor.run { try HelmControlPlane(databasePath: dbPath) }

        switch sub {
        case "create":
            let name = try requireFlag("name", in: flags)
            let goal = try requireFlag("goal", in: flags)
            guard !goal.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
                throw ControlPlaneError.invalidInput("Project goal cannot be empty.")
            }
            let workspace = try requireFlag("workspace", in: flags)
            let trustPolicy: SandboxTrustPolicy
            if let rawTrust = flags.values["trust-policy"] {
                guard let parsed = SandboxTrustPolicy(rawValue: rawTrust) else {
                    throw ControlPlaneError.invalidInput("Unsupported trust policy '\(rawTrust)'. Expected sandboxed|standardWorkspace|trustedFullAccess.")
                }
                trustPolicy = parsed
            } else {
                trustPolicy = .standardWorkspace
            }
            let wsURL = URL(fileURLWithPath: workspace)
            let project = try await cp.createProject(
                name: name,
                goal: goal,
                workspaceRoot: wsURL,
                sandboxTrustPolicy: trustPolicy
            )
            return CLIExecutionOutput(exitCode: 0, stdout: try encodeJSON(project), stderr: "")

        case "list":
            let projects = try await cp.listProjects()
            return CLIExecutionOutput(exitCode: 0, stdout: try encodeJSON(projects), stderr: "")

        case "show":
            let idStr = try requireFlag("id", in: flags)
            guard let id = UUID(uuidString: idStr) else {
                throw ControlPlaneError.invalidInput("Invalid UUID '\(idStr)'")
            }
            guard let project = try await cp.fetchProject(id: id) else {
                throw ControlPlaneError.projectNotFound(id)
            }
            return CLIExecutionOutput(exitCode: 0, stdout: try encodeJSON(project), stderr: "")

        case "update-trust":
            let idStr = try requireFlag("id", in: flags)
            guard let id = UUID(uuidString: idStr) else {
                throw ControlPlaneError.invalidInput("Invalid UUID '\(idStr)'")
            }
            let rawTrust = try requireFlag("trust-policy", in: flags)
            guard let policy = SandboxTrustPolicy(rawValue: rawTrust) else {
                throw ControlPlaneError.invalidInput("Unsupported trust policy '\(rawTrust)'. Expected sandboxed|standardWorkspace|trustedFullAccess.")
            }
            let updated = try await cp.updateProjectTrustPolicy(projectID: id, policy: policy)
            return CLIExecutionOutput(exitCode: 0, stdout: try encodeJSON(updated), stderr: "")

        default:
            return CLIExecutionOutput(exitCode: 2, stdout: "", stderr: encodeErrorJSON("Unknown project subcommand '\(sub)'."))
        }
    }

    private static func handleAgent(args: [String], dbPath: String) async throws -> CLIExecutionOutput {
        guard let sub = args.first else {
            return CLIExecutionOutput(exitCode: 2, stdout: "", stderr: encodeErrorJSON("Missing agent subcommand (add|list|update)."))
        }
        let flags = try parseFlags(Array(args.dropFirst()))
        let cp = try await MainActor.run { try HelmControlPlane(databasePath: dbPath) }

        switch sub {
        case "add":
            let projStr = try requireFlag("project", in: flags)
            guard let projectID = UUID(uuidString: projStr) else {
                throw ControlPlaneError.invalidInput("Invalid project UUID '\(projStr)'")
            }
            let name = try requireFlag("name", in: flags)
            let roleRaw = try requireFlag("role", in: flags)
            let role = AgentRole.parse(roleRaw)
            let goal = try requireFlag("goal", in: flags)
            let backendRaw = flags.values["backend"] ?? "mock"
            guard let backend = LLMBackendKind.parse(backendRaw) else {
                throw ControlPlaneError.invalidInput("Unsupported backend '\(backendRaw)'. Expected mock|claude|codex|agy|pi|http|foundation.")
            }

            let personality: AgentPersonality?
            if let rawPers = flags.values["personality"] {
                guard let parsed = AgentPersonality(rawValue: rawPers) ?? AgentPersonality.parse(rawPers) else {
                    throw ControlPlaneError.invalidInput("Unsupported personality '\(rawPers)'.")
                }
                personality = parsed
            } else {
                personality = nil
            }

            let capabilities: Set<AgentCapability>
            if let csv = flags.values["capabilities"] {
                var parsedCaps: Set<AgentCapability> = []
                for token in csv.split(separator: ",") {
                    let item = String(token).trimmingCharacters(in: .whitespacesAndNewlines)
                    guard !item.isEmpty else { continue }
                    guard let cap = AgentCapability.parse(item) else {
                        throw ControlPlaneError.invalidInput("Unsupported capability '\(item)'.")
                    }
                    parsedCaps.insert(cap)
                }
                capabilities = parsedCaps
            } else {
                capabilities = AgentProfile.RolePreset.preset(for: role).capabilities
            }

            let agent = try await cp.addAgent(
                projectID: projectID,
                name: name,
                role: role,
                goal: goal,
                backend: backend,
                capabilities: capabilities,
                personality: personality,
                systemPrompt: flags.values["system-prompt"]
            )
            return CLIExecutionOutput(exitCode: 0, stdout: try encodeJSON(agent), stderr: "")

        case "list":
            let projStr = try requireFlag("project", in: flags)
            guard let projectID = UUID(uuidString: projStr) else {
                throw ControlPlaneError.invalidInput("Invalid project UUID '\(projStr)'")
            }
            let agents = try await cp.listAgents(projectID: projectID)
            return CLIExecutionOutput(exitCode: 0, stdout: try encodeJSON(agents), stderr: "")

        case "update":
            let idStr = try requireFlag("id", in: flags)
            guard let agentID = UUID(uuidString: idStr) else {
                throw ControlPlaneError.invalidInput("Invalid agent UUID '\(idStr)'")
            }

            let parsedBackend: LLMBackendKind?
            if let rawBackend = flags.values["backend"] {
                guard let b = LLMBackendKind.parse(rawBackend) else {
                    throw ControlPlaneError.invalidInput("Unsupported backend '\(rawBackend)'. Expected mock|claude|codex|agy|pi|http|foundation.")
                }
                parsedBackend = b
            } else {
                parsedBackend = nil
            }

            let parsedPersonality: AgentPersonality?
            if let rawPers = flags.values["personality"] {
                guard let p = AgentPersonality(rawValue: rawPers) ?? AgentPersonality.parse(rawPers) else {
                    throw ControlPlaneError.invalidInput("Unsupported personality '\(rawPers)'.")
                }
                parsedPersonality = p
            } else {
                parsedPersonality = nil
            }

            let nameArg = flags.values["name"]
            let goalArg = flags.values["goal"]
            var resolvedPrompt = flags.values["system-prompt"]
            if resolvedPrompt == nil && flags.booleans.contains("apply-template") {
                guard let existing = try await cp.database.fetchAgent(id: agentID) else {
                    throw HelmDatabaseError.notFound("Agent \(agentID.uuidString)")
                }
                resolvedPrompt = AgentProfile.buildSystemPromptTemplate(
                    role: existing.role,
                    personality: parsedPersonality ?? existing.personality,
                    goal: goalArg ?? existing.goal,
                    notes: existing.personalityNotes
                )
            }

            let updated = try await cp.updateAgent(
                agentID: agentID,
                name: nameArg,
                goal: goalArg,
                backend: parsedBackend,
                personality: parsedPersonality,
                systemPrompt: resolvedPrompt
            )
            return CLIExecutionOutput(exitCode: 0, stdout: try encodeJSON(updated), stderr: "")

        default:
            return CLIExecutionOutput(exitCode: 2, stdout: "", stderr: encodeErrorJSON("Unknown agent subcommand '\(sub)'."))
        }
    }

    private static func handleState(args: [String], dbPath: String) async throws -> CLIExecutionOutput {
        guard let sub = args.first else {
            return CLIExecutionOutput(exitCode: 2, stdout: "", stderr: encodeErrorJSON("Missing state subcommand (list)."))
        }
        let flags = try parseFlags(Array(args.dropFirst()))
        let cp = try await MainActor.run { try HelmControlPlane(databasePath: dbPath) }

        switch sub {
        case "list":
            let projStr = try requireFlag("project", in: flags)
            guard let projectID = UUID(uuidString: projStr) else {
                throw ControlPlaneError.invalidInput("Invalid project UUID '\(projStr)'")
            }
            let entries = try await cp.listSharedState(projectID: projectID)
            return CLIExecutionOutput(exitCode: 0, stdout: try encodeJSON(entries), stderr: "")
        default:
            return CLIExecutionOutput(exitCode: 2, stdout: "", stderr: encodeErrorJSON("Unknown state subcommand '\(sub)'."))
        }
    }

    private static func handleRun(
        args: [String],
        dbPath: String,
        environment: [String: String],
        sandboxExecutorFactory: (@Sendable () -> (any SandboxExecutor)?)?,
        browserServiceFactory: (@Sendable () -> (any BrowserOCRService)?)?
    ) async throws -> CLIExecutionOutput {
        let flags = try parseFlags(args)
        let projStr = try requireFlag("project", in: flags)
        guard let projectID = UUID(uuidString: projStr) else {
            throw ControlPlaneError.invalidInput("Invalid project UUID '\(projStr)'")
        }

        let maxSteps: Int?
        if let maxStr = flags.values["max-steps"] {
            guard let val = Int(maxStr), val >= 0 else {
                throw ControlPlaneError.invalidInput("Invalid --max-steps '\(maxStr)'")
            }
            maxSteps = val
        } else {
            maxSteps = nil
        }

        let simulated: SimulatedConditionKind?
        if flags.booleans.contains("simulate-stall") {
            simulated = .stall
        } else if flags.booleans.contains("simulate-drift") {
            simulated = .drift
        } else if flags.booleans.contains("simulate-decision") {
            simulated = .humanDecision
        } else if flags.booleans.contains("simulate-cycle") || environment["HELM_SIMULATE_TASK_CYCLE"] == "1" {
            simulated = .cycle
        } else {
            simulated = nil
        }

        let registry = LLMProviderRegistry.makeDefault(environment: environment)
        let sandboxExecutor = sandboxExecutorFactory?()
        let browserService = browserServiceFactory?()
        let cp = try await MainActor.run {
            try HelmControlPlane(
                databasePath: dbPath,
                providerRegistry: registry,
                sandboxExecutor: sandboxExecutor,
                browserService: browserService,
                environment: environment
            )
        }
        let report: ProjectRunReport
        do {
            report = try await cp.runProjectUntilSettled(
                projectID: projectID,
                maxSteps: maxSteps,
                simulatedCondition: simulated
            )
        } catch {
            await sandboxExecutor?.shutdownWorkspace(projectID)
            throw error
        }
        await sandboxExecutor?.shutdownWorkspace(projectID)
        return CLIExecutionOutput(exitCode: 0, stdout: try encodeJSON(report), stderr: "")
    }

    private static func handleExceptions(args: [String], dbPath: String) async throws -> CLIExecutionOutput {
        guard let sub = args.first else {
            return CLIExecutionOutput(exitCode: 2, stdout: "", stderr: encodeErrorJSON("Missing exceptions subcommand (list|resolve)."))
        }
        let flags = try parseFlags(Array(args.dropFirst()))
        let cp = try await MainActor.run { try HelmControlPlane(databasePath: dbPath) }

        switch sub {
        case "list":
            let projStr = try requireFlag("project", in: flags)
            guard let projectID = UUID(uuidString: projStr) else {
                throw ControlPlaneError.invalidInput("Invalid project UUID '\(projStr)'")
            }
            let openOnly = flags.booleans.contains("open-only")
            let alerts = try await cp.listExceptions(projectID: projectID, openOnly: openOnly)
            return CLIExecutionOutput(exitCode: 0, stdout: try encodeJSON(alerts), stderr: "")

        case "resolve":
            let excStr = try requireFlag("id", in: flags)
            guard let excID = UUID(uuidString: excStr) else {
                throw ControlPlaneError.invalidInput("Invalid exception UUID '\(excStr)'")
            }
            let action = try requireFlag("action", in: flags).lowercased()
            let resolution: ExceptionResolution
            switch action {
            case "approve": resolution = .approve
            case "retry": resolution = .retry
            case "redirect": resolution = .redirect(note: flags.values["note"] ?? "")
            case "abort": resolution = .abort
            default:
                throw ControlPlaneError.invalidInput("Invalid --action '\(action)'. Expected approve|retry|redirect|abort.")
            }
            let updated = try await cp.resolveException(exceptionID: excID, resolution: resolution)
            return CLIExecutionOutput(exitCode: 0, stdout: try encodeJSON(updated), stderr: "")

        default:
            return CLIExecutionOutput(exitCode: 2, stdout: "", stderr: encodeErrorJSON("Unknown exceptions subcommand '\(sub)'."))
        }
    }

    private static func handleChat(
        args: [String],
        dbPath: String,
        environment: [String: String],
        sandboxExecutorFactory: (@Sendable () -> (any SandboxExecutor)?)?,
        browserServiceFactory: (@Sendable () -> (any BrowserOCRService)?)?
    ) async throws -> CLIExecutionOutput {
        guard let sub = args.first else {
            return CLIExecutionOutput(exitCode: 2, stdout: "", stderr: encodeErrorJSON("Missing chat subcommand (send|list)."))
        }
        let flags = try parseFlags(Array(args.dropFirst()))

        switch sub {
        case "send":
            let projStr = try requireFlag("project", in: flags)
            guard let projectID = UUID(uuidString: projStr) else {
                throw ControlPlaneError.invalidInput("Invalid project UUID '\(projStr)'")
            }
            let rawChannel = try requireFlag("channel", in: flags)
            let channel = try parseChatChannel(rawChannel)
            let content = try requireFlag("content", in: flags)
            let wait = flags.booleans.contains("wait")

            let registry = LLMProviderRegistry.makeDefault(environment: environment)
            let sandboxExecutor = wait ? sandboxExecutorFactory?() : nil
            let browserService = wait ? browserServiceFactory?() : nil
            let cp = try await MainActor.run {
                try HelmControlPlane(
                    databasePath: dbPath,
                    providerRegistry: registry,
                    sandboxExecutor: sandboxExecutor,
                    browserService: browserService,
                    environment: environment
                )
            }

            if channel == .crew, ChatAction.parse(content) != nil {
                let machine = flags.values["machine"].flatMap(UUID.init(uuidString:))
                if flags.values["machine"] != nil && (machine == nil || ChatAction.parse(content) != .build) {
                    throw ControlPlaneError.invalidInput("Use --machine <writer-uuid> only with /do.")
                }
                let goal = try await cp.queueChatAction(projectID: projectID, content: content, machineID: machine)
                if wait {
                    guard let run = try await cp.runChatAction(id: goal.id) else {
                        throw ControlPlaneError.invalidInput("Project busy. Task queued in Automations.")
                    }
                    return CLIExecutionOutput(exitCode: run.status == "blocked" ? 1 : 0, stdout: try encodeJSON(run), stderr: "")
                }
                return CLIExecutionOutput(exitCode: 0, stdout: try encodeJSON(goal), stderr: "")
            }
            if wait {
                let sent: ChatMessage
                do {
                    sent = try await cp.sendChatMessageAndWait(
                        projectID: projectID,
                        channel: channel,
                        content: content
                    )
                } catch {
                    await sandboxExecutor?.shutdownWorkspace(projectID)
                    throw error
                }
                await sandboxExecutor?.shutdownWorkspace(projectID)
                return CLIExecutionOutput(exitCode: 0, stdout: try encodeJSON(sent), stderr: "")
            } else {
                let sent = try await cp.sendChatMessage(
                    projectID: projectID,
                    channel: channel,
                    content: content
                )
                return CLIExecutionOutput(exitCode: 0, stdout: try encodeJSON(sent), stderr: "")
            }

        case "list":
            let projStr = try requireFlag("project", in: flags)
            guard let projectID = UUID(uuidString: projStr) else {
                throw ControlPlaneError.invalidInput("Invalid project UUID '\(projStr)'")
            }
            let channel: ChatChannelKind?
            if let rawChannel = flags.values["channel"] {
                channel = try parseChatChannel(rawChannel)
            } else {
                channel = nil
            }
            let limit: Int
            if let rawLimit = flags.values["limit"] {
                guard let val = Int(rawLimit), val >= 0 else {
                    throw ControlPlaneError.invalidInput("Invalid --limit '\(rawLimit)'")
                }
                limit = val
            } else {
                limit = 200
            }
            let cp = try await MainActor.run { try HelmControlPlane(databasePath: dbPath) }
            let messages = try await cp.listChatMessages(projectID: projectID, channel: channel, limit: limit)
            return CLIExecutionOutput(exitCode: 0, stdout: try encodeJSON(messages), stderr: "")

        default:
            return CLIExecutionOutput(exitCode: 2, stdout: "", stderr: encodeErrorJSON("Unknown chat subcommand '\(sub)'."))
        }
    }

    private static func handleWorkFeed(args: [String], dbPath: String) async throws -> CLIExecutionOutput {
        guard let sub = args.first else {
            return CLIExecutionOutput(exitCode: 2, stdout: "", stderr: encodeErrorJSON("Missing work-feed subcommand (list)."))
        }
        let flags = try parseFlags(Array(args.dropFirst()))
        let cp = try await MainActor.run { try HelmControlPlane(databasePath: dbPath) }

        switch sub {
        case "list":
            let projStr = try requireFlag("project", in: flags)
            guard let projectID = UUID(uuidString: projStr) else {
                throw ControlPlaneError.invalidInput("Invalid project UUID '\(projStr)'")
            }
            let agentID: UUID?
            if let agentStr = flags.values["agent"] {
                guard let parsed = UUID(uuidString: agentStr) else {
                    throw ControlPlaneError.invalidInput("Invalid agent UUID '\(agentStr)'")
                }
                agentID = parsed
            } else {
                agentID = nil
            }
            let limit: Int
            if let rawLimit = flags.values["limit"] {
                guard let val = Int(rawLimit), val >= 0 else {
                    throw ControlPlaneError.invalidInput("Invalid --limit '\(rawLimit)'")
                }
                limit = val
            } else {
                limit = 200
            }
            let entries = try await cp.listAgentWorkFeed(projectID: projectID, agentID: agentID, limit: limit)
            return CLIExecutionOutput(exitCode: 0, stdout: try encodeJSON(entries), stderr: "")

        default:
            return CLIExecutionOutput(exitCode: 2, stdout: "", stderr: encodeErrorJSON("Unknown work-feed subcommand '\(sub)'."))
        }
    }

    private static func handleTasks(args: [String], dbPath: String) async throws -> CLIExecutionOutput {
        guard let sub = args.first else {
            return CLIExecutionOutput(exitCode: 2, stdout: "", stderr: encodeErrorJSON("Missing tasks subcommand (list)."))
        }
        let flags = try parseFlags(Array(args.dropFirst()))
        let cp = try await MainActor.run { try HelmControlPlane(databasePath: dbPath) }

        switch sub {
        case "list":
            let projStr = try requireFlag("project", in: flags)
            guard let projectID = UUID(uuidString: projStr) else {
                throw ControlPlaneError.invalidInput("Invalid project UUID '\(projStr)'")
            }
            let tasks = try await cp.listTasks(projectID: projectID)
            return CLIExecutionOutput(exitCode: 0, stdout: try encodeJSON(tasks), stderr: "")

        default:
            return CLIExecutionOutput(exitCode: 2, stdout: "", stderr: encodeErrorJSON("Unknown tasks subcommand '\(sub)'."))
        }
    }

    private static func parseChatChannel(_ raw: String) throws -> ChatChannelKind {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.lowercased() == "crew" {
            return .crew
        }
        if trimmed.lowercased().hasPrefix("direct:") {
            let uuidPart = String(trimmed.dropFirst("direct:".count))
            if let uuid = UUID(uuidString: uuidPart) {
                return .direct(agentID: uuid)
            }
        }
        if let parsed = ChatChannelKind(channelKey: trimmed) {
            return parsed
        }
        throw ControlPlaneError.invalidInput("Invalid chat channel '\(raw)'. Expected 'crew' or 'direct:<agent_uuid>'.")
    }

    // MARK: - Argument & JSON Helpers

    private struct ParsedFlags {
        var values: [String: String] = [:]
        var booleans: Set<String> = []
    }

    private static func extractDBPath(from args: [String], environment: [String: String]) -> (String, [String]) {
        var filtered: [String] = []
        var explicitDB: String?
        var idx = 0
        while idx < args.count {
            let arg = args[idx]
            if arg == "--db", idx + 1 < args.count {
                explicitDB = args[idx + 1]
                idx += 2
            } else if arg.hasPrefix("--db=") {
                explicitDB = String(arg.dropFirst(5))
                idx += 1
            } else {
                filtered.append(arg)
                idx += 1
            }
        }
        let resolved = explicitDB
            ?? environment["HELM_DB_PATH"]
            ?? HelmDatabase.defaultDatabasePath()
        return (resolved, filtered)
    }

    private static func parseFlags(_ args: [String]) throws -> ParsedFlags {
        var parsed = ParsedFlags()
        var idx = 0
        while idx < args.count {
            let arg = args[idx]
            guard arg.hasPrefix("--") else {
                throw ControlPlaneError.invalidInput("Unexpected positional argument '\(arg)'")
            }
            let stripped = String(arg.dropFirst(2))
            if let eqIdx = stripped.firstIndex(of: "=") {
                let key = String(stripped[..<eqIdx])
                let val = String(stripped[stripped.index(after: eqIdx)...])
                parsed.values[key] = val
                idx += 1
            } else if ["simulate-stall", "simulate-drift", "simulate-decision", "simulate-cycle", "open-only", "wait", "apply-template", "web-search", "monitors-only"].contains(stripped) {
                parsed.booleans.insert(stripped)
                idx += 1
            } else if idx + 1 < args.count {
                parsed.values[stripped] = args[idx + 1]
                idx += 2
            } else {
                throw ControlPlaneError.invalidInput("Flag '--\(stripped)' requires a value.")
            }
        }
        return parsed
    }

    private static func requireFlag(_ name: String, in flags: ParsedFlags) throws -> String {
        guard let value = flags.values[name] else {
            throw ControlPlaneError.invalidInput("Missing required flag '--\(name)'")
        }
        return value
    }

    private static func encodeJSON<T: Encodable>(_ value: T) throws -> String {
        let data = try HelmJSON.makeEncoder(prettyPrinted: true).encode(value)
        return String(data: data, encoding: .utf8) ?? "{}"
    }

    private static func encodeErrorJSON(_ message: String) -> String {
        let payload = ["error": message]
        if let data = try? JSONSerialization.data(withJSONObject: payload, options: [.sortedKeys]),
           let str = String(data: data, encoding: .utf8) {
            return str
        }
        return "{\"error\":\"unknown error\"}"
    }

    private static func usageText() -> String {
        """
        Usage:
          helmctl loop add --project <uuid> --agent <uuid> --title <str> --goal <str> --mode monitor|improve|continuous [--hours <N>] [--github owner/repo] [--web-search] [--suite swift|python|npm] [--machine <writer-uuid>] [--db <path>]
          helmctl loop candidate --id <uuid> --commit <full-sha> --out <source.zip>
          helmctl artifact serve | list | show --id <uuid> | publish --file <markdown-or-json> [--id <uuid>] [--monitor <uuid>]
          helmctl loop writers | list | tick [--monitors-only] | run|pause|resume|history --id <uuid> [--db <path>]
          helmctl project create --name <str> --goal <str> --workspace <dir> [--trust-policy sandboxed|standardWorkspace|trustedFullAccess] [--db <path>]
          helmctl project list [--db <path>]
          helmctl project show --id <uuid> [--db <path>]
          helmctl project update-trust --id <uuid> --trust-policy sandboxed|standardWorkspace|trustedFullAccess [--db <path>]
          helmctl agent add --project <uuid> --name <str> --role <role> --goal <str> [--backend mock|claude|codex|agy|pi|http|foundation] [--personality <p>] [--system-prompt <str>] [--capabilities <csv>] [--db <path>]
          helmctl agent list --project <uuid> [--db <path>]
          helmctl agent update --id <uuid> [--name <str>] [--goal <str>] [--system-prompt <str>] [--personality <p>] [--backend <b>] [--apply-template] [--db <path>]
          helmctl chat send --project <uuid> --channel crew --content "/do <task>" [--machine <writer-uuid>] [--wait]
          helmctl chat send --project <uuid> --channel crew --content "/local|/research|/daily <goal>" [--wait]
          helmctl chat send --project <uuid> --channel crew|direct:<agent_uuid> --content <str> [--wait] [--db <path>]
          helmctl chat list --project <uuid> [--channel crew|direct:<agent_uuid>] [--limit <N>] [--db <path>]
          helmctl work-feed list --project <uuid> [--agent <uuid>] [--limit <N>] [--db <path>]
          helmctl tasks list --project <uuid> [--db <path>]
          helmctl state list --project <uuid> [--db <path>]
          helmctl run --project <uuid> [--simulate-stall | --simulate-drift | --simulate-decision | --simulate-cycle] [--max-steps <N>] [--db <path>]
          helmctl exceptions list --project <uuid> [--open-only] [--db <path>]
          helmctl exceptions resolve --id <uuid> --action approve|retry|redirect|abort [--note <str>] [--db <path>]
          helmctl sandbox exec ...
          helmctl browser act ...
        """
    }
}
