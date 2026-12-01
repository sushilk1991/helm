import Foundation

public enum RoutineScheduleKind: Codable, Sendable, Equatable, Hashable {
    case daily(hour: Int, minute: Int)
    case intervalHours(Int)
    case weekly(weekday: Int, hour: Int, minute: Int)
    case manual

    public var humanDisplayString: String {
        switch self {
        case .daily(let hour, let minute):
            return "Daily at \(Self.formatTime(hour: hour, minute: minute))"
        case .intervalHours(let hours):
            return hours == 1 ? "Every hour" : "Every \(hours) hours"
        case .weekly(let weekday, let hour, let minute):
            return "Weekly · \(Self.shortWeekdayName(weekday)) \(Self.formatTime(hour: hour, minute: minute))"
        case .manual:
            return "Manual"
        }
    }

    public func nextFireDate(after date: Date) -> Date? {
        var cal = Calendar(identifier: .gregorian)
        cal.timeZone = .current
        switch self {
        case .manual:
            return nil
        case .intervalHours(let hours):
            let interval = TimeInterval(max(1, hours)) * 3600
            return date.addingTimeInterval(interval)
        case .daily(let hour, let minute):
            var comps = DateComponents()
            comps.hour = Self.clampHour(hour)
            comps.minute = Self.clampMinute(minute)
            comps.second = 0
            return cal.nextDate(after: date, matching: comps, matchingPolicy: .nextTime)
        case .weekly(let weekday, let hour, let minute):
            var comps = DateComponents()
            comps.weekday = min(7, max(1, weekday))
            comps.hour = Self.clampHour(hour)
            comps.minute = Self.clampMinute(minute)
            comps.second = 0
            return cal.nextDate(after: date, matching: comps, matchingPolicy: .nextTime)
        }
    }

    static func clampHour(_ hour: Int) -> Int { min(23, max(0, hour)) }
    static func clampMinute(_ minute: Int) -> Int { min(59, max(0, minute)) }

    public static func formatTime(hour rawHour: Int, minute rawMinute: Int) -> String {
        let hour = clampHour(rawHour)
        let minute = clampMinute(rawMinute)
        let hour12 = hour % 12 == 0 ? 12 : hour % 12
        let ampm = hour < 12 ? "AM" : "PM"
        return String(format: "%d:%02d %@", hour12, minute, ampm)
    }

    public static func shortWeekdayName(_ weekday: Int) -> String {
        switch min(7, max(1, weekday)) {
        case 1: return "Sun"
        case 2: return "Mon"
        case 3: return "Tue"
        case 4: return "Wed"
        case 5: return "Thu"
        case 6: return "Fri"
        default: return "Sat"
        }
    }

    public static func weekdayName(_ weekday: Int) -> String {
        switch min(7, max(1, weekday)) {
        case 1: return "Sunday"
        case 2: return "Monday"
        case 3: return "Tuesday"
        case 4: return "Wednesday"
        case 5: return "Thursday"
        case 6: return "Friday"
        default: return "Saturday"
        }
    }
}

public enum RoutineTriggerKind: String, Codable, Sendable, Equatable, Hashable, CaseIterable {
    case schedule
    case manual
    case webhook

    public var displayName: String {
        switch self {
        case .schedule: return "Schedule"
        case .manual: return "Manual"
        case .webhook: return "Webhook / Bot"
        }
    }
}

public struct BotTemplate: Identifiable, Sendable, Equatable {
    public let id: String
    public let title: String
    public let subtitle: String
    public let icon: String
    public let prompt: String
    public let schedule: RoutineScheduleKind
    public let triggerKind: RoutineTriggerKind

    public static let builtIn: [BotTemplate] = [
        BotTemplate(
            id: "daily-repo-brief",
            title: "Daily Repo Brief Bot",
            subtitle: "Summarizes git activity, open issues, and next priorities every morning.",
            icon: "sun.max.fill",
            prompt: "Inspect recent git commits, working tree changes, and open TODOs in this project. Post a concise morning brief with top 3 priorities and any blockers.",
            schedule: .daily(hour: 9, minute: 0),
            triggerKind: .schedule
        ),
        BotTemplate(
            id: "build-watchdog",
            title: "Build & Test Watcher Bot",
            subtitle: "Runs the test suite periodically and flags regressions to Needs Review.",
            icon: "checkmark.shield.fill",
            prompt: "Run the project's build and test suite cleanly. If everything passes, post a 1-line green summary. If anything fails, diagnose the root cause and propose a fix.",
            schedule: .intervalHours(6),
            triggerKind: .schedule
        ),
        BotTemplate(
            id: "research-digest",
            title: "Weekly Research Digest Bot",
            subtitle: "Scans dependencies, competitor notes, or docs and updates shared memory.",
            icon: "sparkles.rectangle.stack.fill",
            prompt: "Review the project roadmap and shared memory. Produce a crisp weekly digest of key insights, risks, and recommended next moves.",
            schedule: .weekly(weekday: 2, hour: 9, minute: 0),
            triggerKind: .schedule
        ),
        BotTemplate(
            id: "webhook-bot",
            title: "Webhook / External Trigger Bot",
            subtitle: "Fires on demand from GitHub, Shortcuts, Telegram, or curl over Tailscale.",
            icon: "bolt.horizontal.circle.fill",
            prompt: "Process the incoming webhook payload cleanly, inspect the workspace as needed, take the requested action, and post a concise report to Team Chat.",
            schedule: .manual,
            triggerKind: .webhook
        ),
    ]
}

public struct ProjectRoutine: Identifiable, Codable, Sendable, Equatable, Hashable {
    public let id: UUID
    public let projectID: UUID
    public var title: String
    public var prompt: String
    public var targetAgentIDs: [UUID]
    public var targetMachineID: UUID?
    public var schedule: RoutineScheduleKind
    public var triggerKind: RoutineTriggerKind
    public var webhookToken: String?
    public var isBot: Bool
    public var isEnabled: Bool
    public var lastRunAt: Date?
    public var nextRunAt: Date?
    public var lastRunStatus: String?
    public var lastRunSummary: String?
    public let createdAt: Date
    public var updatedAt: Date

    public init(
        id: UUID = UUID(),
        projectID: UUID,
        title: String,
        prompt: String,
        targetAgentIDs: [UUID] = [],
        targetMachineID: UUID? = nil,
        schedule: RoutineScheduleKind = .daily(hour: 9, minute: 0),
        triggerKind: RoutineTriggerKind? = nil,
        webhookToken: String? = nil,
        isBot: Bool = false,
        isEnabled: Bool = true,
        lastRunAt: Date? = nil,
        nextRunAt: Date? = nil,
        lastRunStatus: String? = nil,
        lastRunSummary: String? = nil,
        createdAt: Date = Date(),
        updatedAt: Date = Date()
    ) {
        let resolvedTrigger: RoutineTriggerKind = triggerKind ?? (schedule == .manual ? .manual : .schedule)
        self.id = id
        self.projectID = projectID
        self.title = title
        self.prompt = prompt
        self.targetAgentIDs = targetAgentIDs
        self.targetMachineID = targetMachineID
        self.schedule = schedule
        self.triggerKind = resolvedTrigger
        self.webhookToken = webhookToken ?? (resolvedTrigger == .webhook ? UUID().uuidString.replacingOccurrences(of: "-", with: "") : nil)
        self.isBot = isBot || resolvedTrigger == .webhook
        self.isEnabled = isEnabled
        self.lastRunAt = lastRunAt
        self.nextRunAt = nextRunAt ?? (isEnabled && resolvedTrigger == .schedule ? schedule.nextFireDate(after: createdAt) : nil)
        self.lastRunStatus = lastRunStatus
        self.lastRunSummary = lastRunSummary
        self.createdAt = createdAt
        self.updatedAt = updatedAt
    }

    /// Filesystem-safe slug derived from the title, used for receipt filenames.
    public var receiptSlug: String {
        let lowered = title.lowercased()
        let scalars = lowered.unicodeScalars.map { scalar -> Character in
            if CharacterSet.alphanumerics.contains(scalar) {
                return Character(scalar)
            }
            return "-"
        }
        let collapsed = String(scalars)
            .split(separator: "-", omittingEmptySubsequences: true)
            .joined(separator: "-")
        return collapsed.isEmpty ? "routine-\(id.uuidString.prefix(8).lowercased())" : collapsed
    }
}

public struct RoutineRunRecord: Identifiable, Codable, Sendable, Equatable, Hashable {
    public let id: UUID
    public let routineID: UUID
    public let projectID: UUID
    public let startedAt: Date
    public var completedAt: Date?
    public var status: String
    public var summary: String
    public var receiptRelativePath: String?

    public init(
        id: UUID = UUID(),
        routineID: UUID,
        projectID: UUID,
        startedAt: Date = Date(),
        completedAt: Date? = nil,
        status: String = "running",
        summary: String = "",
        receiptRelativePath: String? = nil
    ) {
        self.id = id
        self.routineID = routineID
        self.projectID = projectID
        self.startedAt = startedAt
        self.completedAt = completedAt
        self.status = status
        self.summary = summary
        self.receiptRelativePath = receiptRelativePath
    }
}
