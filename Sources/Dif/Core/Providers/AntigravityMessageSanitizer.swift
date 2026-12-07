import Foundation

/// Strips leaked Antigravity internal `<SYSTEM_MESSAGE>` turn-boundary markers from assistant replies.
///
/// Occasionally an `agy` model bleeds past its turn boundary and emits a synthetic `user` line
/// followed by `The following is a <SYSTEM_MESSAGE> not actually sent by the user...` (with or
/// without a closing `</SYSTEM_MESSAGE>`) inside `PLANNER_RESPONSE` / `agent_message_chunk` output.
/// Both the streaming filter and static sanitizer share the exact same state machine so arbitrary
/// chunk splits produce identical output to sanitizing the complete text.
enum AntigravityMessageSanitizer {
    static func sanitize(_ text: String) -> String {
        guard text.contains("<SYSTEM_MESSAGE>") else {
            return text
        }
        var stream = AntigravityStreamingMessageSanitizer()
        let head = stream.push(text)
        let tail = stream.flush()
        return head + tail
    }
}

/// Stateful, chunk-boundary-safe filter for `agent_message_chunk` streams in `AntigravityDriver`.
struct AntigravityStreamingMessageSanitizer: Sendable {
    private enum State: Sendable {
        case normal
        case insideSystemMessage
        case afterSystemMessageClose
    }

    private enum TriggerMatch {
        case notAMatch
        case needsMoreData
        case matched(afterTriggerIndex: String.Index)
    }

    private static let preamblePrefix = "The following is a <SYSTEM_MESSAGE> not actually sent by the user."
    private static let systemTagOpen = "<SYSTEM_MESSAGE>"
    private static let systemTagClose = "</SYSTEM_MESSAGE>"
    private static let messageHeaderPrefix = "[Message] timestamp="
    private static let taskHeaderPrefix = "Task id \""
    private static let roleHeaders = ["model", "assistant"]

    private var state: State = .normal
    private var buffer: String = ""
    private var startsAtLineBoundary: Bool = true
    private var hasEmittedOutput: Bool = false
    private var needsSeparatorBeforeNextEmit: Bool = false

    mutating func reset() {
        state = .normal
        buffer.removeAll(keepingCapacity: true)
        startsAtLineBoundary = true
        hasEmittedOutput = false
        needsSeparatorBeforeNextEmit = false
    }

    mutating func push(_ chunk: String) -> String {
        guard !chunk.isEmpty else { return "" }
        buffer.append(chunk)
        return drainBuffer()
    }

    mutating func flush() -> String {
        let output: String
        switch state {
        case .normal:
            if buffer.isEmpty {
                output = ""
            } else if needsSeparatorBeforeNextEmit,
                      buffer.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                output = ""
            } else {
                output = emitWithPendingSeparatorIfNeeded(buffer)
            }
        case .insideSystemMessage:
            output = ""
        case .afterSystemMessageClose:
            let trimmed = buffer.trimmingCharacters(in: .whitespacesAndNewlines)
            if trimmed.isEmpty || Self.roleHeaders.contains(trimmed) {
                output = ""
            } else {
                output = emitWithPendingSeparatorIfNeeded(buffer)
            }
        }
        reset()
        return output
    }

    private mutating func drainBuffer() -> String {
        var emitted = ""
        while !buffer.isEmpty {
            switch state {
            case .normal:
                let (chunk, madeProgress) = stepNormalState()
                if !chunk.isEmpty {
                    emitted.append(chunk)
                }
                if !madeProgress {
                    return emitted
                }

            case .insideSystemMessage:
                if let closeRange = buffer.range(of: Self.systemTagClose) {
                    buffer = String(buffer[closeRange.upperBound...])
                    state = .afterSystemMessageClose
                } else {
                    let keepCount = Self.systemTagClose.count - 1
                    if buffer.count > keepCount {
                        buffer = String(buffer.suffix(keepCount))
                    }
                    return emitted
                }

            case .afterSystemMessageClose:
                if !stepAfterCloseState() {
                    return emitted
                }
            }
        }
        return emitted
    }

    private mutating func emitWithPendingSeparatorIfNeeded(_ text: String) -> String {
        guard !text.isEmpty else { return "" }
        var result = ""
        if needsSeparatorBeforeNextEmit {
            if !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                result = "\n\n" + text
                needsSeparatorBeforeNextEmit = false
            }
        } else {
            result = text
        }
        if !result.isEmpty {
            hasEmittedOutput = true
        }
        return result
    }

    /// Scans `buffer` in `.normal` state for candidate line starts.
    /// Returns `(safePrefixToEmit, shouldContinueLoopAfterTransition)`.
    private mutating func stepNormalState() -> (String, Bool) {
        let candidates = candidateLineStarts(in: buffer, includeStart: startsAtLineBoundary)
        for candidate in candidates {
            let tail = buffer[candidate.lineStart...]
            switch Self.classifyCandidate(tail) {
            case .notAMatch:
                continue
            case .needsMoreData:
                let safePrefix = String(buffer[..<candidate.cutStart])
                if !safePrefix.isEmpty {
                    startsAtLineBoundary = safePrefix.hasSuffix("\n") || safePrefix.hasSuffix("\r")
                }
                buffer = String(buffer[candidate.cutStart...])
                return (emitWithPendingSeparatorIfNeeded(safePrefix), false)
            case .matched(let afterTriggerIndex):
                let rawPrefix = String(buffer[..<candidate.cutStart])
                let emittedPrefix = emitWithPendingSeparatorIfNeeded(rawPrefix)
                let hadContentBefore = hasEmittedOutput || !rawPrefix.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                needsSeparatorBeforeNextEmit = hadContentBefore
                buffer = String(buffer[afterTriggerIndex...])
                state = .insideSystemMessage
                return (emittedPrefix, true)
            }
        }

        let safeAll = buffer
        buffer.removeAll(keepingCapacity: true)
        startsAtLineBoundary = false
        return (emitWithPendingSeparatorIfNeeded(safeAll), false)
    }

    /// Consumes trailing whitespace and optional leaked `model`/`assistant` role line after `</SYSTEM_MESSAGE>`.
    /// Returns `true` if transitioned back to `.normal`, `false` if waiting for more input.
    private mutating func stepAfterCloseState() -> Bool {
        while let first = buffer.first, first == " " || first == "\t" || first == "\r" || first == "\n" {
            buffer.removeFirst()
        }
        guard !buffer.isEmpty else {
            return false
        }

        for role in Self.roleHeaders {
            if role.hasPrefix(buffer) {
                return false
            }
            if buffer.hasPrefix(role) {
                var idx = buffer.index(buffer.startIndex, offsetBy: role.count)
                while idx < buffer.endIndex, buffer[idx] == " " || buffer[idx] == "\t" {
                    idx = buffer.index(after: idx)
                }
                if idx == buffer.endIndex {
                    return false
                }
                if buffer[idx] == "\r" {
                    let afterCR = buffer.index(after: idx)
                    if afterCR == buffer.endIndex {
                        return false
                    }
                    if buffer[afterCR] == "\n" {
                        buffer = String(buffer[buffer.index(after: afterCR)...])
                        return true
                    }
                }
                if buffer[idx] == "\n" {
                    buffer = String(buffer[buffer.index(after: idx)...])
                    return true
                }
            }
        }

        state = .normal
        startsAtLineBoundary = true
        return true
    }

    private struct CandidateStart {
        let cutStart: String.Index
        let lineStart: String.Index
    }

    private func candidateLineStarts(in text: String, includeStart: Bool) -> [CandidateStart] {
        var results: [CandidateStart] = []
        if includeStart {
            var lineStart = text.startIndex
            while lineStart < text.endIndex, text[lineStart] == "\r" || text[lineStart] == "\n" {
                lineStart = text.index(after: lineStart)
            }
            results.append(CandidateStart(cutStart: text.startIndex, lineStart: lineStart))
        }

        var idx = text.startIndex
        while idx < text.endIndex {
            let ch = text[idx]
            if ch == "\r" || ch == "\n" {
                let cutStart = idx
                var scan = text.index(after: idx)
                while scan < text.endIndex, text[scan] == "\r" || text[scan] == "\n" {
                    scan = text.index(after: scan)
                }
                if !(includeStart && cutStart == text.startIndex) {
                    results.append(CandidateStart(cutStart: cutStart, lineStart: scan))
                }
                idx = scan
            } else {
                idx = text.index(after: idx)
            }
        }
        return results
    }

    private static func classifyCandidate(_ tail: Substring) -> TriggerMatch {
        if tail.isEmpty {
            return .needsMoreData
        }

        // Case 1: Preceded by a standalone `user` line (`user\n...`).
        if "user".hasPrefix(tail) {
            return .needsMoreData
        }
        if tail.hasPrefix("user") {
            var idx = tail.index(tail.startIndex, offsetBy: 4)
            while idx < tail.endIndex, tail[idx] == " " || tail[idx] == "\t" {
                idx = tail.index(after: idx)
            }
            if idx == tail.endIndex {
                return .needsMoreData
            }
            if tail[idx] == "\r" {
                let afterCR = tail.index(after: idx)
                if afterCR == tail.endIndex {
                    return .needsMoreData
                }
            }
            if tail[idx] == "\r" || tail[idx] == "\n" {
                // Skip one or more newlines (and blank lines) between `user` and the marker line.
                var afterNL = idx
                while afterNL < tail.endIndex {
                    let ch = tail[afterNL]
                    if ch == "\r" || ch == "\n" || ch == " " || ch == "\t" {
                        afterNL = tail.index(after: afterNL)
                    } else {
                        break
                    }
                }
                if afterNL == tail.endIndex {
                    return .needsMoreData
                }
                return classifyCoreMarker(tail[afterNL...])
            }
        }

        // Case 2: Direct marker at line start without a preceding `user` line.
        return classifyCoreMarker(tail)
    }

    private static func classifyCoreMarker(_ sub: Substring) -> TriggerMatch {
        if sub.isEmpty {
            return .needsMoreData
        }

        if preamblePrefix.hasPrefix(sub) {
            return .needsMoreData
        }
        if sub.hasPrefix(preamblePrefix) {
            let end = sub.index(sub.startIndex, offsetBy: preamblePrefix.count)
            return .matched(afterTriggerIndex: end)
        }

        if systemTagOpen.hasPrefix(sub) {
            return .needsMoreData
        }
        if sub.hasPrefix(systemTagOpen) {
            var idx = sub.index(sub.startIndex, offsetBy: systemTagOpen.count)
            while idx < sub.endIndex,
                  sub[idx] == " " || sub[idx] == "\t" || sub[idx] == "\r" || sub[idx] == "\n" {
                idx = sub.index(after: idx)
            }
            let rest = sub[idx...]
            if rest.isEmpty {
                return .needsMoreData
            }
            if messageHeaderPrefix.hasPrefix(rest) || taskHeaderPrefix.hasPrefix(rest) {
                return .needsMoreData
            }
            if rest.hasPrefix(messageHeaderPrefix) || rest.hasPrefix(taskHeaderPrefix) {
                return .matched(afterTriggerIndex: idx)
            }
        }

        return .notAMatch
    }
}
