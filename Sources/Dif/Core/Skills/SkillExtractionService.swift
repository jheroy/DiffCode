import Foundation
import OSLog

// MARK: - Automatic Two-Stage Skill Extraction Service (Alma-Aligned)

/// Structured failure report surfaced to users when automatic skill extraction fails.
struct SkillExtractionErrorDetail: Identifiable, Equatable, Hashable, Sendable {
    var id: UUID = UUID()
    var threadID: UUID
    var threadTitle: String
    var turnID: UUID
    var failedPhase: String
    var modelSummary: String
    var summary: String
    var detailText: String
    var logFilePath: String
    var occurredAt: Date = Date()
}

/// Thread-safe file + OSLog logger dedicated to automatic skill extraction diagnostics.
enum SkillExtractionLogger {
    private static let osLogger = Logger(subsystem: "com.nanshanbei.DiffCode", category: "SkillExtraction")
    private static let fileLock = NSLock()
    private static let maxLogFileBytes: UInt64 = 2 * 1024 * 1024
    private static let maxSnippetCharacters = 1_000

    static var defaultLogFileURL: URL {
        URL(fileURLWithPath: Sandbox.realHome, isDirectory: true)
            .appendingPathComponent("Library/Logs/DiffCode", isDirectory: true)
            .appendingPathComponent("skill-extraction.log", isDirectory: false)
    }

    static func log(
        level: String = "INFO",
        event: String,
        threadID: UUID? = nil,
        turnID: UUID? = nil,
        threadTitle: String? = nil,
        fields: [(String, String)] = [],
        detail: String? = nil,
        logFileURL: URL? = nil
    ) {
        let timestamp = ISO8601DateFormatter().string(from: Date())
        var parts: [String] = ["[\(timestamp)]", "[\(level)]", event]
        if let threadID {
            parts.append("thread=\(threadID.uuidString.prefix(8))")
        }
        if let turnID {
            parts.append("turn=\(turnID.uuidString.prefix(8))")
        }
        if let threadTitle {
            let cleanTitle = sanitizeSingleLine(threadTitle, maxLength: 60)
            if !cleanTitle.isEmpty {
                parts.append("title=\"\(cleanTitle)\"")
            }
        }
        for (key, value) in fields {
            let cleanVal = sanitizeSingleLine(value, maxLength: 300)
            parts.append("\(key)=\(cleanVal)")
        }
        var line = parts.joined(separator: " ")
        if let detail {
            let trimmed = detail.trimmingCharacters(in: .whitespacesAndNewlines)
            if !trimmed.isEmpty {
                let clipped = truncate(trimmed, maxLength: maxSnippetCharacters)
                line += "\n  detail: \(clipped.replacingOccurrences(of: "\n", with: "\n  "))"
            }
        }

        switch level {
        case "ERROR":
            osLogger.error("\(line, privacy: .public)")
        case "WARN":
            osLogger.warning("\(line, privacy: .public)")
        default:
            osLogger.notice("\(line, privacy: .public)")
        }

        appendLine(line + "\n", to: logFileURL ?? defaultLogFileURL)
    }

    static func modelLabel(for selection: ModelSelection?, usesDecisions: Bool? = nil) -> String {
        guard let selection else { return "none" }
        let modelID = selection.modelID?.trimmingCharacters(in: .whitespacesAndNewlines)
        let resolvedModelID = (modelID?.isEmpty == false) ? modelID! : "default"
        var base = "\(selection.provider.rawValue)/\(resolvedModelID)"
        if let effort = selection.reasoningEffort, !effort.isEmpty {
            base += " (effort=\(effort))"
        }
        if let usesDecisions {
            base += usesDecisions ? " [decisions]" : " [chat]"
        }
        return base
    }

    static func truncate(_ text: String, maxLength: Int = maxSnippetCharacters) -> String {
        guard text.count > maxLength else { return text }
        let idx = text.index(text.startIndex, offsetBy: maxLength)
        return String(text[..<idx]) + "… (truncated, total \(text.count) chars)"
    }

    private static func sanitizeSingleLine(_ text: String, maxLength: Int) -> String {
        let single = text
            .replacingOccurrences(of: "\r\n", with: " ")
            .replacingOccurrences(of: "\n", with: " ")
            .replacingOccurrences(of: "\r", with: " ")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        return truncate(single, maxLength: maxLength)
    }

    private static func appendLine(_ line: String, to fileURL: URL) {
        guard let data = line.data(using: .utf8) else { return }
        fileLock.lock()
        defer { fileLock.unlock() }

        let fm = FileManager.default
        let dirURL = fileURL.deletingLastPathComponent()
        do {
            if !fm.fileExists(atPath: dirURL.path) {
                try fm.createDirectory(at: dirURL, withIntermediateDirectories: true)
            }
            if let attrs = try? fm.attributesOfItem(atPath: fileURL.path),
               let fileSize = attrs[.size] as? UInt64,
               fileSize >= maxLogFileBytes {
                let backupURL = fileURL.appendingPathExtension("1")
                try? fm.removeItem(at: backupURL)
                try? fm.moveItem(at: fileURL, to: backupURL)
            }
            if fm.fileExists(atPath: fileURL.path) {
                let handle = try FileHandle(forWritingTo: fileURL)
                defer { try? handle.close() }
                try handle.seekToEnd()
                try handle.write(contentsOf: data)
            } else {
                try data.write(to: fileURL, options: .atomic)
            }
        } catch {
            osLogger.error("Failed to write skill-extraction log: \(error.localizedDescription, privacy: .public)")
        }
    }
}

/// Live progress phase emitted while background automatic skill extraction runs for a turn.
enum SkillExtractionProgressStage: String, Equatable, Hashable, Sendable {
    case analyzing
    case extracting
    case saving
    case suggested
    case done
    case skipped
    case noModel
    case failed
}

/// Progress snapshot reported during automatic skill extraction.
struct SkillExtractionProgress: Equatable, Hashable, Sendable {
    var threadID: UUID
    var turnID: UUID
    var stage: SkillExtractionProgressStage
    var message: String
    var extractedSkill: ExtractedSkillRecord? = nil
}

/// Eligibility verdict for triggering automatic skill extraction after a completed turn.
enum SkillExtractionEligibility: Equatable, Sendable {
    case eligible(cumulativeToolCalls: Int, newToolCallsSinceLastAnalysis: Int)
    case skipDisabled
    case skipUnsupportedOrigin
    case skipIncompleteTurn
    case skipAlreadyAnalyzed
    case skipMissingProjectRoot
    case skipBelowMinToolCalls(actual: Int, required: Int)
    case skipBackoffNotMet(newToolCalls: Int, requiredNew: Int, previousAnalyzedCount: Int)
}

/// Stage 1 evaluation output (produced either by a Decisions model like `mercury-decide` or a standard chat LLM).
struct SkillExtractionStage1Result: Equatable, Sendable {
    var worthy: Bool
    var skillName: String
    var skillDescription: String
    var reasoning: String
    var existingSkillToUpdate: String?
    var usedDecisionsProtocol: Bool
    var confidence: Double?
}

/// Result returned when persisting an extracted skill to disk with post-write validation & rollback.
struct SavedExtractedSkillResult: Equatable, Sendable {
    var skillID: String
    var name: String
    var description: String
    var directoryPath: String
    var skillFilePath: String
    var action: ExtractedSkillActionKind
}

/// Final outcome of running the two-stage automatic skill extraction pipeline on a turn.
struct SkillExtractionRunResult: Equatable, Sendable {
    var turnState: TurnSkillExtractionState
    var didWriteToDisk: Bool
    var stage: SkillExtractionProgressStage
    var detailMessage: String
    var errorDetail: SkillExtractionErrorDetail? = nil
}

/// Two-stage background automatic skill extraction engine modeled after Alma:
/// - Trigger gates & exponential backoff on cumulative tool calls
/// - Hierarchical conversation condensation (earlier messages condensed + recent 8 messages full)
/// - Stage 1: Value assessment (auto-routes to `/v1/decisions` when Stage 1 uses `mercury-decide`, or JSON LLM prompt otherwise)
/// - Stage 2: Full `SKILL.md` authoring (create or merge-update existing skill) with YAML frontmatter sanitization
/// - Project-scoped persistence by default (`.agents/skills`) with post-write discovery verification & automatic rollback
enum SkillExtractionService {
    // MARK: - Alma-Aligned Constants

    static let recentMessageWindow = 8
    static let earlierTextMaxLength = 300
    static let earlierSectionMaxLength = 3_000
    static let recentTextMaxLength = 3_000
    static let totalConversationMaxLength = 18_000
    static let stage1TimeoutSeconds: TimeInterval = 35
    static let stage2TimeoutSeconds: TimeInterval = 75
    /// Calibrated probability floor for Mercury Decide `worthy` (`noul`) question, matching Alma's selective posture.
    static let decisionsWorthyThreshold: Double = 0.60
    /// Upper bound on existing skill choices passed into `/v1/decisions` criteria.
    static let maxDecisionsExistingSkillChoices = 25

    typealias OneShotTextGenerator = @Sendable (
        _ prompt: String,
        _ selection: ModelSelection,
        _ cwd: URL?,
        _ timeoutSeconds: TimeInterval
    ) async throws -> String

    typealias UsesDecisionsProtocolChecker = @Sendable (_ selection: ModelSelection) async -> Bool

    // MARK: - Message Normalization & Tool Counting

    struct CondensedMessage: Equatable, Sendable {
        enum Role: String, Sendable {
            case user
            case assistant
        }

        var role: Role
        var textSegments: [String]
        var toolNames: [String]
    }

    /// Returns the prefix of `turns` up to and including `targetTurnID` so subsequent in-flight turns
    /// never pollute tool-call counts, backoff watermarks, or extracted conversation context.
    static func turnsUpTo(targetTurnID: UUID, in turns: [AgentTurnRecord]) -> [AgentTurnRecord] {
        guard let idx = turns.firstIndex(where: { $0.id == targetTurnID }) else {
            return []
        }
        return Array(turns[...idx])
    }

    /// Counts cumulative tool call invocations across all turns in a thread.
    static func countCumulativeToolCalls(in turns: [AgentTurnRecord]) -> Int {
        var total = 0
        for turn in turns {
            for item in turn.items {
                if case .toolCall = item.kind {
                    total += 1
                }
            }
        }
        return total
    }

    /// Evaluates whether a finished turn should trigger automatic skill extraction,
    /// mirroring Alma's threshold and exponential backoff rule (`newToolCalls >= max(minToolCalls, previousCount)`).
    static func evaluateEligibility(
        thread: AgentThreadRecord,
        targetTurn: AgentTurnRecord,
        config: SkillExtractionConfiguration,
        projectRootPath: String?
    ) -> SkillExtractionEligibility {
        guard config.enabled else {
            return .skipDisabled
        }

        if thread.origin.isContextArtifactOrigin || thread.origin == .subagent {
            return .skipUnsupportedOrigin
        }

        guard targetTurn.status == .completed else {
            return .skipIncompleteTurn
        }

        if targetTurn.skillExtraction?.hasAttemptedExtraction == true {
            return .skipAlreadyAnalyzed
        }

        if config.storageTarget.isProjectScoped {
            let trimmedRoot = projectRootPath?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            if trimmedRoot.isEmpty {
                return .skipMissingProjectRoot
            }
        }

        let scopedTurns = turnsUpTo(targetTurnID: targetTurn.id, in: thread.turns)
        guard !scopedTurns.isEmpty else {
            return .skipIncompleteTurn
        }

        let minToolCalls = SkillExtractionConfiguration.clampedMinToolCalls(config.minToolCalls)
        let cumulativeToolCalls = countCumulativeToolCalls(in: scopedTurns)
        guard cumulativeToolCalls >= minToolCalls else {
            return .skipBelowMinToolCalls(actual: cumulativeToolCalls, required: minToolCalls)
        }

        var lastAnalyzedCount = 0
        for turn in scopedTurns {
            if let meta = turn.skillExtraction, meta.countsTowardBackoff, meta.analyzedToolCallCount > lastAnalyzedCount {
                lastAnalyzedCount = meta.analyzedToolCallCount
            }
        }

        let newToolCalls = cumulativeToolCalls - lastAnalyzedCount
        let requiredNew = max(minToolCalls, lastAnalyzedCount)
        if lastAnalyzedCount > 0 && newToolCalls < requiredNew {
            return .skipBackoffNotMet(
                newToolCalls: newToolCalls,
                requiredNew: requiredNew,
                previousAnalyzedCount: lastAnalyzedCount
            )
        }

        return .eligible(
            cumulativeToolCalls: cumulativeToolCalls,
            newToolCallsSinceLastAnalysis: newToolCalls
        )
    }

    // MARK: - Conversation Condensation (Alma `wBi` Algorithm)

    /// Converts DiffCode `AgentTurnRecord`s into flat User/Assistant message entries preserving tool call ordering.
    static func extractMessages(from turns: [AgentTurnRecord]) -> [CondensedMessage] {
        var result: [CondensedMessage] = []
        result.reserveCapacity(turns.count * 2)

        for turn in turns {
            let userText = turn.userMessage.trimmingCharacters(in: .whitespacesAndNewlines)
            if !userText.isEmpty {
                result.append(CondensedMessage(role: .user, textSegments: [userText], toolNames: []))
            }

            var assistantTexts: [String] = []
            var assistantTools: [String] = []

            func flushAssistant() {
                if !assistantTexts.isEmpty || !assistantTools.isEmpty {
                    result.append(CondensedMessage(
                        role: .assistant,
                        textSegments: assistantTexts,
                        toolNames: assistantTools
                    ))
                    assistantTexts.removeAll(keepingCapacity: true)
                    assistantTools.removeAll(keepingCapacity: true)
                }
            }

            var sawMarkdownItem = false
            for item in turn.items {
                switch item.kind {
                case .markdown(let text):
                    let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
                    if !trimmed.isEmpty {
                        assistantTexts.append(trimmed)
                        sawMarkdownItem = true
                    }
                case .toolCall(_, let title, let kind, _, _, _, _, _):
                    let label = normalizedToolLabel(kind: kind, title: title)
                    if !label.isEmpty {
                        assistantTools.append(label)
                    }
                case .userSteerMessage(let text, _, _, _):
                    flushAssistant()
                    let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
                    if !trimmed.isEmpty {
                        result.append(CondensedMessage(role: .user, textSegments: [trimmed], toolNames: []))
                    }
                default:
                    break
                }
            }

            if !sawMarkdownItem {
                let fallback = turn.assistantMarkdown.trimmingCharacters(in: .whitespacesAndNewlines)
                if !fallback.isEmpty {
                    assistantTexts.append(fallback)
                }
            }

            flushAssistant()
        }

        return result
    }

    private static func normalizedToolLabel(kind: String?, title: String) -> String {
        let trimmedKind = kind?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        let trimmedTitle = title.trimmingCharacters(in: .whitespacesAndNewlines)
        if !trimmedKind.isEmpty && !trimmedTitle.isEmpty && trimmedKind.caseInsensitiveCompare(trimmedTitle) != .orderedSame {
            let compactTitle = trimmedTitle.count > 80 ? String(trimmedTitle.prefix(80)) + "..." : trimmedTitle
            return "\(trimmedKind) (\(compactTitle))"
        }
        if !trimmedTitle.isEmpty {
            return trimmedTitle.count > 80 ? String(trimmedTitle.prefix(80)) + "..." : trimmedTitle
        }
        return trimmedKind
    }

    /// Formats a conversation using Alma's exact two-tier condensation algorithm:
    /// - Earlier messages (before last 8): 300-char text cap, `[Tool: name]`, section capped at 3,000 chars
    /// - Recent messages (last 8): 3,000-char text cap, `**Tool:** name`
    /// - Total output capped at 18,000 chars
    static func formatConversation(from turns: [AgentTurnRecord]) -> String {
        formatConversation(messages: extractMessages(from: turns))
    }

    static func formatConversation(messages: [CondensedMessage]) -> String {
        let splitIndex = max(0, messages.count - recentMessageWindow)
        let earlier = Array(messages.prefix(splitIndex))
        let recent = Array(messages.suffix(from: splitIndex))

        var sections: [String] = []

        if !earlier.isEmpty {
            var lines: [String] = []
            for msg in earlier {
                let speaker = msg.role == .user ? "User" : "Assistant"
                for text in msg.textSegments where !text.isEmpty {
                    let clipped = text.count > earlierTextMaxLength
                        ? String(text.prefix(earlierTextMaxLength)) + "..."
                        : text
                    lines.append("\(speaker): \(clipped)")
                }
                for tool in msg.toolNames where !tool.isEmpty {
                    lines.append("[Tool: \(tool)]")
                }
            }
            if !lines.isEmpty {
                let joined = lines.joined(separator: "\n")
                let capped = joined.count > earlierSectionMaxLength
                    ? String(joined.prefix(earlierSectionMaxLength)) + "\n..."
                    : joined
                sections.append("## Earlier Context (\(earlier.count) messages, condensed)\n\n\(capped)")
            }
        }

        if !recent.isEmpty {
            var blocks: [String] = []
            for msg in recent {
                let speaker = msg.role == .user ? "User" : "Assistant"
                for text in msg.textSegments where !text.isEmpty {
                    let clipped = text.count > recentTextMaxLength
                        ? String(text.prefix(recentTextMaxLength)) + "..."
                        : text
                    blocks.append("**\(speaker):** \(clipped)")
                }
                for tool in msg.toolNames where !tool.isEmpty {
                    blocks.append("**Tool:** \(tool)")
                }
            }
            if !blocks.isEmpty {
                sections.append("## Recent Conversation (\(recent.count) messages)\n\n\(blocks.joined(separator: "\n\n"))")
            }
        }

        let combined = sections.joined(separator: "\n\n---\n\n")
        if combined.count > totalConversationMaxLength {
            return String(combined.prefix(totalConversationMaxLength)) + "\n\n...(truncated)"
        }
        return combined
    }

    // MARK: - Stage 1 Prompts & Parsing (Chat LLM & Mercury Decide `/v1/decisions`)

    static func buildStage1ChatPrompt(
        formattedConversation: String,
        toolCallCount: Int,
        existingSkills: [SkillDefinition],
        updatableSkills: [SkillDefinition]? = nil
    ) -> String {
        let resolvedUpdatable = updatableSkills ?? existingSkills
        let existingList = existingSkills.isEmpty
            ? "(none)"
            : existingSkills.map { "- \($0.name): \($0.description)" }.joined(separator: "\n")
        let updatableList = resolvedUpdatable.isEmpty
            ? "(none — set existingSkillToUpdate to null)"
            : resolvedUpdatable.map { "- \($0.name): \($0.description)" }.joined(separator: "\n")

        return """
        You are a skill extraction analyst. Your task is to analyze a completed AI conversation and determine if it contains a reusable workflow pattern worth extracting as a reusable "Skill".

        ## What is a Skill?

        A Skill is a reusable instruction set that teaches an AI assistant how to perform a specific type of task. Skills are stored as markdown files and automatically loaded when relevant.

        ## When to Extract a Skill

        **EXTRACT when the conversation demonstrates:**
        - A multi-step workflow that could be reused (e.g., "deploy to staging", "set up a new React component with tests")
        - Domain-specific procedures with non-obvious steps
        - A tool usage pattern combining multiple tools in a specific way
        - A process the user is likely to repeat in future conversations
        - Specialized knowledge about a codebase, API, or system

        **DO NOT extract when:**
        - The conversation is a simple Q&A or chat
        - The task is highly specific to a one-time situation (e.g., "fix this exact bug")
        - The workflow is trivial (1-2 simple steps)
        - An existing skill already covers this workflow adequately
        - The conversation is mostly debugging/troubleshooting a specific issue
        - The task is purely informational (explaining concepts, reading code)

        ## Guidelines

        - Be VERY selective - most conversations should NOT produce a skill
        - Only extract genuinely reusable patterns
        - Prefer concise, focused skills over broad, vague ones
        - The skill name should be kebab-case (e.g., "deploy-staging", "setup-react-component")
        - The description should be a single concise sentence in Simplified Chinese (简体中文) explaining when to use the skill
        - Write `reasoning` in Simplified Chinese (简体中文)

        ## Existing Skills (Deduplication Reference)

        The following skills already exist. If the conversation's workflow is already adequately covered by any of them, skip extraction:

        \(existingList)

        ## Updatable Skills (Allowed Targets for `existingSkillToUpdate`)

        Only set "existingSkillToUpdate" to a skill name from the list below; if updating is not appropriate or the list is empty, set "existingSkillToUpdate" to null and use a distinct new skillName:

        \(updatableList)

        ## Response Format

        Respond with a JSON object only:
        {
          "worthy": true/false,
          "skillName": "kebab-case-name",
          "skillDescription": "One sentence describing when to use this skill",
          "reasoning": "Brief explanation of your decision",
          "existingSkillToUpdate": "updatable-skill-name or null"
        }

        If not worthy, still provide skillName/skillDescription as empty strings.

        ---

        The following conversation involved \(toolCallCount) tool calls. Analyze whether it contains a reusable workflow worth extracting as a skill.

        ## Conversation:

        \(formattedConversation)

        Respond with JSON only.
        """
    }

    /// Builds a structured `/v1/decisions` envelope prompt for `mercury-decide` Stage 1 evaluation.
    static func buildStage1DecisionsPrompt(
        formattedConversation: String,
        toolCallCount: Int,
        existingSkills: [SkillDefinition],
        updatableSkills: [SkillDefinition]
    ) -> String? {
        let existingList = existingSkills.isEmpty
            ? "(none)"
            : existingSkills.map { "- \($0.name): \($0.description)" }.joined(separator: "\n")

        let stateText = """
        [Skill Extraction Evaluation]
        Cumulative tool calls: \(toolCallCount)

        ## Existing Skills
        \(existingList)

        ## Criteria
        EXTRACT ONLY when the conversation demonstrates a genuinely reusable multi-step workflow, domain-specific procedure with non-obvious steps, repeatable tool usage pattern, or specialized repository/API/system procedure likely to be repeated in future conversations.
        DO NOT extract for simple Q&A/chat, one-time bug fixes or debugging detours, trivial 1-2 step tasks, purely informational explanations, or workflows already adequately covered by an existing skill.
        Be VERY selective - most conversations should NOT produce a skill.

        ## Conversation
        \(formattedConversation)
        """

        var questionDict: [String: JSONValue] = [
            "worthy": .object([
                "type": .string("noul"),
                "instructions": .string(
                    "Be VERY selective. Determine whether this conversation demonstrates a genuinely reusable multi-step workflow worth extracting or updating as a Skill according to the criteria in the state (true only for reusable procedures, false for Q&A, one-off bug fixes, debugging detours, trivial 1-2 step tasks, or already-covered workflows)."
                ),
            ]),
            "action": .object([
                "type": .string("choice"),
                "instructions": .string(
                    "Choose whether to skip extraction, create a brand-new reusable skill, or update one of the existing skills listed in the state."
                ),
                "criteria": .object([
                    "skip": .string("Not worth extracting: simple Q&A, one-off bugfix/debugging, trivial task, purely informational, or already adequately covered by an existing skill."),
                    "create": .string("Demonstrates a genuinely reusable multi-step workflow not yet covered by any existing skill; create a new skill."),
                    "update": .string("Overlaps with an existing skill listed in the state and adds meaningful new steps, commands, or pitfalls; update that existing skill."),
                ]),
            ]),
        ]

        let boundedUpdatable = Array(updatableSkills.prefix(maxDecisionsExistingSkillChoices))
        if !boundedUpdatable.isEmpty {
            var skillCriteria: [String: JSONValue] = [
                "none": .string("None of the existing skills should be updated (either skipping extraction or creating a new skill)."),
            ]
            for skill in boundedUpdatable {
                let desc = skill.description.trimmingCharacters(in: .whitespacesAndNewlines)
                skillCriteria[skill.name] = .string(desc.isEmpty ? "Existing skill \(skill.name)" : desc)
            }
            questionDict["existing_skill"] = .object([
                "type": .string("choice"),
                "instructions": .string(
                    "If action is 'update', select the exact existing skill name to update; otherwise select 'none'."
                ),
                "criteria": .object(skillCriteria),
            ])
        }

        return OpenAICompatibleAPIDriver.buildDecisionsEnvelopePrompt(
            state: .string(stateText),
            questions: .object(questionDict)
        )
    }

    /// Parses a standard JSON Stage 1 evaluation response using balanced-brace JSON extraction.
    static func parseStage1ChatResult(from raw: String) -> SkillExtractionStage1Result? {
        for jsonString in extractBalancedJSONObjects(from: raw) {
            guard let data = jsonString.data(using: .utf8),
                  let decoded = try? JSONValue.decode(from: data),
                  case .object(let obj) = decoded,
                  obj["worthy"] != nil else {
                continue
            }

            let worthy = obj["worthy"]?.boolValue ?? false
            let skillName = obj["skillName"]?.stringValue?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            let skillDescription = obj["skillDescription"]?.stringValue?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            let reasoning = obj["reasoning"]?.stringValue?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            let rawExisting = obj["existingSkillToUpdate"]?.stringValue?.trimmingCharacters(in: .whitespacesAndNewlines)
            let existingSkill: String? = {
                guard let rawExisting,
                      !rawExisting.isEmpty,
                      rawExisting.caseInsensitiveCompare("null") != .orderedSame,
                      rawExisting.caseInsensitiveCompare("none") != .orderedSame else {
                    return nil
                }
                return rawExisting
            }()

            return SkillExtractionStage1Result(
                worthy: worthy,
                skillName: skillName,
                skillDescription: skillDescription,
                reasoning: reasoning,
                existingSkillToUpdate: existingSkill,
                usedDecisionsProtocol: false,
                confidence: nil
            )
        }
        return nil
    }

    /// Parses a `/v1/decisions` Stage 1 response from `mercury-decide`.
    static func parseStage1DecisionsResult(
        from raw: String,
        updatableSkills: [SkillDefinition],
        worthyThreshold: Double = decisionsWorthyThreshold
    ) -> SkillExtractionStage1Result? {
        guard let answers = OpenAICompatibleAPIDriver.parseDecisionsAnswers(from: raw),
              let worthyAnswer = answers["worthy"] else {
            return nil
        }

        let pWorthy = worthyAnswer.probabilityTrue ?? (worthyAnswer.boolValue.map { $0 ? 1.0 : 0.0 })
        guard let pWorthy else { return nil }

        let actionChoice = answers["action"]?.choiceValue?
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .lowercased()

        let pct = Int((pWorthy * 100).rounded())
        let isWorthy = (pWorthy >= worthyThreshold) && (actionChoice != "skip")

        guard isWorthy else {
            let reasonDetail: String
            if actionChoice == "skip" {
                reasonDetail = "Mercury Decide chose skip (worthy confidence \(pct)%)."
            } else {
                reasonDetail = "Mercury Decide below threshold (worthy confidence \(pct)% < \(Int((worthyThreshold * 100).rounded()))%)."
            }
            return SkillExtractionStage1Result(
                worthy: false,
                skillName: "",
                skillDescription: "",
                reasoning: reasonDetail,
                existingSkillToUpdate: nil,
                usedDecisionsProtocol: true,
                confidence: pWorthy
            )
        }

        var matchedExisting: String? = nil
        if actionChoice == "update",
           let rawSelected = answers["existing_skill"]?.choiceValue?.trimmingCharacters(in: .whitespacesAndNewlines),
           !rawSelected.isEmpty,
           rawSelected.caseInsensitiveCompare("none") != .orderedSame {
            if let exact = updatableSkills.first(where: { $0.name.caseInsensitiveCompare(rawSelected) == .orderedSame }) {
                matchedExisting = exact.name
            }
        }

        let resolvedAction = matchedExisting != nil ? "update (\(matchedExisting!))" : "create"
        return SkillExtractionStage1Result(
            worthy: true,
            skillName: matchedExisting ?? "",
            skillDescription: "",
            reasoning: "Mercury Decide: worthy (\(pct)%), action=\(resolvedAction).",
            existingSkillToUpdate: matchedExisting,
            usedDecisionsProtocol: true,
            confidence: pWorthy
        )
    }

    // MARK: - Stage 2 Skill Authoring Prompt & Cleanup (Alma `VQa` + `p$r`/`u$r`)

    static func buildStage2AuthorPrompt(
        formattedConversation: String,
        analysis: SkillExtractionStage1Result,
        existingSkillContent: String?
    ) -> String {
        let nameLine = analysis.skillName.isEmpty
            ? "- Name: (choose a concise kebab-case skill name, e.g. \"deploy-staging\")"
            : "- Name: \(analysis.skillName)"
        let descLine = analysis.skillDescription.isEmpty
            ? "- Description: (write one concise sentence in Simplified Chinese / 简体中文 describing when to use this skill)"
            : "- Description: \(analysis.skillDescription)"

        let taskSection: String
        if let existingSkillContent,
           !existingSkillContent.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
           let targetExisting = analysis.existingSkillToUpdate {
            taskSection = """
            Based on this conversation, UPDATE the existing skill "\(targetExisting)".

            ## Existing Skill Content:
            \(existingSkillContent)

            ## New Conversation (contains improvements/additions):
            \(formattedConversation)

            ## Skill Details:
            \(nameLine)
            \(descLine)

            Generate the complete updated SKILL.md content. Merge the new knowledge with the existing skill, keeping what's still valid and adding what's new.
            """
        } else {
            taskSection = """
            Based on this conversation, create a new skill.

            ## Conversation:
            \(formattedConversation)

            ## Skill Details:
            \(nameLine)
            \(descLine)

            Generate the complete SKILL.md content.
            """
        }

        return """
        You are a skill author. Your task is to generate a complete, high-quality SKILL.md file based on the conversation below.

        ## SKILL.md Format

        A skill file has YAML frontmatter followed by markdown instructions:

        ```markdown
        ---
        name: {skillName}
        description: {skillDescription}
        allowed-tools:
          - Bash
          - Read
          - Write
        ---

        # Skill Title

        Clear, actionable instructions for the AI assistant...
        ```

        ## Guidelines for Writing Skills

        1. **Be specific and actionable** - Write clear step-by-step instructions
        2. **Include tool usage patterns** - Specify which tools to use and how
        3. **Add examples** - Include command examples, code snippets, or templates where helpful
        4. **Handle edge cases** - Mention common pitfalls and how to handle them
        5. **Keep it focused** - One skill = one workflow. Don't try to cover everything
        6. **Use imperative mood** - Write direct, actionable steps
        7. **allowed-tools** - Only list tools that the skill genuinely needs (Bash, Read, Write, Edit, Glob, Grep, etc.)
        8. **Language (简体中文)** - Write the `description` in YAML frontmatter and ALL markdown prose (headings, step instructions, explanations, pitfalls, tables, and notes) in clear, natural **Simplified Chinese (简体中文)**. Keep YAML keys, `name` (lowercase kebab-case), `allowed-tools` tool names, shell commands, code snippets, file paths, and technical identifiers in their original form.

        ## What to Extract From the Conversation

        - The core workflow steps that were performed
        - Key commands, code patterns, or configurations used
        - Decision points and how to handle them
        - Error handling patterns observed
        - Any domain-specific knowledge demonstrated

        ## What NOT to Include

        - Conversation-specific details (file paths, variable names specific to this task)
        - Debugging detours or mistakes made during the conversation
        - User-specific preferences (unless they're part of the workflow)
        - Redundant explanations

        Generate ONLY the complete SKILL.md content (including the --- frontmatter delimiters). No other text.

        ---

        \(taskSection)
        """
    }

    /// Cleans markdown fences (including CRLF line endings and prefatory/trailing prose around fenced blocks)
    /// from a generated `SKILL.md`, verifies `---` frontmatter presence, and applies Alma's YAML scalar quoting repair.
    static func cleanAndSanitizeGeneratedSkillMarkdown(_ raw: String) -> String? {
        let normalized = raw
            .replacingOccurrences(of: "\r\n", with: "\n")
            .replacingOccurrences(of: "\r", with: "\n")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        guard !normalized.isEmpty else { return nil }

        var lines = normalized.components(separatedBy: "\n")

        // Strip leading wrapper fence if the entire response starts with ``` / ```markdown.
        if let first = lines.first?.trimmingCharacters(in: .whitespaces), first.hasPrefix("```") {
            lines.removeFirst()
            if let lastFenceIdx = lines.lastIndex(where: { $0.trimmingCharacters(in: .whitespaces) == "```" }) {
                let trailingAfterFence = lines[(lastFenceIdx + 1)...].allSatisfy {
                    $0.trimmingCharacters(in: .whitespaces).isEmpty
                }
                if trailingAfterFence {
                    lines = Array(lines[..<lastFenceIdx])
                }
            }
        }

        // Trim leading/trailing blank lines.
        while let first = lines.first, first.trimmingCharacters(in: .whitespaces).isEmpty {
            lines.removeFirst()
        }
        while let last = lines.last, last.trimmingCharacters(in: .whitespaces).isEmpty {
            lines.removeLast()
        }

        // If the model prefaced with commentary (optionally followed by ```markdown), locate the opening `---` line.
        if lines.first?.trimmingCharacters(in: .whitespaces) != "---" {
            guard let startIdx = lines.firstIndex(where: { $0.trimmingCharacters(in: .whitespaces) == "---" }) else {
                return nil
            }
            let precededByFence = lines[..<startIdx].contains {
                $0.trimmingCharacters(in: .whitespaces).hasPrefix("```")
            }
            lines = Array(lines[startIdx...])

            // If wrapped in an outer fence after prefatory prose, an odd count of fence lines from `---` onward
            // means the last fence line closes that outer wrapper (preserving any even-paired inner code blocks).
            if precededByFence {
                let fenceIndices = lines.indices.filter {
                    lines[$0].trimmingCharacters(in: .whitespaces).hasPrefix("```")
                }
                if fenceIndices.count % 2 == 1,
                   let closingWrapperIdx = fenceIndices.last,
                   lines[closingWrapperIdx].trimmingCharacters(in: .whitespaces) == "```" {
                    lines = Array(lines[..<closingWrapperIdx])
                }
            }
        }

        let text = lines.joined(separator: "\n").trimmingCharacters(in: .whitespacesAndNewlines)
        guard hasValidFrontmatterBlock(text) else { return nil }
        return sanitizeFrontmatterYAML(text)
    }

    /// Returns `true` iff `markdown` begins with a properly closed `--- ... ---` YAML frontmatter block.
    static func hasValidFrontmatterBlock(_ markdown: String) -> Bool {
        let normalized = markdown
            .replacingOccurrences(of: "\r\n", with: "\n")
            .replacingOccurrences(of: "\r", with: "\n")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        let lines = normalized.components(separatedBy: "\n")
        guard lines.count >= 3,
              lines[0].trimmingCharacters(in: .whitespaces) == "---" else {
            return false
        }
        return lines[1...].contains { $0.trimmingCharacters(in: .whitespaces) == "---" }
    }

    /// Strict structural check for a persistable `SKILL.md`: requires a closed `--- ... ---` frontmatter block,
    /// non-empty `name`, non-empty `description` (or `summary`), and non-empty markdown body.
    static func isValidSkillMarkdown(_ markdown: String) -> Bool {
        guard hasValidFrontmatterBlock(markdown) else { return false }
        let parsed = SkillRegistry.parseFrontmatter(from: markdown)
        let hasName = !(parsed.name?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ?? true)
        let hasDesc = !(parsed.description?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ?? true)
            || !(parsed.summary?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ?? true)
        let hasBody = !parsed.body.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        return hasName && hasDesc && hasBody
    }

    /// Mirrors Alma's `p$r` / `u$r` YAML frontmatter repair: wraps unquoted scalar values
    /// containing `: ` or ending with `:` in JSON double quotes so YAML parsers never fail.
    static func sanitizeFrontmatterYAML(_ markdown: String) -> String {
        let normalized = markdown
            .replacingOccurrences(of: "\r\n", with: "\n")
            .replacingOccurrences(of: "\r", with: "\n")

        let lines = normalized.components(separatedBy: "\n")
        guard lines.count >= 3,
              lines[0].trimmingCharacters(in: .whitespaces) == "---" else {
            return markdown
        }

        var closingIndex: Int?
        for idx in 1..<lines.count {
            if lines[idx].trimmingCharacters(in: .whitespaces) == "---" {
                closingIndex = idx
                break
            }
        }
        guard let closeIdx = closingIndex else { return markdown }

        let frontmatterLines = Array(lines[1..<closeIdx])
        var outLines: [String] = []
        var modified = false
        var i = 0

        while i < frontmatterLines.count {
            let line = frontmatterLines[i]
            guard let (key, firstValue) = parseKeyValueLine(line) else {
                outLines.append(line)
                i += 1
                continue
            }

            var combinedValue = firstValue
            var nextIdx = i + 1
            while nextIdx < frontmatterLines.count {
                let candidate = frontmatterLines[nextIdx]
                if isIndentedContinuationLine(candidate) && !isListItemLine(candidate) {
                    combinedValue += " " + candidate.trimmingCharacters(in: .whitespaces)
                    nextIdx += 1
                } else {
                    break
                }
            }

            if needsYAMLQuoting(combinedValue) {
                let quoted = jsonQuotedString(combinedValue)
                outLines.append("\(key): \(quoted)")
                modified = true
                i = nextIdx
            } else {
                outLines.append(line)
                i += 1
            }
        }

        guard modified else { return markdown }

        var rebuilt: [String] = ["---"]
        rebuilt.append(contentsOf: outLines)
        rebuilt.append("---")
        if closeIdx + 1 < lines.count {
            rebuilt.append(contentsOf: lines[(closeIdx + 1)...])
        }
        return rebuilt.joined(separator: "\n")
    }

    private static func parseKeyValueLine(_ line: String) -> (key: String, value: String)? {
        guard let colonIdx = line.firstIndex(of: ":") else { return nil }
        let keyPart = String(line[..<colonIdx])
        guard !keyPart.isEmpty,
              let firstChar = keyPart.first,
              firstChar.isLetter || firstChar == "_",
              keyPart.allSatisfy({ $0.isLetter || $0.isNumber || $0 == "_" || $0 == "." || $0 == "-" }) else {
            return nil
        }

        let afterColon = line[line.index(after: colonIdx)...]
        guard let firstAfter = afterColon.first, firstAfter == " " || firstAfter == "\t" else {
            return nil
        }
        let value = afterColon.trimmingCharacters(in: .whitespaces)
        guard !value.isEmpty else { return nil }
        return (keyPart, value)
    }

    private static func isIndentedContinuationLine(_ line: String) -> Bool {
        guard let first = line.first, first == " " || first == "\t" else { return false }
        return !line.trimmingCharacters(in: .whitespaces).isEmpty
    }

    private static func isListItemLine(_ line: String) -> Bool {
        let trimmed = line.trimmingCharacters(in: .whitespaces)
        return trimmed == "-" || trimmed.hasPrefix("- ") || trimmed.hasPrefix("-\t")
    }

    private static func needsYAMLQuoting(_ value: String) -> Bool {
        guard let first = value.first else { return false }
        let yamlSpecialStarts = Set<Character>(["\"", "'", "|", ">", "[", "{", "&", "*", "!", "%", "@", "`", "#"])
        if yamlSpecialStarts.contains(first) {
            return false
        }
        return value.contains(": ") || value.hasSuffix(":")
    }

    private static func jsonQuotedString(_ value: String) -> String {
        if let data = try? JSONEncoder().encode(value),
           let encoded = String(data: data, encoding: .utf8) {
            return encoded
        }
        let escaped = value
            .replacingOccurrences(of: "\\", with: "\\\\")
            .replacingOccurrences(of: "\"", with: "\\\"")
        return "\"\(escaped)\""
    }

    /// Ensures frontmatter `name:` matches `targetName` so directory name and parsed skill name stay consistent
    /// and never collide with higher-priority skills during `SkillRegistry` discovery.
    /// Replaces empty `name:`, spaceless `name:foo`, and removes duplicate `name:` entries in frontmatter.
    static func ensureFrontmatterName(_ markdown: String, targetName: String) -> String {
        let normalized = markdown
            .replacingOccurrences(of: "\r\n", with: "\n")
            .replacingOccurrences(of: "\r", with: "\n")
        let lines = normalized.components(separatedBy: "\n")
        guard lines.count >= 3,
              lines[0].trimmingCharacters(in: .whitespaces) == "---" else {
            return markdown
        }
        var closingIdx: Int?
        for idx in 1..<lines.count where lines[idx].trimmingCharacters(in: .whitespaces) == "---" {
            closingIdx = idx
            break
        }
        guard let closeIdx = closingIdx else { return markdown }

        var rebuiltFrontmatter: [String] = []
        var replaced = false
        for idx in 1..<closeIdx {
            let line = lines[idx]
            if isFrontmatterKeyLine(line, matchingKey: "name") {
                if !replaced {
                    rebuiltFrontmatter.append("name: \(targetName)")
                    replaced = true
                }
                // Drop any duplicate `name:` line so later empty/stale entries never overwrite it.
            } else {
                rebuiltFrontmatter.append(line)
            }
        }
        if !replaced {
            rebuiltFrontmatter.insert("name: \(targetName)", at: 0)
        }

        var output: [String] = ["---"]
        output.append(contentsOf: rebuiltFrontmatter)
        output.append("---")
        if closeIdx + 1 < lines.count {
            output.append(contentsOf: lines[(closeIdx + 1)...])
        }
        return output.joined(separator: "\n")
    }

    private static func isFrontmatterKeyLine(_ line: String, matchingKey targetKey: String) -> Bool {
        guard let first = line.first, first != " ", first != "\t", first != "#",
              let colonIdx = line.firstIndex(of: ":") else {
            return false
        }
        let keyPart = String(line[..<colonIdx]).trimmingCharacters(in: .whitespaces)
        return keyPart.caseInsensitiveCompare(targetKey) == .orderedSame
    }

    /// Resolves a non-colliding kebab-case skill name when creating a brand-new skill so higher-priority
    /// built-in, global, or sibling workspace skill directories never shadow the saved `SKILL.md`.
    static func resolveNonCollidingSkillName(
        baseName: String,
        existingSkills: [SkillDefinition],
        targetRootDirectory: String
    ) -> String {
        let normalizedBase = normalizeSkillName(baseName)
        let seed = normalizedBase.isEmpty ? "extracted-workflow" : normalizedBase

        func isShadowed(_ candidate: String) -> Bool {
            let targetFilePath = URL(fileURLWithPath: targetRootDirectory, isDirectory: true)
                .appendingPathComponent(candidate, isDirectory: true)
                .appendingPathComponent("SKILL.md", isDirectory: false)
                .resolvingSymlinksInPath()
                .standardizedFileURL.path
            for skill in existingSkills where skill.name.caseInsensitiveCompare(candidate) == .orderedSame {
                if skill.source == .builtIn || skill.skillFilePath.isEmpty {
                    return true
                }
                let discoveredCanonical = URL(fileURLWithPath: skill.skillFilePath)
                    .resolvingSymlinksInPath()
                    .standardizedFileURL.path
                if discoveredCanonical != targetFilePath {
                    return true
                }
            }
            return false
        }

        if !isShadowed(seed) {
            return seed
        }

        for attempt in 1...50 {
            let suffix = attempt == 1 ? "-workflow" : "-workflow-\(attempt)"
            let maxBaseLen = max(1, 64 - suffix.count)
            var prefix = String(seed.prefix(maxBaseLen))
            while prefix.hasSuffix("-") {
                prefix.removeLast()
            }
            let candidate = "\(prefix.isEmpty ? "skill" : prefix)\(suffix)"
            if !isShadowed(candidate) {
                return candidate
            }
        }
        return "\(String(seed.prefix(54)))-\(Int.random(in: 1000...9999))"
    }

    /// Normalizes a proposed skill name into a filesystem-safe kebab-case folder name.
    static func normalizeSkillName(_ raw: String) -> String {
        let lowered = raw
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .lowercased()
        var result = ""
        var previousWasHyphen = false
        for ch in lowered {
            if (ch >= "a" && ch <= "z") || (ch >= "0" && ch <= "9") {
                result.append(ch)
                previousWasHyphen = false
            } else if ch == "-" || ch == "_" || ch == " " || ch == "/" || ch == "." {
                if !result.isEmpty && !previousWasHyphen {
                    result.append("-")
                    previousWasHyphen = true
                }
            }
        }
        while result.hasSuffix("-") {
            result.removeLast()
        }
        if result.count > 64 {
            result = String(result.prefix(64))
            while result.hasSuffix("-") {
                result.removeLast()
            }
        }
        return result
    }

    // MARK: - Model Selection Resolution

    /// Resolves Stage 1 model selection (explicit Stage 1 config -> active thread model -> default agent model).
    static func resolveStage1ModelSelection(
        config: SkillExtractionConfiguration,
        threadModelSelection: ModelSelection?,
        defaultModelSelection: ModelSelection?
    ) -> ModelSelection? {
        config.stage1ModelSelection ?? threadModelSelection ?? defaultModelSelection
    }

    /// Resolves Stage 2 text-authoring model selection, ensuring a decisions-only model (like `mercury-decide`)
    /// is never accidentally used to author markdown prose.
    static func resolveStage2ModelSelection(
        config: SkillExtractionConfiguration,
        threadModelSelection: ModelSelection?,
        defaultModelSelection: ModelSelection?,
        usesDecisionsChecker: UsesDecisionsProtocolChecker
    ) async -> ModelSelection? {
        let candidates: [ModelSelection] = [
            config.stage2ModelSelection,
            threadModelSelection,
            defaultModelSelection,
        ].compactMap { $0 }

        for candidate in candidates {
            if await !usesDecisionsChecker(candidate) {
                return candidate
            }
        }
        return nil
    }

    // MARK: - Destination Paths & Disk Persistence with Validation & Rollback (Alma `vBi`)

    static func resolveSkillsRootDirectory(
        storageTarget: SkillExtractionStorageTarget,
        projectRootPath: String?,
        homeDirectoryPath: String = Sandbox.realHome
    ) -> String? {
        switch storageTarget {
        case .projectAgents:
            guard let root = projectRootPath?.trimmingCharacters(in: .whitespacesAndNewlines), !root.isEmpty else {
                return nil
            }
            return URL(fileURLWithPath: root, isDirectory: true)
                .appendingPathComponent(".agents/skills", isDirectory: true)
                .standardizedFileURL.path
        case .projectDiffCode:
            guard let root = projectRootPath?.trimmingCharacters(in: .whitespacesAndNewlines), !root.isEmpty else {
                return nil
            }
            return URL(fileURLWithPath: root, isDirectory: true)
                .appendingPathComponent(".diffcode/skills", isDirectory: true)
                .standardizedFileURL.path
        case .userAgents:
            return URL(fileURLWithPath: homeDirectoryPath, isDirectory: true)
                .appendingPathComponent(".agents/skills", isDirectory: true)
                .standardizedFileURL.path
        }
    }

    /// Returns `true` when `filePath` resides inside `projectRootPath`.
    static func isPathInsideProject(_ filePath: String, projectRootPath: String?) -> Bool {
        guard let root = projectRootPath?.trimmingCharacters(in: .whitespacesAndNewlines), !root.isEmpty else {
            return false
        }
        let stdRoot = URL(fileURLWithPath: root, isDirectory: true).standardizedFileURL.path
        let stdFile = URL(fileURLWithPath: filePath).standardizedFileURL.path
        let prefix = stdRoot.hasSuffix("/") ? stdRoot : stdRoot + "/"
        return stdFile.hasPrefix(prefix)
    }

    /// Computes display-friendly relative path when the target skill lives inside `projectRootPath`.
    static func displayPath(
        for filePath: String,
        projectRootPath: String?,
        homeDirectoryPath: String = Sandbox.realHome
    ) -> String {
        if let root = projectRootPath?.trimmingCharacters(in: .whitespacesAndNewlines), !root.isEmpty {
            let stdRoot = URL(fileURLWithPath: root, isDirectory: true).standardizedFileURL.path
            let stdFile = URL(fileURLWithPath: filePath).standardizedFileURL.path
            let prefix = stdRoot.hasSuffix("/") ? stdRoot : stdRoot + "/"
            if stdFile.hasPrefix(prefix) {
                return String(stdFile.dropFirst(prefix.count))
            }
        }
        let stdHome = URL(fileURLWithPath: homeDirectoryPath, isDirectory: true).standardizedFileURL.path
        let stdFile = URL(fileURLWithPath: filePath).standardizedFileURL.path
        let homePrefix = stdHome.hasSuffix("/") ? stdHome : stdHome + "/"
        if stdFile.hasPrefix(homePrefix) {
            return "~/" + String(stdFile.dropFirst(homePrefix.count))
        }
        return filePath
    }

    /// Saves `content` to `<targetDirectory>/SKILL.md`, validates frontmatter/body & refreshes discovery via `SkillRegistry`,
    /// and rolls back cleanly (removes newly created folder or file, or restores previous `SKILL.md`) if validation fails.
    static func saveSkillWithValidation(
        skillName: String,
        content: String,
        storageTarget: SkillExtractionStorageTarget,
        projectRootPath: String?,
        existingDirectoryPath: String? = nil,
        homeDirectoryPath: String = Sandbox.realHome,
        skillRegistry: SkillRegistry = .shared
    ) async -> SavedExtractedSkillResult? {
        let fm = FileManager.default
        let safeName = normalizeSkillName(skillName)
        guard !safeName.isEmpty else { return nil }

        let sanitizedContent = sanitizeFrontmatterYAML(content)
        guard isValidSkillMarkdown(sanitizedContent) else {
            return nil
        }

        let targetDirPath: String
        let action: ExtractedSkillActionKind
        let existedDirBeforeWrite: Bool

        if let existing = existingDirectoryPath?.trimmingCharacters(in: .whitespacesAndNewlines),
           !existing.isEmpty,
           fm.fileExists(atPath: existing) {
            targetDirPath = URL(fileURLWithPath: existing, isDirectory: true).standardizedFileURL.path
            existedDirBeforeWrite = true
            action = .updated
        } else {
            guard let skillsRoot = resolveSkillsRootDirectory(
                storageTarget: storageTarget,
                projectRootPath: projectRootPath,
                homeDirectoryPath: homeDirectoryPath
            ) else {
                return nil
            }
            let dirURL = URL(fileURLWithPath: skillsRoot, isDirectory: true)
                .appendingPathComponent(safeName, isDirectory: true)
                .standardizedFileURL
            // Guard against path traversal outside skillsRoot.
            let rootPrefix = skillsRoot.hasSuffix("/") ? skillsRoot : skillsRoot + "/"
            guard dirURL.path.hasPrefix(rootPrefix) else { return nil }
            targetDirPath = dirURL.path
            existedDirBeforeWrite = fm.fileExists(atPath: targetDirPath)
            action = existedDirBeforeWrite ? .updated : .created
        }

        let skillFileURL = URL(fileURLWithPath: targetDirPath, isDirectory: true)
            .appendingPathComponent("SKILL.md", isDirectory: false)
        let skillFilePath = skillFileURL.path
        let existedFileBeforeWrite = fm.fileExists(atPath: skillFilePath)
        let previousBackup: String? = existedFileBeforeWrite
            ? (try? String(contentsOfFile: skillFilePath, encoding: .utf8))
            : nil

        do {
            try fm.createDirectory(atPath: targetDirPath, withIntermediateDirectories: true)
            try sanitizedContent.write(toFile: skillFilePath, atomically: true, encoding: .utf8)
        } catch {
            if !existedDirBeforeWrite {
                try? fm.removeItem(atPath: targetDirPath)
            }
            return nil
        }

        // Verify the saved file can be discovered and parsed cleanly by SkillRegistry.
        let discovered = await skillRegistry.listSkills(repoRootPath: projectRootPath)
        let canonicalTargetFile = URL(fileURLWithPath: skillFilePath).resolvingSymlinksInPath().standardizedFileURL.path
        let matched = discovered.first { skill in
            guard !skill.skillFilePath.isEmpty else { return false }
            let canonicalDiscovered = URL(fileURLWithPath: skill.skillFilePath).resolvingSymlinksInPath().standardizedFileURL.path
            return canonicalDiscovered == canonicalTargetFile
        }

        guard let verified = matched else {
            // Rollback on validation failure (matching Alma's vBi rollback behavior, plus dirty-file cleanup).
            if !existedDirBeforeWrite {
                try? fm.removeItem(atPath: targetDirPath)
            } else if let previousBackup {
                try? previousBackup.write(toFile: skillFilePath, atomically: true, encoding: .utf8)
            } else if !existedFileBeforeWrite {
                try? fm.removeItem(atPath: skillFilePath)
            }
            _ = await skillRegistry.listSkills(repoRootPath: projectRootPath)
            return nil
        }

        return SavedExtractedSkillResult(
            skillID: verified.id,
            name: verified.name,
            description: verified.description,
            directoryPath: targetDirPath,
            skillFilePath: skillFilePath,
            action: action
        )
    }

    /// Logs noteworthy eligibility skips so users can diagnose why a turn did not trigger extraction.
    static func logEligibilitySkip(
        _ eligibility: SkillExtractionEligibility,
        thread: AgentThreadRecord,
        turnID: UUID,
        logFileURL: URL? = nil
    ) {
        switch eligibility {
        case .eligible, .skipDisabled, .skipUnsupportedOrigin, .skipIncompleteTurn, .skipAlreadyAnalyzed:
            return
        case .skipMissingProjectRoot:
            SkillExtractionLogger.log(
                event: "eligibility.skipped",
                threadID: thread.id,
                turnID: turnID,
                threadTitle: thread.title,
                fields: [("reason", "missing_project_root")],
                logFileURL: logFileURL
            )
        case let .skipBelowMinToolCalls(actual, required):
            SkillExtractionLogger.log(
                event: "eligibility.skipped",
                threadID: thread.id,
                turnID: turnID,
                threadTitle: thread.title,
                fields: [("reason", "below_min_tool_calls"), ("actual", "\(actual)"), ("required", "\(required)")],
                logFileURL: logFileURL
            )
        case let .skipBackoffNotMet(newToolCalls, requiredNew, previousAnalyzedCount):
            SkillExtractionLogger.log(
                event: "eligibility.skipped",
                threadID: thread.id,
                turnID: turnID,
                threadTitle: thread.title,
                fields: [
                    ("reason", "backoff_not_met"),
                    ("new_tools", "\(newToolCalls)"),
                    ("required_new", "\(requiredNew)"),
                    ("previous_analyzed", "\(previousAnalyzedCount)"),
                ],
                logFileURL: logFileURL
            )
        }
    }

    // MARK: - Full Two-Stage Pipeline Orchestration

    /// Runs the full Alma-aligned two-stage automatic skill extraction pipeline for a completed turn.
    static func runExtraction(
        thread: AgentThreadRecord,
        targetTurn: AgentTurnRecord,
        config: SkillExtractionConfiguration,
        projectRootPath: String?,
        threadModelSelection: ModelSelection?,
        defaultModelSelection: ModelSelection?,
        homeDirectoryPath: String = Sandbox.realHome,
        skillRegistry: SkillRegistry = .shared,
        usesDecisionsChecker: UsesDecisionsProtocolChecker? = nil,
        textGenerator: OneShotTextGenerator? = nil,
        logFileURL: URL? = nil,
        onProgress: (@Sendable (SkillExtractionProgress) -> Void)? = nil
    ) async -> SkillExtractionRunResult? {
        guard !Task.isCancelled else { return nil }

        let resolvedLogURL = logFileURL ?? SkillExtractionLogger.defaultLogFileURL
        let pipelineStart = Date()

        let eligibility = evaluateEligibility(
            thread: thread,
            targetTurn: targetTurn,
            config: config,
            projectRootPath: projectRootPath
        )

        guard case let .eligible(cumulativeToolCalls, newToolCallsSinceLast) = eligibility else {
            return nil
        }

        let scopedTurns = turnsUpTo(targetTurnID: targetTurn.id, in: thread.turns)
        guard !scopedTurns.isEmpty else { return nil }

        let resolvedDecisionsChecker: UsesDecisionsProtocolChecker = usesDecisionsChecker ?? { selection in
            await ProviderRegistry.shared.usesDecisionsProtocol(for: selection)
        }
        let resolvedTextGenerator: OneShotTextGenerator = textGenerator ?? { prompt, selection, cwd, timeout in
            try await ProviderRegistry.shared.generateOneShotText(
                prompt: prompt,
                modelSelection: selection,
                cwd: cwd,
                timeoutSeconds: timeout
            )
        }

        func emit(_ stage: SkillExtractionProgressStage, _ message: String, skill: ExtractedSkillRecord? = nil) {
            onProgress?(SkillExtractionProgress(
                threadID: thread.id,
                turnID: targetTurn.id,
                stage: stage,
                message: message,
                extractedSkill: skill
            ))
        }

        func elapsedMs(since start: Date = pipelineStart) -> Int {
            Int((Date().timeIntervalSince(start) * 1000).rounded())
        }

        func makeAnalyzedState(
            stage: SkillExtractionProgressStage,
            detail: String,
            confidence: Double? = nil,
            usedDecisions: Bool? = nil,
            extractedSkill: ExtractedSkillRecord? = nil
        ) -> TurnSkillExtractionState {
            TurnSkillExtractionState(
                analyzed: true,
                analyzedAt: Date(),
                analyzedToolCallCount: cumulativeToolCalls,
                noModelAvailable: false,
                failed: false,
                extractedSkill: extractedSkill,
                lastStageRaw: stage.rawValue,
                lastDetailMessage: detail,
                stage1Confidence: confidence,
                stage1UsedDecisionsProtocol: usedDecisions
            )
        }

        func makeFailedState(
            detail: String,
            confidence: Double? = nil,
            usedDecisions: Bool? = nil
        ) -> TurnSkillExtractionState {
            TurnSkillExtractionState(
                analyzed: false,
                analyzedAt: Date(),
                analyzedToolCallCount: cumulativeToolCalls,
                noModelAvailable: false,
                failed: true,
                extractedSkill: nil,
                lastStageRaw: SkillExtractionProgressStage.failed.rawValue,
                lastDetailMessage: detail,
                stage1Confidence: confidence,
                stage1UsedDecisionsProtocol: usedDecisions
            )
        }

        func makeNoModelState(
            detail: String,
            confidence: Double? = nil,
            usedDecisions: Bool? = nil
        ) -> TurnSkillExtractionState {
            TurnSkillExtractionState(
                analyzed: false,
                analyzedAt: Date(),
                analyzedToolCallCount: cumulativeToolCalls,
                noModelAvailable: true,
                failed: false,
                extractedSkill: nil,
                lastStageRaw: SkillExtractionProgressStage.noModel.rawValue,
                lastDetailMessage: detail,
                stage1Confidence: confidence,
                stage1UsedDecisionsProtocol: usedDecisions
            )
        }

        func makeErrorDetail(
            phase: String,
            modelSummary: String,
            summary: String,
            reason: String,
            rawSnippet: String? = nil
        ) -> SkillExtractionErrorDetail {
            let timestamp = ISO8601DateFormatter().string(from: Date())
            var lines: [String] = [
                "\(L("Time", "时间")): \(timestamp)",
                "\(L("Thread", "会话")): \(thread.title.isEmpty ? thread.id.uuidString : thread.title)",
                "\(L("Thread ID", "会话 ID")): \(thread.id.uuidString)",
                "\(L("Turn ID", "轮次 ID")): \(targetTurn.id.uuidString)",
                "\(L("Phase", "出错阶段")): \(phase)",
                "\(L("Model", "使用模型")): \(modelSummary)",
                "\(L("Tool Calls", "累计工具调用")): \(cumulativeToolCalls)",
                "",
                "\(L("Error Details", "错误详情")):",
                reason,
            ]
            if let rawSnippet {
                let trimmed = rawSnippet.trimmingCharacters(in: .whitespacesAndNewlines)
                if !trimmed.isEmpty {
                    lines.append("")
                    lines.append("\(L("Model Output Snippet", "模型返回片段")):")
                    lines.append(SkillExtractionLogger.truncate(trimmed, maxLength: 1_500))
                }
            }
            lines.append("")
            lines.append("\(L("Log File", "日志文件")): \(resolvedLogURL.path)")
            return SkillExtractionErrorDetail(
                threadID: thread.id,
                threadTitle: thread.title,
                turnID: targetTurn.id,
                failedPhase: phase,
                modelSummary: modelSummary,
                summary: summary,
                detailText: lines.joined(separator: "\n"),
                logFilePath: resolvedLogURL.path
            )
        }

        guard let stage1Selection = resolveStage1ModelSelection(
            config: config,
            threadModelSelection: threadModelSelection,
            defaultModelSelection: defaultModelSelection
        ) else {
            SkillExtractionLogger.log(
                level: "WARN",
                event: "pipeline.no_model",
                threadID: thread.id,
                turnID: targetTurn.id,
                threadTitle: thread.title,
                fields: [("phase", "stage1"), ("tools", "\(cumulativeToolCalls)")],
                logFileURL: resolvedLogURL
            )
            emit(.noModel, L("No model available for skill extraction.", "没有可用于技能提取的模型。"))
            return SkillExtractionRunResult(
                turnState: makeNoModelState(detail: "No Stage 1 model available"),
                didWriteToDisk: false,
                stage: .noModel,
                detailMessage: "No Stage 1 model available"
            )
        }

        let stage2Selection = await resolveStage2ModelSelection(
            config: config,
            threadModelSelection: threadModelSelection,
            defaultModelSelection: defaultModelSelection,
            usesDecisionsChecker: resolvedDecisionsChecker
        )
        guard !Task.isCancelled else { return nil }

        let cwdURL = projectRootPath
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .flatMap { $0.isEmpty ? nil : URL(fileURLWithPath: $0, isDirectory: true) }

        // Load existing skills (built-in excluded from updatable list; project scope restricts updates to workspace-local skills).
        let allSkills = await skillRegistry.listSkills(repoRootPath: projectRootPath)
        guard !Task.isCancelled else { return nil }

        let nonBuiltInSkills = allSkills.filter { $0.source != .builtIn }
        let updatableSkills: [SkillDefinition] = {
            if config.storageTarget.isProjectScoped {
                return nonBuiltInSkills.filter { $0.source == .workspaceLocal }
            }
            return nonBuiltInSkills
        }()

        let formattedConversation = formatConversation(from: scopedTurns)
        guard !formattedConversation.isEmpty else {
            SkillExtractionLogger.log(
                event: "pipeline.skipped",
                threadID: thread.id,
                turnID: targetTurn.id,
                threadTitle: thread.title,
                fields: [("reason", "empty_conversation"), ("tools", "\(cumulativeToolCalls)")],
                logFileURL: resolvedLogURL
            )
            emit(.skipped, L("Conversation has no extractable content.", "对话没有可提取的内容。"))
            return SkillExtractionRunResult(
                turnState: makeAnalyzedState(stage: .skipped, detail: "Empty formatted conversation"),
                didWriteToDisk: false,
                stage: .skipped,
                detailMessage: "Empty formatted conversation"
            )
        }

        // --- Stage 1: Value Evaluation ---
        emit(.analyzing, L("Analyzing conversation for reusable skill patterns…", "正在分析对话是否包含可复用技能流程…"))

        let stage1UsesDecisions = await resolvedDecisionsChecker(stage1Selection)
        guard !Task.isCancelled else { return nil }

        let stage1ModelLabel = SkillExtractionLogger.modelLabel(for: stage1Selection, usesDecisions: stage1UsesDecisions)
        let stage2ModelLabel = SkillExtractionLogger.modelLabel(for: stage2Selection)
        let stage1PhaseTitle = L("Stage 1 (Value Evaluation)", "第一阶段（价值评估）")
        let stage2PhaseTitle = L("Stage 2 (Skill Authoring)", "第二阶段（技能编写）")
        let savePhaseTitle = L("Save & Validation", "保存校验")

        SkillExtractionLogger.log(
            event: "pipeline.started",
            threadID: thread.id,
            turnID: targetTurn.id,
            threadTitle: thread.title,
            fields: [
                ("tools", "\(cumulativeToolCalls)"),
                ("new_tools", "\(newToolCallsSinceLast)"),
                ("stage1", stage1ModelLabel),
                ("stage2", stage2ModelLabel),
                ("existing_skills", "\(nonBuiltInSkills.count)"),
                ("updatable_skills", "\(updatableSkills.count)"),
                ("conv_chars", "\(formattedConversation.count)"),
            ],
            logFileURL: resolvedLogURL
        )

        let stage1Start = Date()
        let stage1Result: SkillExtractionStage1Result?
        var stage1RawOutput: String = ""
        do {
            if stage1UsesDecisions {
                guard let prompt = buildStage1DecisionsPrompt(
                    formattedConversation: formattedConversation,
                    toolCallCount: cumulativeToolCalls,
                    existingSkills: nonBuiltInSkills,
                    updatableSkills: updatableSkills
                ) else {
                    let detailMsg = "Failed to build decisions prompt"
                    SkillExtractionLogger.log(
                        level: "ERROR",
                        event: "stage1.failed",
                        threadID: thread.id,
                        turnID: targetTurn.id,
                        threadTitle: thread.title,
                        fields: [("model", stage1ModelLabel), ("reason", "build_prompt_failed")],
                        logFileURL: resolvedLogURL
                    )
                    let summary = L("Failed to build Decisions request.", "构造决策请求失败。")
                    emit(.failed, summary)
                    return SkillExtractionRunResult(
                        turnState: makeFailedState(detail: detailMsg, usedDecisions: true),
                        didWriteToDisk: false,
                        stage: .failed,
                        detailMessage: detailMsg,
                        errorDetail: makeErrorDetail(
                            phase: stage1PhaseTitle,
                            modelSummary: stage1ModelLabel,
                            summary: summary,
                            reason: detailMsg
                        )
                    )
                }
                let raw = try await resolvedTextGenerator(prompt, stage1Selection, cwdURL, stage1TimeoutSeconds)
                guard !Task.isCancelled else { return nil }
                stage1RawOutput = raw
                stage1Result = parseStage1DecisionsResult(from: raw, updatableSkills: updatableSkills)
            } else {
                let prompt = buildStage1ChatPrompt(
                    formattedConversation: formattedConversation,
                    toolCallCount: cumulativeToolCalls,
                    existingSkills: nonBuiltInSkills,
                    updatableSkills: updatableSkills
                )
                let raw = try await resolvedTextGenerator(prompt, stage1Selection, cwdURL, stage1TimeoutSeconds)
                guard !Task.isCancelled else { return nil }
                stage1RawOutput = raw
                stage1Result = parseStage1ChatResult(from: raw)
            }
        } catch {
            if Task.isCancelled { return nil }
            let errText = error.localizedDescription
            let fullErr = "\(errText)\n(\(String(reflecting: error)))"
            let detailMsg = "Stage 1 error: \(errText)"
            SkillExtractionLogger.log(
                level: "ERROR",
                event: "stage1.error",
                threadID: thread.id,
                turnID: targetTurn.id,
                threadTitle: thread.title,
                fields: [("model", stage1ModelLabel), ("elapsed_ms", "\(elapsedMs(since: stage1Start))")],
                detail: fullErr,
                logFileURL: resolvedLogURL
            )
            let summary = L("Stage 1 analysis failed.", "第一阶段价值评估失败。")
            emit(.failed, summary)
            return SkillExtractionRunResult(
                turnState: makeFailedState(detail: detailMsg, usedDecisions: stage1UsesDecisions),
                didWriteToDisk: false,
                stage: .failed,
                detailMessage: detailMsg,
                errorDetail: makeErrorDetail(
                    phase: stage1PhaseTitle,
                    modelSummary: stage1ModelLabel,
                    summary: summary,
                    reason: fullErr
                )
            )
        }

        guard let analysis = stage1Result else {
            let detailMsg = "Stage 1 parse failed"
            SkillExtractionLogger.log(
                level: "ERROR",
                event: "stage1.parse_failed",
                threadID: thread.id,
                turnID: targetTurn.id,
                threadTitle: thread.title,
                fields: [("model", stage1ModelLabel), ("elapsed_ms", "\(elapsedMs(since: stage1Start))")],
                detail: stage1RawOutput.isEmpty ? "(empty response)" : stage1RawOutput,
                logFileURL: resolvedLogURL
            )
            let summary = L("Stage 1 response could not be parsed.", "第一阶段评估结果解析失败。")
            emit(.failed, summary)
            return SkillExtractionRunResult(
                turnState: makeFailedState(detail: detailMsg, usedDecisions: stage1UsesDecisions),
                didWriteToDisk: false,
                stage: .failed,
                detailMessage: detailMsg,
                errorDetail: makeErrorDetail(
                    phase: stage1PhaseTitle,
                    modelSummary: stage1ModelLabel,
                    summary: summary,
                    reason: L(
                        "Stage 1 model returned a response that did not match the expected evaluation format.",
                        "第一阶段模型返回的结果不符合预期格式，无法解析。"
                    ),
                    rawSnippet: stage1RawOutput.isEmpty ? "(empty response)" : stage1RawOutput
                )
            )
        }

        let confidenceField = analysis.confidence.map { String(format: "%.3f", $0) } ?? "n/a"
        SkillExtractionLogger.log(
            event: "stage1.completed",
            threadID: thread.id,
            turnID: targetTurn.id,
            threadTitle: thread.title,
            fields: [
                ("model", stage1ModelLabel),
                ("worthy", "\(analysis.worthy)"),
                ("confidence", confidenceField),
                ("elapsed_ms", "\(elapsedMs(since: stage1Start))"),
                ("reason", analysis.reasoning.isEmpty ? "none" : analysis.reasoning),
            ],
            logFileURL: resolvedLogURL
        )

        guard analysis.worthy else {
            let reason = analysis.reasoning.isEmpty ? "analysis returned not worthy" : analysis.reasoning
            emit(.skipped, L("No reusable skill pattern found.", "未发现需要提取的可复用技能模式。"))
            return SkillExtractionRunResult(
                turnState: makeAnalyzedState(
                    stage: .skipped,
                    detail: reason,
                    confidence: analysis.confidence,
                    usedDecisions: analysis.usedDecisionsProtocol
                ),
                didWriteToDisk: false,
                stage: .skipped,
                detailMessage: reason
            )
        }

        guard let stage2Selection else {
            SkillExtractionLogger.log(
                level: "WARN",
                event: "stage2.no_model",
                threadID: thread.id,
                turnID: targetTurn.id,
                threadTitle: thread.title,
                fields: [("stage1_confidence", confidenceField)],
                logFileURL: resolvedLogURL
            )
            emit(.noModel, L("No text generation model available for Stage 2 skill authoring.", "没有可用于第二阶段技能编写的文本模型。"))
            return SkillExtractionRunResult(
                turnState: makeNoModelState(
                    detail: "No Stage 2 text model available",
                    confidence: analysis.confidence,
                    usedDecisions: analysis.usedDecisionsProtocol
                ),
                didWriteToDisk: false,
                stage: .noModel,
                detailMessage: "No Stage 2 text model available"
            )
        }

        // Resolve existing updatable skill if Stage 1 recommended updating one.
        var existingSkillFullContent: String? = nil
        var existingSkillDirPath: String? = nil
        if let targetExistingName = analysis.existingSkillToUpdate,
           let matchedExisting = updatableSkills.first(where: { $0.name.caseInsensitiveCompare(targetExistingName) == .orderedSame }),
           !matchedExisting.skillFilePath.isEmpty,
           let diskContent = try? String(contentsOfFile: matchedExisting.skillFilePath, encoding: .utf8) {
            existingSkillFullContent = diskContent
            existingSkillDirPath = matchedExisting.directoryPath
        }

        // --- Stage 2: Skill Authoring (`SKILL.md`) ---
        guard !Task.isCancelled else { return nil }
        let craftingLabel = analysis.skillName.isEmpty
            ? L("Drafting reusable SKILL.md…", "正在提炼编写技能文档…")
            : L("Drafting skill: \(analysis.skillName)…", "正在提炼技能：\(analysis.skillName)…")
        emit(.extracting, craftingLabel)

        let stage2Prompt = buildStage2AuthorPrompt(
            formattedConversation: formattedConversation,
            analysis: analysis,
            existingSkillContent: existingSkillFullContent
        )

        let stage2Start = Date()
        let generatedMarkdown: String
        do {
            let rawStage2 = try await resolvedTextGenerator(stage2Prompt, stage2Selection, cwdURL, stage2TimeoutSeconds)
            guard !Task.isCancelled else { return nil }
            guard let cleaned = cleanAndSanitizeGeneratedSkillMarkdown(rawStage2) else {
                let detailMsg = "Generated SKILL.md missing frontmatter"
                SkillExtractionLogger.log(
                    level: "ERROR",
                    event: "stage2.invalid_frontmatter",
                    threadID: thread.id,
                    turnID: targetTurn.id,
                    threadTitle: thread.title,
                    fields: [("model", stage2ModelLabel), ("elapsed_ms", "\(elapsedMs(since: stage2Start))")],
                    detail: rawStage2.isEmpty ? "(empty response)" : rawStage2,
                    logFileURL: resolvedLogURL
                )
                let summary = L("Generated skill content missing valid frontmatter.", "生成的技能内容缺少合法的前导区格式。")
                emit(.failed, summary)
                return SkillExtractionRunResult(
                    turnState: makeFailedState(
                        detail: detailMsg,
                        confidence: analysis.confidence,
                        usedDecisions: analysis.usedDecisionsProtocol
                    ),
                    didWriteToDisk: false,
                    stage: .failed,
                    detailMessage: detailMsg,
                    errorDetail: makeErrorDetail(
                        phase: stage2PhaseTitle,
                        modelSummary: stage2ModelLabel,
                        summary: summary,
                        reason: detailMsg,
                        rawSnippet: rawStage2.isEmpty ? "(empty response)" : rawStage2
                    )
                )
            }
            generatedMarkdown = cleaned
        } catch {
            if Task.isCancelled { return nil }
            let errText = error.localizedDescription
            let fullErr = "\(errText)\n(\(String(reflecting: error)))"
            let detailMsg = "Stage 2 error: \(errText)"
            SkillExtractionLogger.log(
                level: "ERROR",
                event: "stage2.error",
                threadID: thread.id,
                turnID: targetTurn.id,
                threadTitle: thread.title,
                fields: [("model", stage2ModelLabel), ("elapsed_ms", "\(elapsedMs(since: stage2Start))")],
                detail: fullErr,
                logFileURL: resolvedLogURL
            )
            let summary = L("Stage 2 skill authoring failed.", "第二阶段技能编写失败。")
            emit(.failed, summary)
            return SkillExtractionRunResult(
                turnState: makeFailedState(
                    detail: detailMsg,
                    confidence: analysis.confidence,
                    usedDecisions: analysis.usedDecisionsProtocol
                ),
                didWriteToDisk: false,
                stage: .failed,
                detailMessage: detailMsg,
                errorDetail: makeErrorDetail(
                    phase: stage2PhaseTitle,
                    modelSummary: stage2ModelLabel,
                    summary: summary,
                    reason: fullErr
                )
            )
        }

        // Derive final skill name & description (important especially when Stage 1 used Mercury Decide).
        let parsedFrontmatter = SkillRegistry.parseFrontmatter(from: generatedMarkdown)
        var resolvedName = normalizeSkillName(
            !analysis.skillName.isEmpty
                ? analysis.skillName
                : (parsedFrontmatter.name ?? "")
        )
        if resolvedName.isEmpty {
            resolvedName = normalizeSkillName(parsedFrontmatter.name ?? "extracted-workflow")
        }

        // Compute intended target directory & file path, avoiding collisions with ANY shadowing skill (built-in, global, or higher-priority project dirs).
        let plannedTargetDir: String
        let plannedAction: ExtractedSkillActionKind
        if let existingSkillDirPath {
            plannedTargetDir = existingSkillDirPath
            plannedAction = .updated
        } else {
            guard let rootDir = resolveSkillsRootDirectory(
                storageTarget: config.storageTarget,
                projectRootPath: projectRootPath,
                homeDirectoryPath: homeDirectoryPath
            ) else {
                let detailMsg = "Cannot resolve target directory"
                SkillExtractionLogger.log(
                    level: "ERROR",
                    event: "save.resolve_dir_failed",
                    threadID: thread.id,
                    turnID: targetTurn.id,
                    threadTitle: thread.title,
                    fields: [("storage_target", config.storageTarget.rawValue)],
                    logFileURL: resolvedLogURL
                )
                let summary = L("Cannot resolve skill storage directory.", "无法解析技能保存目录。")
                emit(.failed, summary)
                return SkillExtractionRunResult(
                    turnState: makeFailedState(
                        detail: detailMsg,
                        confidence: analysis.confidence,
                        usedDecisions: analysis.usedDecisionsProtocol
                    ),
                    didWriteToDisk: false,
                    stage: .failed,
                    detailMessage: detailMsg,
                    errorDetail: makeErrorDetail(
                        phase: savePhaseTitle,
                        modelSummary: stage2ModelLabel,
                        summary: summary,
                        reason: detailMsg
                    )
                )
            }
            resolvedName = resolveNonCollidingSkillName(
                baseName: resolvedName,
                existingSkills: allSkills,
                targetRootDirectory: rootDir
            )
            plannedTargetDir = URL(fileURLWithPath: rootDir, isDirectory: true)
                .appendingPathComponent(resolvedName, isDirectory: true)
                .standardizedFileURL.path
            plannedAction = FileManager.default.fileExists(atPath: plannedTargetDir) ? .updated : .created
        }

        let finalMarkdown = ensureFrontmatterName(generatedMarkdown, targetName: resolvedName)
        guard isValidSkillMarkdown(finalMarkdown) else {
            let detailMsg = "Generated SKILL.md failed structural validation"
            SkillExtractionLogger.log(
                level: "ERROR",
                event: "stage2.validation_failed",
                threadID: thread.id,
                turnID: targetTurn.id,
                threadTitle: thread.title,
                fields: [("model", stage2ModelLabel), ("skill", resolvedName)],
                detail: finalMarkdown,
                logFileURL: resolvedLogURL
            )
            let summary = L("Generated skill content is incomplete.", "生成的技能内容不完整（缺少名称、描述或正文）。")
            emit(.failed, summary)
            return SkillExtractionRunResult(
                turnState: makeFailedState(
                    detail: detailMsg,
                    confidence: analysis.confidence,
                    usedDecisions: analysis.usedDecisionsProtocol
                ),
                didWriteToDisk: false,
                stage: .failed,
                detailMessage: detailMsg,
                errorDetail: makeErrorDetail(
                    phase: stage2PhaseTitle,
                    modelSummary: stage2ModelLabel,
                    summary: summary,
                    reason: detailMsg,
                    rawSnippet: finalMarkdown
                )
            )
        }

        let resolvedDescription: String = {
            if let fmDesc = parsedFrontmatter.description?.trimmingCharacters(in: .whitespacesAndNewlines), !fmDesc.isEmpty {
                return fmDesc
            }
            if let fmSummary = parsedFrontmatter.summary?.trimmingCharacters(in: .whitespacesAndNewlines), !fmSummary.isEmpty {
                return fmSummary
            }
            if !analysis.skillDescription.isEmpty {
                return analysis.skillDescription
            }
            return L("Extracted reusable project workflow", "从对话中提取的可复用项目工作流")
        }()

        let plannedFilePath = URL(fileURLWithPath: plannedTargetDir, isDirectory: true)
            .appendingPathComponent("SKILL.md", isDirectory: false)
            .path

        // --- Mode 1: Suggestion Card (autoSave == false, default) ---
        if !config.autoSave {
            let record = ExtractedSkillRecord(
                name: resolvedName,
                description: resolvedDescription,
                content: finalMarkdown,
                action: plannedAction,
                status: .suggested,
                targetDirectoryPath: plannedTargetDir,
                skillFilePath: plannedFilePath,
                existingPath: existingSkillDirPath,
                projectRootPath: projectRootPath,
                reasoning: analysis.reasoning.isEmpty ? nil : analysis.reasoning,
                stage1UsedDecisionsProtocol: analysis.usedDecisionsProtocol,
                stage1Confidence: analysis.confidence,
                extractedAt: Date(),
                savedAt: nil
            )
            let detailMsg = "Suggested skill \(resolvedName)"
            SkillExtractionLogger.log(
                event: "pipeline.suggested",
                threadID: thread.id,
                turnID: targetTurn.id,
                threadTitle: thread.title,
                fields: [
                    ("skill", resolvedName),
                    ("action", plannedAction.rawValue),
                    ("stage1_confidence", confidenceField),
                    ("total_ms", "\(elapsedMs())"),
                ],
                logFileURL: resolvedLogURL
            )
            emit(.suggested, L("Suggested skill: \(resolvedName)", "建议提取技能：\(resolvedName)"), skill: record)
            return SkillExtractionRunResult(
                turnState: makeAnalyzedState(
                    stage: .suggested,
                    detail: detailMsg,
                    confidence: analysis.confidence,
                    usedDecisions: analysis.usedDecisionsProtocol,
                    extractedSkill: record
                ),
                didWriteToDisk: false,
                stage: .suggested,
                detailMessage: detailMsg
            )
        }

        // --- Mode 2: Auto-Save with Validation & Rollback ---
        guard !Task.isCancelled else { return nil }
        emit(.saving, L("Saving skill: \(resolvedName)…", "正在保存技能：\(resolvedName)…"))
        guard let saved = await saveSkillWithValidation(
            skillName: resolvedName,
            content: finalMarkdown,
            storageTarget: config.storageTarget,
            projectRootPath: projectRootPath,
            existingDirectoryPath: existingSkillDirPath,
            homeDirectoryPath: homeDirectoryPath,
            skillRegistry: skillRegistry
        ) else {
            let detailMsg = "Save validation failed and rolled back"
            SkillExtractionLogger.log(
                level: "ERROR",
                event: "save.validation_failed",
                threadID: thread.id,
                turnID: targetTurn.id,
                threadTitle: thread.title,
                fields: [("skill", resolvedName), ("target_dir", plannedTargetDir)],
                logFileURL: resolvedLogURL
            )
            let summary = L("Skill validation failed; changes were rolled back.", "技能格式校验未通过，已自动回滚。")
            emit(.failed, summary)
            return SkillExtractionRunResult(
                turnState: makeFailedState(
                    detail: detailMsg,
                    confidence: analysis.confidence,
                    usedDecisions: analysis.usedDecisionsProtocol
                ),
                didWriteToDisk: false,
                stage: .failed,
                detailMessage: detailMsg,
                errorDetail: makeErrorDetail(
                    phase: savePhaseTitle,
                    modelSummary: stage2ModelLabel,
                    summary: summary,
                    reason: detailMsg
                )
            )
        }

        let savedRecord = ExtractedSkillRecord(
            name: saved.name,
            description: saved.description,
            content: finalMarkdown,
            action: saved.action,
            status: .saved,
            targetDirectoryPath: saved.directoryPath,
            skillFilePath: saved.skillFilePath,
            existingPath: existingSkillDirPath,
            projectRootPath: projectRootPath,
            reasoning: analysis.reasoning.isEmpty ? nil : analysis.reasoning,
            stage1UsedDecisionsProtocol: analysis.usedDecisionsProtocol,
            stage1Confidence: analysis.confidence,
            extractedAt: Date(),
            savedAt: Date()
        )
        let detailMsg = "Saved skill \(saved.name) (\(saved.action.rawValue))"
        SkillExtractionLogger.log(
            event: "pipeline.saved",
            threadID: thread.id,
            turnID: targetTurn.id,
            threadTitle: thread.title,
            fields: [
                ("skill", saved.name),
                ("action", saved.action.rawValue),
                ("path", saved.skillFilePath),
                ("stage1_confidence", confidenceField),
                ("total_ms", "\(elapsedMs())"),
            ],
            logFileURL: resolvedLogURL
        )
        emit(
            .done,
            saved.action == .created
                ? L("New skill created: \(saved.name)", "已自动创建技能：\(saved.name)")
                : L("Skill updated: \(saved.name)", "已自动更新技能：\(saved.name)"),
            skill: savedRecord
        )
        return SkillExtractionRunResult(
            turnState: makeAnalyzedState(
                stage: .done,
                detail: detailMsg,
                confidence: analysis.confidence,
                usedDecisions: analysis.usedDecisionsProtocol,
                extractedSkill: savedRecord
            ),
            didWriteToDisk: true,
            stage: .done,
            detailMessage: detailMsg
        )
    }

    // MARK: - Helpers

    /// Extracts balanced `{ ... }` JSON object candidates while skipping braces inside quoted strings.
    static func extractBalancedJSONObjects(from text: String) -> [String] {
        var results: [String] = []
        var startIndex: String.Index? = nil
        var depth = 0
        var inString = false
        var escaped = false

        var idx = text.startIndex
        while idx < text.endIndex {
            let ch = text[idx]
            if inString {
                if escaped {
                    escaped = false
                } else if ch == "\\" {
                    escaped = true
                } else if ch == "\"" {
                    inString = false
                }
            } else {
                if ch == "\"" {
                    if depth > 0 {
                        inString = true
                    }
                } else if ch == "{" {
                    if depth == 0 {
                        startIndex = idx
                    }
                    depth += 1
                } else if ch == "}" {
                    if depth > 0 {
                        depth -= 1
                        if depth == 0, let start = startIndex {
                            results.append(String(text[start...idx]))
                            startIndex = nil
                        }
                    }
                }
            }
            idx = text.index(after: idx)
        }
        return results
    }
}
