import Foundation

/// Structured result produced by thread title generation.
struct ThreadTitleGenerationResult: Equatable, Sendable {
    let title: String
    let needsRefinement: Bool
}

/// Pure-Swift thread title generation, prompt construction, response sanitization, and local heuristic fallback,
/// modeled after t3code's `textGenerationPrompts.ts` and `ThreadTitleRegenerationService.ts`.
enum ThreadTitleService: Sendable {
    static let maxPromptMessageChars = 8_000
    static let maxAssistantPreviewChars = 2_000
    static let maxInstructionsChars = 4_000
    static let maxParsedTitleChars = 60
    static let maxHeuristicTitleChars = 40

    private static let truncationMarker = "\n[Content truncated]\n"

    private static let genericFallbackRejections: Set<String> = [
        "fix",
        "fix this",
        "fix it",
        "fix bug",
        "help",
        "help me",
        "hello",
        "hi",
        "hey",
        "test",
        "testing",
        "continue",
        "proceed",
        "go",
        "ok",
        "okay",
        "yes",
        "no",
        "thanks",
        "thank you",
        "check",
        "check this",
        "look at this",
        "please",
        "修一下",
        "修复",
        "看看",
        "继续",
        "你好",
        "谢谢",
        "测试",
    ]

    // MARK: - Prompt Construction

    /// Builds the initial or regeneration prompt enforcing t3code's concise 3-8 words / `< 40` char rules
    /// (unless overridden by `customInstructions`) and strict JSON output `{"title":"...","needsRefinement":false}`.
    static func buildPrompt(
        userMessage: String,
        assistantPreview: String? = nil,
        previousTitle: String? = nil,
        projectTitle: String? = nil,
        forkSourceTitle: String? = nil,
        attachmentNames: [String] = [],
        customInstructions: String? = nil
    ) -> String {
        let extractedUser = AgentPromptContextEnvelope.extract(from: userMessage).userMessage
        let cleanMessage = extractedUser.trimmingCharacters(in: .whitespacesAndNewlines)
        let effectiveMessage = cleanMessage.isEmpty ? userMessage.trimmingCharacters(in: .whitespacesAndNewlines) : cleanMessage
        let trimmedProject = nonEmpty(projectTitle)
        let trimmedPrevious = nonEmpty(previousTitle)
        let trimmedForkSource = nonEmpty(forkSourceTitle)
        let trimmedAssistant = nonEmpty(assistantPreview)
        let trimmedInstructions = nonEmpty(customInstructions)
        let hasInstructions = trimmedInstructions != nil

        let lengthRule = hasInstructions
            ? "- Follow the user's title instructions at the end of this prompt. Where they conflict with these rules, including on length and format, they win."
            : "- 3-8 words, fewer than 40 characters."

        let avoidRule = trimmedProject.map {
            "- Never include the project name (\(jsonLiteral($0))); the UI already shows it next to the title. Avoid quotes, labels, filler, and trailing punctuation."
        } ?? "- Avoid project names already visible in the UI, quotes, labels, filler, and trailing punctuation."

        var sections: [String] = []
        if let prev = trimmedPrevious {
            sections.append(
                """
                Regenerate the title for an existing thread so the user can recognize it weeks later.
                The previous title was \(jsonLiteral(prev)).
                Return JSON with keys title and needsRefinement: {"title":"...","needsRefinement":false}. Set needsRefinement to false.

                Determine the title in this order:
                1. Read the USER messages first. Identify the latest explicit durable goal. The original subject remains the subject until the user clearly changes what the thread is about.
                2. Use ASSISTANT messages to resolve vague links, unnamed code, and discovered product nouns. Do not promote one assistant finding into the thread subject unless the user adopts it as a new goal.
                3. Compare that subject with the previous title. Preserve accurate scope words and replace the previous title when it is generic, artifact-based, a completion update, or contradicted by the thread.
                4. Title the durable subject and desired outcome, not the current workflow state.

                Editorial rules:
                \(lengthRule)
                - Use a compact noun phrase or clear action phrase.
                - Preserve the umbrella subject when later messages focus on one finding, provider, platform, or implementation detail.
                - Ignore deliverables and operations such as mocks, plans, HTML, branches, PRs, tests, CI, commits, merging, and monitoring unless they are the actual topic.
                - Models, subagents, tools, and output formats do not belong in the title unless they are themselves the topic.
                - Do not claim the work is complete.
                - Do not copy and truncate a thread message.
                \(avoidRule)
                - Keep the previous title unchanged if it is already accurate. Otherwise return a meaningfully improved title, not a cosmetic paraphrase.
                """
            )
        } else {
            sections.append(
                """
                Generate a title that will help the user recognize this thread weeks later.
                Return JSON with keys title and needsRefinement: {"title":"...","needsRefinement":false}.
                Set needsRefinement to true only if the subject is still unknown, such as an unresolved link, "fix this", or an unexplained attachment. Otherwise set it to false.

                Before answering, silently reduce the request to:
                - Subject: What system, feature, or problem is this really about?
                - Outcome: What does the user ultimately want to understand or change?
                - Incidental instructions: What only describes how the agent should do the work?

                Title the subject and outcome. Discard incidental instructions.

                Editorial rules:
                \(lengthRule)
                - Use a compact noun phrase or clear action phrase.
                - Capture the umbrella goal when the request lists several symptoms or steps.
                - Name the product change, not the mock, plan, report, branch, or PR used to produce it.
                - Models, subagents, tools, and output formats do not belong in the title unless they are themselves the topic.
                - For reviews, name what is being reviewed and the relevant concern.
                - For research, name the question domain rather than the requested research process.
                - Do not claim the work is complete.
                - Do not copy and truncate the user's message.
                \(avoidRule)
                """
            )
        }

        if let forkTitle = trimmedForkSource {
            sections.append(
                """
                This thread is a fork of the thread \(jsonLiteral(forkTitle)). The user branched from that conversation to take it in a new direction.
                Title what this fork is about: keep the inherited subject, and add the direction of the messages after the fork, so the user can tell the fork apart from its source. Do not return the source title unchanged or add the word "fork".
                """
            )
        }

        let limitedMessage = limitMessage(effectiveMessage, maxChars: maxPromptMessageChars)
        let messageLabel: String
        if trimmedPrevious != nil {
            messageLabel = trimmedForkSource == nil ? "Thread contents:" : "Thread contents after the fork:"
        } else {
            messageLabel = trimmedForkSource == nil ? "User message:" : "User message after the fork:"
        }
        sections.append("\(messageLabel)\n\(limitedMessage)")

        if let assistant = trimmedAssistant {
            sections.append("Assistant preview:\n\(limitMessage(assistant, maxChars: maxAssistantPreviewChars))")
        }

        let cleanAttachments = attachmentNames.compactMap(nonEmpty)
        if !cleanAttachments.isEmpty {
            let lines = cleanAttachments.prefix(8).map { "- \($0)" }.joined(separator: "\n")
            sections.append("Attachment metadata:\n\(lines)")
        }

        if let instructions = trimmedInstructions {
            sections.append("Title instructions from the user:\n\(limitMessage(instructions, maxChars: maxInstructionsChars))")
        }

        return sections.joined(separator: "\n\n")
    }

    // MARK: - Response Parsing & Sanitization

    /// Parses raw LLM output (JSON object, Markdown-fenced JSON, or plain-text line fallback) into a clean title result.
    static func parseResponse(_ raw: String, projectTitle: String?) -> ThreadTitleGenerationResult? {
        let stripped = stripMarkdownCodeFences(raw).trimmingCharacters(in: .whitespacesAndNewlines)
        guard !stripped.isEmpty else { return nil }

        if let jsonPayload = extractJSONPayload(from: stripped) {
            if let cleaned = cleanTitle(jsonPayload.title, projectTitle: projectTitle, maxChars: maxParsedTitleChars) {
                return ThreadTitleGenerationResult(
                    title: cleaned,
                    needsRefinement: jsonPayload.needsRefinement
                )
            }
            return nil
        }

        // Plain-text fallback: pick the first meaningful non-JSON line.
        let lines = stripped.components(separatedBy: .newlines)
        for line in lines {
            let trimmedLine = line.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmedLine.isEmpty,
                  trimmedLine != "{",
                  trimmedLine != "}",
                  !trimmedLine.hasPrefix("{"),
                  !trimmedLine.hasPrefix("```") else {
                continue
            }
            var candidate = trimmedLine
            if let colonRange = candidate.range(of: #"^(?:title|thread title)\s*[:：]\s*"#, options: [.regularExpression, .caseInsensitive]) {
                candidate = String(candidate[colonRange.upperBound...])
            }
            if let cleaned = cleanTitle(candidate, projectTitle: projectTitle, maxChars: maxParsedTitleChars) {
                return ThreadTitleGenerationResult(title: cleaned, needsRefinement: false)
            }
        }
        return nil
    }

    /// Generates a clean local fallback title only when AI generation fails/is offline and the user message is descriptive enough.
    static func heuristicFallbackTitle(from message: String, projectTitle: String?) -> String? {
        let extracted = AgentPromptContextEnvelope.extract(from: message).userMessage
        let trimmed = extracted.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }

        // Reject bare URLs without surrounding descriptive context.
        if trimmed.range(of: #"^https?://\S+$"#, options: .regularExpression) != nil {
            return nil
        }

        var firstMeaningfulLine = ""
        for rawLine in trimmed.components(separatedBy: .newlines) {
            var line = rawLine.trimmingCharacters(in: .whitespacesAndNewlines)
            if line.isEmpty || line.hasPrefix("```") { continue }
            // Strip leading markdown heading / bullet prefixes.
            line = line.replacingOccurrences(
                of: #"^(?:#{1,6}\s+|[-*+]\s+|\d+[.)]\s+|>\s+)"#,
                with: "",
                options: .regularExpression
            ).trimmingCharacters(in: .whitespacesAndNewlines)
            if !line.isEmpty {
                firstMeaningfulLine = line
                break
            }
        }
        guard !firstMeaningfulLine.isEmpty else { return nil }

        // Reject bare slash commands without arguments (e.g. "/compact", "/help").
        if firstMeaningfulLine.hasPrefix("/"), !firstMeaningfulLine.contains(" ") {
            return nil
        }

        guard let cleaned = cleanTitle(firstMeaningfulLine, projectTitle: projectTitle, maxChars: maxHeuristicTitleChars) else {
            return nil
        }

        let lowered = cleaned.lowercased()
        if genericFallbackRejections.contains(lowered) {
            return nil
        }

        // Require enough substance so vague 1-3 character inputs never overwrite placeholder titles.
        let hasCJK = cleaned.unicodeScalars.contains { scalar in
            (0x4E00...0x9FFF).contains(scalar.value)
                || (0x3400...0x4DBF).contains(scalar.value)
                || (0x3040...0x30FF).contains(scalar.value)
                || (0xAC00...0xD7AF).contains(scalar.value)
        }
        let minChars = hasCJK ? 3 : 5
        guard cleaned.count >= minChars else {
            return nil
        }
        return cleaned
    }

    // MARK: - Model Selection & One-Shot Generation

    /// Resolves which model selection should run title generation, preferring `preferred`, then `threadSelection`,
    /// then the first installed & authenticated provider from `installedProviders`.
    static func resolveModelSelection(
        preferred: ModelSelection?,
        threadSelection: ModelSelection,
        installedProviders: [ProviderHealthStatus]
    ) -> ModelSelection? {
        let healthy = installedProviders.filter { $0.isInstalled && $0.isAuthenticated }
        guard !healthy.isEmpty else { return nil }

        func isHealthy(_ selection: ModelSelection) -> Bool {
            if let instanceID = nonEmpty(selection.instanceID) {
                return healthy.contains { $0.provider == selection.provider && $0.instanceID == instanceID }
            }
            return healthy.contains { $0.provider == selection.provider }
        }

        if let preferred, isHealthy(preferred) {
            return preferred
        }
        if isHealthy(threadSelection) {
            return threadSelection
        }
        if let firstHealthy = healthy.first {
            return ModelSelection(provider: firstHealthy.provider, instanceID: firstHealthy.instanceID)
        }
        return nil
    }

    /// Generates a thread title via a one-shot provider call using the resolved model selection.
    static func generateTitle(
        userMessage: String,
        assistantPreview: String? = nil,
        previousTitle: String? = nil,
        projectTitle: String? = nil,
        forkSourceTitle: String? = nil,
        attachmentNames: [String] = [],
        customInstructions: String? = nil,
        preferredModelSelection: ModelSelection? = nil,
        threadModelSelection: ModelSelection = ModelSelection(),
        installedProviders: [ProviderHealthStatus]? = nil,
        cwd: URL? = nil,
        timeoutSeconds: TimeInterval = 25,
        textGenerator: (@Sendable (String, ModelSelection, URL?, TimeInterval) async throws -> String)? = nil
    ) async -> ThreadTitleGenerationResult? {
        guard !AppEnvironment.isAppStore else { return nil }

        let statuses: [ProviderHealthStatus]
        if let installedProviders {
            statuses = installedProviders
        } else {
            statuses = await ProviderRegistry.shared.probeAllHealth()
        }

        guard let resolvedSelection = resolveModelSelection(
            preferred: preferredModelSelection,
            threadSelection: threadModelSelection,
            installedProviders: statuses
        ) else {
            return nil
        }

        let prompt = buildPrompt(
            userMessage: userMessage,
            assistantPreview: assistantPreview,
            previousTitle: previousTitle,
            projectTitle: projectTitle,
            forkSourceTitle: forkSourceTitle,
            attachmentNames: attachmentNames,
            customInstructions: customInstructions
        )

        let effectiveCwd: URL? = {
            guard let cwd else { return nil }
            var isDir: ObjCBool = false
            return FileManager.default.fileExists(atPath: cwd.path, isDirectory: &isDir) && isDir.boolValue ? cwd : nil
        }()

        do {
            let raw: String
            if let textGenerator {
                raw = try await textGenerator(prompt, resolvedSelection, effectiveCwd, timeoutSeconds)
            } else {
                raw = try await ProviderRegistry.shared.generateOneShotText(
                    prompt: prompt,
                    modelSelection: resolvedSelection,
                    cwd: effectiveCwd,
                    timeoutSeconds: timeoutSeconds
                )
            }
            return parseResponse(raw, projectTitle: projectTitle)
        } catch {
            return nil
        }
    }

    // MARK: - Private Helpers

    private struct DecodedTitleJSON: Decodable {
        var title: String?
        var needsRefinement: Bool?
    }

    private static func extractJSONPayload(from text: String) -> (title: String, needsRefinement: Bool)? {
        if let direct = decodeTitleJSON(from: text) {
            return direct
        }
        guard let jsonSlice = firstBalancedJSONObject(in: text) else {
            return nil
        }
        return decodeTitleJSON(from: jsonSlice)
    }

    private static func decodeTitleJSON(from candidate: String) -> (title: String, needsRefinement: Bool)? {
        guard let data = candidate.data(using: .utf8),
              let decoded = try? JSONDecoder().decode(DecodedTitleJSON.self, from: data),
              let title = decoded.title else {
            return nil
        }
        return (title, decoded.needsRefinement ?? false)
    }

    private static func firstBalancedJSONObject(in text: String) -> String? {
        var startIndex: String.Index?
        var depth = 0
        var inString = false
        var escaping = false

        var idx = text.startIndex
        while idx < text.endIndex {
            let ch = text[idx]
            if inString {
                if escaping {
                    escaping = false
                } else if ch == "\\" {
                    escaping = true
                } else if ch == "\"" {
                    inString = false
                }
            } else {
                if ch == "\"" {
                    inString = true
                } else if ch == "{" {
                    if depth == 0 { startIndex = idx }
                    depth += 1
                } else if ch == "}" {
                    if depth > 0 {
                        depth -= 1
                        if depth == 0, let start = startIndex {
                            return String(text[start...idx])
                        }
                    }
                }
            }
            idx = text.index(after: idx)
        }
        return nil
    }

    private static func stripMarkdownCodeFences(_ raw: String) -> String {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard trimmed.contains("```") else { return trimmed }

        var lines = trimmed.components(separatedBy: .newlines)
        if let first = lines.first?.trimmingCharacters(in: .whitespacesAndNewlines),
           first.hasPrefix("```") {
            lines.removeFirst()
            if let closingIdx = lines.lastIndex(where: { $0.trimmingCharacters(in: .whitespacesAndNewlines) == "```" }) {
                lines.remove(at: closingIdx)
            }
            return lines.joined(separator: "\n")
        }
        return trimmed.replacingOccurrences(of: #"```[a-zA-Z0-9_-]*\s*"#, with: "", options: .regularExpression)
            .replacingOccurrences(of: "```", with: "")
    }

    private static func cleanTitle(_ raw: String, projectTitle: String?, maxChars: Int) -> String? {
        var s = raw
            .replacingOccurrences(of: #"\s+"#, with: " ", options: .regularExpression)
            .trimmingCharacters(in: .whitespacesAndNewlines)
        guard !s.isEmpty else { return nil }

        s = stripSurroundingQuotes(s)
        s = stripLeadingProjectName(s, projectTitle: projectTitle)
        s = stripSurroundingQuotes(s)
        s = stripTrailingPunctuation(s)
        s = stripSurroundingQuotes(s)
        s = s.trimmingCharacters(in: .whitespacesAndNewlines)

        guard !s.isEmpty else { return nil }
        if s.lowercased() == "title" || AgentThreadRecord.isPlaceholderTitle(s) {
            return nil
        }

        if s.count > maxChars {
            s = truncateCleanly(s, maxChars: maxChars)
            s = stripTrailingPunctuation(s).trimmingCharacters(in: .whitespacesAndNewlines)
        }
        guard !s.isEmpty, !AgentThreadRecord.isPlaceholderTitle(s) else { return nil }
        return s
    }

    private static func stripSurroundingQuotes(_ text: String) -> String {
        var s = text.trimmingCharacters(in: .whitespacesAndNewlines)
        let pairs: [(Character, Character)] = [
            ("\"", "\""),
            ("'", "'"),
            ("`", "`"),
            ("“", "”"),
            ("‘", "’"),
        ]
        var changed = true
        while changed, s.count >= 2 {
            changed = false
            for (open, close) in pairs {
                if s.first == open && s.last == close {
                    s = String(s.dropFirst().dropLast()).trimmingCharacters(in: .whitespacesAndNewlines)
                    changed = true
                    break
                }
            }
        }
        return s
    }

    private static func stripLeadingProjectName(_ text: String, projectTitle: String?) -> String {
        guard let project = nonEmpty(projectTitle) else { return text }
        var s = text.trimmingCharacters(in: .whitespacesAndNewlines)

        // Bracketed prefix: "[Project] Title" or "(Project) Title"
        for (open, close) in [("[", "]"), ("(", ")")] {
            let bracketed = "\(open)\(project)\(close)"
            if s.count > bracketed.count,
               s.prefix(bracketed.count).compare(bracketed, options: [.caseInsensitive, .diacriticInsensitive]) == .orderedSame {
                let remainder = String(s.dropFirst(bracketed.count))
                    .replacingOccurrences(of: #"^[\s:：\-–—/|]+"#, with: "", options: .regularExpression)
                    .trimmingCharacters(in: .whitespacesAndNewlines)
                if !remainder.isEmpty {
                    return remainder
                }
            }
        }

        // Plain prefix with separator: "Project: Title", "Project - Title", "Project — Title", "Project / Title"
        if s.count > project.count,
           s.prefix(project.count).compare(project, options: [.caseInsensitive, .diacriticInsensitive]) == .orderedSame {
            let afterPrefix = s.index(s.startIndex, offsetBy: project.count)
            let tail = String(s[afterPrefix...])
            if let sepRange = tail.range(of: #"^(?:\s*[:：\-–—/|]+\s*|\s+)"#, options: .regularExpression) {
                let remainder = String(tail[sepRange.upperBound...]).trimmingCharacters(in: .whitespacesAndNewlines)
                if !remainder.isEmpty {
                    s = remainder
                }
            }
        } else if s.compare(project, options: [.caseInsensitive, .diacriticInsensitive]) == .orderedSame {
            return ""
        }
        return s
    }

    private static func stripTrailingPunctuation(_ text: String) -> String {
        let trailingSet = CharacterSet(charactersIn: ".,;:!?。，；：！？")
        var s = text.trimmingCharacters(in: .whitespacesAndNewlines)
        while let lastScalar = s.unicodeScalars.last, trailingSet.contains(lastScalar) {
            s.unicodeScalars.removeLast()
        }
        return s
    }

    private static func truncateCleanly(_ text: String, maxChars: Int) -> String {
        guard text.count > maxChars else { return text }
        let limit = max(1, maxChars - 1)
        let prefixStr = String(text.prefix(limit))
        if let lastSpace = prefixStr.lastIndex(of: " "),
           prefixStr.distance(from: prefixStr.startIndex, to: lastSpace) >= max(4, limit / 2) {
            let trimmed = String(prefixStr[..<lastSpace]).trimmingCharacters(in: .whitespacesAndNewlines)
            if !trimmed.isEmpty {
                return "\(trimmed)…"
            }
        }
        return "\(prefixStr.trimmingCharacters(in: .whitespacesAndNewlines))…"
    }

    private static func limitMessage(_ text: String, maxChars: Int) -> String {
        guard text.count > maxChars else { return text }
        let budget = maxChars - truncationMarker.count
        guard budget > 0 else { return "" }
        let headCount = (budget + 1) / 2
        let tailCount = budget - headCount
        let head = String(text.prefix(headCount))
        let tail = tailCount > 0 ? String(text.suffix(tailCount)) : ""
        return "\(head)\(truncationMarker)\(tail)"
    }

    private static func jsonLiteral(_ value: String) -> String {
        guard let data = try? JSONEncoder().encode(value),
              let str = String(data: data, encoding: .utf8) else {
            return "\"\(value)\""
        }
        return str
    }

    private static func nonEmpty(_ raw: String?) -> String? {
        guard let trimmed = raw?.trimmingCharacters(in: .whitespacesAndNewlines), !trimmed.isEmpty else {
            return nil
        }
        return trimmed
    }
}
