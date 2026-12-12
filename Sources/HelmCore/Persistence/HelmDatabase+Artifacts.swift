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
        let text: String
        var created = Date()
        let version: Int
        var replyTo: String?
    }
    let id: String
    let title: String
    let subtitle: String
    let kind: String
    let sections: [Section]
    let version: Int
    let updated: Date
    var messages: [Message] = []
}

extension HelmDatabase {
    func publishDocument(_ draft: HelmArtifact.Draft, id: UUID, routineID: UUID? = nil) throws -> HelmArtifact {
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
            let old = try document(id)
            if let old, old.sections == draft.sections, old.title == draft.title,
               old.subtitle == draft.subtitle, old.kind == draft.kind { return old }
            let doc = HelmArtifact(id: key, title: draft.title, subtitle: draft.subtitle, kind: draft.kind,
                sections: draft.sections, version: (old?.version ?? 0) + 1, updated: Date())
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

    func publishGoal(_ goal: ProjectRoutine) throws {
        guard goal.mode != .chat, let summary = goal.lastRunSummary, !summary.isEmpty,
              let status = goal.lastRunStatus, !["running", "failed", "interrupted"].contains(status) else { return }
        let finding = summary.components(separatedBy: "\n---\n## 80/20").first ?? summary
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
        let thread = try prepare("SELECT payload FROM review_messages WHERE document_id=? AND version<=? ORDER BY rowid")
        defer { sqlite3_finalize(thread) }
        try bindText(thread,index: 1,value: key)
        try bindInt(thread,index: 2,value: doc.version)
        while sqlite3_step(thread) == SQLITE_ROW {
            doc.messages.append(try decodeJSONString(HelmArtifact.Message.self, from: columnText(thread,index: 0) ?? ""))
        }
        return doc
    }

    func appendMessage(_ message: HelmArtifact.Message, to id: UUID) throws -> HelmArtifact {
        try inTransaction {
            guard var doc = try document(id, version: message.replyTo == nil ? nil : message.version),
                  doc.version == message.version else { throw ControlPlaneError.invalidInput("Refresh to see the latest revision.") }
            guard message.section.isEmpty || doc.sections.contains(where: { $0.id == message.section }) else {
                throw ControlPlaneError.invalidInput("Section no longer exists.")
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
