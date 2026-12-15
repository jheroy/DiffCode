import Foundation

/// Liveness / stall severity for an actively running agent turn.
public enum AgentRunStallLevel: String, Codable, Equatable, Hashable, Sendable {
    /// Normal active run: streaming deltas, tool activity, or active subagents are progressing.
    case healthy
    /// Main turn has been waiting >= 60s while one or more subagents are still actively working.
    case waitingForSubagent
    /// Main turn has been waiting >= 60s while one or more long-running command tools are active.
    case waitingForCommand
    /// No activity for >= 60s on a main turn without active subagents or running commands.
    case silent
    /// No activity for >= 180s (including when all subagents have also been silent without active commands).
    case suspectedStall
    /// User requested cancellation >= 15s ago and the turn has still not exited.
    case cancelTimeout

    public var isWarning: Bool {
        switch self {
        case .healthy, .waitingForSubagent, .waitingForCommand:
            return false
        case .silent, .suspectedStall, .cancelTimeout:
            return true
        }
    }
}

/// Evaluated liveness result at a specific instant.
public struct AgentRunLivenessEvaluation: Equatable, Hashable, Sendable {
    public let level: AgentRunStallLevel
    public let silentSeconds: Int
    public let cancelingSeconds: Int
    public let waitingSeconds: Int

    public init(
        level: AgentRunStallLevel,
        silentSeconds: Int,
        cancelingSeconds: Int,
        waitingSeconds: Int = 0
    ) {
        self.level = level
        self.silentSeconds = silentSeconds
        self.cancelingSeconds = cancelingSeconds
        self.waitingSeconds = max(0, waitingSeconds)
    }
}

/// High-water-mark lengths already counted for a single tool call so full/merged `toolCallUpdated`
/// payloads never inflate `outputCharCount` across repeated updates.
public struct AgentToolCharHighWaterMark: Equatable, Hashable, Sendable {
    public var input: Int
    public var output: Int

    public init(input: Int = 0, output: Int = 0) {
        self.input = max(0, input)
        self.output = max(0, output)
    }
}

/// Runtime liveness snapshot for an active turn, used by both the timeline running bar
/// and the sidebar warning indicator.
public struct AgentRunLivenessSnapshot: Equatable, Hashable, Sendable {
    public static let silentThresholdSeconds: TimeInterval = 60
    public static let suspectedStallThresholdSeconds: TimeInterval = 180
    public static let cancelTimeoutThresholdSeconds: TimeInterval = 15

    public var turnID: UUID
    public var outputCharCount: Int
    public var lastActivityAt: Date
    public var lastMainActivityAt: Date
    public var lastSubagentActivityAt: Date?
    public var activeSubagentCount: Int
    public var subagentHasActiveCommand: Bool
    public var activeCommandToolCount: Int
    public var earliestActiveCommandStartedAt: Date?
    public var isWaitingApproval: Bool
    public var cancelingSince: Date?
    public var toolCharHighWaterMarks: [String: AgentToolCharHighWaterMark]

    public init(
        turnID: UUID,
        outputCharCount: Int = 0,
        lastActivityAt: Date = Date(),
        lastMainActivityAt: Date? = nil,
        lastSubagentActivityAt: Date? = nil,
        activeSubagentCount: Int = 0,
        subagentHasActiveCommand: Bool = false,
        activeCommandToolCount: Int = 0,
        earliestActiveCommandStartedAt: Date? = nil,
        isWaitingApproval: Bool = false,
        cancelingSince: Date? = nil,
        toolCharHighWaterMarks: [String: AgentToolCharHighWaterMark] = [:]
    ) {
        self.turnID = turnID
        self.outputCharCount = max(0, outputCharCount)
        self.lastActivityAt = lastActivityAt
        self.lastMainActivityAt = lastMainActivityAt ?? lastActivityAt
        self.lastSubagentActivityAt = lastSubagentActivityAt
        self.activeSubagentCount = max(0, activeSubagentCount)
        self.subagentHasActiveCommand = subagentHasActiveCommand
        self.activeCommandToolCount = max(0, activeCommandToolCount)
        self.earliestActiveCommandStartedAt = earliestActiveCommandStartedAt
        self.isWaitingApproval = isWaitingApproval
        self.cancelingSince = cancelingSince
        self.toolCharHighWaterMarks = toolCharHighWaterMarks
    }

    /// Evaluates the current stall severity at `now`.
    public func evaluate(at now: Date = Date()) -> AgentRunLivenessEvaluation {
        let silentSeconds = max(0, Int(now.timeIntervalSince(lastActivityAt)))
        let mainSilentSeconds = max(0, Int(now.timeIntervalSince(lastMainActivityAt)))
        let cancelingSeconds: Int
        if let cancelingSince {
            cancelingSeconds = max(0, Int(now.timeIntervalSince(cancelingSince)))
            if TimeInterval(cancelingSeconds) >= Self.cancelTimeoutThresholdSeconds {
                return AgentRunLivenessEvaluation(
                    level: .cancelTimeout,
                    silentSeconds: silentSeconds,
                    cancelingSeconds: cancelingSeconds
                )
            }
        } else {
            cancelingSeconds = 0
        }

        if isWaitingApproval {
            return AgentRunLivenessEvaluation(
                level: .healthy,
                silentSeconds: silentSeconds,
                cancelingSeconds: cancelingSeconds
            )
        }

        let silentInterval = TimeInterval(silentSeconds)
        let commandWaitSeconds: Int = {
            if let earliestActiveCommandStartedAt {
                return max(0, Int(now.timeIntervalSince(earliestActiveCommandStartedAt)))
            }
            return mainSilentSeconds
        }()
        let commandWaitInterval = TimeInterval(commandWaitSeconds)

        if activeSubagentCount > 0 {
            let subagentSilentSeconds: Int
            if let lastSubagentActivityAt {
                subagentSilentSeconds = max(0, Int(now.timeIntervalSince(lastSubagentActivityAt)))
            } else {
                subagentSilentSeconds = silentSeconds
            }
            // Combine overall silence with subagent silence so starting a new subagent batch after
            // recent main-turn activity never falsely triggers "May be stalled · 0s" due to an older
            // `lastSubagentActivityAt` timestamp from a prior subagent in the same turn.
            let effectiveSubagentSilentSeconds = min(silentSeconds, subagentSilentSeconds)
            let subagentIsProgressing = subagentHasActiveCommand
                || TimeInterval(effectiveSubagentSilentSeconds) < Self.suspectedStallThresholdSeconds
            if subagentIsProgressing {
                let waitSeconds = max(mainSilentSeconds, silentSeconds)
                if TimeInterval(waitSeconds) >= Self.silentThresholdSeconds {
                    return AgentRunLivenessEvaluation(
                        level: .waitingForSubagent,
                        silentSeconds: silentSeconds,
                        cancelingSeconds: cancelingSeconds,
                        waitingSeconds: waitSeconds
                    )
                }
                if activeCommandToolCount > 0,
                   max(commandWaitInterval, silentInterval) >= Self.silentThresholdSeconds {
                    return AgentRunLivenessEvaluation(
                        level: .waitingForCommand,
                        silentSeconds: silentSeconds,
                        cancelingSeconds: cancelingSeconds,
                        waitingSeconds: max(commandWaitSeconds, silentSeconds)
                    )
                }
                return AgentRunLivenessEvaluation(
                    level: .healthy,
                    silentSeconds: silentSeconds,
                    cancelingSeconds: cancelingSeconds
                )
            }

            // All subagents have been silent for >= 180s with no active command.
            // If the main turn itself is still executing a long command, apply the same 60s waiting threshold.
            if activeCommandToolCount > 0 {
                let waitSeconds = max(commandWaitSeconds, silentSeconds)
                if TimeInterval(waitSeconds) >= Self.silentThresholdSeconds {
                    return AgentRunLivenessEvaluation(
                        level: .waitingForCommand,
                        silentSeconds: silentSeconds,
                        cancelingSeconds: cancelingSeconds,
                        waitingSeconds: waitSeconds
                    )
                }
                return AgentRunLivenessEvaluation(
                    level: .healthy,
                    silentSeconds: silentSeconds,
                    cancelingSeconds: cancelingSeconds
                )
            }
            return AgentRunLivenessEvaluation(
                level: .suspectedStall,
                silentSeconds: silentSeconds,
                cancelingSeconds: cancelingSeconds
            )
        }

        if activeCommandToolCount > 0 {
            let waitSeconds = max(commandWaitSeconds, silentSeconds)
            if TimeInterval(waitSeconds) >= Self.silentThresholdSeconds {
                return AgentRunLivenessEvaluation(
                    level: .waitingForCommand,
                    silentSeconds: silentSeconds,
                    cancelingSeconds: cancelingSeconds,
                    waitingSeconds: waitSeconds
                )
            }
            return AgentRunLivenessEvaluation(
                level: .healthy,
                silentSeconds: silentSeconds,
                cancelingSeconds: cancelingSeconds
            )
        }

        if silentInterval >= Self.suspectedStallThresholdSeconds {
            return AgentRunLivenessEvaluation(
                level: .suspectedStall,
                silentSeconds: silentSeconds,
                cancelingSeconds: cancelingSeconds
            )
        }
        if silentInterval >= Self.silentThresholdSeconds {
            return AgentRunLivenessEvaluation(
                level: .silent,
                silentSeconds: silentSeconds,
                cancelingSeconds: cancelingSeconds
            )
        }
        return AgentRunLivenessEvaluation(
            level: .healthy,
            silentSeconds: silentSeconds,
            cancelingSeconds: cancelingSeconds
        )
    }

    /// Applies a single stream delta, deduplicating full/merged tool call payloads via per-tool
    /// high-water marks. Returns `true` if `outputCharCount` or activity timestamps changed.
    @discardableResult
    mutating func applyDelta(_ delta: ProviderStreamDelta, at now: Date = Date()) -> Bool {
        let isSubagentDelta: Bool
        let increment: Int
        switch delta {
        case .messageDelta(let text):
            isSubagentDelta = false
            increment = text.count
        case .thinkingDelta(let text):
            isSubagentDelta = false
            increment = text.count
        case .toolCallStarted(let id, _, _, let input, _):
            isSubagentDelta = false
            increment = recordToolHighWaterMark(key: "tool:\(id)", inputCount: input?.count, outputCount: nil)
        case .toolCallUpdated(let id, _, _, let input, let output):
            isSubagentDelta = false
            increment = recordToolHighWaterMark(key: "tool:\(id)", inputCount: input?.count, outputCount: output?.count)
        case .subagentUpdated:
            isSubagentDelta = true
            increment = 0
        case .subagentChildEvent(let subagentID, _, let payload):
            isSubagentDelta = true
            switch payload {
            case .messageDelta(let text):
                increment = text.count
            case .thinkingDelta(let text):
                increment = text.count
            case .toolCallStarted(let id, _, _, let input, _):
                increment = recordToolHighWaterMark(key: "sub:\(subagentID):\(id)", inputCount: input?.count, outputCount: nil)
            case .toolCallUpdated(let id, _, _, let input, let output):
                increment = recordToolHighWaterMark(key: "sub:\(subagentID):\(id)", inputCount: input?.count, outputCount: output?.count)
            default:
                increment = 0
            }
        default:
            isSubagentDelta = false
            increment = 0
        }

        var changed = false
        if increment > 0 {
            outputCharCount += increment
            changed = true
        }
        if Self.refreshesActivity(for: delta) {
            if now > lastActivityAt {
                lastActivityAt = now
                changed = true
            }
            if isSubagentDelta {
                if let existing = lastSubagentActivityAt {
                    if now > existing {
                        lastSubagentActivityAt = now
                        changed = true
                    }
                } else {
                    lastSubagentActivityAt = now
                    changed = true
                }
            } else if now > lastMainActivityAt {
                lastMainActivityAt = now
                changed = true
            }
        }
        return changed
    }

    private mutating func recordToolHighWaterMark(
        key: String,
        inputCount: Int?,
        outputCount: Int?
    ) -> Int {
        var mark = toolCharHighWaterMarks[key] ?? AgentToolCharHighWaterMark()
        var added = 0
        if let inputCount, inputCount > mark.input {
            added += inputCount - mark.input
            mark.input = inputCount
        }
        if let outputCount, outputCount > mark.output {
            added += outputCount - mark.output
            mark.output = outputCount
        }
        toolCharHighWaterMarks[key] = mark
        return added
    }

    /// Compact display string for streamed output character count (e.g. `420`, `4.2k`, `100k`, `1.0M`).
    public static func formatOutputCharCount(_ count: Int) -> String {
        let clamped = max(0, count)
        if clamped < 1_000 {
            return "\(clamped)"
        }
        if clamped >= 999_950 {
            let m = Double(clamped) / 1_000_000.0
            return String(format: "%.1fM", m)
        }
        let k = Double(clamped) / 1_000.0
        if clamped >= 99_950 {
            return String(format: "%.0fk", k)
        }
        return String(format: "%.1fk", k)
    }

    /// Coarse-grained output character bucket for sidebar tooltips so `< 1k` streaming does not
    /// trigger 30Hz sidebar summary mutations on every token.
    public static func formatSidebarBucketedOutputCharCount(_ count: Int) -> String? {
        let clamped = max(0, count)
        guard clamped >= 100 else { return nil }
        if clamped < 1_000 {
            return "\((clamped / 100) * 100)+"
        }
        return formatOutputCharCount(clamped)
    }

    /// Formats a silent/cancel duration compactly (e.g. `45s`, `1m 20s`, `1h 02m`).
    public static func formatCompactDuration(seconds: Int) -> String {
        let s = max(0, seconds)
        if s < 60 {
            return "\(s)s"
        }
        let h = s / 3600
        let m = (s % 3600) / 60
        let r = s % 60
        if h > 0 {
            return String(format: "%dh %02dm", h, m)
        }
        return String(format: "%dm %02ds", m, r)
    }

    /// Computes how many output characters a single stream delta contributes in isolation.
    static func deltaOutputCharIncrement(for delta: ProviderStreamDelta) -> Int {
        var scratch = AgentRunLivenessSnapshot(turnID: UUID())
        scratch.applyDelta(delta, at: scratch.lastActivityAt)
        return scratch.outputCharCount
    }

    /// Whether receiving this delta counts as genuine forward liveness activity.
    static func refreshesActivity(for delta: ProviderStreamDelta) -> Bool {
        switch delta {
        case .slashCommandsUpdated:
            return false
        case .messageDelta(let text):
            return !text.isEmpty
        case .thinkingDelta(let text):
            return !text.isEmpty
        case .subagentChildEvent(_, _, let payload):
            switch payload {
            case .messageDelta(let text):
                return !text.isEmpty
            case .thinkingDelta(let text):
                return !text.isEmpty
            default:
                return true
            }
        case .sessionStarted,
             .turnCursor,
             .thinkingFinished,
             .toolCallStarted,
             .toolCallUpdated,
             .permissionRequested,
             .userInputRequested,
             .usageUpdated,
             .taskStepsUpdated,
             .subagentUpdated,
             .swarmBoardUpdated,
             .statusNote,
             .turnCompleted,
             .turnFailed:
            return true
        }
    }

    /// Estimates output character count and initial tool high-water marks from an existing turn record.
    static func estimateOutputStats(for turn: AgentTurnRecord) -> (count: Int, toolMarks: [String: AgentToolCharHighWaterMark]) {
        var total = turn.assistantMarkdown.count + turn.thinkingText.count
        var marks: [String: AgentToolCharHighWaterMark] = [:]
        for item in turn.items {
            if case let .toolCall(id, _, _, input, output, _, _, _) = item.kind {
                let inCount = input?.count ?? 0
                let outCount = output?.count ?? 0
                let key = "tool:\(id)"
                var mark = marks[key] ?? AgentToolCharHighWaterMark()
                if inCount > mark.input {
                    total += inCount - mark.input
                    mark.input = inCount
                }
                if outCount > mark.output {
                    total += outCount - mark.output
                    mark.output = outCount
                }
                marks[key] = mark
            }
        }
        return (total, marks)
    }

    /// Estimates output character count from an existing turn record.
    static func estimateOutputCharCount(for turn: AgentTurnRecord) -> Int {
        estimateOutputStats(for: turn).count
    }

    /// Returns `true` when the tool call represents a shell/command execution tool whose execution
    /// may legitimately run for minutes without streaming intermediate output.
    static func isCommandTool(kind: String?, title: String) -> Bool {
        let normalizedKind = kind?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() ?? ""
        if ["execute", "bash", "shell", "command", "run", "commandexecution", "command_execution"].contains(normalizedKind) {
            return true
        }
        if [
            "read", "view", "edit", "write", "delete", "move", "patch",
            "search", "grep", "glob", "find",
            "fetch", "web", "browser",
            "ask_question", "question", "elicitation", "think", "switch_mode",
        ].contains(normalizedKind) {
            return false
        }
        let trimmedTitle = title.trimmingCharacters(in: .whitespacesAndNewlines)
        if !trimmedTitle.isEmpty,
           trimmedTitle.lowercased() != "tool",
           CommandToolFormatter.isGenericCommandToolName(trimmedTitle) {
            return true
        }
        return false
    }

    /// Counts currently active (non-terminal, non-approval-waiting) shell/command tools in `turn`
    /// along with the earliest start timestamp among them.
    static func activeCommandStats(for turn: AgentTurnRecord) -> (count: Int, earliestStartedAt: Date?) {
        var count = 0
        var earliest: Date?
        for item in turn.items {
            guard case let .toolCall(_, title, kind, _, _, status, _, _) = item.kind,
                  !status.isTerminal,
                  status != .permissionRequested,
                  status != .approvalRequested,
                  isCommandTool(kind: kind, title: title) else {
                continue
            }
            count += 1
            if let existing = earliest {
                if item.createdAt < existing {
                    earliest = item.createdAt
                }
            } else {
                earliest = item.createdAt
            }
        }
        return (count, earliest)
    }

    /// Estimates the latest known activity timestamp from an existing turn record.
    static func estimateLastActivityAt(for turn: AgentTurnRecord) -> Date {
        var latest = turn.startedAt
        for item in turn.items where item.createdAt > latest {
            latest = item.createdAt
        }
        return latest
    }
}
