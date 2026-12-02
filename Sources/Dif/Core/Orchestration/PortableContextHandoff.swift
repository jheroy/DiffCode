import Foundation

/// Token- and byte-budgeted portable conversation context builder modeled after `t3code` (`handoffBudget` + `ContextHandoffService`).
///
/// Serves four unified scenarios across all 11 providers:
/// 1. Side-chat fallback (`portable_context`) or post-fork incremental activity (`sideChatContextHandoff`).
/// 2. Non-native conversation rollback / rewind recovery (preserving kept turns when rebuilding a fresh session).
/// 3. Thread fork fallback when native `forkThread` is unavailable or fails.
/// 4. Inline expansion of referenced threads (`t3-context://v1/thread/...`) into `<t3_context>`.
enum PortableContextHandoff {
    static let defaultTokenCap = 16_000
    static let defaultByteCap = 64_000
    static let referencedThreadTokenCap = 6_000
    static let referencedThreadByteCap = 24_000
    static let sideChatActivityMaxChars = 8_000
    static let sideChatQuoteMaxChars = 2_400

    struct SelectedHistory: Equatable, Sendable {
        var entries: [String]
        var omittedTurnCount: Int
        var totalTurnCount: Int
    }

    static func estimateTokens(for text: String) -> Int {
        max(1, (text.utf8.count + 3) / 4)
    }

    /// Trims long text while preserving both the opening intent and the trailing outcome.
    static func compactPreservingEnds(_ raw: String, maxChars: Int) -> String {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard maxChars > 40, trimmed.count > maxChars else { return trimmed }
        let headCount = Int(Double(maxChars) * 0.58)
        let tailCount = max(16, maxChars - headCount - 28)
        let head = String(trimmed.prefix(headCount)).trimmingCharacters(in: .whitespacesAndNewlines)
        let tail = String(trimmed.suffix(tailCount)).trimmingCharacters(in: .whitespacesAndNewlines)
        return "\(head)\n\n[... truncated \(max(0, trimmed.count - head.count - tail.count)) chars ...]\n\n\(tail)"
    }

    /// Compacts `raw` so its UTF-8 byte count fits within `maxBytes` and its token estimate fits within `maxTokens`.
    /// Properly accounts for multi-byte UTF-8 text (e.g. CJK characters) so long turns never exceed budget or get dropped.
    static func compactPreservingEndsFitting(_ raw: String, maxBytes: Int, maxTokens: Int) -> String {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        let byteCeiling = max(64, min(maxBytes, max(64, maxTokens * 4)))
        if trimmed.utf8.count <= byteCeiling && estimateTokens(for: trimmed) <= maxTokens {
            return trimmed
        }

        let avgBytesPerChar = max(1.0, Double(trimmed.utf8.count) / Double(max(1, trimmed.count)))
        var charLimit = max(48, Int(Double(byteCeiling) / avgBytesPerChar) - 24)
        var candidate = compactPreservingEnds(trimmed, maxChars: charLimit)

        for _ in 0..<8 {
            let currentBytes = candidate.utf8.count
            if currentBytes <= byteCeiling && estimateTokens(for: candidate) <= maxTokens {
                return candidate
            }
            if charLimit <= 44 {
                break
            }
            let ratio = Double(byteCeiling) / Double(max(1, currentBytes))
            let nextLimit = max(44, Int(Double(charLimit) * ratio * 0.9) - 8)
            if nextLimit >= charLimit {
                charLimit = max(44, charLimit - 16)
            } else {
                charLimit = nextLimit
            }
            candidate = compactPreservingEnds(trimmed, maxChars: charLimit)
        }

        // Hard UTF-8-safe prefix fallback if `byteCeiling` is extremely tight.
        var result = ""
        var usedBytes = 0
        let ellipsis = "…"
        let ellipsisBytes = ellipsis.utf8.count
        for ch in trimmed {
            let chBytes = ch.utf8.count
            if usedBytes + chBytes + ellipsisBytes > byteCeiling {
                break
            }
            result.append(ch)
            usedBytes += chBytes
        }
        return result.isEmpty ? String(trimmed.prefix(1)) : result + ellipsis
    }

    /// Single-line compact summary matching `t3code`'s `compactText(..., 240)` for activity digests.
    static func compactLine(_ raw: String, maxChars: Int = 240) -> String {
        let collapsed = raw
            .replacingOccurrences(of: "\r\n", with: "\n")
            .replacingOccurrences(of: "\r", with: "\n")
            .split(whereSeparator: \.isWhitespace)
            .joined(separator: " ")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        guard collapsed.count > maxChars else { return collapsed }
        return String(collapsed.prefix(max(0, maxChars - 1))) + "…"
    }

    /// Formats one turn into a compact, readable transcript block including assistant output, tool highlights, and changed files.
    static func formatTurnEntry(
        _ turn: AgentTurnRecord,
        turnNumber: Int,
        maxUserChars: Int = 1_800,
        maxAssistantChars: Int = 3_600
    ) -> String {
        var lines: [String] = ["### Turn \(turnNumber)"]
        let cleanUser = turn.userMessage.trimmingCharacters(in: .whitespacesAndNewlines)
        if !cleanUser.isEmpty {
            lines.append("User: \(compactPreservingEnds(cleanUser, maxChars: maxUserChars))")
        }

        let assistantBody = resolvedAssistantText(for: turn)
        if !assistantBody.isEmpty {
            lines.append("Assistant: \(compactPreservingEnds(assistantBody, maxChars: maxAssistantChars))")
        }

        let toolNames = turn.items.compactMap { item -> String? in
            if case .toolCall(_, let title, _, _, _, _, _, _) = item.kind {
                let cleanTitle = title.trimmingCharacters(in: .whitespacesAndNewlines)
                return cleanTitle.isEmpty ? nil : cleanTitle
            }
            return nil
        }
        if !toolNames.isEmpty {
            let uniqueTools = Array(NSOrderedSet(array: toolNames).compactMap { $0 as? String }.prefix(12))
            lines.append("Tools used: \(uniqueTools.joined(separator: ", "))")
        }

        if !turn.changedFiles.isEmpty {
            let files = turn.changedFiles.prefix(16).map(\.path)
            let suffix = turn.changedFiles.count > 16 ? " (+\(turn.changedFiles.count - 16) more)" : ""
            lines.append("Changed files: \(files.joined(separator: ", "))\(suffix)")
        }

        if turn.status != .completed {
            lines.append("Status: \(turnStatusLabel(turn.status))")
        }
        return lines.joined(separator: "\n")
    }

    /// Selects turns within `tokenCap` and `byteCap`, prioritizing the first user goal and the newest turns (from newest to oldest).
    static func selectHistory(
        from turns: [AgentTurnRecord],
        tokenCap: Int = defaultTokenCap,
        byteCap: Int = defaultByteCap
    ) -> SelectedHistory {
        guard !turns.isEmpty else {
            return SelectedHistory(entries: [], omittedTurnCount: 0, totalTurnCount: 0)
        }

        let effectiveTokenCap = max(64, tokenCap)
        let effectiveByteCap = min(max(256, byteCap), max(256, effectiveTokenCap * 4))
        let formatted = turns.enumerated().map { idx, turn in
            formatTurnEntry(turn, turnNumber: idx + 1)
        }

        // Priority order: newest turn first, then first turn (anchors original intent), then remaining from newest to oldest.
        var priorityIndices: [Int] = []
        if turns.count > 1 {
            priorityIndices.append(turns.count - 1)
            priorityIndices.append(0)
            if turns.count > 2 {
                for idx in stride(from: turns.count - 2, through: 1, by: -1) {
                    priorityIndices.append(idx)
                }
            }
        } else {
            priorityIndices.append(0)
        }

        var selectedByIndex: [Int: String] = [:]
        var usedBytes = 0
        var usedTokens = 0

        for idx in priorityIndices {
            var candidate = formatted[idx]
            var bytes = candidate.utf8.count
            var tokens = estimateTokens(for: candidate)

            // Ensure at least the newest turn fits within both byte and token caps (including multi-byte CJK text).
            if selectedByIndex.isEmpty && (bytes > effectiveByteCap || tokens > effectiveTokenCap) {
                candidate = compactPreservingEndsFitting(
                    candidate,
                    maxBytes: effectiveByteCap,
                    maxTokens: effectiveTokenCap
                )
                bytes = candidate.utf8.count
                tokens = estimateTokens(for: candidate)
            }

            if usedBytes + bytes <= effectiveByteCap && usedTokens + tokens <= effectiveTokenCap {
                selectedByIndex[idx] = candidate
                usedBytes += bytes
                usedTokens += tokens
            }
        }

        let orderedEntries = turns.indices.compactMap { selectedByIndex[$0] }

        return SelectedHistory(
            entries: orderedEntries,
            omittedTurnCount: max(0, turns.count - selectedByIndex.count),
            totalTurnCount: turns.count
        )
    }

    /// Builds portable conversation history context for non-native rollback, rewind, fork fallback, or cross-provider resume.
    static func buildPortableHistoryContext(
        for thread: AgentThreadRecord,
        turns: [AgentTurnRecord]? = nil,
        reason: String,
        tokenCap: Int = defaultTokenCap,
        byteCap: Int = defaultByteCap
    ) -> String {
        let targetTurns = turns ?? thread.turns
        guard !targetTurns.isEmpty else { return "" }

        let selection = selectHistory(from: targetTurns, tokenCap: tokenCap, byteCap: byteCap)
        guard !selection.entries.isEmpty else { return "" }

        var lines: [String] = [
            "# Portable Conversation Context (\(reason))",
            "Thread: \(thread.title) (id: \(thread.id.uuidString))",
        ]

        switch reason {
        case "rollback", "rewind":
            lines.append("Notice: This thread was rolled back to an earlier checkpoint and started on a fresh provider session. Continue seamlessly from the kept conversation turns below; do not reference or assume anything from discarded later turns.")
        case "fork", "portable_context":
            lines.append("Notice: This thread branched from a parent conversation and uses a portable history summary because native session forking was unavailable.")
        default:
            lines.append("Notice: Continuing on a rebuilt provider session with prior conversation history restored below.")
        }

        if selection.omittedTurnCount > 0 {
            lines.append("[Earlier \(selection.omittedTurnCount) of \(selection.totalTurnCount) turn(s) omitted due to context budget.]")
        }

        lines.append("")
        lines.append(selection.entries.joined(separator: "\n\n"))
        return lines.joined(separator: "\n")
    }

    /// Builds side-chat framing + focused quote + either post-fork parent delta (when `usedNativeFork == true`)
    /// or full budgeted portable history (when `usedNativeFork == false`).
    static func buildSideChatContext(
        parentThread: AgentThreadRecord?,
        quote: String?,
        forkBoundaryTurnCount: Int?,
        usedNativeFork: Bool
    ) -> String {
        var sections: [String] = []

        var headerLines: [String] = [
            "# Side Chat Context",
            "You are answering in a focused Side Chat branched from the main conversation.",
            "Stay focused on the user's side question and the quoted excerpt below. Do not modify repository files or run destructive actions for the main task unless the user explicitly asks you to do so in this side chat.",
        ]

        if let cleanQuote = quote?.trimmingCharacters(in: .whitespacesAndNewlines), !cleanQuote.isEmpty {
            headerLines.append("")
            headerLines.append("Focused excerpt from parent thread:")
            headerLines.append("```")
            headerLines.append(compactPreservingEnds(cleanQuote, maxChars: sideChatQuoteMaxChars))
            headerLines.append("```")
        }
        sections.append(headerLines.joined(separator: "\n"))

        guard let parentThread else {
            return sections.joined(separator: "\n\n")
        }

        let boundary = min(max(0, forkBoundaryTurnCount ?? parentThread.turns.count), parentThread.turns.count)

        if usedNativeFork {
            // Native fork already inherited turns [0..<boundary]; only inject activity after boundary.
            if boundary < parentThread.turns.count {
                let deltaTurns = Array(parentThread.turns[boundary...])
                let activity = buildActivityDigest(
                    title: "Parent thread activity since fork (\(parentThread.title))",
                    turns: deltaTurns,
                    maxChars: sideChatActivityMaxChars
                )
                if !activity.isEmpty {
                    sections.append(activity)
                }
            }
        } else if !parentThread.turns.isEmpty {
            // Portable fallback: inject budgeted history up to current parent state.
            let portable = buildPortableHistoryContext(
                for: parentThread,
                turns: parentThread.turns,
                reason: "portable_context"
            )
            if !portable.isEmpty {
                sections.append(portable)
            }
        }

        return sections.joined(separator: "\n\n")
    }

    /// Builds an inline `<t3_context>` body for a referenced thread (`t3-context://v1/thread/...`).
    static func buildReferencedThreadContext(
        thread: AgentThreadRecord,
        tokenCap: Int = referencedThreadTokenCap,
        byteCap: Int = referencedThreadByteCap
    ) -> String {
        var lines: [String] = [
            "title: \(thread.title)",
            "threadId: \(thread.id.uuidString)",
            "origin: \(thread.origin.rawValue)",
        ]
        if let quote = thread.sideChatSourceQuote?.trimmingCharacters(in: .whitespacesAndNewlines),
           !quote.isEmpty {
            lines.append("sourceQuote: \(compactLine(quote, maxChars: 600))")
        }

        let selection = selectHistory(from: thread.turns, tokenCap: tokenCap, byteCap: byteCap)
        if selection.omittedTurnCount > 0 {
            lines.append("note: Earlier \(selection.omittedTurnCount) of \(selection.totalTurnCount) turn(s) omitted due to budget.")
        }
        if !selection.entries.isEmpty {
            lines.append("transcript:")
            lines.append(selection.entries.joined(separator: "\n\n"))
        }
        return lines.joined(separator: "\n")
    }

    // MARK: - Helpers

    private static func buildActivityDigest(title: String, turns: [AgentTurnRecord], maxChars: Int) -> String {
        guard !turns.isEmpty else { return "" }
        var itemLines: [String] = []
        var usedChars = 0
        var truncated = false

        // Keep newest activity within `maxChars` matching t3code's `makeSideChatContext`.
        for turn in turns.reversed() {
            var block: [String] = []
            let u = compactLine(turn.userMessage, maxChars: 240)
            if !u.isEmpty { block.append("- User: \(u)") }
            let a = compactLine(resolvedAssistantText(for: turn), maxChars: 240)
            if !a.isEmpty { block.append("  Assistant: \(a)") }
            guard !block.isEmpty else { continue }
            let joined = block.joined(separator: "\n")
            if usedChars + joined.count > maxChars && !itemLines.isEmpty {
                truncated = true
                break
            }
            itemLines.append(joined)
            usedChars += joined.count + 1
        }

        guard !itemLines.isEmpty else { return "" }
        var out: [String] = ["\(title):"]
        if truncated {
            out.append("- Earlier items truncated.")
        }
        out.append(contentsOf: itemLines.reversed())
        return out.joined(separator: "\n")
    }

    private static func resolvedAssistantText(for turn: AgentTurnRecord) -> String {
        let direct = turn.assistantMarkdown.trimmingCharacters(in: .whitespacesAndNewlines)
        if !direct.isEmpty { return direct }
        let itemsText = turn.items.compactMap { item -> String? in
            if case .markdown(let text) = item.kind {
                let t = text.trimmingCharacters(in: .whitespacesAndNewlines)
                return t.isEmpty ? nil : t
            }
            return nil
        }.joined(separator: "\n\n")
        return itemsText
    }

    private static func turnStatusLabel(_ status: AgentTurnStatus) -> String {
        switch status {
        case .running: return "running"
        case .waitingApproval: return "waiting_approval"
        case .completed: return "completed"
        case .failed(let msg): return msg.isEmpty ? "failed" : "failed: \(compactLine(msg, maxChars: 120))"
        case .cancelled: return "cancelled"
        }
    }
}
