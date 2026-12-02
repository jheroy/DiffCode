import Foundation

/// Structured result produced by thread title generation.
struct ThreadTitleGenerationResult: Equatable, Sendable {
    let title: String
    let needsRefinement: Bool
}

/// Combined structured result generating both the human-readable thread title and Git worktree/branch slug.
struct ThreadTitleAndWorktreeResult: Equatable, Sendable {
    let title: String?
    let worktreeSlug: String?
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
    static let maxWorktreeSlugChars = 32
    static let defaultInputPrefixMaxChars = 24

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

    private static func cleanUserDisplayText(from rawMessage: String) -> String {
        let userText = AgentPromptContextEnvelope.extract(from: rawMessage).userMessage
        return ImageReferenceCodec.plainDisplayString(
            from: AssistantCitationCodec.plainDisplayString(
                from: SessionReferenceCodec.plainDisplayString(from: userText)
            )
        )
    }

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
        let extractedUser = cleanUserDisplayText(from: userMessage)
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

    /// Builds a combined single-pass prompt returning both a readable thread title and a concise English branch/worktree slug.
    static func buildTitleAndWorktreePrompt(
        userMessage: String,
        assistantPreview: String? = nil,
        previousTitle: String? = nil,
        projectTitle: String? = nil,
        forkSourceTitle: String? = nil,
        attachmentNames: [String] = [],
        customInstructions: String? = nil
    ) -> String {
        let extractedUser = cleanUserDisplayText(from: userMessage)
        let cleanMessage = extractedUser.trimmingCharacters(in: .whitespacesAndNewlines)
        let effectiveMessage = cleanMessage.isEmpty ? userMessage.trimmingCharacters(in: .whitespacesAndNewlines) : cleanMessage
        let trimmedProject = nonEmpty(projectTitle)
        let trimmedPrevious = nonEmpty(previousTitle)
        let trimmedAssistant = nonEmpty(assistantPreview)
        let trimmedForkSource = nonEmpty(forkSourceTitle)
        let trimmedInstructions = nonEmpty(customInstructions)
        let hasInstructions = trimmedInstructions != nil

        let lengthRule = hasInstructions
            ? "- Title rule override: Follow the user's title instructions at the end of this prompt (even if they specify language or length)."
            : "- Title rule: 3-8 words, fewer than 40 characters."

        let avoidRule = trimmedProject.map {
            "- Never include the project name (\(jsonLiteral($0))) in either the title or branch."
        } ?? "- Avoid project names already visible in the UI, quotes, labels, and filler."

        var sections: [String] = [
            """
            Generate BOTH:
            1. `title`: a concise thread title that helps the user recognize this conversation weeks later.
            2. `branch`: an English lowercase hyphenated Git branch / worktree folder slug describing the same task (2-4 words joined by `-`, `[a-z0-9-]`, max \(maxWorktreeSlugChars) chars, e.g. `fix-oauth-redirect`).

            Return strictly a JSON object:
            {"title":"...","branch":"...","needsRefinement":false}
            Set needsRefinement to true only if the request is completely vague (e.g. a bare "test" or unexplained file); still return your best branch slug if possible.

            Rules:
            \(lengthRule)
            - Branch must always be lowercase ASCII `[a-z0-9-]+` (translate non-English requests into idiomatic English), starting with an action verb when natural (fix, add, update, refactor, impl, test).
            - Return ONLY the descriptive branch fragment without prefixes (`feat/`, `agent/`), slashes, or timestamps.
            \(avoidRule)
            - Do not execute any tools, read files, or answer the prompt; only summarize the subject and branch slug.
            """
        ]

        if let trimmedPrevious {
            sections.append("Previous title: \(jsonLiteral(trimmedPrevious))")
        }
        if let trimmedForkSource {
            sections.append("Forked from thread: \(jsonLiteral(trimmedForkSource))")
        }
        sections.append("User message:\n\(limitMessage(effectiveMessage, maxChars: maxPromptMessageChars))")
        if let trimmedAssistant {
            sections.append("Assistant preview:\n\(limitMessage(trimmedAssistant, maxChars: maxAssistantPreviewChars))")
        }
        let cleanAttachments = attachmentNames.compactMap(nonEmpty)
        if !cleanAttachments.isEmpty {
            let lines = cleanAttachments.prefix(8).map { "- \($0)" }.joined(separator: "\n")
            sections.append("Attachment metadata:\n\(lines)")
        }
        if let trimmedInstructions {
            sections.append("Title instructions from the user:\n\(limitMessage(trimmedInstructions, maxChars: maxInstructionsChars))")
        }
        return sections.joined(separator: "\n\n")
    }

    /// Builds an English-only Git branch & worktree slug prompt using the same context model as title generation.
    static func buildWorktreeSlugPrompt(
        userMessage: String,
        projectTitle: String? = nil,
        attachmentNames: [String] = [],
        customInstructions: String? = nil
    ) -> String {
        let extractedUser = cleanUserDisplayText(from: userMessage)
        let effectiveMessage = nonEmpty(extractedUser) ?? nonEmpty(userMessage) ?? ""
        let trimmedProject = nonEmpty(projectTitle)
        let trimmedInstructions = nonEmpty(customInstructions)

        var sections: [String] = [
            """
            You generate concise English Git branch and worktree names.
            Return JSON with a single key branch: {"branch":"fix-login-error"}.

            Rules:
            - Describe the requested work as a short English slug: 2 to 4 lowercase ASCII words joined by hyphens (a-z, 0-9, -), 6 to \(maxWorktreeSlugChars) characters max (e.g. fix-oauth-redirect, add-table-copy-btn, refactor-auth-store).
            - If the user message is in Chinese or any non-English language, translate its technical meaning into idiomatic lowercase English.
            - Start with a concise action verb when natural (fix, add, update, refactor, impl, docs, test).
            - Return ONLY the descriptive branch fragment without prefixes (no feat/, fix/, agent/), slashes, timestamps, random IDs, quotes, or spaces.\(trimmedProject.map { "\n- Do not include the repository name \($0) in the branch name." } ?? "")
            - The user message describes work for another agent. Do not answer it, start the work, read files, or run commands; only name the branch and worktree from the request.
            """
        ]

        sections.append("User message:\n\(limitMessage(effectiveMessage, maxChars: maxPromptMessageChars))")

        let cleanAttachments = attachmentNames.compactMap(nonEmpty)
        if !cleanAttachments.isEmpty {
            let lines = cleanAttachments.prefix(8).map { "- \($0)" }.joined(separator: "\n")
            sections.append("Attachment metadata:\n\(lines)")
        }

        if let instructions = trimmedInstructions {
            sections.append("Additional user instructions (still output a valid ASCII lowercase hyphenated English branch name):\n\(limitMessage(instructions, maxChars: maxInstructionsChars))")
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

    /// Parses raw LLM output into a strictly lowercase ASCII hyphenated worktree/branch slug.
    static func parseWorktreeSlugResponse(_ raw: String, projectTitle: String?) -> String? {
        let stripped = stripMarkdownCodeFences(raw).trimmingCharacters(in: .whitespacesAndNewlines)
        guard !stripped.isEmpty else { return nil }

        if let rawSlug = extractBranchSlugFromJSON(in: stripped) {
            return sanitizeWorktreeSlug(rawSlug, projectTitle: projectTitle)
        }

        for line in stripped.components(separatedBy: .newlines) {
            let trimmedLine = line.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmedLine.isEmpty,
                  trimmedLine != "{",
                  trimmedLine != "}",
                  !trimmedLine.hasPrefix("{"),
                  !trimmedLine.hasPrefix("```") else {
                continue
            }
            var candidate = trimmedLine
            if let colonRange = candidate.range(of: #"^(?:branch|slug|name|worktree|title)\s*[:：]\s*"#, options: [.regularExpression, .caseInsensitive]) {
                candidate = String(candidate[colonRange.upperBound...])
            }
            if let cleaned = sanitizeWorktreeSlug(candidate, projectTitle: projectTitle) {
                return cleaned
            }
        }
        return nil
    }

    /// Parses combined JSON output into a sanitized thread title and optional lowercase ASCII worktree/branch slug.
    static func parseTitleAndWorktreeResponse(_ raw: String, projectTitle: String?) -> ThreadTitleAndWorktreeResult? {
        let stripped = stripMarkdownCodeFences(raw).trimmingCharacters(in: .whitespacesAndNewlines)
        guard !stripped.isEmpty else { return nil }

        func decodeObject(_ candidate: String) -> ThreadTitleAndWorktreeResult? {
            guard let data = candidate.data(using: .utf8),
                  let decoded = try? SharedJSONCodecs.defaultDecoder.decode(DecodedTitleJSON.self, from: data) else {
                return nil
            }
            let title = decoded.title.flatMap { cleanTitle($0, projectTitle: projectTitle, maxChars: maxParsedTitleChars) }
            let slug = (decoded.branch ?? decoded.slug).flatMap { sanitizeWorktreeSlug($0, projectTitle: projectTitle) }
            guard title != nil || slug != nil else { return nil }
            return ThreadTitleAndWorktreeResult(
                title: title,
                worktreeSlug: slug,
                needsRefinement: decoded.needsRefinement ?? false
            )
        }

        if let direct = decodeObject(stripped) {
            return direct
        }
        if let slice = firstBalancedJSONObject(in: stripped),
           let extracted = decodeObject(slice) {
            return extracted
        }
        if let fallbackTitle = parseResponse(raw, projectTitle: projectTitle) {
            return ThreadTitleAndWorktreeResult(
                title: fallbackTitle.title,
                worktreeSlug: nil,
                needsRefinement: fallbackTitle.needsRefinement
            )
        }
        return nil
    }

    /// Generates an instant non-semantic random worktree branch placeholder (`agent-wt-<6-char>`).
    static func makeRandomWorktreeBranch() -> String {
        let alphabet = Array("abcdefghjkmnpqrstuvwxyz23456789")
        var token = ""
        token.reserveCapacity(6)
        for _ in 0..<6 {
            token.append(alphabet.randomElement() ?? "x")
        }
        return "agent-wt-\(token)"
    }

    /// Truncates a single-line title preview to `maxChars` characters and appends `"…"` when shortened.
    static func truncatedTitlePreview(_ raw: String, maxChars: Int = defaultInputPrefixMaxChars) -> String {
        guard maxChars > 0, raw.count > maxChars else { return raw }
        let prefix = String(raw.prefix(maxChars)).trimmingCharacters(in: .whitespacesAndNewlines)
        return (prefix.isEmpty ? String(raw.prefix(maxChars)) : prefix) + "…"
    }

    /// Derives a default initial title directly from the leading characters of the user's input (or attachment name).
    static func inputPrefixFallbackTitle(
        from message: String,
        attachmentNames: [String] = [],
        maxChars: Int = defaultInputPrefixMaxChars
    ) -> String? {
        let cleanedUser = cleanUserDisplayText(from: message)
        let source = nonEmpty(cleanedUser) ?? nonEmpty(message)
        if let source {
            let collapsed = source
                .replacingOccurrences(of: #"\s+"#, with: " ", options: .regularExpression)
                .trimmingCharacters(in: .whitespacesAndNewlines)
            if !collapsed.isEmpty, !AgentThreadRecord.isPlaceholderTitle(collapsed) {
                return truncatedTitlePreview(collapsed, maxChars: maxChars)
            }
        }
        if let firstFile = attachmentNames.compactMap(nonEmpty).first {
            return truncatedTitlePreview(firstFile, maxChars: maxChars)
        }
        return nil
    }

    /// Sanitizes an arbitrary model string into a safe Git branch / folder ASCII slug (`[a-z0-9-]`).
    static func sanitizeWorktreeSlug(
        _ raw: String,
        projectTitle: String?,
        maxChars: Int = maxWorktreeSlugChars
    ) -> String? {
        var s = raw
            .replacingOccurrences(of: #"\s+"#, with: " ", options: .regularExpression)
            .trimmingCharacters(in: .whitespacesAndNewlines)
        guard !s.isEmpty else { return nil }

        s = stripSurroundingQuotes(s)
        s = stripLeadingProjectName(s, projectTitle: projectTitle)
        s = stripSurroundingQuotes(s)

        let folded = s.folding(options: [.diacriticInsensitive, .widthInsensitive], locale: Locale(identifier: "en_US_POSIX"))
            .lowercased()

        var normalized = ""
        var prevDash = false
        for scalar in folded.unicodeScalars {
            if (scalar.value >= 97 && scalar.value <= 122) || (scalar.value >= 48 && scalar.value <= 57) {
                normalized.unicodeScalars.append(scalar)
                prevDash = false
            } else if !normalized.isEmpty && !prevDash {
                normalized.append("-")
                prevDash = true
            }
        }
        normalized = normalized.trimmingCharacters(in: CharacterSet(charactersIn: "-"))
        if normalized.hasPrefix("agent-") {
            let strippedAgent = String(normalized.dropFirst("agent-".count)).trimmingCharacters(in: CharacterSet(charactersIn: "-"))
            if strippedAgent.contains("-") || strippedAgent.count >= 4 {
                normalized = strippedAgent
            }
        }

        guard normalized.count >= 3,
              normalized.unicodeScalars.contains(where: { $0.value >= 97 && $0.value <= 122 }) else {
            return nil
        }

        let rejectedSlugs: Set<String> = [
            "title", "branch", "slug", "worktree", "task", "default", "untitled",
            "new-thread", "thread", "new-worktree", "fix-this", "fix-it", "fix-bug", "look-at-this"
        ]
        if rejectedSlugs.contains(normalized) {
            return nil
        }

        if normalized.count > maxChars {
            let prefixStr = String(normalized.prefix(maxChars))
            if let lastDash = prefixStr.lastIndex(of: "-"),
               prefixStr.distance(from: prefixStr.startIndex, to: lastDash) >= max(4, maxChars / 2) {
                normalized = String(prefixStr[..<lastDash])
            } else {
                normalized = prefixStr.trimmingCharacters(in: CharacterSet(charactersIn: "-"))
            }
        }

        normalized = normalized.trimmingCharacters(in: CharacterSet(charactersIn: "-"))
        guard normalized.count >= 3,
              normalized.unicodeScalars.contains(where: { $0.value >= 97 && $0.value <= 122 }),
              !rejectedSlugs.contains(normalized) else {
            return nil
        }
        return normalized
    }

    /// Returns `true` when `branch` matches Dif's temporary worktree placeholder (`agent-wt-<token>` or `agent-<repo>-MMdd-HHmmss[-n]`).
    static func isAutoGeneratedWorktreeBranch(_ branch: String) -> Bool {
        let trimmed = branch.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.range(of: #"^agent-(?:wt-[a-z0-9]{4,12}|.+-\d{4}-\d{6})(?:-\d+)?$"#, options: .regularExpression) != nil
    }

    /// Best-effort local ASCII slug fallback extracted from English technical tokens when offline or timed out.
    static func heuristicWorktreeSlugFallback(from message: String) -> String? {
        let extracted = cleanUserDisplayText(from: message)
        var text = extracted
            .replacingOccurrences(of: #"```[\s\S]*?```"#, with: " ", options: .regularExpression)
            .replacingOccurrences(of: #"https?://\S+"#, with: " ", options: .regularExpression)
            .trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty else { return nil }
        if text.hasPrefix("/") {
            if let space = text.firstIndex(where: \.isWhitespace) {
                text = String(text[space...]).trimmingCharacters(in: .whitespacesAndNewlines)
            } else {
                return nil
            }
        }

        let stopWords: Set<String> = [
            "the", "and", "for", "with", "this", "that", "from", "into", "when", "what", "why", "how",
            "please", "help", "me", "hi", "hello", "hey", "test", "testing", "check", "look", "see",
            "can", "you", "need", "want", "make", "just", "now", "are", "was", "were", "not", "all"
        ]
        var tokens: [String] = []
        let matches = text.lowercased().components(separatedBy: CharacterSet.alphanumerics.inverted)
        for token in matches where !token.isEmpty {
            let asciiOnly = String(token.unicodeScalars.filter {
                ($0.value >= 97 && $0.value <= 122) || ($0.value >= 48 && $0.value <= 57)
            })
            guard !asciiOnly.isEmpty, asciiOnly.count >= 2, !stopWords.contains(asciiOnly) else { continue }
            if !tokens.contains(asciiOnly) {
                tokens.append(asciiOnly)
            }
            if tokens.count >= 4 { break }
        }
        guard tokens.count >= 2 || (tokens.count == 1 && tokens[0].count >= 5 && !tokens[0].allSatisfy(\.isNumber)) else {
            return nil
        }
        return sanitizeWorktreeSlug(tokens.joined(separator: "-"), projectTitle: nil)
    }

    /// Generates a clean local fallback title only when AI generation fails/is offline and the user message is descriptive enough.
    static func heuristicFallbackTitle(from message: String, projectTitle: String?) -> String? {
        let extracted = cleanUserDisplayText(from: message)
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
        timeoutSeconds: TimeInterval = 35,
        textGenerator: (@Sendable (String, ModelSelection, URL?, TimeInterval) async throws -> String)? = nil
    ) async -> ThreadTitleGenerationResult? {
        let prompt = buildPrompt(
            userMessage: userMessage,
            assistantPreview: assistantPreview,
            previousTitle: previousTitle,
            projectTitle: projectTitle,
            forkSourceTitle: forkSourceTitle,
            attachmentNames: attachmentNames,
            customInstructions: customInstructions
        )
        return await runOneShotGeneration(
            prompt: prompt,
            preferredModelSelection: preferredModelSelection,
            threadModelSelection: threadModelSelection,
            installedProviders: installedProviders,
            cwd: cwd,
            timeoutSeconds: timeoutSeconds,
            textGenerator: textGenerator
        ) { raw in
            parseResponse(raw, projectTitle: projectTitle)
        }
    }

    /// Generates a concise English worktree & Git branch slug via a one-shot call using the same Title Generation model selection.
    static func generateWorktreeSlug(
        userMessage: String,
        projectTitle: String? = nil,
        attachmentNames: [String] = [],
        customInstructions: String? = nil,
        preferredModelSelection: ModelSelection? = nil,
        threadModelSelection: ModelSelection = ModelSelection(),
        installedProviders: [ProviderHealthStatus]? = nil,
        cwd: URL? = nil,
        timeoutSeconds: TimeInterval = 12,
        textGenerator: (@Sendable (String, ModelSelection, URL?, TimeInterval) async throws -> String)? = nil
    ) async -> String? {
        let prompt = buildWorktreeSlugPrompt(
            userMessage: userMessage,
            projectTitle: projectTitle,
            attachmentNames: attachmentNames,
            customInstructions: customInstructions
        )
        return await runOneShotGeneration(
            prompt: prompt,
            preferredModelSelection: preferredModelSelection,
            threadModelSelection: threadModelSelection,
            installedProviders: installedProviders,
            cwd: cwd,
            timeoutSeconds: timeoutSeconds,
            textGenerator: textGenerator
        ) { raw in
            parseWorktreeSlugResponse(raw, projectTitle: projectTitle)
        }
    }

    /// Generates both thread title and worktree branch slug together in one AI call when available.
    static func generateTitleAndWorktreeSlug(
        userMessage: String,
        assistantPreview: String? = nil,
        previousTitle: String? = nil,
        projectTitle: String? = nil,
        forkSourceTitle: String? = nil,
        attachmentNames: [String] = [],
        customInstructions: String? = nil,
        preferredModelSelection: ModelSelection?,
        threadModelSelection: ModelSelection,
        installedProviders: [ProviderHealthStatus]? = nil,
        cwd: URL? = nil,
        timeoutSeconds: TimeInterval = 8.0,
        textGenerator: (@Sendable (String, ModelSelection, URL?, TimeInterval) async throws -> String)? = nil
    ) async -> ThreadTitleAndWorktreeResult? {
        let prompt = buildTitleAndWorktreePrompt(
            userMessage: userMessage,
            assistantPreview: assistantPreview,
            previousTitle: previousTitle,
            projectTitle: projectTitle,
            forkSourceTitle: forkSourceTitle,
            attachmentNames: attachmentNames,
            customInstructions: customInstructions
        )
        return await runOneShotGeneration(
            prompt: prompt,
            preferredModelSelection: preferredModelSelection,
            threadModelSelection: threadModelSelection,
            installedProviders: installedProviders,
            cwd: cwd,
            timeoutSeconds: timeoutSeconds,
            textGenerator: textGenerator
        ) { raw in
            parseTitleAndWorktreeResponse(raw, projectTitle: projectTitle)
        }
    }

    private static func runOneShotGeneration<Result: Sendable>(
        prompt: String,
        preferredModelSelection: ModelSelection?,
        threadModelSelection: ModelSelection,
        installedProviders: [ProviderHealthStatus]?,
        cwd: URL?,
        timeoutSeconds: TimeInterval,
        textGenerator: (@Sendable (String, ModelSelection, URL?, TimeInterval) async throws -> String)?,
        parse: (String) -> Result?
    ) async -> Result? {
        guard !AppEnvironment.isAppStore else { return nil }

        let statuses: [ProviderHealthStatus]
        if let installedProviders {
            statuses = installedProviders
        } else {
            statuses = await ProviderRegistry.shared.probeAllHealth()
        }

        let effectiveCwd: URL? = {
            guard let cwd else { return nil }
            var isDir: ObjCBool = false
            return FileManager.default.fileExists(atPath: cwd.path, isDirectory: &isDir) && isDir.boolValue ? cwd : nil
        }()

        // Keep unit-test injected generator deterministic using exact resolveModelSelection semantics.
        if let textGenerator {
            guard let resolvedSelection = resolveModelSelection(
                preferred: preferredModelSelection,
                threadSelection: threadModelSelection,
                installedProviders: statuses
            ) else {
                return nil
            }
            guard let raw = try? await textGenerator(prompt, resolvedSelection, effectiveCwd, timeoutSeconds) else {
                return nil
            }
            return parse(raw)
        }

        // For live runs, re-probe if supplied health statuses had no healthy candidate or rejected preferred selection,
        // and cascade across candidates so stale/cached health statuses never silently block generation.
        var effectiveStatuses = statuses
        let initialResolved = resolveModelSelection(
            preferred: preferredModelSelection,
            threadSelection: threadModelSelection,
            installedProviders: effectiveStatuses
        )
        if installedProviders != nil && (initialResolved == nil || (preferredModelSelection != nil && initialResolved?.provider != preferredModelSelection?.provider)) {
            effectiveStatuses = await ProviderRegistry.shared.probeAllHealth()
        }

        let configs = await ProviderRegistry.shared.loadConfigs()
        let enabledInstanceIDs = Set(configs.filter(\.isEnabled).map(\.id))
        let enabledKinds = Set(configs.filter(\.isEnabled).map(\.kind))

        func isEnabled(_ sel: ModelSelection) -> Bool {
            if let iid = nonEmpty(sel.instanceID) {
                return enabledInstanceIDs.contains(iid)
            }
            return enabledKinds.contains(sel.provider)
        }

        var candidates: [ModelSelection] = []
        if let resolved = resolveModelSelection(
            preferred: preferredModelSelection,
            threadSelection: threadModelSelection,
            installedProviders: effectiveStatuses
        ), isEnabled(resolved) {
            candidates.append(resolved)
        }
        if let preferredModelSelection, isEnabled(preferredModelSelection), !candidates.contains(preferredModelSelection) {
            // Prioritize explicit user pick first if enabled and installed, even if static auth check was inconclusive.
            let isInstalled = effectiveStatuses.first(where: { $0.provider == preferredModelSelection.provider })?.isInstalled ?? true
            if isInstalled {
                candidates.insert(preferredModelSelection, at: 0)
            }
        }
        if isEnabled(threadModelSelection), !candidates.contains(threadModelSelection) {
            let isInstalled = effectiveStatuses.first(where: { $0.provider == threadModelSelection.provider })?.isInstalled ?? false
            if isInstalled {
                candidates.append(threadModelSelection)
            }
        }
        for healthy in effectiveStatuses where healthy.isInstalled && healthy.isAuthenticated {
            let fallback = ModelSelection(provider: healthy.provider, instanceID: healthy.instanceID)
            if isEnabled(fallback), !candidates.contains(where: { $0.provider == fallback.provider && $0.instanceID == fallback.instanceID }) {
                candidates.append(fallback)
            }
        }

        // Enforce a total wall-clock budget across all candidate providers so multiple offline/hung backends
        // never stack timeouts sequentially (e.g. 4 x 35s = 140s).
        let oneShotCwd = effectiveCwd ?? FileManager.default.temporaryDirectory
        let totalBudget = max(1.0, min(timeoutSeconds, 45.0))
        let deadline = Date().addingTimeInterval(totalBudget)
        let boundedCandidates = Array(candidates.prefix(4))
        for (idx, candidate) in boundedCandidates.enumerated() {
            if Task.isCancelled { return nil }
            let remainingBudget = deadline.timeIntervalSinceNow
            let remainingCandidates = boundedCandidates.count - idx
            guard let attemptTimeout = computeCandidateAttemptTimeout(
                remainingBudget: remainingBudget,
                remainingCandidates: remainingCandidates
            ) else {
                break
            }
            if let raw = try? await ProviderRegistry.shared.generateOneShotText(
                prompt: prompt,
                modelSelection: candidate,
                cwd: oneShotCwd,
                timeoutSeconds: attemptTimeout
            ), let parsed = parse(raw) {
                return parsed
            }
        }
        return nil
    }

    /// Computes the per-candidate timeout slice within the remaining total budget so multi-provider fallback
    /// stays strictly bounded while giving the last remaining candidate all leftover time.
    static func computeCandidateAttemptTimeout(
        remainingBudget: TimeInterval,
        remainingCandidates: Int
    ) -> TimeInterval? {
        guard remainingCandidates > 0, remainingBudget >= 0.5 else { return nil }
        if remainingCandidates == 1 {
            return remainingBudget
        }
        let fairShare = remainingBudget / Double(remainingCandidates)
        return min(remainingBudget, max(min(remainingBudget, 3.0), fairShare))
    }

    // MARK: - Private Helpers

    private struct DecodedTitleJSON: Decodable {
        var title: String?
        var branch: String?
        var slug: String?
        var name: String?
        var needsRefinement: Bool?
    }

    private static func extractBranchSlugFromJSON(in text: String) -> String? {
        func decode(_ candidate: String) -> String? {
            guard let data = candidate.data(using: .utf8),
                  let decoded = try? SharedJSONCodecs.defaultDecoder.decode(DecodedTitleJSON.self, from: data) else {
                return nil
            }
            return decoded.branch ?? decoded.slug ?? decoded.name ?? decoded.title
        }
        if let direct = decode(text) {
            return direct
        }
        guard let slice = firstBalancedJSONObject(in: text) else {
            return nil
        }
        return decode(slice)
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
              let decoded = try? SharedJSONCodecs.defaultDecoder.decode(DecodedTitleJSON.self, from: data),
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
        guard let data = try? SharedJSONCodecs.sortedEncoder.encode(value),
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
