import Foundation
import SQLite3

/// Reviewable documents are data, never executable HTML supplied by a worker.
public struct HelmArtifact: Codable, Sendable {
    public static var origin: String? {
        guard let raw = ProcessInfo.processInfo.environment["HELM_ARTIFACT_ORIGIN"],
              raw.wholeMatch(of: /https:\/\/[a-z0-9-]+\.[a-z0-9-]+\.ts\.net(:[0-9]{1,5})?/) != nil else { return nil }
        return raw
    }

    struct Section: Codable, Sendable, Equatable {
        let id: String
        let title: String
        let body: String
        var code: String?
    }
    struct Draft: Codable, Sendable, Equatable {
        let title: String
        let subtitle: String
        let kind: String
        let sections: [Section]
    }
    struct Message: Codable, Sendable {
        var id = UUID().uuidString.lowercased()
        let section: String
        let kind: String
        var text: String
        var created = Date()
        let version: Int
        var replyTo: String?
        var runID: UUID?
        var runStatus: String?
    }
    let id: String
    let title: String
    let subtitle: String
    let kind: String
    let sections: [Section]
    let version: Int
    let updated: Date
    var messages: [Message] = []
    var monitorID: UUID?
    var monitorTitle: String?
    var goalFeedback: Bool?

    var unanswered: [Message] {
        let answered = Set(messages.compactMap(\.replyTo))
        return messages.filter { ($0.kind == "question" || $0.kind == "feedback") && !answered.contains($0.id) }
    }
}

extension HelmDatabase {
    func publishDocument(_ draft: HelmArtifact.Draft, id: UUID, routineID: UUID? = nil, monitorID: UUID? = nil) throws -> HelmArtifact {
        let key = id.uuidString.lowercased()
        guard !draft.title.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
              ["report", "brief", "patch"].contains(draft.kind),
              (1...80).contains(draft.sections.count), Set(draft.sections.map(\.id)).count == draft.sections.count,
              draft.sections.allSatisfy({ $0.id.wholeMatch(of: /[a-zA-Z0-9_-]{1,80}/) != nil }),
              try encodeJSONString(draft).utf8.count <= 512_000 else {
            throw ControlPlaneError.invalidInput("Supply a title, kind, and distinct section IDs. Maximum document size is 512 KB.")
        }
        return try inTransaction {
            if routineID == nil, try fetchRoutine(id: id) != nil {
                throw ControlPlaneError.invalidInput("This artifact belongs to a goal.")
            }
            if let monitorID, try fetchRoutine(id: monitorID)?.mode != .monitor {
                throw ControlPlaneError.invalidInput("Choose an existing read-only monitor.")
            }
            let old = try document(id)
            if let old, old.monitorID == monitorID, old.sections == draft.sections, old.title == draft.title,
               old.subtitle == draft.subtitle, old.kind == draft.kind { return old }
            let doc = HelmArtifact(id: key, title: draft.title, subtitle: draft.subtitle, kind: draft.kind,
                sections: draft.sections, version: (old?.version ?? 0) + 1, updated: Date(), monitorID: monitorID)
            let stmt = try prepare("INSERT INTO review_documents(id,version,payload,routine_id) VALUES(?,?,?,?)")
            defer { sqlite3_finalize(stmt) }
            try bindText(stmt, index: 1, value: key)
            try bindInt(stmt, index: 2, value: doc.version)
            try bindText(stmt, index: 3, value: try encodeJSONString(doc))
            try bindOptionalText(stmt, index: 4, value: routineID?.uuidString)
            try stepDone(stmt)
            return doc
        }
    }

    private func findingBody(_ summary: String) -> String {
        summary.components(separatedBy: "\n---\n## 80/20").first ?? summary
    }

    func publishGoal(_ goal: ProjectRoutine) throws {
        guard goal.mode != .chat, let summary = goal.lastRunSummary, !summary.isEmpty,
              let status = goal.lastRunStatus, !["running", "failed", "interrupted"].contains(status) else { return }
        let finding = findingBody(summary)
        _ = try publishDocument(.init(title: goal.title, subtitle: goal.schedule.humanDisplayString + " · " + status,
            kind: goal.mode == .monitor ? "report" : "patch",
            sections: [.init(id: "result", title: "Latest result", body: finding),
                       .init(id: "goal", title: "Goal", body: String(goal.prompt.prefix(16000)))]), id: goal.id, routineID: goal.id)
    }

    func documentLibrary() throws -> [[String: String]] {
        let stmt = try prepare("""
            SELECT d.id,json_extract(payload,'$.title'),json_extract(payload,'$.updated'),json_extract(payload,'$.kind')
            FROM review_documents d JOIN (SELECT id,max(version) AS version FROM review_documents GROUP BY id)
            USING(id,version) ORDER BY d.rowid DESC
            """)
        defer { sqlite3_finalize(stmt) }
        var items: [[String: String]] = []
        while sqlite3_step(stmt) == SQLITE_ROW {
            items.append(["id": columnText(stmt,index: 0) ?? "", "title": columnText(stmt,index: 1) ?? "",
                          "updated": columnText(stmt,index: 2) ?? "", "kind": columnText(stmt,index: 3) ?? ""])
        }
        return items
    }

    func document(_ id: UUID, version: Int? = nil) throws -> HelmArtifact? {
        let key = id.uuidString.lowercased()
        let stmt = try prepare("SELECT payload FROM review_documents WHERE id=? AND (? IS NULL OR version=?) ORDER BY version DESC LIMIT 1")
        defer { sqlite3_finalize(stmt) }
        try bindText(stmt,index: 1,value: key)
        if let version {
            try bindInt(stmt,index: 2,value: version)
            try bindInt(stmt,index: 3,value: version)
        }
        guard sqlite3_step(stmt) == SQLITE_ROW, let payload = columnText(stmt,index: 0) else { return nil }
        var doc = try decodeJSONString(HelmArtifact.self, from: payload)
        if let goal = try fetchRoutine(id: doc.monitorID ?? id) {
            if goal.mode == .monitor, goal.isEnabled { doc.monitorTitle = goal.title }
            if doc.monitorID == nil, goal.mode != .chat { doc.goalFeedback = true }
        }
        // A review references the real receipt, including its running or interrupted state.
        let thread = try prepare("""
            SELECT m.payload,r.status,r.summary FROM review_messages m
            LEFT JOIN routine_runs r ON r.id=json_extract(m.payload,'$.runID')
            WHERE m.document_id=? AND m.version<=? ORDER BY m.rowid
            """)
        defer { sqlite3_finalize(thread) }
        try bindText(thread,index: 1,value: key)
        try bindInt(thread,index: 2,value: doc.version)
        while sqlite3_step(thread) == SQLITE_ROW {
            var message = try decodeJSONString(HelmArtifact.Message.self, from: columnText(thread,index: 0) ?? "")
            if message.runID != nil {
                message.runStatus = columnText(thread,index: 1) ?? "unavailable"
                message.text = message.runStatus == "completed" ? findingBody(columnText(thread,index: 2) ?? "")
                    : (message.runStatus == "running" ? "Review in progress…" : "Check the run in Helm History.")
            }
            doc.messages.append(message)
        }
        return doc
    }

    // The note, exclusive project lease and receipt link commit together. A restart can
    // recover the receipt without ever re-executing the user's request.
    func claimArtifactReview(_ id: UUID, version: Int, note: HelmArtifact.Message?, existingID: String?) throws
        -> (RoutineClaim, HelmArtifact.Message, HelmArtifact) {
        try inTransaction {
            guard let latest = try document(id), latest.version == version, latest.monitorTitle != nil,
                  let claim = try claimRoutine(id: latest.monitorID ?? id, dueAt: nil, webhook: false, modes: [.monitor]) else {
                throw ControlPlaneError.invalidInput("Review unavailable or busy. Refresh and try again.")
            }
            let parent: HelmArtifact.Message
            if let note, note.kind == "feedback", note.version == version {
                _ = try appendMessage(note, to: id)
                parent = note
            } else if note == nil, let saved = latest.messages.first(where: { $0.id == existingID && $0.kind == "feedback" }) {
                parent = saved
            } else { throw ControlPlaneError.invalidInput("Feedback unavailable.") }
            _ = try appendMessage(.init(section: parent.section, kind: "answer", text: "", version: parent.version,
                                        replyTo: parent.id, runID: claim.1.id), to: id)
            guard let updated = try document(id) else { throw ControlPlaneError.invalidInput("Artifact unavailable.") }
            return (claim, parent, updated)
        }
    }

    func appendMessage(_ message: HelmArtifact.Message, to id: UUID) throws -> HelmArtifact {
        try inTransaction {
            guard var doc = try document(id, version: message.replyTo == nil ? nil : message.version),
                  doc.version == message.version else { throw ControlPlaneError.invalidInput("Refresh to see the latest revision.") }
            guard message.section.isEmpty || doc.sections.contains(where: { $0.id == message.section }) else {
                throw ControlPlaneError.invalidInput("Section no longer exists.")
            }
            if let parent = message.replyTo {
                guard doc.messages.contains(where: { $0.id == parent && $0.section == message.section && $0.version == message.version && $0.replyTo == nil }),
                      !doc.messages.contains(where: { $0.replyTo == parent && ($0.runID == nil) == (message.runID == nil) }) else {
                    throw ControlPlaneError.invalidInput("This note already has a reply or is unavailable.")
                }
            }
            let stmt = try prepare("INSERT INTO review_messages(id,document_id,version,payload) VALUES(?,?,?,?)")
            defer { sqlite3_finalize(stmt) }
            try bindText(stmt,index: 1,value: message.id)
            try bindText(stmt,index: 2,value: doc.id)
            try bindInt(stmt,index: 3,value: message.version)
            try bindText(stmt,index: 4,value: try encodeJSONString(message))
            try stepDone(stmt)
            doc.messages.append(message)
            return doc
        }
    }
}

extension HelmArtifact.Draft {
    static func markdown(_ text: String) -> Self {
        var title = "", heading = "Summary", fenced = false
        var sections: [HelmArtifact.Section] = []
        var lines: [String] = []
        func finish() {
            let body = lines.joined(separator: "\n").trimmingCharacters(in: .whitespacesAndNewlines)
            lines.removeAll()
            if body.isEmpty { return }
            let slug = heading.lowercased().split { !$0.isASCII || (!$0.isLetter && !$0.isNumber) }.joined(separator: "-")
            let key = String(slug.prefix(64))
            var id = key.isEmpty ? "section" : key
            var n = 1
            while sections.contains(where: { $0.id == id }) {
                n += 1
                id = "\(key)-\(n)"
            }
            sections.append(.init(id: id, title: heading, body: body))
        }
        for line in text.components(separatedBy: .newlines) {
            if line.hasPrefix("\u{60}\u{60}\u{60}") { fenced.toggle() }
            if !fenced && title.isEmpty && line.hasPrefix("# ") { title = String(line.dropFirst(2)) }
            else if !fenced && line.hasPrefix("## ") { finish(); heading = String(line.dropFirst(3)) }
            else { lines.append(line) }
        }
        finish()
        return .init(title: title, subtitle: "", kind: "brief", sections: sections)
    }
}
