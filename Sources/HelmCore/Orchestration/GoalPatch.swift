import Foundation
import SQLite3

// A shallow Git pack contains the exact base commit and its tracked tree. The peer
// needs neither a project checkout nor access to the user's remote or Git history.
struct GoalPatchJob: Codable, Sendable {
    static let action = "goal-patch-v1"
    static let subscriptionCapability = "goal-subscription-v1"
    var subscriptionOnly: Bool? = nil
    static let maxPack = 32 * 1024 * 1024
    static let maxDiff = 2 * 1024 * 1024
    let base: String
    let pack: Data
    let instructions: String
    let model: String?
    let timeout: TimeInterval

    struct Result: Codable, Sendable {
        let base: String
        let tree: String
        let diff: Data
        let report: String
    }

    static func read(_ url: URL, limit: Int) throws -> Data {
        guard let size = try url.resourceValues(forKeys: [.fileSizeKey]).fileSize,
              (1...limit).contains(size) else {
            throw WriterUnavailable("Empty or oversized Git transfer. Limit is \(limit / 1_048_576) MiB.")
        }
        return try Data(contentsOf: url)
    }

    func write(agentID: UUID) async throws -> Result {
        guard base.wholeMatch(of: /[0-9a-f]{40}/) != nil, pack.count <= Self.maxPack else {
            throw ControlPlaneError.invalidInput("Invalid goal snapshot.")
        }
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("helm-writer-\(UUID())")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: root) }
        let work = root.appendingPathComponent("work")
        try await GoalCheckout.git(["init", "-q", "--template=", work.path], in: root)
        try await GoalCheckout.git(["index-pack", "--stdin"], in: work, input: pack)
        try (base + "\n").write(to: work.appendingPathComponent(".git/shallow"), atomically: true, encoding: .utf8)
        try await GoalCheckout.git(["checkout", "-q", "--detach", base], in: work)
        guard try await GoalCheckout.git(["rev-parse", "HEAD"], in: work) == base else {
            throw ControlPlaneError.invalidInput("The writer could not restore the requested base.")
        }
        let writer: NativeHarnessResult
        if subscriptionOnly == true {
            var access = GoalSubscriptions(codex: await GoalSubscriptions.signedIn(.codex), claude: false)
            (writer, _) = try await access.write(agentID: agentID, projectID: agentID, model: model,
                                                instructions: instructions, root: work, timeout: timeout)
        } else {
            writer = try await DeliveryAttempt.write(agentID: agentID, model: model, instructions: instructions,
                                                     in: work, timeout: timeout, onProgress: nil)
        }
        try await GoalCheckout.git(["add", "-A"], in: work)
        let tree = try await GoalCheckout.git(["write-tree"], in: work)
        let file = root.appendingPathComponent("change.patch")
        try await GoalCheckout.git(["diff", "--binary", "--full-index", "--no-renames", "--no-ext-diff",
                                    "--no-textconv", "--src-prefix=a/", "--dst-prefix=b/", "--output=" + file.path,
                                    base, tree], in: work)
        return Result(base: base, tree: tree, diff: try Self.read(file, limit: Self.maxDiff),
                      report: String(writer.text.prefix(6000)))
    }
}

extension MachineNode {
    public var supportsSubscriptionPatches: Bool {
        supportsGoalPatches && capabilities.contains(GoalPatchJob.subscriptionCapability)
    }

    public var supportsGoalPatches: Bool {
        role == .remote && osName == "macOS" && capabilities.contains(GoalPatchJob.action)
            && FleetScheduler.isAdvertisedBackend(.codexCLI, in: harnesses)
    }
}

extension HelmDatabase {
    func idleGoalWriter(pressure: PreflightVerdict, now: Date = Date()) throws -> UUID? {
        switch pressure {
        case .warn, .hold: break
        default: return nil
        }
        let busy = try activeDispatchCountsByMachine()
        return try listMachines().filter { node in
            guard node.supportsSubscriptionPatches,
                  node.status == .online, let seen = node.lastSeenAt, now.timeIntervalSince(seen) < 45,
                  busy[node.id] == nil, let t = node.telemetry else { return false }
            return t.activeDispatchCount == 0 && t.freeMemoryGB >= 2 && t.cpuLoadPercent < 90
        }.max { ($0.telemetry?.freeMemoryGB ?? 0) < ($1.telemetry?.freeMemoryGB ?? 0) }?.id
    }
}

struct WriterUnavailable: LocalizedError {
    let errorDescription: String?
    init(_ reason: String) { errorDescription = reason }
}

extension GoalCheckout {
    func snapshot() async throws -> Data {
        let objects = try await Self.git(["rev-list", "--objects", "--no-object-names", "--no-walk", base], in: clone)
        let prefix = directory.appendingPathComponent("snapshot-\(UUID())").path
        let hash = try await Self.git(["pack-objects", "-q", prefix], in: clone, input: Data((objects + "\n").utf8))
        let file = URL(fileURLWithPath: prefix + "-" + hash + ".pack")
        defer { try? FileManager.default.removeItem(at: file) }
        return try GoalPatchJob.read(file, limit: GoalPatchJob.maxPack)
    }

    func apply(_ result: GoalPatchJob.Result) async throws -> NativeHarnessResult {
        guard result.base == base, !result.diff.isEmpty, result.diff.count <= GoalPatchJob.maxDiff,
              try await Self.git(["rev-parse", "HEAD"], in: clone) == base else {
            throw ControlPlaneError.invalidInput("Missing patch or mismatched base. Nothing was integrated.")
        }
        try await Self.git(["apply", "--index", "--binary", "--whitespace=nowarn", "-"], in: clone, input: result.diff)
        guard try await Self.git(["write-tree"], in: clone) == result.tree,
              try await Self.git(["rev-parse", base + "^{tree}"], in: clone) != result.tree else {
            throw ControlPlaneError.invalidInput("The applied tree is incomplete or unchanged. Nothing was integrated.")
        }
        return NativeHarnessResult(text: result.report)
    }

    func remoteWrite(machineID: UUID, database: HelmDatabase, agent: AgentProfile, instructions: String,
                     timeout: TimeInterval, subscriptionOnly: Bool = false, automatic: Bool = false) async throws -> (NativeHarnessResult, String, String) {
        guard let machine = try await database.fetchMachine(id: machineID), machine.supportsGoalPatches,
              !subscriptionOnly || machine.capabilities.contains(GoalPatchJob.subscriptionCapability),
              machine.status == .online, let lastSeen = machine.lastSeenAt, Date().timeIntervalSince(lastSeen) < 90 else {
            throw WriterUnavailable("The selected Mac is offline or needs the current Helm node and Codex.")
        }
        let job = GoalPatchJob(subscriptionOnly: subscriptionOnly, base: base, pack: try await snapshot(), instructions: instructions,
                               model: agent.modelOverride, timeout: timeout)
        let payload = try JSONEncoder().encode(job)
        let item = DispatchOutboxItem(projectID: agent.projectID, agentID: agent.id, machineID: machineID,
            action: GoalPatchJob.action, payloadJSON: String(decoding: payload, as: UTF8.self))
        try Task.checkCancellation()
        try await database.enqueueDispatch(item)
        // The node supervises the writer timeout. Account for the Git commands
        // separately, but detect lost connections via dispatch activity within a minute.
        let deadline = ContinuousClock.now.advanced(by: .seconds(timeout + 8 * 120 + 120))
        while ContinuousClock.now < deadline {
            try await Task.sleep(for: .seconds(1))
            if let result = try await database.goalPatchResult(item.id, automatic: automatic) {
                let writer = try await apply(result)
                return (writer, result.tree, machine.name)
            }
        }
        throw WriterUnavailable("Timed out waiting for the patch from \(machine.name). Nothing was integrated.")
    }
}

extension HelmDatabase {
    // Reuse the outbox slot for the reply. Only its assigned, authenticated worker
    // can transition a claimed job once. Ordinary dispatch completions stay separate.
    func returnGoalPatch(id: UUID, machineID: UUID, ok: Bool, payload: String) throws -> Bool {
        let stmt = try prepare("""
            UPDATE dispatch_outbox SET payload_json=?,status=?,updated_at=?
            WHERE dispatch_id=? AND machine_id=? AND action=? AND status='dispatched'
            """)
        defer { sqlite3_finalize(stmt) }
        try bindText(stmt, index: 1, value: payload)
        try bindText(stmt, index: 2, value: ok ? "completed" : "failed")
        try bindDouble(stmt, index: 3, value: Date().timeIntervalSince1970)
        try bindText(stmt, index: 4, value: id.uuidString)
        try bindText(stmt, index: 5, value: machineID.uuidString)
        try bindText(stmt, index: 6, value: GoalPatchJob.action)
        try stepDone(stmt)
        return sqlite3_changes(dbHandle) == 1
    }

    func goalPatchResult(_ id: UUID, automatic: Bool = false, now: Date = Date()) throws -> GoalPatchJob.Result? {
        let stmt = try prepare("""
            SELECT status,updated_at,attempt,payload_json FROM dispatch_outbox WHERE id=? AND action=?
            """)
        defer { sqlite3_finalize(stmt) }
        try bindText(stmt, index: 1, value: id.uuidString)
        try bindText(stmt, index: 2, value: GoalPatchJob.action)
        guard sqlite3_step(stmt) == SQLITE_ROW else { throw ControlPlaneError.invalidInput("Missing patch dispatch.") }
        let seen = sqlite3_column_double(stmt, 1)
        let age = now.timeIntervalSince1970 - seen
        switch columnText(stmt, index: 0) {
        case "pending":
            guard age < (automatic ? 25 : 120) else { throw WriterUnavailable("The selected Mac did not pick up the patch request.") }
            return nil
        case "dispatched":
            guard age >= 60 else { return nil }
            if automatic { throw WriterUnavailable("Lost contact with the paired writer.") }
            guard sqlite3_column_int(stmt, 2) < 3 else {
                throw ControlPlaneError.invalidInput("Lost contact with the remote writer three times.")
            }
            // Replace the wire ID before redelivery. A late heartbeat or completion
            // cannot overwrite a newer attempt, even from the same machine.
            let retry = try prepare("""
                UPDATE dispatch_outbox SET dispatch_id=?, status='pending', attempt=attempt+1, updated_at=?
                WHERE id=? AND status='dispatched' AND updated_at=?
                """)
            defer { sqlite3_finalize(retry) }
            try bindText(retry, index: 1, value: UUID().uuidString)
            try bindDouble(retry, index: 2, value: now.timeIntervalSince1970)
            try bindText(retry, index: 3, value: id.uuidString)
            try bindDouble(retry, index: 4, value: seen)
            try stepDone(retry)
            return nil
        case "completed":
            return try JSONDecoder().decode(GoalPatchJob.Result.self, from: Data((columnText(stmt, index: 3) ?? "").utf8))
        case "failed":
            let message = columnText(stmt, index: 3) ?? "Remote writer failed."
            if automatic && message.contains("No available ChatGPT or Claude subscription") {
                throw WriterUnavailable("Remote subscription unavailable.")
            }
            throw ControlPlaneError.invalidInput(message)
        default: throw ControlPlaneError.invalidInput("The patch dispatch is no longer active.")
        }
    }

    // Called on finish, crash recovery or before taking an automatic dispatch back locally.
    // The routine lease permits only one running goal per project.
    func clearGoalPatches(projectID: UUID) throws {
        let stmt = try prepare("DELETE FROM dispatch_outbox WHERE project_id=? AND action=?")
        defer { sqlite3_finalize(stmt) }
        try bindText(stmt, index: 1, value: projectID.uuidString)
        try bindText(stmt, index: 2, value: GoalPatchJob.action)
        try stepDone(stmt)
    }
}
