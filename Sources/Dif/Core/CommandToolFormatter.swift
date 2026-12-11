import Foundation

/// Normalized presentation metadata extracted from a tool call (shell/command or file-read tools).
struct FormattedCommandToolCall: Equatable, Sendable {
    var isCommandTool: Bool
    var isReadFileTool: Bool = false
    var title: String
    var kind: String?
    var input: String?

    var shouldUseFormattedPresentation: Bool { isCommandTool || isReadFileTool }
    var hasCollapsibleOutput: Bool { isCommandTool || isReadFileTool }
}

/// Extracts human-readable descriptions, commands, and file-read line ranges from tool calls across providers.
enum CommandToolFormatter {
    private static let commandKinds: Set<String> = [
        "execute", "bash", "shell", "command", "run", "commandexecution", "command_execution",
    ]

    private static let readKinds: Set<String> = [
        "read", "view",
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

    private static let readToolNames: Set<String> = [
        "read", "read_file", "read file",
        "view", "view_file", "view file",
        "read_text_file", "fs/read_text_file",
    ]

    private static let excludedReadToolNames: Set<String> = [
        "list_dir", "list dir", "listdir", "read_dir",
        "view_file_outline", "view file outline",
        "view_code_item", "view code item",
    ]

    private static let descriptionKeys: [String] = [
        "toolSummary", "description", "summary", "reason", "label", "title",
    ]

    private static let commandKeys: [String] = [
        "CommandLine", "command", "cmd", "commandLine", "script", "Command",
    ]

    private static let pathKeys: [String] = [
        "Path", "path", "file_path", "filePath", "AbsolutePath", "absolutePath",
        "target_file", "targetFile", "uri", "File", "file",
    ]

    private static let startLineKeys: [String] = [
        "StartLine", "startLine", "start_line", "line_start", "from_line", "offset", "start",
    ]

    private static let endLineKeys: [String] = [
        "EndLine", "endLine", "end_line", "line_end", "to_line", "end",
    ]

    private static let limitLineKeys: [String] = [
        "limit", "num_lines", "line_count", "lines",
    ]

    private static let genericNonCommandToolNames: Set<String> = [
        "write", "write_file", "write file", "write_to_file", "write to file",
        "create_file", "create file", "save_file",
        "edit", "edit_file", "edit file", "replace_file_content", "multi_replace_file_content",
        "apply_patch", "patch", "patch_file", "multiedit", "multi_edit",
        "grep", "glob", "find", "ls", "list_dir", "list dir", "listdir",
        "webfetch", "web_fetch", "websearch", "web_search", "fetch", "search",
        "question", "ask_question",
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

    /// Returns `true` when `title` is any bare/generic tool name (`read`, `write`, `edit`, `bash`, etc.) without a target or description.
    static func isGenericToolName(_ title: String) -> Bool {
        if isGenericCommandToolName(title) {
            return true
        }
        var normalized = title.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        if normalized.hasSuffix("?") {
            normalized.removeLast()
            normalized = normalized.trimmingCharacters(in: .whitespacesAndNewlines)
        }
        if readToolNames.contains(normalized) || genericNonCommandToolNames.contains(normalized) {
            return true
        }
        for prefix in ["running ", "run ", "reading ", "read ", "viewing ", "view ", "writing ", "write ", "editing ", "edit "]
        where normalized.hasPrefix(prefix) {
            let remainder = String(normalized.dropFirst(prefix.count)).trimmingCharacters(in: .whitespacesAndNewlines)
            if readToolNames.contains(remainder) || genericNonCommandToolNames.contains(remainder) {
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
        fallbackMeta: JSONValue? = nil,
        fallbackLocationPaths: [String] = []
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
            if let formattedRead = formatReadFileIfApplicable(
                trimmedTitle: trimmedTitle,
                normalizedKind: normalizedKind,
                effectiveInput: effectiveInput,
                rawInput: rawInput,
                fallbackLocationPaths: fallbackLocationPaths
            ) {
                return formattedRead
            }
            let isEdit = SessionFileAttribution.isEditTool(kind: trimmedKind, title: trimmedTitle)
                || SessionFileAttribution.looksLikeEditInput(effectiveInput ?? rawInput)
            let maxInputChars = isEdit ? 65_536 : 4000
            return FormattedCommandToolCall(
                isCommandTool: false,
                isReadFileTool: false,
                title: trimmedTitle,
                kind: trimmedKind?.isEmpty == true ? nil : trimmedKind,
                input: effectiveInput?.compactText(maxChars: maxInputChars)
                    ?? rawInput?.compactText(maxChars: maxInputChars)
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

    private struct StringFormatCacheKey: Hashable {
        let rawTitle: String
        let rawKind: String?
        let inputText: String?
    }

    private static let maxCachedInputUTF8Bytes = 8_192

    private final class StringFormatCache: @unchecked Sendable {
        static let shared = StringFormatCache()
        private let lock = NSLock()
        private var entries: [StringFormatCacheKey: FormattedCommandToolCall] = [:]
        private var order: [StringFormatCacheKey] = []
        private var head = 0
        private let maxEntries = 512

        var count: Int {
            lock.lock()
            defer { lock.unlock() }
            return entries.count
        }

        func clear() {
            lock.lock()
            defer { lock.unlock() }
            entries.removeAll(keepingCapacity: false)
            order.removeAll(keepingCapacity: false)
            head = 0
        }

        func get(_ key: StringFormatCacheKey) -> FormattedCommandToolCall? {
            lock.lock()
            defer { lock.unlock() }
            return entries[key]
        }

        func set(_ value: FormattedCommandToolCall, for key: StringFormatCacheKey) {
            lock.lock()
            defer { lock.unlock() }
            if entries[key] == nil {
                while entries.count >= maxEntries, head < order.count {
                    let oldest = order[head]
                    head += 1
                    entries.removeValue(forKey: oldest)
                }
                if head > 0 && (head >= maxEntries || head * 2 >= order.count) {
                    order.removeFirst(head)
                    head = 0
                }
                order.append(key)
            }
            entries[key] = value
        }
    }

    static var formatCacheCount: Int {
        StringFormatCache.shared.count
    }

    static func clearFormatCacheForTesting() {
        StringFormatCache.shared.clear()
    }

    /// Formats a command tool call when `inputText` may be either raw JSON or an already-extracted command string.
    static func format(
        rawTitle: String,
        rawKind: String?,
        inputText: String?
    ) -> FormattedCommandToolCall {
        let canCacheInput = (inputText?.utf8.count ?? 0) <= maxCachedInputUTF8Bytes
        let cacheKey: StringFormatCacheKey? = canCacheInput
            ? StringFormatCacheKey(rawTitle: rawTitle, rawKind: rawKind, inputText: inputText)
            : nil
        if let cacheKey, let hit = StringFormatCache.shared.get(cacheKey) {
            return hit
        }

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

        let formatted: FormattedCommandToolCall
        if let decodedJSON {
            formatted = format(rawTitle: rawTitle, rawKind: rawKind, rawInput: decodedJSON)
        } else {
            let rawInputValue: JSONValue? = (trimmedInput?.isEmpty == false) ? .string(trimmedInput!) : nil
            formatted = format(rawTitle: rawTitle, rawKind: rawKind, rawInput: rawInputValue)
        }

        if let cacheKey, formatted.shouldUseFormattedPresentation {
            StringFormatCache.shared.set(formatted, for: cacheKey)
        }
        return formatted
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

    /// Normalizes a `.outputAvailable` status to `.outputError` when a command output or structured
    /// ACP payload reports a non-zero exit code or explicit tool error flag.
    static func resolvedToolStatus(
        _ status: ToolCallStatus,
        output: String?,
        rawOutput: JSONValue? = nil,
        isCommandTool: Bool,
        isReadFileTool: Bool = false
    ) -> ToolCallStatus {
        guard status == .outputAvailable, !isReadFileTool else { return status }
        if let rawOutput, jsonValueIndicatesFailure(rawOutput, isCommandTool: isCommandTool) {
            return .outputError
        }
        if let output, outputStringIndicatesFailure(output, isCommandTool: isCommandTool) {
            return .outputError
        }
        return status
    }

    private static let leadingExitCodeRegex = try! NSRegularExpression(
        pattern: #"^\{\s*"(?:exit_code|exitCode)"\s*:\s*(-?\d+)"#
    )

    private static func jsonValueIndicatesFailure(_ value: JSONValue, isCommandTool: Bool) -> Bool {
        switch value {
        case .object(let dict):
            return jsonObjectIndicatesFailure(dict)
        case .array(let items):
            for item in items {
                if case .object(let block) = item {
                    if let text = block["text"]?.stringValue ?? block["content"]?.stringValue,
                       outputStringIndicatesFailure(text, isCommandTool: isCommandTool) {
                        return true
                    }
                    if jsonObjectIndicatesFailure(block) {
                        return true
                    }
                }
            }
            return false
        case .string(let text):
            return outputStringIndicatesFailure(text, isCommandTool: isCommandTool)
        default:
            return false
        }
    }

    private static func jsonObjectIndicatesFailure(_ dict: [String: JSONValue]) -> Bool {
        if dict["is_error"]?.boolValue == true || dict["isError"]?.boolValue == true {
            return true
        }
        if let code = dict["exit_code"]?.intValue ?? dict["exitCode"]?.intValue {
            return code != 0
        }
        return false
    }

    private static func outputStringIndicatesFailure(_ output: String, isCommandTool: Bool) -> Bool {
        let trimmed = output.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return false }

        if isCommandTool, trimmed.hasPrefix("Command exited with code ") {
            let suffix = trimmed.dropFirst("Command exited with code ".count)
            let digits = suffix.prefix(while: { $0 == "-" || $0.isNumber })
            if let code = Int(digits) {
                return code != 0
            }
        }

        let mightCarryStructuredStatus = trimmed.contains("exit_code")
            || trimmed.contains("exitCode")
            || trimmed.contains("is_error")
            || trimmed.contains("isError")
        guard mightCarryStructuredStatus else { return false }

        if trimmed.hasPrefix("{"),
           let data = trimmed.data(using: .utf8),
           let decoded = try? JSONValue.decode(from: data),
           case .object(let dict) = decoded {
            if dict["is_error"]?.boolValue == true || dict["isError"]?.boolValue == true {
                return true
            }
            if let code = dict["exit_code"]?.intValue ?? dict["exitCode"]?.intValue {
                let looksLikeCommandResult = isCommandTool
                    || dict["output"] != nil
                    || dict["stdout"] != nil
                    || dict["stderr"] != nil
                if looksLikeCommandResult {
                    return code != 0
                }
            }
            return false
        }

        // Handle truncated command JSON payloads (e.g. `{"exit_code":2,"output":"...…`) where
        // full JSON decoding fails because `compactText` clipped the end of `output`.
        if isCommandTool, trimmed.hasPrefix("{") {
            let range = NSRange(trimmed.startIndex..., in: trimmed)
            if let match = leadingExitCodeRegex.firstMatch(in: trimmed, range: range),
               match.numberOfRanges >= 2,
               let codeRange = Range(match.range(at: 1), in: trimmed),
               let code = Int(trimmed[codeRange]) {
                return code != 0
            }
        }
        return false
    }

    // MARK: - Command Output Formatting

    private static let commandOutputWrapperKeys: [String] = [
        "output", "aggregatedOutput", "aggregated_output", "stdout", "stderr",
    ]

    private static let truncationSuffixRegex = try! NSRegularExpression(
        pattern: #"\n?…\s*\[truncated\s+\d+\s+chars\]\s*$"#
    )

    /// Formats raw tool output for display, unwrapping structured command JSON envelopes (`exit_code` / `output` /
    /// `stdout` / `stderr`) and normalizing CRLF/CR line endings while leaving file-read contents untouched.
    static func formatToolOutput(
        _ rawOutput: String?,
        isCommandTool: Bool,
        isReadFileTool: Bool = false
    ) -> String? {
        guard let rawOutput else { return nil }
        let trimmed = rawOutput.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }
        guard !isReadFileTool else { return rawOutput }

        if trimmed.hasPrefix("{"),
           let data = trimmed.data(using: .utf8),
           let decoded = try? JSONValue.decode(from: data),
           case .object(let dict) = decoded {
            switch formatStructuredCommandOutputObject(dict, isCommandTool: isCommandTool) {
            case .handled(let formatted):
                return formatted
            case .notHandled:
                if isCommandTool,
                   !trimmed.contains("\n"),
                   let pretty = prettyPrintedJSONString(from: dict.mapValues(\.foundationValue)) {
                    return pretty
                }
                return normalizeOutputLineEndings(rawOutput)
            }
        }

        if trimmed.hasPrefix("{") {
            switch extractTruncatedCommandOutput(from: trimmed, isCommandTool: isCommandTool) {
            case .handled(let unwrapped):
                return unwrapped
            case .notHandled:
                break
            }
        }

        if isCommandTool,
           trimmed.hasPrefix("["),
           let data = trimmed.data(using: .utf8),
           let decoded = try? JSONValue.decode(from: data) {
            if let extracted = extractTextFromJSONValue(decoded) {
                let normalized = stripCommandOutputMetadataPrefix(normalizeOutputLineEndings(extracted))
                return normalized.isEmpty ? nil : normalized
            }
            if !trimmed.contains("\n"),
               case .array(let arr) = decoded,
               let pretty = prettyPrintedJSONString(from: arr.map(\.foundationValue)) {
                return pretty
            }
        }

        if isCommandTool,
           trimmed.hasPrefix("\""),
           trimmed.hasSuffix("\""),
           let data = trimmed.data(using: .utf8),
           let unwrappedString = try? JSONDecoder().decode(String.self, from: data) {
            let innerTrimmed = unwrappedString.trimmingCharacters(in: .whitespacesAndNewlines)
            if !innerTrimmed.isEmpty {
                return formatToolOutput(unwrappedString, isCommandTool: true, isReadFileTool: false)
            }
        }

        if isCommandTool {
            let cleaned = stripCommandOutputMetadataPrefix(normalizeOutputLineEndings(rawOutput))
            return cleaned.isEmpty ? nil : cleaned
        }
        return rawOutput
    }

    /// Extracts a non-zero command exit code from `rawOutput` for badge display beside the error icon.
    /// Returns `nil` for exit code `0`, non-command tools, or outputs without an explicit exit code.
    static func extractNonZeroExitCode(from rawOutput: String?, isCommandTool: Bool) -> Int? {
        guard isCommandTool, let rawOutput else { return nil }
        let trimmed = rawOutput.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }

        if trimmed.hasPrefix("{"),
           let data = trimmed.data(using: .utf8),
           let decoded = try? JSONValue.decode(from: data),
           case .object(let dict) = decoded {
            if let code = dict["exit_code"]?.intValue ?? dict["exitCode"]?.intValue {
                return code != 0 ? code : nil
            }
            if let inner = extractTextFromJSONValue(
                dict["output"] ?? dict["aggregatedOutput"] ?? dict["aggregated_output"]
            ) {
                return extractExitCodeFromHeaderLines(inner).flatMap { $0 != 0 ? $0 : nil }
            }
            return nil
        }

        if trimmed.hasPrefix("{") {
            let range = NSRange(trimmed.startIndex..., in: trimmed)
            if let match = leadingExitCodeRegex.firstMatch(in: trimmed, range: range),
               match.numberOfRanges >= 2,
               let codeRange = Range(match.range(at: 1), in: trimmed),
               let code = Int(trimmed[codeRange]) {
                return code != 0 ? code : nil
            }
        }

        return extractExitCodeFromHeaderLines(trimmed).flatMap { $0 != 0 ? $0 : nil }
    }

    private static func extractExitCodeFromHeaderLines(_ text: String) -> Int? {
        let normalized = normalizeOutputLineEndings(text)
        let lines = normalized.split(separator: "\n", omittingEmptySubsequences: false).prefix(4)
        for rawLine in lines {
            let line = rawLine.trimmingCharacters(in: .whitespaces)
            if line.hasPrefix("Command exited with code ") {
                let suffix = line.dropFirst("Command exited with code ".count)
                let digits = suffix.prefix(while: { $0 == "-" || $0.isNumber })
                if let code = Int(digits) {
                    return code
                }
            }
        }
        return nil
    }

    private enum StructuredOutputResult {
        case handled(String?)
        case notHandled
    }

    private static func formatStructuredCommandOutputObject(
        _ dict: [String: JSONValue],
        isCommandTool: Bool
    ) -> StructuredOutputResult {
        let exitCode = dict["exit_code"]?.intValue ?? dict["exitCode"]?.intValue
        let outputText = extractTextFromJSONValue(
            dict["output"] ?? dict["aggregatedOutput"] ?? dict["aggregated_output"]
        )
        let stdoutText = extractTextFromJSONValue(dict["stdout"])
        let stderrText = extractTextFromJSONValue(dict["stderr"])
        let contentText = extractTextFromJSONValue(
            dict["content"] ?? dict["text"] ?? dict["result"] ?? dict["message"]
        )
        let errorText = extractTextFromJSONValue(dict["error"])
            ?? dict["error"]?["message"]?.stringValue

        let hasExplicitCommandEnvelope = exitCode != nil
            || dict["output"] != nil
            || dict["aggregatedOutput"] != nil
            || dict["aggregated_output"] != nil
            || dict["stdout"] != nil
            || dict["stderr"] != nil

        guard hasExplicitCommandEnvelope || (isCommandTool && (contentText != nil || errorText != nil)) else {
            return .notHandled
        }

        var body: String?
        if let outputText {
            let norm = stripCommandOutputMetadataPrefix(normalizeOutputLineEndings(outputText))
            if !norm.isEmpty || (stdoutText == nil && stderrText == nil) {
                body = norm
            }
        }
        if body == nil || (body?.isEmpty == true && (stdoutText != nil || stderrText != nil)) {
            let normOut = stdoutText.map { stripCommandOutputMetadataPrefix(normalizeOutputLineEndings($0)) } ?? ""
            let normErr = stderrText.map { stripCommandOutputMetadataPrefix(normalizeOutputLineEndings($0)) } ?? ""
            switch (!normOut.isEmpty, !normErr.isEmpty) {
            case (true, true):
                body = "\(normOut)\n\n[stderr]\n\(normErr)"
            case (true, false):
                body = normOut
            case (false, true):
                body = normErr
            case (false, false):
                break
            }
        }
        if (body == nil || body?.isEmpty == true), let errorText {
            let norm = stripCommandOutputMetadataPrefix(normalizeOutputLineEndings(errorText))
            if !norm.isEmpty { body = norm }
        }
        if (body == nil || body?.isEmpty == true), let contentText {
            let norm = stripCommandOutputMetadataPrefix(normalizeOutputLineEndings(contentText))
            if !norm.isEmpty { body = norm }
        }

        let resolvedBody = body ?? ""
        return .handled(resolvedBody.isEmpty ? nil : resolvedBody)
    }

    private static func extractTruncatedCommandOutput(
        from trimmedJSON: String,
        isCommandTool: Bool
    ) -> StructuredOutputResult {
        let range = NSRange(trimmedJSON.startIndex..., in: trimmedJSON)
        let trailingTruncation: String?
        let jsonBody: String
        if let match = truncationSuffixRegex.firstMatch(in: trimmedJSON, range: range),
           let swiftRange = Range(match.range, in: trimmedJSON) {
            trailingTruncation = String(trimmedJSON[swiftRange]).trimmingCharacters(in: .newlines)
            jsonBody = String(trimmedJSON[..<swiftRange.lowerBound])
        } else {
            trailingTruncation = nil
            jsonBody = trimmedJSON
        }

        let exitCode: Int? = {
            let bodyRange = NSRange(jsonBody.startIndex..., in: jsonBody)
            guard let match = leadingExitCodeRegex.firstMatch(in: jsonBody, range: bodyRange),
                  match.numberOfRanges >= 2,
                  let codeRange = Range(match.range(at: 1), in: jsonBody) else {
                return nil
            }
            return Int(jsonBody[codeRange])
        }()

        let canUnwrap = isCommandTool || exitCode != nil
        guard canUnwrap else { return .notHandled }

        let searchKeys = commandOutputWrapperKeys + (isCommandTool ? ["content", "text", "error"] : [])
        var extracted: String?
        for key in searchKeys {
            if let value = scanJSONStringField(named: key, in: jsonBody) {
                extracted = value
                break
            }
        }
        guard var body = extracted else { return .notHandled }
        body = stripCommandOutputMetadataPrefix(normalizeOutputLineEndings(body))
        if let trailingTruncation, !trailingTruncation.isEmpty, !body.contains("[truncated") {
            body = body.isEmpty ? trailingTruncation : "\(body)\n\(trailingTruncation)"
        }
        return .handled(body.isEmpty ? nil : body)
    }

    private static func scanJSONStringField(named key: String, in json: String) -> String? {
        let escapedKey = NSRegularExpression.escapedPattern(for: key)
        guard let regex = try? NSRegularExpression(pattern: #""\#(escapedKey)"\s*:\s*""#),
              let match = regex.firstMatch(in: json, range: NSRange(json.startIndex..., in: json)),
              let matchRange = Range(match.range, in: json) else {
            return nil
        }

        var result = ""
        var idx = matchRange.upperBound
        while idx < json.endIndex {
            let ch = json[idx]
            if ch == "\"" {
                break
            }
            if ch == "\\" {
                let nextIdx = json.index(after: idx)
                guard nextIdx < json.endIndex else { break }
                let esc = json[nextIdx]
                switch esc {
                case "\"": result.append("\"")
                case "\\": result.append("\\")
                case "/": result.append("/")
                case "b": result.append("\u{0008}")
                case "f": result.append("\u{000C}")
                case "n": result.append("\n")
                case "r": result.append("\r")
                case "t": result.append("\t")
                case "u":
                    let hexStart = json.index(after: nextIdx)
                    if let hexEnd = json.index(hexStart, offsetBy: 4, limitedBy: json.endIndex),
                       let codeUnit = UInt32(json[hexStart..<hexEnd], radix: 16),
                       let scalar = UnicodeScalar(codeUnit) {
                        result.unicodeScalars.append(scalar)
                        idx = hexEnd
                        continue
                    }
                    result.append("\\u")
                default:
                    result.append(esc)
                }
                idx = json.index(after: nextIdx)
                continue
            }
            result.append(ch)
            idx = json.index(after: idx)
        }
        return result
    }

    private static func extractTextFromJSONValue(_ value: JSONValue?) -> String? {
        guard let value, !value.isNull else { return nil }
        switch value {
        case .string(let s):
            return s
        case .array(let items):
            let parts = items.compactMap { item -> String? in
                switch item {
                case .string(let s):
                    return s.isEmpty ? nil : s
                case .object(let dict):
                    if let text = dict["text"]?.stringValue, !text.isEmpty { return text }
                    if let content = dict["content"]?.stringValue, !content.isEmpty { return content }
                    return nil
                default:
                    return nil
                }
            }
            return parts.isEmpty ? nil : parts.joined(separator: "\n")
        default:
            return nil
        }
    }

    private static func normalizeOutputLineEndings(_ text: String) -> String {
        text.replacingOccurrences(of: "\r\n", with: "\n")
            .replacingOccurrences(of: "\r", with: "\n")
            .trimmingCharacters(in: .newlines)
    }

    private static let metadataExitLineRegex = try! NSRegularExpression(
        pattern: #"^Command exited with code (-?\d+)\.?$"#
    )

    private static func stripCommandOutputMetadataPrefix(_ text: String) -> String {
        let lines = text.components(separatedBy: "\n")
        guard !lines.isEmpty else { return text }

        func isExitLine(_ line: String) -> Bool {
            let trimmed = line.trimmingCharacters(in: .whitespaces)
            let range = NSRange(trimmed.startIndex..., in: trimmed)
            return metadataExitLineRegex.firstMatch(in: trimmed, range: range) != nil
        }

        func isCommandOutputHeader(_ line: String) -> Bool {
            line.trimmingCharacters(in: .whitespaces) == "Command output:"
        }

        var idx = 0
        var stripped = false
        let firstTrimmed = lines[0].trimmingCharacters(in: .whitespaces)
        if firstTrimmed.hasPrefix("Duration:"),
           lines.count > 1,
           (isExitLine(lines[1]) || isCommandOutputHeader(lines[1])) {
            idx = 1
            stripped = true
        }

        while stripped && idx < lines.count && lines[idx].trimmingCharacters(in: .whitespaces).isEmpty {
            idx += 1
        }
        if idx < lines.count && isExitLine(lines[idx]) {
            idx += 1
            stripped = true
            while idx < lines.count && lines[idx].trimmingCharacters(in: .whitespaces).isEmpty {
                idx += 1
            }
        }
        if idx < lines.count && isCommandOutputHeader(lines[idx]) {
            idx += 1
            stripped = true
            while idx < lines.count && lines[idx].trimmingCharacters(in: .whitespaces).isEmpty {
                idx += 1
            }
        }

        guard stripped else { return text }
        guard idx < lines.count else { return "" }
        return lines[idx...].joined(separator: "\n").trimmingCharacters(in: .newlines)
    }

    private static func prettyPrintedJSONString(from object: Any) -> String? {
        guard JSONSerialization.isValidJSONObject(object),
              let data = try? JSONSerialization.data(
                  withJSONObject: object,
                  options: [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]
              ) else {
            return nil
        }
        return String(data: data, encoding: .utf8)
    }

    /// Prevents a follow-up `tool_call_update` carrying only a raw command or generic tool name from overwriting an existing description or formatted file title.
    static func shouldPreservePreviousTitle(
        previousTitle: String,
        previousInput: String?,
        incomingTitle: String?
    ) -> Bool {
        let prev = previousTitle.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !prev.isEmpty, !isGenericToolName(prev) else { return false }
        guard let incoming = incomingTitle?.trimmingCharacters(in: .whitespacesAndNewlines),
              !incoming.isEmpty else {
            return true
        }
        if isGenericToolName(incoming) {
            return true
        }
        if prev.hasPrefix(incoming + ":"), prev.count > incoming.count + 1 {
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

    /// Merges an incremental `tool_call_update` onto an existing tool call while preserving command descriptions, file-read summaries, and normalized kind/input.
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
        let nextInput: String? = {
            let trimmedIncoming = incomingInput?.trimmingCharacters(in: .whitespacesAndNewlines)
            guard let trimmedIncoming, !trimmedIncoming.isEmpty, trimmedIncoming != "{}", trimmedIncoming != "[]" else {
                return previousInput
            }
            // Preserve previously attached location paths if the incremental update drops them.
            if let previousInput, !previousInput.isEmpty {
                let normalizedIncoming = trimmedIncoming.replacingOccurrences(of: "\\/", with: "/")
                let preservedLocations = extractPreservedLocations(from: previousInput)
                    .filter { !normalizedIncoming.contains($0) }
                if !preservedLocations.isEmpty {
                    if let mergedJSON = mergeLocationsIntoJSONObject(trimmedIncoming, locations: preservedLocations) {
                        return mergedJSON
                    }
                    return "\(incomingInput!)\n\(preservedLocations.joined(separator: "\n"))"
                }
            }
            return incomingInput
        }()
        let formatted = format(rawTitle: nextTitle, rawKind: previousKind, inputText: nextInput)
        let resolvedKind: String? = {
            if let previousKind, !previousKind.isEmpty, previousKind.lowercased() != "other" {
                return previousKind
            }
            return formatted.shouldUseFormattedPresentation ? formatted.kind : previousKind
        }()
        if formatted.isCommandTool {
            let finalTitle = (!formatted.title.isEmpty && !keepPrev) ? formatted.title : nextTitle
            return (finalTitle, resolvedKind, formatted.input ?? nextInput)
        }
        if formatted.isReadFileTool {
            let prevFormatted = format(rawTitle: previousTitle, rawKind: previousKind, inputText: previousInput)
            if prevFormatted.isReadFileTool {
                if prevFormatted.title.contains(":"), !formatted.title.contains(":") {
                    return (prevFormatted.title, resolvedKind ?? "read", nil)
                }
                if !isGenericToolName(prevFormatted.title), isGenericToolName(formatted.title) {
                    return (prevFormatted.title, resolvedKind ?? "read", nil)
                }
            }
            let finalTitle = formatted.title.isEmpty ? nextTitle : formatted.title
            return (finalTitle, resolvedKind ?? "read", nil)
        }
        return (nextTitle, resolvedKind, nextInput)
    }

    /// Formats provider tool calls (`read`, `write`, `edit`, `bash`/`shell`, `grep`, `glob`, `webfetch`, `websearch`)
    /// with concise filenames, line ranges/counts, and normalized kinds for Pi and OpenCode drivers.
    static func formatProviderToolCall(
        rawTitle: String,
        rawKind: String?,
        rawInput: JSONValue?,
        rawOutputText: String? = nil,
        rawResultDetails: JSONValue? = nil,
        isError: Bool = false
    ) -> FormattedCommandToolCall {
        let baseFormatted = format(rawTitle: rawTitle, rawKind: rawKind, rawInput: rawInput)
        let effectiveInput = unwrapJSONInput(rawInput)
        let dict = effectiveInput?.objectValue
        let trimmedTitle = rawTitle.trimmingCharacters(in: .whitespacesAndNewlines)
        let lowerTitle = trimmedTitle.lowercased()
        let lowerKind = (baseFormatted.kind ?? rawKind ?? "").trimmingCharacters(in: .whitespacesAndNewlines).lowercased()

        if baseFormatted.isCommandTool {
            return baseFormatted
        }

        if baseFormatted.isReadFileTool || lowerTitle == "read" || lowerKind == "read" {
            var title = baseFormatted.title.isEmpty ? trimmedTitle : baseFormatted.title
            if !isError,
               !title.contains(":"),
               !isGenericToolName(title),
               let rawOutputText,
               let lineSuffix = extractReadLineRangeSuffixFromOutput(rawOutputText, hasExplicitRangeInInput: extractReadLineRange(from: dict) != nil) {
                title = "\(title):\(lineSuffix)"
            }
            return FormattedCommandToolCall(
                isCommandTool: false,
                isReadFileTool: true,
                title: title,
                kind: "read",
                input: nil
            )
        }

        let isWriteTool = lowerKind == "write"
            || ["write", "write_file", "write file", "write_to_file", "write to file", "create_file", "save_file"].contains(lowerTitle)
        let isEditTool = lowerKind == "edit" || lowerKind == "patch"
            || [
                "edit", "edit_file", "edit file", "replace_file_content", "multi_replace_file_content",
                "apply_patch", "patch", "patch_file", "multiedit", "multi_edit",
            ].contains(lowerTitle)
        let maxInputChars = (isWriteTool || isEditTool || SessionFileAttribution.looksLikeEditInput(effectiveInput ?? rawInput))
            ? 65_536
            : 4000
        let compactInput = effectiveInput?.compactText(maxChars: maxInputChars)
            ?? rawInput?.compactText(maxChars: maxInputChars)

        if isWriteTool {
            let fileName = extractFilePath(from: dict).map(readDisplayName)
            let content = dict?["content"]?.stringValue
                ?? dict?["text"]?.stringValue
                ?? dict?["newString"]?.stringValue
                ?? dict?["newText"]?.stringValue
            let lineCount = content.map(countTextLines) ?? 0
            let title: String = {
                guard let fileName, !fileName.isEmpty else {
                    return trimmedTitle.isEmpty ? "write" : trimmedTitle
                }
                return lineCount > 0 ? "\(fileName):1-\(lineCount)" : fileName
            }()
            return FormattedCommandToolCall(
                isCommandTool: false,
                isReadFileTool: false,
                title: title,
                kind: "write",
                input: compactInput
            )
        }

        if isEditTool {
            let path = extractFilePath(from: dict) ?? extractPatchFilePath(from: effectiveInput)
            let fileName = path.map(readDisplayName)
            let lineSuffix = extractEditLineSuffix(
                dict: dict,
                rawResultDetails: rawResultDetails,
                rawOutputText: rawOutputText
            )
            let title: String = {
                guard let fileName, !fileName.isEmpty else {
                    return trimmedTitle.isEmpty ? "edit" : trimmedTitle
                }
                if let lineSuffix, !lineSuffix.isEmpty {
                    return "\(fileName):\(lineSuffix)"
                }
                return fileName
            }()
            return FormattedCommandToolCall(
                isCommandTool: false,
                isReadFileTool: false,
                title: title,
                kind: "edit",
                input: compactInput
            )
        }

        if ["grep", "glob", "find", "search"].contains(lowerTitle) || ["grep", "glob", "find", "search"].contains(lowerKind) {
            let pattern = dict?["pattern"]?.stringValue?.trimmingCharacters(in: .whitespacesAndNewlines)
                ?? dict?["query"]?.stringValue?.trimmingCharacters(in: .whitespacesAndNewlines)
            let resolvedTitle: String = {
                if let pattern, !pattern.isEmpty {
                    if let path = extractFilePath(from: dict), !path.isEmpty {
                        let shortPath = readDisplayName(for: path)
                        if !shortPath.isEmpty {
                            return "\(pattern) (\(shortPath))"
                        }
                    }
                    return pattern
                }
                if let path = extractFilePath(from: dict), !path.isEmpty {
                    return readDisplayName(for: path)
                }
                return trimmedTitle
            }()
            return FormattedCommandToolCall(
                isCommandTool: false,
                isReadFileTool: false,
                title: resolvedTitle,
                kind: "search",
                input: compactInput
            )
        }

        if ["webfetch", "web_fetch", "fetch"].contains(lowerTitle) || lowerKind == "fetch" {
            let url = dict?["url"]?.stringValue?.trimmingCharacters(in: .whitespacesAndNewlines)
            return FormattedCommandToolCall(
                isCommandTool: false,
                isReadFileTool: false,
                title: (url?.isEmpty == false) ? url! : trimmedTitle,
                kind: "fetch",
                input: compactInput
            )
        }

        if ["websearch", "web_search"].contains(lowerTitle) {
            let query = dict?["query"]?.stringValue?.trimmingCharacters(in: .whitespacesAndNewlines)
            return FormattedCommandToolCall(
                isCommandTool: false,
                isReadFileTool: false,
                title: (query?.isEmpty == false) ? query! : trimmedTitle,
                kind: "search",
                input: compactInput
            )
        }

        if ["ls", "list_dir", "listdir"].contains(lowerTitle) {
            let path = extractFilePath(from: dict).map(readDisplayName)
            return FormattedCommandToolCall(
                isCommandTool: false,
                isReadFileTool: false,
                title: (path?.isEmpty == false) ? path! : trimmedTitle,
                kind: "read",
                input: compactInput
            )
        }

        return baseFormatted
    }

    private static func countTextLines(_ text: String) -> Int {
        guard !text.isEmpty else { return 0 }
        let normalized = text.replacingOccurrences(of: "\r\n", with: "\n").replacingOccurrences(of: "\r", with: "\n")
        var lines = normalized.split(separator: "\n", omittingEmptySubsequences: false).count
        if normalized.hasSuffix("\n"), lines > 1 {
            lines -= 1
        }
        return max(1, lines)
    }

    private static func extractReadLineRangeSuffixFromOutput(
        _ output: String,
        hasExplicitRangeInInput: Bool
    ) -> String? {
        guard !hasExplicitRangeInInput else { return nil }
        let trimmed = output.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }
        if trimmed.hasPrefix("Read image file [") || trimmed.hasPrefix("Read directory ") {
            return nil
        }
        if let firstLine = trimmed.split(separator: "\n", maxSplits: 1).first.map(String.init),
           firstLine.hasPrefix("Read file "),
           let match = firstLine.range(of: #", lines (\d+)-(\d+)$"#, options: .regularExpression) {
            let nums = String(firstLine[match]).components(separatedBy: CharacterSet.decimalDigits.inverted).compactMap { Int($0) }
            if nums.count >= 2 {
                return "\(nums[0])-\(nums[1])"
            }
        }
        if let match = trimmed.range(of: #"\[Showing lines (\d+)-(\d+) of \d+"#, options: .regularExpression) {
            let nums = String(trimmed[match]).components(separatedBy: CharacterSet.decimalDigits.inverted).compactMap { Int($0) }
            if nums.count >= 2 {
                return "\(nums[0])-\(nums[1])"
            }
        }
        let lineCount = countTextLines(trimmed)
        return lineCount > 0 ? "1-\(lineCount)" : nil
    }

    private static func extractPatchFilePath(from effectiveInput: JSONValue?) -> String? {
        let patchText: String? = {
            if let s = effectiveInput?.stringValue { return s }
            if let dict = effectiveInput?.objectValue {
                return dict["patchText"]?.stringValue ?? dict["patch"]?.stringValue ?? dict["diff"]?.stringValue
            }
            return nil
        }()
        guard let patchText, !patchText.isEmpty else { return nil }
        for line in patchText.components(separatedBy: .newlines) {
            let trimmed = line.trimmingCharacters(in: .whitespaces)
            for prefix in ["*** Update File:", "*** Add File:", "*** Delete File:"] where trimmed.hasPrefix(prefix) {
                let candidate = String(trimmed.dropFirst(prefix.count)).trimmingCharacters(in: .whitespaces)
                if !candidate.isEmpty { return candidate }
            }
        }
        return nil
    }

    private static func extractEditLineSuffix(
        dict: [String: JSONValue]?,
        rawResultDetails: JSONValue?,
        rawOutputText: String?
    ) -> String? {
        if let bounds = extractReadLineRange(from: dict) {
            if let start = bounds.start, let end = bounds.end { return "\(start)-\(end)" }
            if let start = bounds.start { return "\(start)" }
            if let end = bounds.end { return "1-\(end)" }
        }
        if let firstChanged = intValue(rawResultDetails?["firstChangedLine"]), firstChanged > 0 {
            if let diffText = rawResultDetails?["diff"]?.stringValue,
               let range = extractDiffLineSpan(from: diffText) {
                return range.start == range.end ? "\(range.start)" : "\(range.start)-\(range.end)"
            }
            return "\(firstChanged)"
        }
        if let diffText = rawResultDetails?["diff"]?.stringValue ?? rawOutputText,
           let range = extractDiffLineSpan(from: diffText) {
            return range.start == range.end ? "\(range.start)" : "\(range.start)-\(range.end)"
        }
        return nil
    }

    private static func extractDiffLineSpan(from text: String) -> (start: Int, end: Int)? {
        var minLine: Int?
        var maxLine: Int?
        for rawLine in text.components(separatedBy: .newlines) {
            let trimmed = rawLine.trimmingCharacters(in: .whitespaces)
            if trimmed.hasPrefix("@@"),
               let plusRange = trimmed.range(of: #"\+(\d+)(?:,(\d+))?"#, options: .regularExpression) {
                let nums = String(trimmed[plusRange]).components(separatedBy: CharacterSet.decimalDigits.inverted).compactMap { Int($0) }
                if let start = nums.first, start > 0 {
                    let count = nums.count > 1 ? max(1, nums[1]) : 1
                    let end = start + count - 1
                    minLine = minLine.map { min($0, start) } ?? start
                    maxLine = maxLine.map { max($0, end) } ?? end
                }
            } else if trimmed.hasPrefix("+") || trimmed.hasPrefix("-"),
                      !trimmed.hasPrefix("+++"),
                      !trimmed.hasPrefix("---") {
                let rest = trimmed.dropFirst().trimmingCharacters(in: .whitespaces)
                let digits = rest.prefix(while: \.isNumber)
                if let lineNum = Int(digits), lineNum > 0 {
                    minLine = minLine.map { min($0, lineNum) } ?? lineNum
                    maxLine = maxLine.map { max($0, lineNum) } ?? lineNum
                }
            }
        }
        guard let minLine, let maxLine else { return nil }
        return (minLine, maxLine)
    }

    // MARK: - File Read Formatting

    private static func formatReadFileIfApplicable(
        trimmedTitle: String,
        normalizedKind: String,
        effectiveInput: JSONValue?,
        rawInput: JSONValue?,
        fallbackLocationPaths: [String]
    ) -> FormattedCommandToolCall? {
        let lowerTitle = trimmedTitle.lowercased()
        if excludedReadToolNames.contains(lowerTitle) {
            return nil
        }
        for excluded in excludedReadToolNames where lowerTitle.contains(excluded) {
            return nil
        }
        if !nonCommandKinds.contains(normalizedKind),
           !normalizedKind.isEmpty,
           normalizedKind != "other",
           !readKinds.contains(normalizedKind) {
            return nil
        }
        if nonCommandKinds.contains(normalizedKind), !readKinds.contains(normalizedKind) {
            return nil
        }

        let isExplicitReadName: Bool = {
            if readToolNames.contains(lowerTitle) { return true }
            for prefix in ["running ", "run ", "reading ", "read ", "viewing ", "view "] where lowerTitle.hasPrefix(prefix) {
                let remainder = String(lowerTitle.dropFirst(prefix.count)).trimmingCharacters(in: .whitespacesAndNewlines)
                if readToolNames.contains(remainder) { return true }
            }
            if lowerTitle.hasPrefix("read ") || lowerTitle.hasPrefix("reading ")
                || lowerTitle.hasPrefix("view ") || lowerTitle.hasPrefix("viewing ") {
                return true
            }
            return false
        }()

        let dict = effectiveInput?.objectValue
        let dictPath = extractFilePath(from: dict)
        let titlePath = extractReadPathFromTitle(trimmedTitle)
        let locationPath = fallbackLocationPaths
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .first { !$0.isEmpty }
        let extractedPath: String? = {
            if let dictPath {
                return dictPath
            }
            if let titlePath {
                if titlePath.contains("/") || locationPath == nil {
                    return titlePath
                }
                return locationPath
            }
            return locationPath
        }()
        let lineBounds = extractReadLineRange(from: dict) ?? extractLineRangeFromText(trimmedTitle)
        let hasFileLikeReadArgs = extractedPath != nil || lineBounds.start != nil || lineBounds.end != nil

        guard readKinds.contains(normalizedKind) || isExplicitReadName else {
            return nil
        }
        guard hasFileLikeReadArgs || isExplicitReadName else {
            return nil
        }

        let fileName = extractedPath.map(readDisplayName) ?? nonGenericTitleTail(trimmedTitle)
        let formattedSummary: String = {
            let base = fileName.isEmpty ? trimmedTitle : fileName
            if let start = lineBounds.start, let end = lineBounds.end {
                return "\(base):\(start)-\(end)"
            }
            if let start = lineBounds.start {
                return "\(base):\(start)+"
            }
            if let end = lineBounds.end {
                return "\(base):1-\(end)"
            }
            return base
        }()

        return FormattedCommandToolCall(
            isCommandTool: false,
            isReadFileTool: true,
            title: formattedSummary,
            kind: "read",
            input: nil
        )
    }

    private static func extractFilePath(from dict: [String: JSONValue]?) -> String? {
        guard let dict else { return nil }
        for key in pathKeys {
            if let raw = dict[key]?.stringValue?.trimmingCharacters(in: .whitespacesAndNewlines),
               !raw.isEmpty {
                if raw.hasPrefix("file://"), let url = URL(string: raw), url.isFileURL {
                    return url.path
                }
                return raw
            }
        }
        return nil
    }

    private static func extractReadPathFromTitle(_ title: String) -> String? {
        let lower = title.lowercased()
        var rest = title
        for prefix in ["reading ", "read ", "viewing ", "view "] where lower.hasPrefix(prefix) {
            rest = String(title.dropFirst(prefix.count)).trimmingCharacters(in: .whitespacesAndNewlines)
            break
        }
        guard !rest.isEmpty else { return nil }
        let lowerRest = rest.lowercased()
        if readToolNames.contains(lowerRest) || excludedReadToolNames.contains(lowerRest) {
            return nil
        }
        // Strip trailing line range suffixes like `:10-20` or ` (L10-L20)` if present.
        if let parenIdx = rest.lastIndex(of: "("),
           rest.hasSuffix(")"),
           rest[parenIdx...].contains(where: \.isNumber) {
            rest = String(rest[..<parenIdx]).trimmingCharacters(in: .whitespacesAndNewlines)
        }
        if let colonRange = rest.range(of: #":[0-9]+(?:-[0-9]+|\+)?$"#, options: .regularExpression) {
            rest = String(rest[..<colonRange.lowerBound]).trimmingCharacters(in: .whitespacesAndNewlines)
        }
        return rest.isEmpty ? nil : rest
    }

    private static func extractReadLineRange(from dict: [String: JSONValue]?) -> (start: Int?, end: Int?)? {
        guard let dict else { return nil }
        var startLine: Int?
        for key in startLineKeys {
            if let val = intValue(dict[key]), val > 0 {
                startLine = val
                break
            }
        }
        var endLine: Int?
        for key in endLineKeys {
            if let val = intValue(dict[key]), val > 0 {
                endLine = val
                break
            }
        }
        if endLine == nil, let startLine {
            for key in limitLineKeys {
                if let limit = intValue(dict[key]), limit > 0 {
                    endLine = startLine + limit - 1
                    break
                }
            }
        }
        guard startLine != nil || endLine != nil else { return nil }
        return (startLine, endLine)
    }

    private static func extractLineRangeFromText(_ text: String) -> (start: Int?, end: Int?) {
        if let match = text.range(of: #"(?:L|:)([0-9]+)\s*[-–]\s*L?([0-9]+)"#, options: .regularExpression) {
            let sub = String(text[match])
            let nums = sub.components(separatedBy: CharacterSet.decimalDigits.inverted).compactMap { Int($0) }
            if nums.count >= 2 {
                return (nums[0], nums[1])
            }
        }
        return (nil, nil)
    }

    private static func intValue(_ value: JSONValue?) -> Int? {
        guard let value else { return nil }
        switch value {
        case .int(let i):
            return i
        case .double(let d):
            return Int(d)
        case .string(let s):
            return Int(s.trimmingCharacters(in: .whitespacesAndNewlines))
        default:
            return nil
        }
    }

    private static func readDisplayName(for rawPath: String) -> String {
        let trimmed = rawPath.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return "" }
        let last = (trimmed as NSString).lastPathComponent
        let resolvedLast = last.isEmpty ? trimmed : last
        if resolvedLast.caseInsensitiveCompare("SKILL.md") == .orderedSame,
           let skillName = extractSkillParentDirectoryName(from: trimmed) {
            return "\(skillName)/\(resolvedLast)"
        }
        return resolvedLast
    }

    private static func extractSkillParentDirectoryName(from rawPath: String) -> String? {
        let normalizedSlashes = rawPath.replacingOccurrences(of: "\\", with: "/")
        var stack: [String] = []
        for rawComponent in normalizedSlashes.split(separator: "/", omittingEmptySubsequences: true) {
            let component = String(rawComponent)
            if component == "." { continue }
            if component == ".." {
                if !stack.isEmpty {
                    stack.removeLast()
                }
                continue
            }
            stack.append(component)
        }
        guard stack.count >= 2 else { return nil }
        let parent = stack[stack.count - 2].trimmingCharacters(in: .whitespacesAndNewlines)
        guard !parent.isEmpty, !parent.hasSuffix(":") else { return nil }
        return parent
    }

    private static func nonGenericTitleTail(_ title: String) -> String {
        let trimmed = title.trimmingCharacters(in: .whitespacesAndNewlines)
        let lower = trimmed.lowercased()
        if readToolNames.contains(lower) { return "" }
        return extractReadPathFromTitle(trimmed).map(readDisplayName) ?? ""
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

    private static func extractPreservedLocations(from previousInput: String) -> [String] {
        var result: [String] = []
        var seen = Set<String>()

        func appendLocation(_ raw: String) {
            let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmed.isEmpty, trimmed.contains("/"), seen.insert(trimmed).inserted else { return }
            result.append(trimmed)
        }

        // First inspect structured JSON arrays (`paths`, `_locations`, `locations`) if `previousInput` is a JSON object.
        let trimmedPrev = previousInput.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmedPrev.hasPrefix("{"),
           let data = trimmedPrev.data(using: .utf8),
           let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any]
        {
            for key in ["paths", "_locations", "locations"] {
                if let list = obj[key] as? [String] {
                    for item in list {
                        appendLocation(item)
                    }
                }
            }
        }

        // Also support legacy newline-appended raw path lines.
        for rawLine in previousInput.components(separatedBy: .newlines) {
            let line = rawLine.trimmingCharacters(in: .whitespacesAndNewlines)
            if !line.isEmpty
                && !line.contains("{")
                && !line.contains("}")
                && !line.contains(" ")
                && line.contains("/")
            {
                appendLocation(line)
            }
        }

        return result
    }

    private static func mergeLocationsIntoJSONObject(_ trimmedJSON: String, locations: [String]) -> String? {
        guard trimmedJSON.hasPrefix("{"),
              let data = trimmedJSON.data(using: .utf8),
              var dict = try? JSONSerialization.jsonObject(with: data) as? [String: Any]
        else {
            return nil
        }

        let targetKey: String
        var mergedList: [String]
        if let existing = dict["paths"] as? [String] {
            targetKey = "paths"
            mergedList = existing
        } else if dict["paths"] == nil {
            targetKey = "paths"
            mergedList = []
        } else if let existing = dict["_locations"] as? [String] {
            targetKey = "_locations"
            mergedList = existing
        } else {
            targetKey = "_locations"
            mergedList = []
        }

        var seen = Set(mergedList)
        for loc in locations where seen.insert(loc).inserted {
            mergedList.append(loc)
        }
        dict[targetKey] = mergedList

        guard let encoded = try? JSONSerialization.data(
            withJSONObject: dict,
            options: [.sortedKeys, .withoutEscapingSlashes]
        ) else {
            return nil
        }
        return String(data: encoded, encoding: .utf8)
    }
}
