import Foundation
import SQLite3

extension HelmDatabase {

    // MARK: - ProviderThread (Dual-Layer Context Handoff)

    public func upsertProviderThread(_ record: ProviderThreadRecord) throws {
        let sql = """
        INSERT INTO provider_threads (
            project_id, channel_key, agent_id, machine_id, backend_kind,
            native_session_id, last_synced_message_at, last_synced_ledger_seq, updated_at
        ) VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?)
        ON CONFLICT(project_id, channel_key, agent_id) DO UPDATE SET
            machine_id = excluded.machine_id,
            backend_kind = excluded.backend_kind,
            native_session_id = excluded.native_session_id,
            last_synced_message_at = excluded.last_synced_message_at,
            last_synced_ledger_seq = excluded.last_synced_ledger_seq,
            updated_at = excluded.updated_at;
        """
        let stmt = try prepare(sql)
        defer { sqlite3_finalize(stmt) }
        try bindText(stmt, index: 1, value: record.projectID.uuidString)
        try bindText(stmt, index: 2, value: record.channelKey)
        try bindText(stmt, index: 3, value: record.agentID.uuidString)
        try bindOptionalText(stmt, index: 4, value: record.machineID?.uuidString)
        try bindText(stmt, index: 5, value: record.backendKind.rawValue)
        try bindText(stmt, index: 6, value: record.nativeSessionID)
        try bindDouble(stmt, index: 7, value: record.lastSyncedMessageAt.timeIntervalSince1970)
        try bindInt64(stmt, index: 8, value: record.lastSyncedLedgerSeq)
        try bindDouble(stmt, index: 9, value: record.updatedAt.timeIntervalSince1970)
        try stepDone(stmt)
    }

    public func fetchProviderThread(
        projectID: UUID,
        channelKey: String,
        agentID: UUID
    ) throws -> ProviderThreadRecord? {
        let sql = """
        SELECT project_id, channel_key, agent_id, machine_id, backend_kind,
               native_session_id, last_synced_message_at, last_synced_ledger_seq, updated_at
        FROM provider_threads
        WHERE project_id = ? AND channel_key = ? AND agent_id = ?;
        """
        let stmt = try prepare(sql)
        defer { sqlite3_finalize(stmt) }
        try bindText(stmt, index: 1, value: projectID.uuidString)
        try bindText(stmt, index: 2, value: channelKey)
        try bindText(stmt, index: 3, value: agentID.uuidString)
        let rc = sqlite3_step(stmt)
        if rc == SQLITE_DONE { return nil }
        guard rc == SQLITE_ROW else {
            throw HelmDatabaseError.stepFailed(code: rc, message: lastErrorMessage())
        }
        guard
            let pStr = columnText(stmt, index: 0), let pid = UUID(uuidString: pStr),
            let ch = columnText(stmt, index: 1),
            let aStr = columnText(stmt, index: 2), let aid = UUID(uuidString: aStr),
            let bStr = columnText(stmt, index: 4), let backend = LLMBackendKind(rawValue: bStr),
            let sessionID = columnText(stmt, index: 5)
        else {
            throw HelmDatabaseError.invalidData("Malformed provider_threads row")
        }
        return ProviderThreadRecord(
            projectID: pid,
            channelKey: ch,
            agentID: aid,
            machineID: columnText(stmt, index: 3).flatMap(UUID.init(uuidString:)),
            backendKind: backend,
            nativeSessionID: sessionID,
            lastSyncedMessageAt: Date(timeIntervalSince1970: sqlite3_column_double(stmt, 6)),
            lastSyncedLedgerSeq: sqlite3_column_int64(stmt, 7),
            updatedAt: Date(timeIntervalSince1970: sqlite3_column_double(stmt, 8))
        )
    }

    public func deleteProviderThread(projectID: UUID, channelKey: String, agentID: UUID) throws {
        let stmt = try prepare("DELETE FROM provider_threads WHERE project_id = ? AND channel_key = ? AND agent_id = ?;")
        defer { sqlite3_finalize(stmt) }
        try bindText(stmt, index: 1, value: projectID.uuidString)
        try bindText(stmt, index: 2, value: channelKey)
        try bindText(stmt, index: 3, value: agentID.uuidString)
        try stepDone(stmt)
    }

    // MARK: - Shared Work Ledger

    @discardableResult
    public func appendWorkLedger(_ entry: WorkLedgerEntry) throws -> WorkLedgerEntry {
        let sql = """
        INSERT INTO work_ledger (
            id, project_id, agent_id, agent_name, machine_id, machine_name,
            task_id, summary, touched_files_json, branch_name, created_at
        ) VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?);
        """
        let stmt = try prepare(sql)
        defer { sqlite3_finalize(stmt) }
        try bindText(stmt, index: 1, value: entry.id.uuidString)
        try bindText(stmt, index: 2, value: entry.projectID.uuidString)
        try bindOptionalText(stmt, index: 3, value: entry.agentID?.uuidString)
        try bindText(stmt, index: 4, value: entry.agentName)
        try bindOptionalText(stmt, index: 5, value: entry.machineID?.uuidString)
        try bindText(stmt, index: 6, value: entry.machineName)
        try bindOptionalText(stmt, index: 7, value: entry.taskID?.uuidString)
        try bindText(stmt, index: 8, value: entry.summary)
        try bindText(stmt, index: 9, value: try encodeJSONString(entry.touchedFiles))
        try bindOptionalText(stmt, index: 10, value: entry.branchName)
        try bindDouble(stmt, index: 11, value: entry.createdAt.timeIntervalSince1970)
        try stepDone(stmt)
        let seq = sqlite3_last_insert_rowid(dbHandle)
        return WorkLedgerEntry(
            seq: seq,
            id: entry.id,
            projectID: entry.projectID,
            agentID: entry.agentID,
            agentName: entry.agentName,
            machineID: entry.machineID,
            machineName: entry.machineName,
            taskID: entry.taskID,
            summary: entry.summary,
            touchedFiles: entry.touchedFiles,
            branchName: entry.branchName,
            createdAt: entry.createdAt
        )
    }

    public func listWorkLedger(
        projectID: UUID,
        afterSeq: Int64 = 0,
        taskID: UUID? = nil,
        limit: Int = 50
    ) throws -> [WorkLedgerEntry] {
        let sql = """
        SELECT seq, id, project_id, agent_id, agent_name, machine_id, machine_name,
               task_id, summary, touched_files_json, branch_name, created_at
        FROM work_ledger
        WHERE project_id = ? AND seq > ? AND (?3 IS NULL OR task_id = ?3)
        ORDER BY seq DESC
        LIMIT ?;
        """
        let stmt = try prepare(sql)
        defer { sqlite3_finalize(stmt) }
        try bindText(stmt, index: 1, value: projectID.uuidString)
        try bindInt64(stmt, index: 2, value: afterSeq)
        try bindOptionalText(stmt, index: 3, value: taskID?.uuidString)
        try bindInt(stmt, index: 4, value: max(1, limit))
        var rows: [WorkLedgerEntry] = []
        while true {
            let rc = sqlite3_step(stmt)
            if rc == SQLITE_DONE { break }
            guard rc == SQLITE_ROW else {
                throw HelmDatabaseError.stepFailed(code: rc, message: lastErrorMessage())
            }
            guard
                let idStr = columnText(stmt, index: 1), let id = UUID(uuidString: idStr),
                let pStr = columnText(stmt, index: 2), let pid = UUID(uuidString: pStr),
                let agentName = columnText(stmt, index: 4),
                let machineName = columnText(stmt, index: 6),
                let summary = columnText(stmt, index: 8),
                let filesJSON = columnText(stmt, index: 9)
            else { continue }
            let files = (try? decodeJSONString([String].self, from: filesJSON)) ?? []
            rows.append(WorkLedgerEntry(
                seq: sqlite3_column_int64(stmt, 0),
                id: id,
                projectID: pid,
                agentID: columnText(stmt, index: 3).flatMap(UUID.init(uuidString:)),
                agentName: agentName,
                machineID: columnText(stmt, index: 5).flatMap(UUID.init(uuidString:)),
                machineName: machineName,
                taskID: columnText(stmt, index: 7).flatMap(UUID.init(uuidString:)),
                summary: summary,
                touchedFiles: files,
                branchName: columnText(stmt, index: 10),
                createdAt: Date(timeIntervalSince1970: sqlite3_column_double(stmt, 11))
            ))
        }
        return rows.reversed()
    }

    // MARK: - Persistent Agent Mailboxes

    public func insertMailMessage(_ mail: AgentMailMessage) throws {
        let sql = """
        INSERT INTO agent_mailboxes (
            id, project_id, from_agent_id, from_agent_name, to_agent_id, to_agent_name,
            body, reply_to_id, status, created_at, delivered_at
        ) VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?);
        """
        let stmt = try prepare(sql)
        defer { sqlite3_finalize(stmt) }
        try bindText(stmt, index: 1, value: mail.id.uuidString)
        try bindText(stmt, index: 2, value: mail.projectID.uuidString)
        try bindOptionalText(stmt, index: 3, value: mail.fromAgentID?.uuidString)
        try bindText(stmt, index: 4, value: mail.fromAgentName)
        try bindText(stmt, index: 5, value: mail.toAgentID.uuidString)
        try bindText(stmt, index: 6, value: mail.toAgentName)
        try bindText(stmt, index: 7, value: mail.body)
        try bindOptionalText(stmt, index: 8, value: mail.replyToID?.uuidString)
        try bindText(stmt, index: 9, value: mail.status.rawValue)
        try bindDouble(stmt, index: 10, value: mail.createdAt.timeIntervalSince1970)
        try bindOptionalDouble(stmt, index: 11, value: mail.deliveredAt?.timeIntervalSince1970)
        try stepDone(stmt)
    }

    public func listUnreadMail(projectID: UUID, toAgentID: UUID) throws -> [AgentMailMessage] {
        let sql = """
        SELECT id, project_id, from_agent_id, from_agent_name, to_agent_id, to_agent_name,
               body, reply_to_id, status, created_at, delivered_at
        FROM agent_mailboxes
        WHERE project_id = ? AND to_agent_id = ? AND status = 'unread'
        ORDER BY created_at ASC;
        """
        let stmt = try prepare(sql)
        defer { sqlite3_finalize(stmt) }
        try bindText(stmt, index: 1, value: projectID.uuidString)
        try bindText(stmt, index: 2, value: toAgentID.uuidString)
        return try readMailRows(stmt)
    }

    public func listProjectMail(projectID: UUID, limit: Int = 60) throws -> [AgentMailMessage] {
        let sql = """
        SELECT id, project_id, from_agent_id, from_agent_name, to_agent_id, to_agent_name,
               body, reply_to_id, status, created_at, delivered_at
        FROM agent_mailboxes
        WHERE project_id = ?
        ORDER BY created_at DESC
        LIMIT ?;
        """
        let stmt = try prepare(sql)
        defer { sqlite3_finalize(stmt) }
        try bindText(stmt, index: 1, value: projectID.uuidString)
        try bindInt(stmt, index: 2, value: max(1, limit))
        return try readMailRows(stmt).reversed()
    }

    public func markMailDelivered(ids: [UUID]) throws {
        guard !ids.isEmpty else { return }
        let now = Date().timeIntervalSince1970
        let sql = "UPDATE agent_mailboxes SET status = 'delivered', delivered_at = ? WHERE id = ? AND status = 'unread';"
        let stmt = try prepare(sql)
        defer { sqlite3_finalize(stmt) }
        for id in ids {
            sqlite3_reset(stmt)
            sqlite3_clear_bindings(stmt)
            try bindDouble(stmt, index: 1, value: now)
            try bindText(stmt, index: 2, value: id.uuidString)
            try stepDone(stmt)
        }
    }

    private func readMailRows(_ stmt: OpaquePointer) throws -> [AgentMailMessage] {
        var out: [AgentMailMessage] = []
        while true {
            let rc = sqlite3_step(stmt)
            if rc == SQLITE_DONE { break }
            guard rc == SQLITE_ROW else {
                throw HelmDatabaseError.stepFailed(code: rc, message: lastErrorMessage())
            }
            guard
                let idStr = columnText(stmt, index: 0), let id = UUID(uuidString: idStr),
                let pStr = columnText(stmt, index: 1), let pid = UUID(uuidString: pStr),
                let fromName = columnText(stmt, index: 3),
                let toStr = columnText(stmt, index: 4), let toID = UUID(uuidString: toStr),
                let toName = columnText(stmt, index: 5),
                let body = columnText(stmt, index: 6),
                let stStr = columnText(stmt, index: 8), let status = AgentMailStatus(rawValue: stStr)
            else { continue }
            out.append(AgentMailMessage(
                id: id,
                projectID: pid,
                fromAgentID: columnText(stmt, index: 2).flatMap(UUID.init(uuidString:)),
                fromAgentName: fromName,
                toAgentID: toID,
                toAgentName: toName,
                body: body,
                replyToID: columnText(stmt, index: 7).flatMap(UUID.init(uuidString:)),
                status: status,
                createdAt: Date(timeIntervalSince1970: sqlite3_column_double(stmt, 9)),
                deliveredAt: columnOptionalDouble(stmt, index: 10).map(Date.init(timeIntervalSince1970:))
            ))
        }
        return out
    }

    // MARK: - Transactional Outbox & Dispatch Fencing

    public func enqueueDispatch(_ item: DispatchOutboxItem) throws {
        let sql = """
        INSERT INTO dispatch_outbox (
            id, dispatch_id, project_id, task_id, agent_id, machine_id,
            action, payload_json, status, attempt, created_at, updated_at
        ) VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?);
        """
        let stmt = try prepare(sql)
        defer { sqlite3_finalize(stmt) }
        try bindText(stmt, index: 1, value: item.id.uuidString)
        try bindText(stmt, index: 2, value: item.dispatchID.uuidString)
        try bindText(stmt, index: 3, value: item.projectID.uuidString)
        try bindOptionalText(stmt, index: 4, value: item.taskID?.uuidString)
        try bindText(stmt, index: 5, value: item.agentID.uuidString)
        try bindOptionalText(stmt, index: 6, value: item.machineID?.uuidString)
        try bindText(stmt, index: 7, value: item.action)
        try bindText(stmt, index: 8, value: item.payloadJSON)
        try bindText(stmt, index: 9, value: item.status.rawValue)
        try bindInt(stmt, index: 10, value: item.attempt)
        try bindDouble(stmt, index: 11, value: item.createdAt.timeIntervalSince1970)
        try bindDouble(stmt, index: 12, value: item.updatedAt.timeIntervalSince1970)
        try stepDone(stmt)
    }

    /// Atomically claims the oldest pending dispatch targeted at `machineID`.
    public func claimNextPendingDispatch(machineID: UUID) throws -> DispatchOutboxItem? {
        let selectSQL = """
        SELECT id, dispatch_id, project_id, task_id, agent_id, machine_id,
               action, payload_json, status, attempt, created_at, updated_at
        FROM dispatch_outbox
        WHERE machine_id = ? AND status = 'pending'
        ORDER BY created_at ASC
        LIMIT 1;
        """
        let stmt = try prepare(selectSQL)
        defer { sqlite3_finalize(stmt) }
        try bindText(stmt, index: 1, value: machineID.uuidString)
        let rc = sqlite3_step(stmt)
        if rc == SQLITE_DONE { return nil }
        guard rc == SQLITE_ROW else {
            throw HelmDatabaseError.stepFailed(code: rc, message: lastErrorMessage())
        }
        guard var item = decodeOutboxRow(stmt) else { return nil }

        let now = Date()
        let updateSQL = "UPDATE dispatch_outbox SET status = 'dispatched', updated_at = ? WHERE dispatch_id = ? AND status = 'pending';"
        let upd = try prepare(updateSQL)
        defer { sqlite3_finalize(upd) }
        try bindDouble(upd, index: 1, value: now.timeIntervalSince1970)
        try bindText(upd, index: 2, value: item.dispatchID.uuidString)
        try stepDone(upd)
        guard sqlite3_changes(dbHandle) > 0 else { return nil }
        item.status = .dispatched
        item.updatedAt = now
        return item
    }

    /// Fenced completion: returns `true` ONLY if `dispatchID` is still active (`dispatched` or `pending`).
    /// Stale/late workers with fenced/superseded dispatch IDs are rejected cleanly.
    public func completeDispatchFenced(
        dispatchID: UUID,
        status: DispatchOutboxStatus
    ) throws -> Bool {
        let sql = """
        UPDATE dispatch_outbox
        SET status = ?, updated_at = ?
        WHERE dispatch_id = ? AND status IN ('pending', 'dispatched');
        """
        let stmt = try prepare(sql)
        defer { sqlite3_finalize(stmt) }
        try bindText(stmt, index: 1, value: status.rawValue)
        try bindDouble(stmt, index: 2, value: Date().timeIntervalSince1970)
        try bindText(stmt, index: 3, value: dispatchID.uuidString)
        try stepDone(stmt)
        return sqlite3_changes(dbHandle) > 0
    }

    public func fenceActiveDispatches(taskID: UUID) throws {
        let sql = """
        UPDATE dispatch_outbox
        SET status = 'fenced', updated_at = ?
        WHERE task_id = ? AND status IN ('pending', 'dispatched');
        """
        let stmt = try prepare(sql)
        defer { sqlite3_finalize(stmt) }
        try bindDouble(stmt, index: 1, value: Date().timeIntervalSince1970)
        try bindText(stmt, index: 2, value: taskID.uuidString)
        try stepDone(stmt)
    }

    public func touchDispatchActivity(dispatchID: UUID) throws {
        let sql = "UPDATE dispatch_outbox SET updated_at = ? WHERE dispatch_id = ? AND status = 'dispatched';"
        let stmt = try prepare(sql)
        defer { sqlite3_finalize(stmt) }
        try bindDouble(stmt, index: 1, value: Date().timeIntervalSince1970)
        try bindText(stmt, index: 2, value: dispatchID.uuidString)
        try stepDone(stmt)
    }

    public func activeDispatchCountsByMachine() throws -> [UUID: Int] {
        let sql = """
        SELECT machine_id, COUNT(*)
        FROM dispatch_outbox
        WHERE status IN ('pending', 'dispatched') AND machine_id IS NOT NULL
        GROUP BY machine_id;
        """
        let stmt = try prepare(sql)
        defer { sqlite3_finalize(stmt) }
        var counts: [UUID: Int] = [:]
        while true {
            let rc = sqlite3_step(stmt)
            if rc == SQLITE_DONE { break }
            guard rc == SQLITE_ROW else {
                throw HelmDatabaseError.stepFailed(code: rc, message: lastErrorMessage())
            }
            if let idStr = columnText(stmt, index: 0), let mid = UUID(uuidString: idStr) {
                counts[mid] = Int(sqlite3_column_int(stmt, 1))
            }
        }
        return counts
    }

    public func fetchDispatch(dispatchID: UUID) throws -> DispatchOutboxItem? {
        let sql = """
        SELECT id, dispatch_id, project_id, task_id, agent_id, machine_id,
               action, payload_json, status, attempt, created_at, updated_at
        FROM dispatch_outbox WHERE dispatch_id = ?;
        """
        let stmt = try prepare(sql)
        defer { sqlite3_finalize(stmt) }
        try bindText(stmt, index: 1, value: dispatchID.uuidString)
        let rc = sqlite3_step(stmt)
        if rc == SQLITE_DONE { return nil }
        guard rc == SQLITE_ROW else {
            throw HelmDatabaseError.stepFailed(code: rc, message: lastErrorMessage())
        }
        return decodeOutboxRow(stmt)
    }

    private func decodeOutboxRow(_ stmt: OpaquePointer) -> DispatchOutboxItem? {
        guard
            let idStr = columnText(stmt, index: 0), let id = UUID(uuidString: idStr),
            let dStr = columnText(stmt, index: 1), let dispatchID = UUID(uuidString: dStr),
            let pStr = columnText(stmt, index: 2), let pid = UUID(uuidString: pStr),
            let aStr = columnText(stmt, index: 4), let aid = UUID(uuidString: aStr),
            let action = columnText(stmt, index: 6),
            let payloadJSON = columnText(stmt, index: 7),
            let stStr = columnText(stmt, index: 8), let status = DispatchOutboxStatus(rawValue: stStr)
        else { return nil }
        return DispatchOutboxItem(
            id: id,
            dispatchID: dispatchID,
            projectID: pid,
            taskID: columnText(stmt, index: 3).flatMap(UUID.init(uuidString:)),
            agentID: aid,
            machineID: columnText(stmt, index: 5).flatMap(UUID.init(uuidString:)),
            action: action,
            payloadJSON: payloadJSON,
            status: status,
            attempt: Int(sqlite3_column_int64(stmt, 9)),
            createdAt: Date(timeIntervalSince1970: sqlite3_column_double(stmt, 10)),
            updatedAt: Date(timeIntervalSince1970: sqlite3_column_double(stmt, 11))
        )
    }

    // MARK: - Machines Registry (Tailscale Fleet)

    // Recheck inside the write transaction. Two clients may have read the same pending row.
    func consumePairingCode(_ machine: MachineNode) throws -> Bool {
        try inTransaction {
            guard let pending = try fetchMachine(id: machine.id), pending.role == .remote,
                  pending.status == .pairing, pending.pairingCode == machine.pairingCode else { return false }
            var paired = machine
            paired.pairingCode = MachineNode.generatePairingCode()
            try upsertMachine(paired)
            return true
        }
    }

    public func upsertMachine(_ machine: MachineNode) throws {
        let sql = """
        INSERT INTO machines (
            id, name, hostname, tailscale_ip, os_name, role, pairing_code, auth_token,
            status, capabilities_json, harnesses_json, default_workspace_root,
            active_task_summary, last_seen_at, created_at
        ) VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?)
        ON CONFLICT(id) DO UPDATE SET
            name = excluded.name,
            hostname = excluded.hostname,
            tailscale_ip = excluded.tailscale_ip,
            os_name = excluded.os_name,
            role = excluded.role,
            pairing_code = excluded.pairing_code,
            auth_token = excluded.auth_token,
            status = excluded.status,
            capabilities_json = excluded.capabilities_json,
            harnesses_json = excluded.harnesses_json,
            default_workspace_root = excluded.default_workspace_root,
            active_task_summary = excluded.active_task_summary,
            last_seen_at = excluded.last_seen_at;
        """
        let stmt = try prepare(sql)
        defer { sqlite3_finalize(stmt) }
        try bindText(stmt, index: 1, value: machine.id.uuidString)
        try bindText(stmt, index: 2, value: machine.name)
        try bindText(stmt, index: 3, value: machine.hostname)
        try bindOptionalText(stmt, index: 4, value: machine.tailscaleIP)
        try bindText(stmt, index: 5, value: machine.osName)
        try bindText(stmt, index: 6, value: machine.role.rawValue)
        try bindText(stmt, index: 7, value: machine.pairingCode)
        try bindText(stmt, index: 8, value: machine.authToken)
        try bindText(stmt, index: 9, value: machine.status.rawValue)
        try bindText(stmt, index: 10, value: try encodeJSONString(machine.capabilities))
        try bindText(stmt, index: 11, value: try encodeJSONString(machine.harnesses))
        try bindOptionalText(stmt, index: 12, value: machine.defaultWorkspaceRoot)
        try bindOptionalText(stmt, index: 13, value: machine.activeTaskSummary)
        try bindOptionalDouble(stmt, index: 14, value: machine.lastSeenAt?.timeIntervalSince1970)
        try bindDouble(stmt, index: 15, value: machine.createdAt.timeIntervalSince1970)
        try stepDone(stmt)
    }

    public func listMachines() throws -> [MachineNode] {
        let sql = """
        SELECT id, name, hostname, tailscale_ip, os_name, role, pairing_code, auth_token,
               status, capabilities_json, harnesses_json, default_workspace_root,
               active_task_summary, last_seen_at, created_at
        FROM machines ORDER BY role ASC, created_at ASC;
        """
        let stmt = try prepare(sql)
        defer { sqlite3_finalize(stmt) }
        var out: [MachineNode] = []
        while true {
            let rc = sqlite3_step(stmt)
            if rc == SQLITE_DONE { break }
            guard rc == SQLITE_ROW else {
                throw HelmDatabaseError.stepFailed(code: rc, message: lastErrorMessage())
            }
            if let node = decodeMachineRow(stmt) {
                out.append(node)
            }
        }
        return out
    }

    public func fetchMachine(id: UUID) throws -> MachineNode? {
        let sql = """
        SELECT id, name, hostname, tailscale_ip, os_name, role, pairing_code, auth_token,
               status, capabilities_json, harnesses_json, default_workspace_root,
               active_task_summary, last_seen_at, created_at
        FROM machines WHERE id = ?;
        """
        let stmt = try prepare(sql)
        defer { sqlite3_finalize(stmt) }
        try bindText(stmt, index: 1, value: id.uuidString)
        let rc = sqlite3_step(stmt)
        if rc == SQLITE_DONE { return nil }
        guard rc == SQLITE_ROW else {
            throw HelmDatabaseError.stepFailed(code: rc, message: lastErrorMessage())
        }
        return decodeMachineRow(stmt)
    }

    public func fetchMachineByPairingCode(_ code: String) throws -> MachineNode? {
        let normalized = code.trimmingCharacters(in: .whitespacesAndNewlines).uppercased()
        let sql = """
        SELECT id, name, hostname, tailscale_ip, os_name, role, pairing_code, auth_token,
               status, capabilities_json, harnesses_json, default_workspace_root,
               active_task_summary, last_seen_at, created_at
        FROM machines WHERE UPPER(pairing_code) = ? LIMIT 1;
        """
        let stmt = try prepare(sql)
        defer { sqlite3_finalize(stmt) }
        try bindText(stmt, index: 1, value: normalized)
        let rc = sqlite3_step(stmt)
        if rc == SQLITE_DONE { return nil }
        guard rc == SQLITE_ROW else {
            throw HelmDatabaseError.stepFailed(code: rc, message: lastErrorMessage())
        }
        return decodeMachineRow(stmt)
    }

    public func fetchMachineByToken(_ token: String) throws -> MachineNode? {
        let sql = """
        SELECT id, name, hostname, tailscale_ip, os_name, role, pairing_code, auth_token,
               status, capabilities_json, harnesses_json, default_workspace_root,
               active_task_summary, last_seen_at, created_at
        FROM machines WHERE auth_token = ? LIMIT 1;
        """
        let stmt = try prepare(sql)
        defer { sqlite3_finalize(stmt) }
        try bindText(stmt, index: 1, value: token)
        let rc = sqlite3_step(stmt)
        if rc == SQLITE_DONE { return nil }
        guard rc == SQLITE_ROW else {
            throw HelmDatabaseError.stepFailed(code: rc, message: lastErrorMessage())
        }
        return decodeMachineRow(stmt)
    }

    public func deleteMachine(id: UUID) throws {
        let stmt = try prepare("DELETE FROM machines WHERE id = ?;")
        defer { sqlite3_finalize(stmt) }
        try bindText(stmt, index: 1, value: id.uuidString)
        try stepDone(stmt)
    }

    private func decodeMachineRow(_ stmt: OpaquePointer) -> MachineNode? {
        guard
            let idStr = columnText(stmt, index: 0), let id = UUID(uuidString: idStr),
            let name = columnText(stmt, index: 1),
            let hostname = columnText(stmt, index: 2),
            let osName = columnText(stmt, index: 4),
            let roleStr = columnText(stmt, index: 5), let role = MachineRole(rawValue: roleStr),
            let code = columnText(stmt, index: 6),
            let token = columnText(stmt, index: 7),
            let stStr = columnText(stmt, index: 8), let status = MachineStatus(rawValue: stStr),
            let capsJSON = columnText(stmt, index: 9),
            let harnessesJSON = columnText(stmt, index: 10)
        else { return nil }
        let caps = (try? decodeJSONString([String].self, from: capsJSON)) ?? []
        let harnesses = (try? decodeJSONString([String].self, from: harnessesJSON)) ?? []
        return MachineNode(
            id: id,
            name: name,
            hostname: hostname,
            tailscaleIP: columnText(stmt, index: 3),
            osName: osName,
            role: role,
            pairingCode: code,
            authToken: token,
            status: status,
            capabilities: caps,
            harnesses: harnesses,
            defaultWorkspaceRoot: columnText(stmt, index: 11),
            activeTaskSummary: columnText(stmt, index: 12),
            lastSeenAt: columnOptionalDouble(stmt, index: 13).map(Date.init(timeIntervalSince1970:)),
            createdAt: Date(timeIntervalSince1970: sqlite3_column_double(stmt, 14))
        )
    }
}
