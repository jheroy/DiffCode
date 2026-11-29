import Foundation

/// Normalized presentation metadata extracted from a tool call (especially shell/command tools).
struct FormattedCommandToolCall: Equatable, Sendable {
    var isCommandTool: Bool
    var title: String
    var kind: String?
    var input: String?
}

/// Extracts human-readable descriptions and concrete executed commands from command tool calls across providers.
enum CommandToolFormatter {
    private static let commandKinds: Set<String> = [
        "execute", "bash", "shell", "command", "run", "commandexecution", "command_execution",
    ]

    private static let nonCommandKinds: Set<String> = [
        "read", "view", "edit", "write", "delete", "move", "patch",
        "search", "grep", "glob", "find",
        "fetch", "web", "browser",
        "ask_question", "question", "elicitation", "think", "switch_mode",
    ]

    private static let genericToolNames: Set<String> = [
        "", "tool", "execute", "run", "command",
        "run_command", "run command",
        "bash", "shell", "sh",
        "exec_command", "exec command",
        "execute_command", "execute command",
        "command_execution", "commandexecution",
        "run_terminal_cmd", "terminal",
    ]

    private static let descriptionKeys: [String] = [
        "toolSummary", "description", "summary", "reason", "label", "title",
    ]

    private static let commandKeys: [String] = [
        "CommandLine", "command", "cmd", "commandLine", "script", "Command",
    ]

    /// Returns `true` when `title` is a generic command tool identifier (e.g. `run_command`, `Bash`, `shell`) rather than a task description.
    static func isGenericCommandToolName(_ title: String) -> Bool {
        var normalized = title.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        if normalized.hasSuffix("?") {
            normalized.removeLast()
            normalized = normalized.trimmingCharacters(in: .whitespacesAndNewlines)
        }
        if genericToolNames.contains(normalized) {
            return true
        }
        for prefix in ["running ", "run "] where normalized.hasPrefix(prefix) {
            let remainder = String(normalized.dropFirst(prefix.count)).trimmingCharacters(in: .whitespacesAndNewlines)
            if genericToolNames.contains(remainder) {
                return true
            }
        }
        return false
    }

    /// Formats a command tool call from structured `JSONValue` input (used by live provider drivers and subagent transcript parsers).
    static func format(
        rawTitle: String,
        rawKind: String?,
        rawInput: JSONValue?,
        fallbackMeta: JSONValue? = nil
    ) -> FormattedCommandToolCall {
        let trimmedTitle = rawTitle.trimmingCharacters(in: .whitespacesAndNewlines)
        let trimmedKind = rawKind?.trimmingCharacters(in: .whitespacesAndNewlines)
        let normalizedKind = trimmedKind?.lowercased() ?? ""

        let effectiveInput = unwrapJSONInput(rawInput)
        let extractedCommand = extractCommand(from: effectiveInput)
        let extractedDescription = extractDescription(from: effectiveInput, fallbackMeta: fallbackMeta)

        let isCommand: Bool = {
            if commandKinds.contains(normalizedKind) {
                return true
            }
            if nonCommandKinds.contains(normalizedKind) {
                return false
            }
            if isGenericCommandToolName(trimmedTitle), !trimmedTitle.isEmpty, trimmedTitle.lowercased() != "tool" {
                return true
            }
            if (normalizedKind.isEmpty || normalizedKind == "other"), extractedCommand != nil {
                return true
            }
            return false
        }()

        guard isCommand else {
            return FormattedCommandToolCall(
                isCommandTool: false,
                title: trimmedTitle,
                kind: trimmedKind?.isEmpty == true ? nil : trimmedKind,
                input: effectiveInput?.compactText() ?? rawInput?.compactText()
            )
        }

        let resolvedKind: String = {
            if let trimmedKind, !trimmedKind.isEmpty, normalizedKind != "other" {
                return trimmedKind
            }
            return "execute"
        }()

        let resolvedInput = extractedCommand ?? effectiveInput?.compactText() ?? rawInput?.compactText()

        let resolvedTitle: String = {
            if let extractedDescription, !extractedDescription.isEmpty {
                return singleLine(extractedDescription)
            }
            if !trimmedTitle.isEmpty,
               !isGenericCommandToolName(trimmedTitle),
               !titlesMatchCommand(trimmedTitle, command: extractedCommand) {
                return trimmedTitle
            }
            if let extractedCommand, !extractedCommand.isEmpty {
                return conciseCommandSummary(extractedCommand)
            }
            return trimmedTitle
        }()

        return FormattedCommandToolCall(
            isCommandTool: true,
            title: resolvedTitle,
            kind: resolvedKind,
            input: resolvedInput
        )
    }

    /// Formats a command tool call when `inputText` may be either raw JSON or an already-extracted command string.
    static func format(
        rawTitle: String,
        rawKind: String?,
        inputText: String?
    ) -> FormattedCommandToolCall {
        let trimmedInput = inputText?.trimmingCharacters(in: .whitespacesAndNewlines)
        let decodedJSON: JSONValue? = {
            guard let trimmedInput,
                  trimmedInput.hasPrefix("{"),
                  let data = trimmedInput.data(using: .utf8),
                  let parsed = try? JSONValue.decode(from: data) else {
                return nil
            }
            return parsed
        }()

        if let decodedJSON {
            return format(rawTitle: rawTitle, rawKind: rawKind, rawInput: decodedJSON)
        }

        let rawInputValue: JSONValue? = (trimmedInput?.isEmpty == false) ? .string(trimmedInput!) : nil
        return format(rawTitle: rawTitle, rawKind: rawKind, rawInput: rawInputValue)
    }

    /// Extracts a concise human-readable description/summary from tool input or `_meta`.
    static func extractDescription(from rawInput: JSONValue?, fallbackMeta: JSONValue? = nil) -> String? {
        for source in [rawInput, fallbackMeta] {
            guard let dict = source?.objectValue else { continue }
            for key in descriptionKeys {
                if let text = dict[key]?.stringValue?.trimmingCharacters(in: .whitespacesAndNewlines),
                   !text.isEmpty {
                    return text
                }
            }
        }
        return nil
    }

    /// Extracts the concrete shell command string from structured tool input.
    static func extractCommand(from rawInput: JSONValue?) -> String? {
        guard let rawInput, !rawInput.isNull else { return nil }
        if case .string(let s) = rawInput {
            let trimmed = s.trimmingCharacters(in: .whitespacesAndNewlines)
            return trimmed.isEmpty ? nil : trimmed
        }
        guard case .object(let dict) = rawInput else { return nil }
        for key in commandKeys {
            if let cmd = dict[key]?.stringValue?.trimmingCharacters(in: .whitespacesAndNewlines),
               !cmd.isEmpty {
                if !cmd.contains(" "),
                   let args = dict["args"]?.arrayValue?.compactMap(\.stringValue),
                   !args.isEmpty {
                    return ([cmd] + args.map(quoteShellArgumentIfNeeded)).joined(separator: " ")
                }
                return cmd
            }
            if let arr = dict[key]?.arrayValue?.compactMap(\.stringValue),
               !arr.isEmpty {
                let joined = arr.map(quoteShellArgumentIfNeeded).joined(separator: " ")
                    .trimmingCharacters(in: .whitespacesAndNewlines)
                if !joined.isEmpty {
                    return joined
                }
            }
        }
        if let args = dict["args"]?.arrayValue?.compactMap(\.stringValue), !args.isEmpty {
            let joined = args.map(quoteShellArgumentIfNeeded).joined(separator: " ")
                .trimmingCharacters(in: .whitespacesAndNewlines)
            if !joined.isEmpty {
                return joined
            }
        }
        return nil
    }

    /// Produces a single-line concise fallback title from a raw shell command when no description is available.
    static func conciseCommandSummary(_ command: String, maxLength: Int = 90) -> String {
        let lines = command
            .components(separatedBy: .newlines)
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty }
        guard let firstLine = lines.first else { return "" }
        let collapsed = firstLine.split(whereSeparator: \.isWhitespace).joined(separator: " ")
        let hasMoreLines = lines.count > 1
        if collapsed.count > maxLength {
            let clipped = String(collapsed.prefix(max(1, maxLength - 1))).trimmingCharacters(in: .whitespaces)
            return clipped + "…"
        }
        return hasMoreLines ? collapsed + " …" : collapsed
    }

    /// Prevents a follow-up `tool_call_update` carrying only a raw command or generic tool name from overwriting an existing description title.
    static func shouldPreservePreviousTitle(
        previousTitle: String,
        previousInput: String?,
        incomingTitle: String?
    ) -> Bool {
        let prev = previousTitle.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !prev.isEmpty, !isGenericCommandToolName(prev) else { return false }
        guard let incoming = incomingTitle?.trimmingCharacters(in: .whitespacesAndNewlines),
              !incoming.isEmpty else {
            return true
        }
        if isGenericCommandToolName(incoming) {
            return true
        }
        if let prevInput = previousInput?.trimmingCharacters(in: .whitespacesAndNewlines),
           !prevInput.isEmpty,
           titlesMatchCommand(incoming, command: prevInput),
           !titlesMatchCommand(prev, command: prevInput) {
            return true
        }
        return false
    }

    /// Merges an incremental `tool_call_update` onto an existing tool call while preserving command descriptions and normalizing command kind/input.
    static func mergeToolCallUpdate(
        previousTitle: String,
        previousKind: String?,
        previousInput: String?,
        incomingTitle: String?,
        incomingInput: String?
    ) -> (title: String, kind: String?, input: String?) {
        let keepPrev = shouldPreservePreviousTitle(
            previousTitle: previousTitle,
            previousInput: previousInput,
            incomingTitle: incomingTitle
        )
        let nextTitle = keepPrev ? previousTitle : ((incomingTitle?.isEmpty == false) ? incomingTitle! : previousTitle)
        let nextInput = incomingInput ?? previousInput
        let formatted = format(rawTitle: nextTitle, rawKind: previousKind, inputText: nextInput)
        let resolvedKind: String? = {
            if let previousKind, !previousKind.isEmpty, previousKind.lowercased() != "other" {
                return previousKind
            }
            return formatted.isCommandTool ? formatted.kind : previousKind
        }()
        if formatted.isCommandTool {
            let finalTitle = (!formatted.title.isEmpty && !keepPrev) ? formatted.title : nextTitle
            return (finalTitle, resolvedKind, formatted.input ?? nextInput)
        }
        return (nextTitle, resolvedKind, nextInput)
    }

    // MARK: - Private Helpers

    private static func unwrapJSONInput(_ rawInput: JSONValue?) -> JSONValue? {
        guard case .string(let str) = rawInput else { return rawInput }
        let trimmed = str.trimmingCharacters(in: .whitespacesAndNewlines)
        guard trimmed.hasPrefix("{"),
              let data = trimmed.data(using: .utf8),
              let decoded = try? JSONValue.decode(from: data) else {
            return rawInput
        }
        return decoded
    }

    private static func singleLine(_ text: String) -> String {
        text.components(separatedBy: .newlines)
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty }
            .joined(separator: " ")
    }

    private static func titlesMatchCommand(_ title: String, command: String?) -> Bool {
        guard let command = command?.trimmingCharacters(in: .whitespacesAndNewlines), !command.isEmpty else {
            return false
        }
        let normalizedTitle = normalizeComparisonText(title)
        let normalizedCommand = normalizeComparisonText(command)
        if normalizedTitle == normalizedCommand {
            return true
        }
        for prefix in ["running ", "run "] where normalizedTitle.hasPrefix(prefix) {
            let remainder = String(normalizedTitle.dropFirst(prefix.count))
                .trimmingCharacters(in: CharacterSet(charactersIn: "`\"' "))
            if remainder == normalizedCommand {
                return true
            }
        }
        return false
    }

    private static func normalizeComparisonText(_ text: String) -> String {
        text.split(whereSeparator: \.isWhitespace).joined(separator: " ")
    }

    private static func quoteShellArgumentIfNeeded(_ arg: String) -> String {
        if arg.contains(" ") || arg.contains("\t") || arg.contains("'") {
            return "\"" + arg.replacingOccurrences(of: "\\", with: "\\\\")
                .replacingOccurrences(of: "\"", with: "\\\"") + "\""
        }
        return arg
    }
}
