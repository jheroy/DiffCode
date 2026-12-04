import Foundation

// MARK: - Cron Parser & Evaluator

/// Parsed 5-field cron expression (`minute hour dayOfMonth month dayOfWeek`).
///
/// Supports `*`, comma lists (`1,15`), ranges (`1-5`), and step values (`*/5`, `1-10/2`),
/// evaluated in an explicit IANA `TimeZone`.
struct CronExpression: Equatable, Hashable, Sendable {
    struct Field: Equatable, Hashable, Sendable {
        let allowedValues: Set<Int>
        let isWildcard: Bool

        func contains(_ value: Int) -> Bool {
            allowedValues.contains(value)
        }
    }

    let raw: String
    let minute: Field
    let hour: Field
    let dayOfMonth: Field
    let month: Field
    let dayOfWeek: Field

    /// Parses a standard 5-field cron expression. Returns `nil` if malformed.
    init?(_ expression: String) {
        let parts = expression
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .split(whereSeparator: { $0.isWhitespace })
            .map(String.init)
        guard parts.count == 5 else { return nil }

        guard
            let minute = Self.parseField(parts[0], min: 0, max: 59),
            let hour = Self.parseField(parts[1], min: 0, max: 23),
            let dayOfMonth = Self.parseField(parts[2], min: 1, max: 31),
            let month = Self.parseField(parts[3], min: 1, max: 12),
            let dayOfWeek = Self.parseField(parts[4], min: 0, max: 7, mapSevenToZero: true)
        else {
            return nil
        }

        self.raw = parts.joined(separator: " ")
        self.minute = minute
        self.hour = hour
        self.dayOfMonth = dayOfMonth
        self.month = month
        self.dayOfWeek = dayOfWeek
    }

    /// Returns `true` if `date` matches this cron expression in `timeZone`.
    func matches(_ date: Date, timeZone: TimeZone = .current) -> Bool {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = timeZone
        let comps = calendar.dateComponents([.minute, .hour, .day, .month, .weekday], from: date)
        guard
            let min = comps.minute,
            let hr = comps.hour,
            let dom = comps.day,
            let mon = comps.month,
            let weekday = comps.weekday
        else {
            return false
        }
        // Calendar.weekday is 1 (Sunday) ... 7 (Saturday); cron dayOfWeek is 0 (Sunday) ... 6 (Saturday).
        let dow = weekday - 1

        guard minute.contains(min), hour.contains(hr), month.contains(mon) else {
            return false
        }

        let domMatches = dayOfMonth.contains(dom)
        let dowMatches = dayOfWeek.contains(dow)

        // Standard Vixie cron: if both DOM and DOW are restricted, either may match; otherwise both must match.
        if !dayOfMonth.isWildcard && !dayOfWeek.isWildcard {
            return domMatches || dowMatches
        }
        return domMatches && dowMatches
    }

    /// Computes the next `Date` strictly after `date` (aligned to whole minutes) that matches this expression.
    func nextFireDate(after date: Date, timeZone: TimeZone = .current) -> Date? {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = timeZone

        // Start from the next whole minute strictly after `date`.
        let truncated = calendar.dateInterval(of: .minute, for: date)?.start ?? date
        guard var candidate = calendar.date(byAdding: .minute, value: 1, to: truncated) else {
            return nil
        }

        // Search up to 4 years ahead (covers leap years).
        guard let limit = calendar.date(byAdding: .year, value: 4, to: candidate) else {
            return nil
        }

        while candidate < limit {
            let comps = calendar.dateComponents([.year, .month, .day, .hour, .minute, .weekday], from: candidate)
            guard
                let mon = comps.month,
                let dom = comps.day,
                let hr = comps.hour,
                let min = comps.minute,
                let weekday = comps.weekday
            else {
                return nil
            }

            if !month.contains(mon) {
                let nextMonthStart: Date? = {
                    if let interval = calendar.dateInterval(of: .month, for: candidate), interval.end > candidate {
                        return interval.end
                    }
                    let comps = calendar.dateComponents([.year, .month], from: candidate)
                    if let start = calendar.date(from: comps),
                       let added = calendar.date(byAdding: .month, value: 1, to: start),
                       added > candidate
                    {
                        return added
                    }
                    return calendar.date(byAdding: .month, value: 1, to: candidate)
                }()
                guard let nextMonthStart, nextMonthStart > candidate else {
                    return nil
                }
                candidate = nextMonthStart
                continue
            }

            let dow = weekday - 1
            let dayMatches: Bool = {
                if !dayOfMonth.isWildcard && !dayOfWeek.isWildcard {
                    return dayOfMonth.contains(dom) || dayOfWeek.contains(dow)
                }
                return dayOfMonth.contains(dom) && dayOfWeek.contains(dow)
            }()

            if !dayMatches {
                let nextDayStart: Date? = {
                    if let interval = calendar.dateInterval(of: .day, for: candidate), interval.end > candidate {
                        return interval.end
                    }
                    let start = calendar.startOfDay(for: candidate)
                    if let added = calendar.date(byAdding: .day, value: 1, to: start), added > candidate {
                        return added
                    }
                    return calendar.date(byAdding: .day, value: 1, to: candidate)
                }()
                guard let nextDayStart, nextDayStart > candidate else {
                    return nil
                }
                candidate = nextDayStart
                continue
            }

            if !hour.contains(hr) {
                let nextHourStart: Date? = {
                    if let interval = calendar.dateInterval(of: .hour, for: candidate), interval.end > candidate {
                        return interval.end
                    }
                    if let added = calendar.date(byAdding: .hour, value: 1, to: candidate), added > candidate {
                        return added
                    }
                    return candidate.addingTimeInterval(3600)
                }()
                guard let nextHourStart, nextHourStart > candidate else {
                    return nil
                }
                candidate = nextHourStart
                continue
            }

            if !minute.contains(min) {
                let nextMinute: Date? = {
                    if let interval = calendar.dateInterval(of: .minute, for: candidate), interval.end > candidate {
                        return interval.end
                    }
                    if let added = calendar.date(byAdding: .minute, value: 1, to: candidate), added > candidate {
                        return added
                    }
                    return candidate.addingTimeInterval(60)
                }()
                guard let nextMinute, nextMinute > candidate else {
                    return nil
                }
                candidate = nextMinute
                continue
            }

            return candidate
        }

        return nil
    }

    private static func parseField(
        _ token: String,
        min: Int,
        max: Int,
        mapSevenToZero: Bool = false
    ) -> Field? {
        let trimmed = token.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }
        if trimmed == "*" {
            var values = Set(min...max)
            if mapSevenToZero, values.remove(7) != nil {
                values.insert(0)
            }
            return Field(allowedValues: values, isWildcard: true)
        }

        var result = Set<Int>()
        for segment in trimmed.split(separator: ",", omittingEmptySubsequences: false) {
            let part = String(segment)
            guard !part.isEmpty else { return nil }

            let stepSplit = part.split(separator: "/", omittingEmptySubsequences: false)
            guard stepSplit.count <= 2 else { return nil }

            let step: Int
            if stepSplit.count == 2 {
                guard let parsedStep = Int(stepSplit[1]), parsedStep > 0 else { return nil }
                step = parsedStep
            } else {
                step = 1
            }

            let rangePart = String(stepSplit[0])
            let lower: Int
            let upper: Int

            if rangePart == "*" {
                lower = min
                upper = max
            } else if rangePart.contains("-") {
                let bounds = rangePart.split(separator: "-", omittingEmptySubsequences: false)
                guard bounds.count == 2,
                      let start = Int(bounds[0]),
                      let end = Int(bounds[1]),
                      start >= min, end <= max, start <= end
                else {
                    return nil
                }
                lower = start
                upper = end
            } else {
                guard let single = Int(rangePart), single >= min, single <= max else {
                    return nil
                }
                lower = single
                upper = single
            }

            var value = lower
            while value <= upper {
                result.insert(mapSevenToZero && value == 7 ? 0 : value)
                value += step
            }
        }

        guard !result.isEmpty else { return nil }
        return Field(allowedValues: result, isWildcard: false)
    }
}

// MARK: - Schedule Evaluation & Tool Specs

/// Outcome returned by the scheduler's execution hook after running a scheduled task.
struct ScheduledTaskRunOutcome: Equatable, Sendable {
    var succeeded: Bool
    var statusLabel: String
    var outputText: String
    var threadID: UUID?
    var errorMessage: String?
    var suppressedNotification: Bool

    init(
        succeeded: Bool,
        statusLabel: String? = nil,
        outputText: String = "",
        threadID: UUID? = nil,
        errorMessage: String? = nil,
        suppressedNotification: Bool = false
    ) {
        self.succeeded = succeeded
        self.statusLabel = statusLabel ?? (succeeded ? "succeeded" : "failed")
        self.outputText = outputText
        self.threadID = threadID
        self.errorMessage = errorMessage
        self.suppressedNotification = suppressedNotification
    }
}

/// Built-in agent tool descriptor exposed by `SchedulerService`.
struct SchedulerToolSpec: Identifiable, Codable, Equatable, Hashable, Sendable {
    var id: String { name }
    var name: String
    var description: String
    var requiredParameters: [String]
    var optionalParameters: [String]
}

/// Pure schedule evaluation helpers for `interval`, `fixedTime`, `once`, and `cron` tasks.
enum ScheduleEvaluator {
    /// Minimum allowed interval in seconds for `.interval` tasks.
    static let minimumIntervalSeconds = 60

    /// Grace window in seconds (10 minutes) for missed `.fixedTime` runs.
    static let fixedTimeGraceWindowSeconds: TimeInterval = 10 * 60

    /// Clamps an interval to at least `minimumIntervalSeconds` (60s).
    static func clampedIntervalSeconds(_ raw: Int?) -> Int {
        max(minimumIntervalSeconds, raw ?? minimumIntervalSeconds)
    }

    /// Resolves the `TimeZone` for a task, falling back to `.current`.
    static func timeZone(for task: ScheduledTaskRecord) -> TimeZone {
        if let id = task.timeZoneIdentifier, let tz = TimeZone(identifier: id) {
            return tz
        }
        return .current
    }

    /// Parses `"HH:MM"` into `(hour, minute)` if valid.
    static func parseHHMM(_ raw: String?) -> (hour: Int, minute: Int)? {
        guard let raw else { return nil }
        let parts = raw.trimmingCharacters(in: .whitespacesAndNewlines).split(separator: ":")
        guard parts.count == 2,
              let hour = Int(parts[0]), (0...23).contains(hour),
              let minute = Int(parts[1]), (0...59).contains(minute)
        else {
            return nil
        }
        return (hour, minute)
    }

    /// Checks whether a `Calendar.component(.weekday, ...)` (1 = Sunday ... 7 = Saturday) matches `weekdayMask`.
    /// A `nil` or `0` mask matches every day.
    static func weekdayMatches(calendarWeekday: Int, mask: Int?) -> Bool {
        guard let mask, mask != 0 else { return true }
        let bit = 1 << (calendarWeekday - 1)
        return (mask & bit) != 0
    }

    /// Computes the next fire date strictly after `referenceDate` (or the pending fire date for `.once`).
    static func nextFireDate(for task: ScheduledTaskRecord, after referenceDate: Date = Date()) -> Date? {
        guard task.isEnabled else { return nil }
        switch task.kind {
        case .interval:
            let interval = TimeInterval(clampedIntervalSeconds(task.intervalSeconds))
            if let last = task.lastRunAt {
                let candidate = last.addingTimeInterval(interval)
                return candidate > referenceDate ? candidate : referenceDate
            }
            return referenceDate.addingTimeInterval(interval)

        case .fixedTime:
            guard let (hour, minute) = parseHHMM(task.fixedTimeHHMM) else { return nil }
            var calendar = Calendar(identifier: .gregorian)
            calendar.timeZone = timeZone(for: task)
            let startOfToday = calendar.startOfDay(for: referenceDate)

            for dayOffset in 0..<8 {
                guard let day = calendar.date(byAdding: .day, value: dayOffset, to: startOfToday) else { continue }
                let weekday = calendar.component(.weekday, from: day)
                guard weekdayMatches(calendarWeekday: weekday, mask: task.weekdayMask) else { continue }
                var comps = calendar.dateComponents([.year, .month, .day], from: day)
                comps.hour = hour
                comps.minute = minute
                comps.second = 0
                if let fire = calendar.date(from: comps), fire > referenceDate {
                    return fire
                }
            }
            return nil

        case .once:
            guard let onceAt = task.onceAt else { return nil }
            if let last = task.lastRunAt, last >= onceAt {
                return nil
            }
            return onceAt

        case .cron:
            guard let exprStr = task.cronExpression, let expr = CronExpression(exprStr) else {
                return nil
            }
            return expr.nextFireDate(after: referenceDate, timeZone: timeZone(for: task))
        }
    }

    /// Returns `true` if `task` is due to execute at `now`.
    static func isDue(_ task: ScheduledTaskRecord, at now: Date) -> Bool {
        guard task.isEnabled else { return false }
        switch task.kind {
        case .interval:
            let interval = TimeInterval(clampedIntervalSeconds(task.intervalSeconds))
            guard let last = task.lastRunAt else {
                if let next = task.nextRunAt {
                    return now >= next
                }
                return true
            }
            return now.timeIntervalSince(last) >= interval

        case .fixedTime:
            guard let (hour, minute) = parseHHMM(task.fixedTimeHHMM) else { return false }
            var calendar = Calendar(identifier: .gregorian)
            calendar.timeZone = timeZone(for: task)
            let startOfToday = calendar.startOfDay(for: now)

            // Check today and yesterday to support grace windows crossing midnight (e.g. 23:55 -> 00:02).
            for dayOffset in [0, -1] {
                guard let targetDay = calendar.date(byAdding: .day, value: dayOffset, to: startOfToday) else {
                    continue
                }
                let weekday = calendar.component(.weekday, from: targetDay)
                guard weekdayMatches(calendarWeekday: weekday, mask: task.weekdayMask) else {
                    continue
                }
                var comps = calendar.dateComponents([.year, .month, .day], from: targetDay)
                comps.hour = hour
                comps.minute = minute
                comps.second = 0
                guard let scheduledAt = calendar.date(from: comps) else { continue }

                let elapsed = now.timeIntervalSince(scheduledAt)
                guard elapsed >= 0, elapsed <= fixedTimeGraceWindowSeconds else { continue }
                if let last = task.lastRunAt, last >= scheduledAt {
                    continue
                }
                return true
            }
            return false

        case .once:
            guard let onceAt = task.onceAt else { return false }
            if let last = task.lastRunAt, last >= onceAt {
                return false
            }
            return now >= onceAt

        case .cron:
            guard let exprStr = task.cronExpression, let expr = CronExpression(exprStr) else {
                return false
            }
            let tz = timeZone(for: task)
            var calendar = Calendar(identifier: .gregorian)
            calendar.timeZone = tz
            let currentMinuteStart = calendar.dateInterval(of: .minute, for: now)?.start ?? now
            if let last = task.lastRunAt, last >= currentMinuteStart {
                return false
            }
            if expr.matches(currentMinuteStart, timeZone: tz) {
                return true
            }
            if let next = task.nextRunAt, now >= next {
                return true
            }
            return false
        }
    }
}

// MARK: - Scheduled Task Draft & Execution Target Resolution

/// Editable form state shared by both scheduled task creation and inline editing.
struct ScheduledTaskDraft: Equatable, Sendable {
    var name: String = ""
    var isEnabled: Bool = true
    var kind: ScheduleKind = .interval
    var intervalMinutes: String = "30"
    var fixedTimeHHMM: String = "09:00"
    var onceDate: Date = Date().addingTimeInterval(3600)
    var cronExpression: String = "0 9 * * 1-5"
    var threadMode: ScheduleThreadMode = .newThread
    /// Target workspace path (`nil` explicitly means No Project / General Chat).
    var repoRootPath: String? = nil
    /// Explicit provider, model, and reasoning effort selection (`nil` follows global Agent defaults).
    var modelSelection: ModelSelection? = nil
    var runtimeMode: RuntimeMode = .readOnly
    var isHeartbeat: Bool = false
    var prompt: String = ""

    /// Normalizes a raw repository path string, collapsing whitespace-only inputs to `nil`.
    static func normalizedRepoRootPath(_ raw: String?) -> String? {
        guard let raw else { return nil }
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty ? nil : trimmed
    }

    /// Returns a canonical lookup key for comparing workspace paths, or `nil` for No Project.
    static func canonicalPathKey(_ raw: String?) -> String? {
        guard let normalized = normalizedRepoRootPath(raw) else { return nil }
        let resolved = CanonicalPathCache.resolve(normalized)
        return resolved.isEmpty ? nil : resolved
    }

    init(
        defaultRepoRootPath: String? = nil,
        defaultModelSelection: ModelSelection? = nil
    ) {
        self.repoRootPath = Self.normalizedRepoRootPath(defaultRepoRootPath)
        self.modelSelection = defaultModelSelection
    }

    init(task: ScheduledTaskRecord) {
        self.name = task.name
        self.isEnabled = task.isEnabled
        self.kind = task.kind
        let mins = max(1, (task.intervalSeconds ?? 1800) / 60)
        self.intervalMinutes = String(mins)
        self.fixedTimeHHMM = Self.normalizedRepoRootPath(task.fixedTimeHHMM) ?? "09:00"
        self.onceDate = task.onceAt ?? Date().addingTimeInterval(3600)
        self.cronExpression = Self.normalizedRepoRootPath(task.cronExpression) ?? "0 9 * * 1-5"
        self.threadMode = task.threadMode
        self.repoRootPath = Self.normalizedRepoRootPath(task.repoRootPath)
        self.modelSelection = task.modelSelection
        self.runtimeMode = task.runtimeMode
        self.isHeartbeat = task.isHeartbeat
        self.prompt = task.prompt
    }

    /// Validates only the schedule rule fields so the UI can show targeted hints before name/prompt are filled.
    var scheduleValidationMessage: String? {
        switch kind {
        case .interval:
            let trimmed = intervalMinutes.trimmingCharacters(in: .whitespacesAndNewlines)
            guard let mins = Int(trimmed), mins >= 1 else {
                return L("Interval must be at least 1 minute.", "执行间隔至少需要 1 分钟。")
            }
            return nil
        case .fixedTime:
            guard ScheduleEvaluator.parseHHMM(fixedTimeHHMM) != nil else {
                return L("Enter time in HH:mm format (e.g. 09:00).", "请按 HH:mm 格式输入时间（例如 09:00）。")
            }
            return nil
        case .once:
            return nil
        case .cron:
            guard CronExpression(cronExpression) != nil else {
                return L("Enter a valid 5-field cron expression.", "请输入有效的 5 段式 Cron 表达式。")
            }
            return nil
        }
    }

    /// Indicates whether required fields and schedule parameters are valid for saving.
    var canSubmit: Bool {
        !name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            && !prompt.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            && scheduleValidationMessage == nil
    }

    /// Builds a `ScheduledTaskRecord` from this draft, preserving execution history and resetting `targetThreadID` if the target project changed.
    func buildRecord(
        updating existing: ScheduledTaskRecord? = nil
    ) -> ScheduledTaskRecord? {
        let trimmedName = name.trimmingCharacters(in: .whitespacesAndNewlines)
        let trimmedPrompt = prompt.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmedName.isEmpty, !trimmedPrompt.isEmpty, scheduleValidationMessage == nil else {
            return nil
        }

        let normalizedRepo = Self.normalizedRepoRootPath(repoRootPath)
        let intervalSec: Int? = {
            guard kind == .interval else { return nil }
            let mins = max(1, Int(intervalMinutes.trimmingCharacters(in: .whitespacesAndNewlines)) ?? 30)
            return ScheduleEvaluator.clampedIntervalSeconds(mins * 60)
        }()
        let resolvedFixedHHMM: String? = {
            guard kind == .fixedTime, let parsed = ScheduleEvaluator.parseHHMM(fixedTimeHHMM) else { return nil }
            return String(format: "%02d:%02d", parsed.hour, parsed.minute)
        }()
        let resolvedCron: String? = {
            guard kind == .cron, let expr = CronExpression(cronExpression) else { return nil }
            return expr.raw
        }()

        let resolvedTargetThreadID: UUID? = {
            guard let existing, threadMode == .continueThread else { return nil }
            let oldKey = Self.canonicalPathKey(existing.repoRootPath)
            let newKey = Self.canonicalPathKey(normalizedRepo)
            return oldKey == newKey ? existing.targetThreadID : nil
        }()

        return ScheduledTaskRecord(
            id: existing?.id ?? UUID(),
            name: trimmedName,
            isEnabled: existing != nil ? isEnabled : true,
            kind: kind,
            intervalSeconds: intervalSec,
            fixedTimeHHMM: resolvedFixedHHMM,
            weekdayMask: kind == .fixedTime ? existing?.weekdayMask : nil,
            onceAt: kind == .once ? onceDate : nil,
            cronExpression: resolvedCron,
            timeZoneIdentifier: existing?.timeZoneIdentifier,
            threadMode: threadMode,
            targetThreadID: resolvedTargetThreadID,
            repoRootPath: normalizedRepo,
            prompt: trimmedPrompt,
            modelSelection: modelSelection,
            runtimeMode: runtimeMode,
            isHeartbeat: isHeartbeat,
            timeoutSeconds: existing?.timeoutSeconds ?? 300,
            lastRunAt: existing?.lastRunAt,
            nextRunAt: existing?.nextRunAt,
            lastStatus: existing?.lastStatus,
            lastError: existing?.lastError
        )
    }
}

/// Lightweight descriptor of an open project or worktree used when resolving a scheduled task's target workspace.
struct ScheduledTaskProjectCandidate: Equatable, Sendable {
    let id: UUID
    let path: String
    let repoRootPath: String
}

/// Concrete thread workspace binding resolved for executing a `ScheduledTaskRecord`.
struct ScheduledTaskExecutionTarget: Equatable, Sendable {
    let projectID: UUID?
    let repoRootPath: String?
    let worktreePath: String?
}

/// Resolves whether a scheduled task runs in a bound project/worktree or a scratch No-Project session.
enum ScheduledTaskExecutionResolver {
    static func resolveTarget(
        taskRepoRootPath: String?,
        openProjects: [ScheduledTaskProjectCandidate],
        createScratchDirectory: (() -> String)? = nil
    ) -> ScheduledTaskExecutionTarget {
        guard let rawPath = ScheduledTaskDraft.normalizedRepoRootPath(taskRepoRootPath),
              let targetKey = ScheduledTaskDraft.canonicalPathKey(rawPath) else {
            return ScheduledTaskExecutionTarget(
                projectID: nil,
                repoRootPath: nil,
                worktreePath: createScratchDirectory?()
            )
        }

        if let matched = openProjects.first(where: { ScheduledTaskDraft.canonicalPathKey($0.path) == targetKey }) {
            return ScheduledTaskExecutionTarget(
                projectID: matched.id,
                repoRootPath: matched.repoRootPath,
                worktreePath: matched.path
            )
        }

        return ScheduledTaskExecutionTarget(
            projectID: nil,
            repoRootPath: rawPath,
            worktreePath: rawPath
        )
    }

    static func threadMatchesTarget(
        _ thread: AgentThreadRecord,
        target: ScheduledTaskExecutionTarget
    ) -> Bool {
        guard let targetRepo = target.repoRootPath else {
            return thread.projectID == nil && thread.repoRootPath == nil
        }
        if let targetProjectID = target.projectID, thread.projectID == targetProjectID {
            return true
        }
        guard let targetKey = ScheduledTaskDraft.canonicalPathKey(target.worktreePath ?? targetRepo) else {
            return false
        }
        if let threadKey = ScheduledTaskDraft.canonicalPathKey(thread.worktreePath ?? thread.repoRootPath) {
            return threadKey == targetKey
        }
        return false
    }
}

// MARK: - SchedulerService

/// Local 5-second precision scheduler persisting `[ScheduledTaskRecord]` to Application Support.
///
/// Active execution is gated by `!AppEnvironment.isAppStore` (Direct edition only).
actor SchedulerService {
    typealias ExecutionHandler = @Sendable (ScheduledTaskRecord) async -> ScheduledTaskRunOutcome
    typealias CancellationHandler = @Sendable (ScheduledTaskRecord) async -> Void

    static let shared = SchedulerService(fileURL: defaultFileURL)

    /// Default persistence URL (`~/Library/Application Support/DiffCode/schedules.json`),
    /// isolated to a temporary directory under `XCTestConfigurationFilePath`.
    static var defaultFileURL: URL {
        DiffCodeStoragePaths.item("schedules.json", isDirectory: false)
    }

    /// Built-in agent tool specifications exposed to local AI providers.
    static let builtInToolSpecs: [SchedulerToolSpec] = [
        SchedulerToolSpec(
            name: "schedule_task",
            description: "Create or update a local scheduled agent task (interval >= 60s, fixedTime HH:MM, once ISO8601, or 5-field cron).",
            requiredParameters: ["name", "kind", "prompt"],
            optionalParameters: [
                "intervalSeconds", "fixedTimeHHMM", "weekdayMask", "onceAt",
                "cronExpression", "timeZoneIdentifier", "threadMode", "targetThreadID",
                "repoRootPath", "runtimeMode", "isHeartbeat", "timeoutSeconds"
            ]
        ),
        SchedulerToolSpec(
            name: "list_scheduled_tasks",
            description: "List all persisted local scheduled tasks with their nextRunAt, lastRunAt, and status.",
            requiredParameters: [],
            optionalParameters: []
        ),
        SchedulerToolSpec(
            name: "delete_scheduled_task",
            description: "Delete a local scheduled task by its UUID string.",
            requiredParameters: ["id"],
            optionalParameters: []
        ),
    ]

    /// Returns `true` if `output` represents a `HEARTBEAT_OK` acknowledgment that should suppress notifications.
    static func isHeartbeatOK(_ output: String) -> Bool {
        let trimmed = output.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return false }
        if trimmed == "HEARTBEAT_OK" { return true }
        return trimmed.split(whereSeparator: { $0.isNewline }).contains {
            $0.trimmingCharacters(in: .whitespaces) == "HEARTBEAT_OK"
        }
    }

    private let fileURL: URL
    private let respectsEdition: Bool
    private let jsonEncoder = SharedJSONCodecs.makeEncoder(
        iso8601Dates: true,
        outputFormatting: [.prettyPrinted, .sortedKeys]
    )
    private let jsonDecoder = SharedJSONCodecs.makeDecoder(iso8601Dates: true)
    private var loaded = false
    private var tasks: [ScheduledTaskRecord] = []
    private var activeTaskIDs: Set<UUID> = []
    private var runningTasks: [UUID: Task<Void, Never>] = [:]
    private var loopTask: Task<Void, Never>?
    private var executionHandler: ExecutionHandler?
    private var cancellationHandler: CancellationHandler?

    init(fileURL: URL = SchedulerService.defaultFileURL, respectsEdition: Bool = true) {
        self.fileURL = fileURL
        self.respectsEdition = respectsEdition
    }

    /// Registers the execution hook invoked when a scheduled task fires.
    func setExecutionHandler(_ handler: ExecutionHandler?) {
        self.executionHandler = handler
    }

    /// Registers an optional interruption/cancellation hook invoked when a scheduled task times out or is cancelled.
    func setCancellationHandler(_ handler: CancellationHandler?) {
        self.cancellationHandler = handler
    }

    /// Starts the 5-second precision tick loop (no-op in App Store edition).
    func start() {
        guard !respectsEdition || !AppEnvironment.isAppStore else { return }
        guard loopTask == nil else { return }
        ensureLoaded()
        loopTask = Task { [weak self] in
            while !Task.isCancelled {
                guard let self else { break }
                await self.tick(now: Date())
                try? await Task.sleep(nanoseconds: 5_000_000_000)
            }
        }
    }

    /// Stops the background tick loop and cancels any in-flight scheduled runs.
    func stop() {
        loopTask?.cancel()
        loopTask = nil
        for running in runningTasks.values {
            running.cancel()
        }
        runningTasks.removeAll()
    }

    /// Waits for all concurrently dispatched tasks from `tick(now:)` to settle.
    func waitForActiveTasks() async {
        while !runningTasks.isEmpty {
            let pending = Array(runningTasks.values)
            for task in pending {
                await task.value
            }
        }
    }

    // MARK: - CRUD

    func listTasks() -> [ScheduledTaskRecord] {
        ensureLoaded()
        return tasks
    }

    func task(id: UUID) -> ScheduledTaskRecord? {
        ensureLoaded()
        return tasks.first { $0.id == id }
    }

    @discardableResult
    func upsert(_ record: ScheduledTaskRecord) -> ScheduledTaskRecord {
        ensureLoaded()
        var normalized = record
        if normalized.kind == .interval {
            normalized.intervalSeconds = ScheduleEvaluator.clampedIntervalSeconds(normalized.intervalSeconds)
        }
        let existingIndex = tasks.firstIndex(where: { $0.id == normalized.id })
        let scheduleChanged: Bool = {
            guard let existingIndex else { return false }
            let existing = tasks[existingIndex]
            return existing.kind != normalized.kind
                || existing.intervalSeconds != normalized.intervalSeconds
                || existing.fixedTimeHHMM != normalized.fixedTimeHHMM
                || existing.weekdayMask != normalized.weekdayMask
                || existing.onceAt != normalized.onceAt
                || existing.cronExpression != normalized.cronExpression
                || existing.timeZoneIdentifier != normalized.timeZoneIdentifier
                || existing.isEnabled != normalized.isEnabled
        }()
        if !normalized.isEnabled {
            normalized.nextRunAt = nil
        } else if normalized.nextRunAt == nil || scheduleChanged {
            normalized.nextRunAt = ScheduleEvaluator.nextFireDate(for: normalized, after: Date())
        }
        if let idx = existingIndex {
            tasks[idx] = normalized
        } else {
            tasks.append(normalized)
        }
        persist()
        return normalized
    }

    @discardableResult
    func delete(id: UUID) -> Bool {
        ensureLoaded()
        let before = tasks.count
        tasks.removeAll { $0.id == id }
        if let running = runningTasks.removeValue(forKey: id) {
            running.cancel()
        }
        guard tasks.count != before else { return false }
        persist()
        return true
    }

    @discardableResult
    func toggle(id: UUID, isEnabled: Bool? = nil) -> ScheduledTaskRecord? {
        ensureLoaded()
        guard let idx = tasks.firstIndex(where: { $0.id == id }) else { return nil }
        let nextState = isEnabled ?? !tasks[idx].isEnabled
        tasks[idx].isEnabled = nextState
        tasks[idx].nextRunAt = nextState
            ? ScheduleEvaluator.nextFireDate(for: tasks[idx], after: Date())
            : nil
        persist()
        return tasks[idx]
    }

    /// Immediately runs the task with `id`, bypassing schedule timing while preventing overlapping runs for the same task.
    @discardableResult
    func runNow(id: UUID) async -> ScheduledTaskRunOutcome? {
        guard !respectsEdition || !AppEnvironment.isAppStore else { return nil }
        ensureLoaded()
        guard !activeTaskIDs.contains(id) else { return nil }
        guard let record = tasks.first(where: { $0.id == id }) else { return nil }
        activeTaskIDs.insert(record.id)
        return await executeClaimedTask(record, at: Date())
    }

    /// Evaluates all enabled tasks against `now` and concurrently dispatches any that are due without blocking the scheduler loop.
    func tick(now: Date = Date()) async {
        guard !respectsEdition || !AppEnvironment.isAppStore else { return }
        ensureLoaded()
        let dueTasks = tasks.filter { task in
            !activeTaskIDs.contains(task.id) && ScheduleEvaluator.isDue(task, at: now)
        }
        for task in dueTasks {
            activeTaskIDs.insert(task.id)
            let taskID = task.id
            let runner = Task { [weak self] in
                guard let self else { return }
                _ = await self.executeClaimedTask(task, at: now)
            }
            runningTasks[taskID] = runner
        }
    }

    // MARK: - Execution

    private func executeClaimedTask(_ record: ScheduledTaskRecord, at startedAt: Date) async -> ScheduledTaskRunOutcome {
        defer {
            activeTaskIDs.remove(record.id)
            runningTasks.removeValue(forKey: record.id)
        }

        let timeoutSeconds = max(1, record.timeoutSeconds)
        let handler = executionHandler
        let cancelHandler = cancellationHandler

        let outcome: ScheduledTaskRunOutcome
        if let handler {
            outcome = await runWithTimeout(
                seconds: timeoutSeconds,
                record: record,
                cancellationHandler: cancelHandler
            ) {
                await handler(record)
            }
        } else {
            outcome = ScheduledTaskRunOutcome(
                succeeded: false,
                statusLabel: "no-handler",
                errorMessage: "No execution handler configured"
            )
        }

        let suppress = outcome.suppressedNotification || (record.isHeartbeat && Self.isHeartbeatOK(outcome.outputText))
        let finalOutcome = ScheduledTaskRunOutcome(
            succeeded: outcome.succeeded,
            statusLabel: suppress ? "heartbeat-ok" : outcome.statusLabel,
            outputText: outcome.outputText,
            threadID: outcome.threadID,
            errorMessage: outcome.errorMessage,
            suppressedNotification: suppress
        )

        if let idx = tasks.firstIndex(where: { $0.id == record.id }) {
            tasks[idx].lastRunAt = startedAt
            tasks[idx].lastStatus = finalOutcome.statusLabel
            tasks[idx].lastError = finalOutcome.errorMessage
            if let returnedThreadID = finalOutcome.threadID, tasks[idx].threadMode == .continueThread {
                tasks[idx].targetThreadID = returnedThreadID
            }
            if tasks[idx].kind == .once {
                tasks[idx].isEnabled = false
                tasks[idx].nextRunAt = nil
            } else {
                tasks[idx].nextRunAt = ScheduleEvaluator.nextFireDate(for: tasks[idx], after: startedAt)
            }
            persist()
        }

        return finalOutcome
    }

    private final class TimeoutRunState: @unchecked Sendable {
        private let lock = NSLock()
        private var continuation: CheckedContinuation<ScheduledTaskRunOutcome, Never>?
        private var workTask: Task<Void, Never>?
        private var timeoutTask: Task<Void, Never>?
        private var settledOutcome: ScheduledTaskRunOutcome?
        private var finished = false

        func attach(
            continuation: CheckedContinuation<ScheduledTaskRunOutcome, Never>,
            workTask: Task<Void, Never>,
            timeoutTask: Task<Void, Never>
        ) {
            lock.lock()
            if finished {
                let outcome = settledOutcome ?? ScheduledTaskRunOutcome(
                    succeeded: false,
                    statusLabel: "cancelled",
                    errorMessage: "Scheduled task cancelled"
                )
                lock.unlock()
                workTask.cancel()
                timeoutTask.cancel()
                continuation.resume(returning: outcome)
                return
            }
            self.continuation = continuation
            self.workTask = workTask
            self.timeoutTask = timeoutTask
            lock.unlock()
        }

        func claimCompletion(_ outcome: ScheduledTaskRunOutcome) -> (
            claimed: Bool,
            continuation: CheckedContinuation<ScheduledTaskRunOutcome, Never>?,
            workTask: Task<Void, Never>?,
            timeoutTask: Task<Void, Never>?
        ) {
            lock.lock()
            defer { lock.unlock() }
            guard !finished else { return (false, nil, nil, nil) }
            finished = true
            settledOutcome = outcome
            let cont = continuation
            let work = workTask
            let timer = timeoutTask
            continuation = nil
            workTask = nil
            timeoutTask = nil
            return (true, cont, work, timer)
        }
    }

    private func runWithTimeout(
        seconds: Int,
        record: ScheduledTaskRecord,
        cancellationHandler: CancellationHandler?,
        operation: @escaping @Sendable () async -> ScheduledTaskRunOutcome
    ) async -> ScheduledTaskRunOutcome {
        let state = TimeoutRunState()
        return await withTaskCancellationHandler {
            await withCheckedContinuation { continuation in
                let workTask = Task {
                    let outcome = await operation()
                    let res = state.claimCompletion(outcome)
                    if res.claimed {
                        res.timeoutTask?.cancel()
                        res.continuation?.resume(returning: outcome)
                    }
                }
                let timeoutTask = Task {
                    try? await Task.sleep(nanoseconds: UInt64(seconds) * 1_000_000_000)
                    guard !Task.isCancelled else { return }
                    let timedOut = ScheduledTaskRunOutcome(
                        succeeded: false,
                        statusLabel: "timed-out",
                        errorMessage: "Scheduled task timed out after \(seconds)s"
                    )
                    let res = state.claimCompletion(timedOut)
                    if res.claimed {
                        res.workTask?.cancel()
                        if let cancellationHandler {
                            await cancellationHandler(record)
                        }
                        res.continuation?.resume(returning: timedOut)
                    }
                }
                state.attach(continuation: continuation, workTask: workTask, timeoutTask: timeoutTask)
            }
        } onCancel: {
            let cancelled = ScheduledTaskRunOutcome(
                succeeded: false,
                statusLabel: "cancelled",
                errorMessage: "Scheduled task cancelled"
            )
            let res = state.claimCompletion(cancelled)
            if res.claimed {
                res.workTask?.cancel()
                res.timeoutTask?.cancel()
                if let cancellationHandler {
                    Task {
                        await cancellationHandler(record)
                    }
                }
                res.continuation?.resume(returning: cancelled)
            }
        }
    }

    // MARK: - Persistence

    private func ensureLoaded() {
        guard !loaded else { return }
        loaded = true
        guard let data = try? Data(contentsOf: fileURL), !data.isEmpty else {
            tasks = []
            return
        }
        tasks = (try? jsonDecoder.decode([ScheduledTaskRecord].self, from: data)) ?? []
    }

    private func persist() {
        guard let data = try? jsonEncoder.encode(tasks) else { return }
        let dir = fileURL.deletingLastPathComponent()
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        try? data.write(to: fileURL, options: .atomic)
    }
}
