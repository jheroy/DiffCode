import CryptoKit
import Foundation

// MARK: - Provider CLI Maintenance, Version Check & Auto-Update (modeled after t3code desktop)

/// Executable command specification for updating a provider CLI through its owning package manager or native updater.
struct ProviderMaintenanceCommandAction: Equatable, Hashable, Sendable {
    var command: String
    var executable: String
    var args: [String]
    var lockKey: String
    var env: [String: String] = [:]

    var shortDescription: String {
        let exeName = (executable as NSString).lastPathComponent
        let base = exeName.isEmpty ? executable : exeName
        return ([base] + args).joined(separator: " ")
    }
}

/// Resolved update ownership and latest-version lookup strategy for one installed provider CLI.
struct ProviderMaintenanceCapabilities: Sendable {
    typealias LatestVersionLookup = @Sendable () async -> String?

    var provider: T3ProviderKind
    var packageName: String?
    var update: ProviderMaintenanceCommandAction?
    var installPath: String?
    var manualCommand: String?
    var latestVersion: String?
    var latestVersionCacheKey: String?
    var lookupLatestVersion: LatestVersionLookup?
}

/// Result from running a provider maintenance/update command.
struct ProviderMaintenanceCommandResult: Equatable, Sendable {
    var stdout: String
    var stderr: String
    var exitCode: Int32?
    var stdoutTruncated: Bool = false
    var stderrTruncated: Bool = false
}

/// Homebrew keg ownership parsed from a symlink-resolved binary path.
struct ProviderHomebrewOwnership: Equatable, Sendable {
    enum Kind: String, Sendable {
        case formula
        case cask
    }

    var kind: Kind
    var name: String
    var prefix: String
}

/// Package-manager & native-updater definition per `T3ProviderKind`.
struct ProviderPackageMaintenanceDefinition: Sendable {
    struct NativeUpdate: Sendable {
        var args: [String]
        var isCommandPath: (@Sendable (String) -> Bool)?
        var requiresCommandPath: Bool = false
        var env: (@Sendable (ProviderMaintenanceResolutionContext) -> [String: String])? = nil
    }

    var provider: T3ProviderKind
    var npmPackageNames: [String]
    var miseTool: String?
    var nativeUpdate: NativeUpdate?
    var homebrewFormulaWhitelist: Set<String>? = nil
    var officialLatestLookup: (@Sendable (ProviderMaintenanceEnvironment) async -> String?)? = nil
}

/// Resolved filesystem & environment context for a provider CLI executable.
struct ProviderMaintenanceResolutionContext: Sendable {
    var binaryPath: String
    var resolvedCommandPath: String
    var realCommandPath: String
    var env: [String: String]
}

/// Abstracts filesystem, process probing, HTTP fetching, and update execution so maintenance logic can be tested deterministically.
struct ProviderMaintenanceEnvironment: Sendable {
    typealias CommandResolver = @Sendable (_ command: String, _ env: [String: String]) -> String?
    typealias RealPathResolver = @Sendable (_ path: String) -> String
    typealias FileExistsChecker = @Sendable (_ path: String) -> Bool
    typealias FileStringReader = @Sendable (_ path: String) -> String?
    typealias ProbeRunner = @Sendable (_ executable: String, _ args: [String], _ env: [String: String], _ okExitCodes: Set<Int32>, _ timeoutSeconds: TimeInterval?) async -> String?
    typealias HTTPTextFetcher = @Sendable (_ url: URL, _ timeoutSeconds: TimeInterval) async -> String?
    typealias UpdateCommandRunner = @Sendable (_ action: ProviderMaintenanceCommandAction, _ onProgress: @escaping @Sendable (String) async -> Void) async -> ProviderMaintenanceCommandResult

    var resolveCommand: CommandResolver
    var realPath: RealPathResolver
    var fileExists: FileExistsChecker
    var readFileString: FileStringReader
    var runProbe: ProbeRunner
    var fetchText: HTTPTextFetcher
    var runUpdateCommand: UpdateCommandRunner
    var baseEnvironment: @Sendable () -> [String: String]
    var npmCacheDir: String?
    var userHome: String

    static var live: ProviderMaintenanceEnvironment {
        let appSupport = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
            ?? URL(fileURLWithPath: (Sandbox.realHome as NSString).appendingPathComponent("Library/Application Support"))
        let npmCache = appSupport
            .appendingPathComponent("DiffCode/cache/npm", isDirectory: true)
            .path

        return ProviderMaintenanceEnvironment(
            resolveCommand: { command, env in
                if command.contains("/") {
                    let expanded = ProviderInstanceConfig.expandTildePath(command) ?? command
                    return FileManager.default.isExecutableFile(atPath: expanded) ? expanded : nil
                }
                let pathEntries = (env["PATH"] ?? "").split(separator: ":").map(String.init)
                let mergedSearchPaths = pathEntries + LocalAgentEnvironment.searchPaths()
                return LocalAgentEnvironment.resolve(executable: command, searchPaths: mergedSearchPaths)
            },
            realPath: { path in
                URL(fileURLWithPath: path).standardizedFileURL.resolvingSymlinksInPath().path
            },
            fileExists: { path in
                FileManager.default.fileExists(atPath: path)
            },
            readFileString: { path in
                guard let attrs = try? FileManager.default.attributesOfItem(atPath: path),
                      let size = attrs[.size] as? NSNumber,
                      size.int64Value <= 64 * 1024 else {
                    return nil
                }
                return try? String(contentsOfFile: path, encoding: .utf8)
            },
            runProbe: { executable, args, env, okExitCodes, timeoutSeconds in
                await ProviderCLISubprocess.runProbe(
                    executable: executable,
                    arguments: args,
                    environment: env,
                    okExitCodes: okExitCodes,
                    timeoutSeconds: timeoutSeconds
                )
            },
            fetchText: { url, timeoutSeconds in
                var request = URLRequest(url: url)
                request.timeoutInterval = timeoutSeconds
                request.setValue("application/json, text/plain;q=0.9", forHTTPHeaderField: "Accept")
                guard let (data, response) = try? await URLSession.shared.data(for: request),
                      let http = response as? HTTPURLResponse,
                      (200..<300).contains(http.statusCode) else {
                    return nil
                }
                return String(data: data, encoding: .utf8)
            },
            runUpdateCommand: { action, onProgress in
                await ProviderCLISubprocess.runStreamingUpdate(action: action, onProgress: onProgress)
            },
            baseEnvironment: {
                LocalAgentEnvironment.environment()
            },
            npmCacheDir: npmCache,
            userHome: Sandbox.realHome
        )
    }
}

// MARK: - Subprocess Probes & Streaming Update Execution

private enum ProviderCLISubprocess {
    static let probeMaxBytes = 256 * 1024
    static let updateOutputMaxBytes = 10_000
    static let updateProgressMaxLength = 200
    static let updatePartialLineMaxLength = 4_096

    static func runProbe(
        executable: String,
        arguments: [String],
        environment: [String: String],
        okExitCodes: Set<Int32>,
        timeoutSeconds: TimeInterval?
    ) async -> String? {
        guard !AppEnvironment.isAppStore else { return nil }
        let process = Process()
        process.executableURL = URL(fileURLWithPath: executable)
        process.arguments = arguments
        process.environment = environment
        process.currentDirectoryURL = FileManager.default.temporaryDirectory
        process.standardInput = FileHandle.nullDevice

        let outPipe = Pipe()
        let errPipe = Pipe()
        process.standardOutput = outPipe
        process.standardError = errPipe

        return await withTaskCancellationHandler {
            await withCheckedContinuation { (continuation: CheckedContinuation<String?, Never>) in
                final class ProbeState: @unchecked Sendable {
                    let lock = NSLock()
                    var outData = Data()
                    var outTruncated = false
                    var outClosed = false
                    var errClosed = false
                    var exited = false
                    var exitStatus: Int32 = -1
                    var finished = false
                    var watchdog: DispatchWorkItem?
                }
                let state = ProbeState()

                @Sendable func finishIfReady(forceAbort: Bool = false) {
                    state.lock.lock()
                    if state.finished {
                        state.lock.unlock()
                        return
                    }
                    if forceAbort {
                        state.outClosed = true
                        state.errClosed = true
                        state.exited = true
                    }
                    guard state.exited && state.outClosed && state.errClosed else {
                        state.lock.unlock()
                        return
                    }
                    state.finished = true
                    state.watchdog?.cancel()
                    state.watchdog = nil
                    let ok = !forceAbort && !state.outTruncated && okExitCodes.contains(state.exitStatus)
                    let result = ok ? String(data: state.outData, encoding: .utf8) : nil
                    state.lock.unlock()

                    outPipe.fileHandleForReading.readabilityHandler = nil
                    errPipe.fileHandleForReading.readabilityHandler = nil
                    try? outPipe.fileHandleForReading.close()
                    try? errPipe.fileHandleForReading.close()
                    continuation.resume(returning: result)
                }

                outPipe.fileHandleForReading.readabilityHandler = { handle in
                    let chunk = handle.availableData
                    if chunk.isEmpty {
                        handle.readabilityHandler = nil
                        state.lock.lock()
                        state.outClosed = true
                        state.lock.unlock()
                        finishIfReady()
                    } else {
                        state.lock.lock()
                        if state.outData.count + chunk.count <= probeMaxBytes {
                            state.outData.append(chunk)
                        } else {
                            state.outTruncated = true
                        }
                        state.lock.unlock()
                    }
                }

                errPipe.fileHandleForReading.readabilityHandler = { handle in
                    let chunk = handle.availableData
                    if chunk.isEmpty {
                        handle.readabilityHandler = nil
                        state.lock.lock()
                        state.errClosed = true
                        state.lock.unlock()
                        finishIfReady()
                    }
                }

                process.terminationHandler = { proc in
                    state.lock.lock()
                    state.exited = true
                    state.exitStatus = proc.terminationStatus
                    state.lock.unlock()
                    finishIfReady()
                }

                if let timeoutSeconds {
                    let timer = DispatchWorkItem {
                        if process.isRunning {
                            process.terminate()
                        }
                        DispatchQueue.global(qos: .utility).asyncAfter(deadline: .now() + 0.5) {
                            if process.isRunning {
                                kill(process.processIdentifier, SIGKILL)
                            }
                            finishIfReady(forceAbort: true)
                        }
                    }
                    state.lock.lock()
                    state.watchdog = timer
                    state.lock.unlock()
                    DispatchQueue.global(qos: .utility).asyncAfter(deadline: .now() + timeoutSeconds, execute: timer)
                }

                do {
                    try process.run()
                } catch {
                    finishIfReady(forceAbort: true)
                }
            }
        } onCancel: {
            if process.isRunning {
                process.terminate()
            }
        }
    }

    static func runStreamingUpdate(
        action: ProviderMaintenanceCommandAction,
        onProgress: @escaping @Sendable (String) async -> Void
    ) async -> ProviderMaintenanceCommandResult {
        guard !AppEnvironment.isAppStore else {
            return ProviderMaintenanceCommandResult(
                stdout: "",
                stderr: "CLI updates are unavailable in the Mac App Store edition.",
                exitCode: 1
            )
        }

        let process = Process()
        process.executableURL = URL(fileURLWithPath: action.executable)
        process.arguments = action.args
        process.environment = action.env.isEmpty ? LocalAgentEnvironment.environment() : action.env
        process.currentDirectoryURL = FileManager.default.temporaryDirectory
        process.standardInput = FileHandle.nullDevice

        let outPipe = Pipe()
        let errPipe = Pipe()
        process.standardOutput = outPipe
        process.standardError = errPipe

        return await withCheckedContinuation { (continuation: CheckedContinuation<ProviderMaintenanceCommandResult, Never>) in
            final class StreamState: @unchecked Sendable {
                let lock = NSLock()
                var stdoutData = Data()
                var stderrData = Data()
                var stdoutTruncated = false
                var stderrTruncated = false
                var partialOut = ""
                var partialErr = ""
                var lastProgressEmit = Date.distantPast
                var lastProgressTask: Task<Void, Never>?
                var outClosed = false
                var errClosed = false
                var exited = false
                var exitStatus: Int32?
                var finished = false
            }
            let state = StreamState()

            @Sendable func appendChunk(
                _ chunk: Data,
                buffer: inout Data,
                truncated: inout Bool,
                partialLine: inout String,
                lastProgressEmit: inout Date
            ) -> String? {
                if buffer.count < updateOutputMaxBytes {
                    let remaining = updateOutputMaxBytes - buffer.count
                    if chunk.count <= remaining {
                        buffer.append(chunk)
                    } else {
                        buffer.append(chunk.prefix(remaining))
                        truncated = true
                    }
                } else {
                    truncated = true
                }
                let text = String(decoding: chunk, as: UTF8.self)
                let split = ProviderCLIMaintenanceParser.splitOutputLines(partialLine: partialLine, text: text)
                partialLine = split.partialLine
                let candidate = ProviderCLIMaintenanceParser.toProgressLine(split.partialLine)
                    ?? split.lines.reversed().compactMap { ProviderCLIMaintenanceParser.toProgressLine($0) }.first
                if let candidate, Date().timeIntervalSince(lastProgressEmit) >= 0.5 {
                    lastProgressEmit = Date()
                    return candidate
                }
                return nil
            }

            @Sendable func handleChunk(_ chunk: Data, isStderr: Bool) {
                state.lock.lock()
                let progressLineToEmit: String?
                if state.finished {
                    progressLineToEmit = nil
                } else if isStderr {
                    progressLineToEmit = appendChunk(
                        chunk,
                        buffer: &state.stderrData,
                        truncated: &state.stderrTruncated,
                        partialLine: &state.partialErr,
                        lastProgressEmit: &state.lastProgressEmit
                    )
                } else {
                    progressLineToEmit = appendChunk(
                        chunk,
                        buffer: &state.stdoutData,
                        truncated: &state.stdoutTruncated,
                        partialLine: &state.partialOut,
                        lastProgressEmit: &state.lastProgressEmit
                    )
                }
                if let line = progressLineToEmit {
                    let previousTask = state.lastProgressTask
                    state.lastProgressTask = Task {
                        await previousTask?.value
                        await onProgress(line)
                    }
                }
                state.lock.unlock()
            }

            @Sendable func finishIfReady(launchError: String? = nil) {
                state.lock.lock()
                if state.finished {
                    state.lock.unlock()
                    return
                }
                if let launchError {
                    state.finished = true
                    let pendingTask = state.lastProgressTask
                    state.lock.unlock()
                    outPipe.fileHandleForReading.readabilityHandler = nil
                    errPipe.fileHandleForReading.readabilityHandler = nil
                    try? outPipe.fileHandleForReading.close()
                    try? errPipe.fileHandleForReading.close()
                    Task {
                        await pendingTask?.value
                        continuation.resume(returning: ProviderMaintenanceCommandResult(
                            stdout: "",
                            stderr: launchError,
                            exitCode: nil
                        ))
                    }
                    return
                }
                guard state.exited && state.outClosed && state.errClosed else {
                    state.lock.unlock()
                    return
                }
                state.finished = true
                let pendingTask = state.lastProgressTask
                let result = ProviderMaintenanceCommandResult(
                    stdout: String(decoding: state.stdoutData, as: UTF8.self),
                    stderr: String(decoding: state.stderrData, as: UTF8.self),
                    exitCode: state.exitStatus,
                    stdoutTruncated: state.stdoutTruncated,
                    stderrTruncated: state.stderrTruncated
                )
                state.lock.unlock()

                outPipe.fileHandleForReading.readabilityHandler = nil
                errPipe.fileHandleForReading.readabilityHandler = nil
                try? outPipe.fileHandleForReading.close()
                try? errPipe.fileHandleForReading.close()
                Task {
                    await pendingTask?.value
                    continuation.resume(returning: result)
                }
            }

            outPipe.fileHandleForReading.readabilityHandler = { handle in
                let chunk = handle.availableData
                if chunk.isEmpty {
                    handle.readabilityHandler = nil
                    state.lock.lock()
                    state.outClosed = true
                    state.lock.unlock()
                    finishIfReady()
                } else {
                    handleChunk(chunk, isStderr: false)
                }
            }

            errPipe.fileHandleForReading.readabilityHandler = { handle in
                let chunk = handle.availableData
                if chunk.isEmpty {
                    handle.readabilityHandler = nil
                    state.lock.lock()
                    state.errClosed = true
                    state.lock.unlock()
                    finishIfReady()
                } else {
                    handleChunk(chunk, isStderr: true)
                }
            }

            process.terminationHandler = { proc in
                state.lock.lock()
                state.exited = true
                state.exitStatus = proc.terminationStatus
                state.lock.unlock()
                finishIfReady()
            }

            do {
                try process.run()
            } catch {
                finishIfReady(launchError: "Failed to run \(action.shortDescription): \(error.localizedDescription)")
            }
        }
    }
}

// MARK: - Output Parsing & Formatting Helpers

enum ProviderCLIMaintenanceParser {
    // ICU NSRegularExpression uses `\x1B`/`\x07` (not Swift's `\u{...}` syntax).
    private static let ansiEscapeRegex = try? NSRegularExpression(
        pattern: #"\x1B(?:\[[0-9;?]*[ -/]*[@-~]|\][^\x07\x1B]*(?:\x07|\x1B\\)|[@-Z\\_-])"#,
        options: []
    )
    private static let cursorResetRegex = try? NSRegularExpression(
        pattern: #"\x1B\[(?:0*1?G|999D)"#,
        options: []
    )
    private static let trailingPartialANSIRegex = try? NSRegularExpression(
        pattern: #"\x1B(?:\[[0-9;?]*)?$"#,
        options: []
    )

    static func stripVTControlCharacters(_ text: String) -> String {
        guard let ansiEscapeRegex else { return text }
        let range = NSRange(text.startIndex..., in: text)
        return ansiEscapeRegex.stringByReplacingMatches(in: text, range: range, withTemplate: "")
    }

    static func splitOutputLines(partialLine: String, text: String) -> (lines: [String], partialLine: String) {
        let combined = partialLine + text
        let normalized: String
        if let cursorResetRegex {
            normalized = cursorResetRegex.stringByReplacingMatches(
                in: combined,
                range: NSRange(combined.startIndex..., in: combined),
                withTemplate: "\r"
            )
        } else {
            normalized = combined
        }
        var parts = normalized
            .replacingOccurrences(of: "\r\n", with: "\n")
            .replacingOccurrences(of: "\r", with: "\n")
            .split(separator: "\n", omittingEmptySubsequences: false)
            .map(String.init)
        let tail = String((parts.popLast() ?? "").suffix(ProviderCLISubprocess.updatePartialLineMaxLength))
        return (parts, tail)
    }

    static func toProgressLine(_ rawLine: String) -> String? {
        if let trailingPartialANSIRegex,
           trailingPartialANSIRegex.firstMatch(in: rawLine, range: NSRange(rawLine.startIndex..., in: rawLine)) != nil {
            return nil
        }
        let stripped = stripVTControlCharacters(rawLine)
        let collapsed = stripped
            .split(whereSeparator: \.isWhitespace)
            .joined(separator: " ")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        guard !collapsed.isEmpty else { return nil }
        let maxLen = ProviderCLISubprocess.updateProgressMaxLength
        if collapsed.count <= maxLen {
            return collapsed
        }
        return String(collapsed.prefix(maxLen - 1)) + "…"
    }

    static func combinedCommandOutput(_ result: ProviderMaintenanceCommandResult) -> String? {
        let parts = [result.stderr, result.stdout]
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty }
        guard !parts.isEmpty else { return nil }
        let joined = parts.joined(separator: "\n\n")
        if joined.count <= ProviderCLISubprocess.updateOutputMaxBytes {
            return joined
        }
        return String(joined.prefix(ProviderCLISubprocess.updateOutputMaxBytes))
    }

    static func failureMessage(for result: ProviderMaintenanceCommandResult) -> String {
        let summary: String
        if let code = result.exitCode, code != 0 {
            summary = "Update command exited with code \(code)"
        } else {
            summary = "Update command failed"
        }
        let streams = [result.stderr, result.stdout].map { output in
            output
                .replacingOccurrences(of: "\r\n", with: "\n")
                .replacingOccurrences(of: "\r", with: "\n")
                .split(separator: "\n")
                .compactMap { toProgressLine(String($0)) }
        }
        let reason = streams
            .compactMap { lines in lines.last(where: { $0.range(of: "error|fail", options: .caseInsensitive) != nil }) }
            .first
            ?? streams.compactMap(\.last).first
        if let reason {
            return "\(summary): \(reason)"
        }
        return "\(summary)."
    }

    static func parseNpmPackVersion(stdout: String, packageName: String) -> String? {
        let stripped = packageName.hasPrefix("@") ? String(packageName.dropFirst()) : packageName
        let prefix = stripped.replacingOccurrences(of: "/", with: "-") + "-"
        let filename = stdout.trimmingCharacters(in: .whitespacesAndNewlines)
        guard filename.hasPrefix(prefix), filename.hasSuffix(".tgz") else { return nil }
        let version = String(filename.dropFirst(prefix.count).dropLast(".tgz".count))
        guard !version.isEmpty, version.rangeOfCharacter(from: .whitespacesAndNewlines) == nil else {
            return nil
        }
        return version
    }

    static func parseBunOutdatedLatestVersion(output: String, packageName: String) -> String? {
        for rawLine in output.split(separator: "\n") {
            let cells = rawLine.split(separator: "|", omittingEmptySubsequences: false)
                .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            if cells.count == 6, cells[1] == packageName {
                let rawLatest = cells[4].replacingOccurrences(of: " *", with: "").trimmingCharacters(in: .whitespacesAndNewlines)
                return rawLatest.isEmpty ? nil : rawLatest
            }
        }
        return nil
    }

    static func parseHomebrewLatestVersion(infoJSON: String, ownership: ProviderHomebrewOwnership) -> String? {
        guard let data = infoJSON.data(using: .utf8),
              let json = try? JSONValue.decode(from: data) else {
            return nil
        }
        let raw: String?
        switch ownership.kind {
        case .formula:
            raw = json["formulae"]?.arrayValue?.first?["versions"]?["stable"]?.stringValue
        case .cask:
            raw = json["casks"]?.arrayValue?.first?["version"]?.stringValue?
                .split(separator: ",", maxSplits: 1)
                .first
                .map(String.init)
        }
        let trimmed = ProviderInstanceConfig.nonEmpty(raw)
        return trimmed == "latest" ? nil : trimmed
    }

    static func parseNpmOutdatedJSON(_ stdout: String) -> [String: String]? {
        guard let data = stdout.data(using: .utf8),
              let json = try? JSONValue.decode(from: data),
              let obj = json.objectValue else {
            return nil
        }
        if obj["error"] != nil {
            return nil
        }
        var result: [String: String] = [:]
        for (pkg, entry) in obj {
            if let latest = ProviderInstanceConfig.nonEmpty(entry["latest"]?.stringValue) {
                result[pkg] = latest
            }
        }
        return result
    }

    static func parseNpmListVersion(_ stdout: String, packageName: String) -> String? {
        guard let data = stdout.data(using: .utf8),
              let json = try? JSONValue.decode(from: data) else {
            return nil
        }
        if let version = json["dependencies"]?[packageName]?["version"]?.stringValue {
            return ProviderInstanceConfig.nonEmpty(version)
        }
        if let firstObj = json.arrayValue?.first,
           let version = firstObj["dependencies"]?[packageName]?["version"]?.stringValue {
            return ProviderInstanceConfig.nonEmpty(version)
        }
        return nil
    }

    static func parseNpmViewVersion(_ stdout: String) -> String? {
        let trimmed = stdout.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }
        if let data = trimmed.data(using: .utf8),
           let json = try? JSONValue.decode(from: data) {
            if let str = ProviderInstanceConfig.nonEmpty(json.stringValue) {
                return str
            }
            if let first = ProviderInstanceConfig.nonEmpty(json.arrayValue?.first?.stringValue) {
                return first
            }
        }
        return SemVer.parse(trimmed)?.description
    }

    static func parseVersionLine(_ text: String) -> String? {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }
        return SemVer.parse(trimmed)?.description
    }

    static func parseCodexLatestVersion(_ text: String) -> String? {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }
        if let data = trimmed.data(using: .utf8),
           let json = try? JSONValue.decode(from: data),
           let obj = json.objectValue {
            if let tag = ProviderInstanceConfig.nonEmpty(obj["tag_name"]?.stringValue),
               let parsed = SemVer.parse(tag)?.description {
                return parsed
            }
            if let ver = ProviderInstanceConfig.nonEmpty(obj["version"]?.stringValue),
               let parsed = SemVer.parse(ver)?.description {
                return parsed
            }
            return nil
        }
        return parseVersionLine(trimmed)
    }
}

// MARK: - Ownership & Latest-Version Cache

/// 1-hour TTL cache for resolved latest versions (1 minute when missing/failed), coalescing concurrent lookups.
actor ProviderLatestVersionCache {
    static let foundTTL: TimeInterval = 3600
    static let missingTTL: TimeInterval = 60

    private struct Entry {
        var version: String?
        var expiresAt: Date
    }

    private var entries: [String: Entry] = [:]
    private var inFlight: [String: Task<String?, Never>] = [:]

    func cached(
        key: String,
        fresh: Bool = false,
        lookup: @escaping @Sendable () async -> String?
    ) async -> String? {
        let now = Date()
        if !fresh, let existing = entries[key], existing.expiresAt > now {
            return existing.version
        }
        if !fresh, let running = inFlight[key] {
            return await running.value
        }

        let task = Task<String?, Never> {
            await lookup()
        }
        inFlight[key] = task
        let version = await task.value
        if inFlight[key] != nil {
            inFlight.removeValue(forKey: key)
        }
        let ttl = version == nil ? Self.missingTTL : Self.foundTTL
        entries[key] = Entry(version: version, expiresAt: Date().addingTimeInterval(ttl))
        return version
    }

    func invalidate(keys: [String]) {
        for key in keys {
            entries.removeValue(forKey: key)
            inFlight.removeValue(forKey: key)
        }
    }

    func invalidateAll() {
        entries.removeAll()
        inFlight.removeAll()
    }
}

// MARK: - Package Ownership & Maintenance Resolver

enum ProviderMaintenanceResolver {
    static let wrapperScriptMaxBytes = 16 * 1024

    static func definition(for kind: T3ProviderKind) -> ProviderPackageMaintenanceDefinition {
        switch kind {
        case .agy:
            return ProviderPackageMaintenanceDefinition(
                provider: .agy,
                npmPackageNames: [],
                miseTool: nil,
                nativeUpdate: nil
            )

        case .codex:
            return ProviderPackageMaintenanceDefinition(
                provider: .codex,
                npmPackageNames: ["@openai/codex", "@zed-industries/codex-acp"],
                miseTool: "codex",
                nativeUpdate: .init(
                    args: ["update"],
                    isCommandPath: { path in
                        codexStandaloneHome(from: path) != nil
                    },
                    requiresCommandPath: true,
                    env: { ctx in
                        if let home = codexStandaloneHome(from: ctx.realCommandPath) ?? codexStandaloneHome(from: ctx.resolvedCommandPath) {
                            return ["CODEX_HOME": home]
                        }
                        return [:]
                    }
                ),
                officialLatestLookup: { env in
                    guard let url = URL(string: "https://releases.openai.com/codex/channels/latest"),
                          let body = await env.fetchText(url, 4.0) else {
                        return nil
                    }
                    return ProviderCLIMaintenanceParser.parseCodexLatestVersion(body)
                }
            )

        case .claude:
            return ProviderPackageMaintenanceDefinition(
                provider: .claude,
                npmPackageNames: ["@anthropic-ai/claude-code"],
                miseTool: "claude",
                nativeUpdate: .init(
                    args: ["update"],
                    isCommandPath: { path in
                        let norm = normalizeCommandPath(path)
                        return norm.hasSuffix("/.local/bin/claude.exe")
                            || norm.contains("/.local/share/claude/")
                            || norm.contains("/claude/versions/")
                    },
                    requiresCommandPath: true
                ),
                officialLatestLookup: { env in
                    let channel = readClaudeAutoUpdateChannel(env: env)
                    guard let url = URL(string: "https://downloads.claude.ai/claude-code-releases/\(channel)"),
                          let body = await env.fetchText(url, 4.0) else {
                        return nil
                    }
                    return ProviderCLIMaintenanceParser.parseVersionLine(body)
                }
            )

        case .opencode:
            return ProviderPackageMaintenanceDefinition(
                provider: .opencode,
                npmPackageNames: ["opencode-ai", "@opencode/cli"],
                miseTool: nil,
                nativeUpdate: .init(
                    args: ["upgrade", "--method", "curl"],
                    isCommandPath: { path in
                        openCodeNativeHome(from: path) != nil
                    },
                    requiresCommandPath: true,
                    env: { ctx in
                        if let home = openCodeNativeHome(from: ctx.realCommandPath) ?? openCodeNativeHome(from: ctx.resolvedCommandPath) {
                            return ["HOME": home]
                        }
                        return [:]
                    }
                )
            )

        case .pi:
            return ProviderPackageMaintenanceDefinition(
                provider: .pi,
                npmPackageNames: ["@mariozechner/pi-coding-agent", "@earendil-works/pi-coding-agent"],
                miseTool: "pi",
                nativeUpdate: .init(args: ["update", "--self"])
            )

        case .grok:
            return ProviderPackageMaintenanceDefinition(
                provider: .grok,
                npmPackageNames: ["@xai-official/grok"],
                miseTool: nil,
                nativeUpdate: nil
            )

        case .kiro:
            return ProviderPackageMaintenanceDefinition(
                provider: .kiro,
                npmPackageNames: [],
                miseTool: nil,
                nativeUpdate: nil
            )

        case .fx:
            return ProviderPackageMaintenanceDefinition(
                provider: .fx,
                npmPackageNames: [],
                miseTool: nil,
                nativeUpdate: .init(args: ["upgrade"]),
                homebrewFormulaWhitelist: ["fx-agent"],
                officialLatestLookup: { env in
                    guard let url = URL(string: "https://releases.fx.sh/latest.txt"),
                          let body = await env.fetchText(url, 4.0) else {
                        return nil
                    }
                    return ProviderCLIMaintenanceParser.parseVersionLine(body)
                }
            )

        case .codebuddy:
            return ProviderPackageMaintenanceDefinition(
                provider: .codebuddy,
                npmPackageNames: ["@tencent-ai/codebuddy-code"],
                miseTool: nil,
                nativeUpdate: .init(args: ["update"])
            )

        case .acpCustom, .openAIAPI, .anthropicAPI:
            return ProviderPackageMaintenanceDefinition(
                provider: kind,
                npmPackageNames: [],
                miseTool: nil,
                nativeUpdate: nil
            )
        }
    }

    static func normalizeCommandPath(_ commandPath: String) -> String {
        commandPath.replacingOccurrences(of: "\\", with: "/").lowercased()
    }

    static func quoteShellWord(_ word: String) -> String {
        let allowed = CharacterSet(charactersIn: "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789_./:@=-")
        if !word.isEmpty && word.unicodeScalars.allSatisfy({ allowed.contains($0) }) {
            return word
        }
        return "'" + word.replacingOccurrences(of: "'", with: "'\\''") + "'"
    }

    static func makeCapabilities(
        provider: T3ProviderKind,
        packageName: String?,
        updateExecutable: String?,
        updateArgs: [String],
        updateLockKey: String?,
        updateCommand: String? = nil,
        env: [String: String] = [:],
        latestVersion: String? = nil,
        latestVersionCacheKey: String? = nil,
        lookupLatestVersion: ProviderMaintenanceCapabilities.LatestVersionLookup? = nil
    ) -> ProviderMaintenanceCapabilities {
        let action: ProviderMaintenanceCommandAction?
        if let updateExecutable, let updateLockKey {
            let formattedCommand = updateCommand ?? ([quoteShellWord(updateExecutable)] + updateArgs.map(quoteShellWord)).joined(separator: " ")
            action = ProviderMaintenanceCommandAction(
                command: formattedCommand,
                executable: updateExecutable,
                args: updateArgs,
                lockKey: updateLockKey,
                env: env
            )
        } else {
            action = nil
        }
        return ProviderMaintenanceCapabilities(
            provider: provider,
            packageName: packageName,
            update: action,
            latestVersion: latestVersion,
            latestVersionCacheKey: latestVersionCacheKey,
            lookupLatestVersion: lookupLatestVersion
        )
    }

    static func makeManualOnlyCapabilities(
        provider: T3ProviderKind,
        packageName: String?,
        installPath: String? = nil,
        manualCommand: String? = nil,
        lookupLatestVersion: ProviderMaintenanceCapabilities.LatestVersionLookup? = nil
    ) -> ProviderMaintenanceCapabilities {
        ProviderMaintenanceCapabilities(
            provider: provider,
            packageName: packageName,
            update: nil,
            installPath: installPath,
            manualCommand: manualCommand,
            latestVersion: nil,
            latestVersionCacheKey: nil,
            lookupLatestVersion: lookupLatestVersion
        )
    }

    static func makeTargetedUpdateAction(
        capabilities: ProviderMaintenanceCapabilities,
        version: String
    ) -> ProviderMaintenanceCommandAction? {
        guard SemVer.parse(version) != nil,
              let update = capabilities.update,
              let packageName = capabilities.packageName else {
            return nil
        }
        let supportedManagers = ["npm-global:", "bun-global", "pnpm-global", "vite-plus-global", "yarn-global", "volta"]
        guard supportedManagers.contains(where: { update.lockKey == $0 || update.lockKey.hasPrefix($0) }) else {
            return nil
        }
        guard let pkgIdx = update.args.firstIndex(where: { $0 == "\(packageName)@latest" || $0 == packageName }) else {
            return nil
        }
        var args = update.args
        let previous = args[pkgIdx]
        let targeted = "\(packageName)@\(version)"
        args[pkgIdx] = targeted
        let command: String
        if let range = update.command.range(of: previous, options: .backwards) {
            command = update.command.replacingCharacters(in: range, with: targeted)
        } else {
            command = update.command
        }
        return ProviderMaintenanceCommandAction(
            command: command,
            executable: update.executable,
            args: args,
            lockKey: update.lockKey,
            env: update.env
        )
    }

    /// pnpm 11 holds `@latest` behind `minimumReleaseAge`; pin the exact discovered version when updating via pnpm.
    static func resolveLatestUpdateAction(
        capabilities: ProviderMaintenanceCapabilities,
        latestVersion: String?
    ) -> ProviderMaintenanceCommandAction? {
        guard let update = capabilities.update else { return nil }
        guard update.lockKey == "pnpm-global", let latestVersion else {
            return update
        }
        return makeTargetedUpdateAction(capabilities: capabilities, version: latestVersion) ?? update
    }

    static func npmGlobalPrefixFromCommandPath(_ realCommandPath: String, packageName: String) -> String? {
        let slashPath = realCommandPath.replacingOccurrences(of: "\\", with: "/")
        let normalized = slashPath.lowercased()
        let segment = "/lib/node_modules/\(packageName.lowercased())/"
        guard let range = normalized.range(of: segment, options: .backwards) else {
            return nil
        }
        let prefixLower = normalized[..<range.lowerBound]
        if prefixLower.contains("/node_modules/") {
            return nil
        }
        // Mise tool layouts resemble npm globals; only globals under its Node install belong to npm.
        if let miseRange = prefixLower.range(of: "/mise/installs/") {
            let afterMise = prefixLower[miseRange.upperBound...]
            let toolName = afterMise.split(separator: "/").first.map(String.init)
            if let toolName, toolName != "node" {
                return nil
            }
        }
        let prefixRaw = String(slashPath[..<range.lowerBound])
        return prefixRaw.isEmpty ? "/" : prefixRaw
    }

    /// Inspects `realCommandPath` for an enclosing `node_modules/<pkg>/package.json` so even custom/aliased npm packages resolve cleanly.
    static func detectNpmPackageInfo(from realCommandPath: String, env: ProviderMaintenanceEnvironment) -> (prefix: String, packageName: String)? {
        let slashPath = realCommandPath.replacingOccurrences(of: "\\", with: "/")
        let parts = slashPath.split(separator: "/", omittingEmptySubsequences: false).map(String.init)
        guard let nmIdx = parts.lastIndex(of: "node_modules"), nmIdx + 1 < parts.count else {
            return nil
        }
        let firstPart = parts[nmIdx + 1]
        let pkgPartsCount: Int
        let packageName: String
        if firstPart.hasPrefix("@"), nmIdx + 2 < parts.count {
            pkgPartsCount = 2
            packageName = "\(firstPart)/\(parts[nmIdx + 2])"
        } else {
            pkgPartsCount = 1
            packageName = firstPart
        }
        let pkgJSONPath = (parts[...(nmIdx + pkgPartsCount)] + ["package.json"]).joined(separator: "/")
        let effectiveName: String
        if let content = env.readFileString(pkgJSONPath),
           let data = content.data(using: .utf8),
           let json = try? JSONValue.decode(from: data),
           let declared = ProviderInstanceConfig.nonEmpty(json["name"]?.stringValue) {
            effectiveName = declared
        } else {
            effectiveName = packageName
        }
        if let prefix = npmGlobalPrefixFromCommandPath(realCommandPath, packageName: effectiveName) {
            return (prefix, effectiveName)
        }
        return nil
    }

    static func homebrewOwnershipFromCommandPath(_ realCommandPath: String) -> ProviderHomebrewOwnership? {
        let slashPath = realCommandPath.replacingOccurrences(of: "\\", with: "/")
        let lower = slashPath.lowercased()
        for kindToken in ["cellar", "caskroom"] {
            let needle = "/\(kindToken)/"
            guard let markerRange = lower.range(of: needle) else { continue }
            let prefix = String(slashPath[..<markerRange.lowerBound])
            let remainder = slashPath[markerRange.upperBound...]
            let components = remainder.split(separator: "/", omittingEmptySubsequences: true)
            guard components.count >= 2 else { continue }
            let name = String(components[0])
            return ProviderHomebrewOwnership(
                kind: kindToken == "cellar" ? .formula : .cask,
                name: name,
                prefix: prefix
            )
        }
        return nil
    }

    static func isNixStoreCommandPath(_ path: String) -> Bool {
        normalizeCommandPath(path).hasPrefix("/nix/store/")
    }

    static func isVitePlusGlobalCommandPath(_ path: String) -> Bool {
        let norm = normalizeCommandPath(path)
        return norm.contains("/.vite-plus/bin/") || norm.contains("/.local/share/vite-plus/bin/")
    }

    static func isBunGlobalCommandPath(_ path: String) -> Bool {
        normalizeCommandPath(path).contains("/.bun/bin/")
    }

    static func isYarnGlobalCommandPath(_ path: String) -> Bool {
        let norm = normalizeCommandPath(path)
        return norm.contains("/yarn/global/node_modules/") || norm.contains("/yarn/data/global/node_modules/")
    }

    static func isPnpmGlobalCommandPath(_ path: String) -> Bool {
        let norm = normalizeCommandPath(path)
        return norm.contains("/.local/share/pnpm/")
            || norm.contains("/library/pnpm/")
            || norm.contains("/local/share/pnpm/")
            || norm.contains("/pnpm/global/")
    }

    static func isMiseExecutablePath(_ path: String) -> Bool {
        let name = (normalizeCommandPath(path) as NSString).lastPathComponent
        return name == "mise"
    }

    static func isMiseCommandPath(_ path: String, env: [String: String]) -> Bool {
        let norm = normalizeCommandPath(path)
        func normDir(_ raw: String?, _ suffix: String? = nil) -> String? {
            guard let raw = ProviderInstanceConfig.nonEmpty(raw) else { return nil }
            let base = normalizeCommandPath(raw).trimmingCharacters(in: CharacterSet(charactersIn: "/"))
            let prefix = "/" + base
            if let suffix { return prefix + "/" + suffix }
            return prefix
        }
        let installRoots = [
            normDir(env["MISE_DATA_DIR"], "installs"),
            normDir(env["MISE_DATA_DIR"], "i"),
            normDir(env["MISE_SYSTEM_DATA_DIR"], "installs"),
            normDir(env["MISE_INSTALLS_DIR"]),
            normDir(env["MISE_INSTALL_STORE_DIR"]),
            normDir(env["MISE_SYSTEM_INSTALLS_DIR"]),
        ].compactMap { $0 }
        let otherRoots = [
            normDir(env["MISE_DATA_DIR"], "shims"),
            normDir(env["MISE_DATA_DIR"], "command-wrappers"),
            normDir(env["MISE_SYSTEM_DATA_DIR"], "shims"),
        ].compactMap { $0 }

        if norm.contains("/mise/installs/") && !norm.contains("/mise/installs/node/") {
            return true
        }
        if norm.contains("/mise/shims/") || norm.contains("/mise/command-wrappers/") {
            return true
        }
        for root in installRoots where norm.hasPrefix("\(root)/") && !norm.hasPrefix("\(root)/node/") {
            return true
        }
        for root in otherRoots where norm.hasPrefix("\(root)/") {
            return true
        }
        return false
    }

    static func resolveCapabilities(
        kind: T3ProviderKind,
        executablePath: String?,
        installedVersion: String? = nil,
        configEnvironment: [String: String] = [:],
        env: ProviderMaintenanceEnvironment
    ) async -> ProviderMaintenanceCapabilities {
        let definition = definition(for: kind)
        let primaryPackage = definition.npmPackageNames.first
        guard let binaryPath = ProviderInstanceConfig.nonEmpty(executablePath) else {
            return makeManualOnlyCapabilities(provider: kind, packageName: primaryPackage)
        }

        var mergedEnv = env.baseEnvironment()
        for (k, v) in configEnvironment {
            mergedEnv[k] = v
        }

        guard let resolvedPath = env.resolveCommand(binaryPath, mergedEnv) else {
            return makeManualOnlyCapabilities(provider: kind, packageName: primaryPackage)
        }
        let realPath = env.realPath(resolvedPath)
        let context = followVitePlusSystemFirstShim(
            context: ProviderMaintenanceResolutionContext(
                binaryPath: binaryPath,
                resolvedCommandPath: resolvedPath,
                realCommandPath: realPath,
                env: mergedEnv
            ),
            env: env
        )

        // Identify the concrete npm package name (supports opencode v1 vs v2, codex vs codex-acp, pi forks, acpCustom npm tools).
        let detectedNpm = detectNpmPackageInfo(from: context.realCommandPath, env: env)
        let resolvedPackageName: String? = {
            if let detected = detectedNpm?.packageName {
                if definition.npmPackageNames.isEmpty || definition.npmPackageNames.contains(detected) {
                    return detected
                }
            }
            let base = (context.resolvedCommandPath as NSString).lastPathComponent.lowercased()
            if kind == .codex && base == "codex-acp" {
                return "@zed-industries/codex-acp"
            }
            if kind == .opencode {
                if let parsed = SemVer.parse(installedVersion), parsed.major < 2 {
                    return "opencode-ai"
                }
                return "@opencode/cli"
            }
            return detectedNpm?.packageName ?? primaryPackage
        }()

        let baseCaps = await resolveCapabilitiesCore(
            definition: definition,
            resolvedPackageName: resolvedPackageName,
            detectedNpm: detectedNpm,
            context: context,
            env: env
        )
        return await withFallbackLatestVersionLookup(
            capabilities: baseCaps,
            definition: definition,
            lookupEnv: mergedEnv,
            env: env
        )
    }

    private static func resolveCapabilitiesCore(
        definition: ProviderPackageMaintenanceDefinition,
        resolvedPackageName: String?,
        detectedNpm: (prefix: String, packageName: String)?,
        context: ProviderMaintenanceResolutionContext,
        env: ProviderMaintenanceEnvironment
    ) async -> ProviderMaintenanceCapabilities {
        let commandPaths = [context.resolvedCommandPath, context.realCommandPath]
        let manual = makeManualOnlyCapabilities(
            provider: definition.provider,
            packageName: resolvedPackageName,
            installPath: context.realCommandPath
        )

        if let miseCaps = await resolveMiseMaintenance(
            provider: definition.provider,
            packageName: resolvedPackageName,
            miseTool: definition.miseTool,
            context: context,
            env: env
        ) {
            return miseCaps
        }

        if commandPaths.contains(where: isNixStoreCommandPath) {
            return manual
        }

        if let macPortsName = await resolveMacPortsOwner(context: context, env: env) {
            let cmd = macPortsName.isEmpty ? nil : "sudo port upgrade \(macPortsName)"
            return makeManualOnlyCapabilities(
                provider: definition.provider,
                packageName: resolvedPackageName,
                installPath: context.realCommandPath,
                manualCommand: cmd
            )
        }

        let nativeCaps: ProviderMaintenanceCapabilities
        if let nativeUpdate = definition.nativeUpdate {
            var nativeEnv = context.env
            if let extraEnv = nativeUpdate.env?(context) {
                for (k, v) in extraEnv {
                    nativeEnv[k] = v
                }
            }
            nativeCaps = makeCapabilities(
                provider: definition.provider,
                packageName: resolvedPackageName,
                updateExecutable: context.resolvedCommandPath,
                updateArgs: nativeUpdate.args,
                updateLockKey: "\(definition.provider.rawValue)-native:\(context.realCommandPath)",
                env: nativeEnv
            )
        } else {
            nativeCaps = manual
        }

        // Native self-updating launchers win when explicitly matched and not owned by an npm prefix.
        if let nativeUpdate = definition.nativeUpdate,
           let matcher = nativeUpdate.isCommandPath,
           commandPaths.contains(where: matcher),
           detectedNpm == nil {
            return nativeCaps
        }

        let fallback = (definition.nativeUpdate?.requiresCommandPath == true
            || commandPaths.contains(where: { normalizeCommandPath($0).contains("/node_modules/") }))
            ? manual
            : nativeCaps

        if let packageName = resolvedPackageName {
            if commandPaths.contains(where: isVitePlusGlobalCommandPath),
               let vpPath = env.resolveCommand("vp", context.env) {
                return makeCapabilities(
                    provider: definition.provider,
                    packageName: packageName,
                    updateExecutable: vpPath,
                    updateArgs: ["i", "-g", packageName],
                    updateLockKey: "vite-plus-global",
                    updateCommand: "vp i -g \(packageName)",
                    env: context.env,
                    latestVersion: nil,
                    latestVersionCacheKey: ["vite-plus-global", packageName, environmentCacheKey(context.env)].joined(separator: "\0"),
                    lookupLatestVersion: {
                        await resolveVitePlusLatestVersion(vpPath: vpPath, packageName: packageName, lookupEnv: context.env, env: env)
                    }
                )
            }

            if commandPaths.contains(where: isBunGlobalCommandPath),
               let bunPath = env.resolveCommand("bun", context.env) {
                return makeCapabilities(
                    provider: definition.provider,
                    packageName: packageName,
                    updateExecutable: bunPath,
                    updateArgs: ["i", "-g", "\(packageName)@latest"],
                    updateLockKey: "bun-global",
                    updateCommand: "bun i -g \(packageName)@latest",
                    env: context.env,
                    latestVersionCacheKey: ["bun-global", bunPath, packageName, environmentCacheKey(context.env)].joined(separator: "\0"),
                    lookupLatestVersion: {
                        var bunEnv = context.env
                        bunEnv["FORCE_COLOR"] = "0"
                        guard let out = await env.runProbe(bunPath, ["outdated", "-g", packageName], bunEnv, [0], 10) else {
                            return nil
                        }
                        return ProviderCLIMaintenanceParser.parseBunOutdatedLatestVersion(output: out, packageName: packageName)
                    }
                )
            }

            if commandPaths.contains(where: isPnpmGlobalCommandPath),
               let pnpmPath = env.resolveCommand("pnpm", context.env) {
                let pnpmVer = await env.runProbe(pnpmPath, ["--version"], context.env, [0], 6)
                let supportsAllowBuild = pnpmVer.flatMap { SemVer.parse($0) }.map { $0 >= SemVer(10, 4, 0) } ?? false
                var args = ["add", "-g"]
                if supportsAllowBuild {
                    args.append("--allow-build=\(packageName)")
                }
                args.append("\(packageName)@latest")
                return makeCapabilities(
                    provider: definition.provider,
                    packageName: packageName,
                    updateExecutable: pnpmPath,
                    updateArgs: args,
                    updateLockKey: "pnpm-global",
                    updateCommand: (["pnpm"] + args).joined(separator: " "),
                    env: context.env,
                    latestVersionCacheKey: ["pnpm-global", pnpmPath, packageName, environmentCacheKey(context.env)].joined(separator: "\0"),
                    lookupLatestVersion: {
                        await resolvePnpmGlobalLatestVersion(pnpmPath: pnpmPath, packageName: packageName, lookupEnv: context.env, env: env)
                    }
                )
            }

            if commandPaths.contains(where: isYarnGlobalCommandPath),
               let yarnPath = env.resolveCommand("yarn", context.env) {
                return makeCapabilities(
                    provider: definition.provider,
                    packageName: packageName,
                    updateExecutable: yarnPath,
                    updateArgs: ["global", "add", "\(packageName)@latest"],
                    updateLockKey: "yarn-global",
                    updateCommand: "yarn global add \(packageName)@latest",
                    env: context.env
                )
            }

            if isVoltaPackageInstall(context: context, packageName: packageName, env: env),
               let voltaPath = env.resolveCommand("volta", context.env) {
                return makeCapabilities(
                    provider: definition.provider,
                    packageName: packageName,
                    updateExecutable: voltaPath,
                    updateArgs: ["install", "\(packageName)@latest"],
                    updateLockKey: "volta",
                    updateCommand: "volta install \(packageName)@latest",
                    env: context.env
                )
            }

            if let npmPrefix = npmGlobalPrefixFromCommandPath(context.realCommandPath, packageName: packageName),
               let npmPath = env.resolveCommand("npm", context.env) {
                let npmVer = await env.runProbe(npmPath, ["--version"], context.env, [0], 6)
                let supportsAllowScripts = npmVer.flatMap { SemVer.parse($0) }.map { $0 >= SemVer(12, 0, 0) } ?? false
                var args = ["install", "-g", "--prefix", npmPrefix]
                if supportsAllowScripts {
                    args.append("--allow-scripts=\(packageName)")
                }
                args.append("\(packageName)@latest")
                let displayCmd = (["npm"] + args.map(quoteShellWord)).joined(separator: " ")
                return makeCapabilities(
                    provider: definition.provider,
                    packageName: packageName,
                    updateExecutable: npmPath,
                    updateArgs: args,
                    updateLockKey: "npm-global:\(normalizeCommandPath(npmPrefix))",
                    updateCommand: displayCmd,
                    env: context.env,
                    latestVersion: nil,
                    latestVersionCacheKey: ["npm-global", normalizeCommandPath(npmPrefix), packageName, environmentCacheKey(context.env)].joined(separator: "\0"),
                    lookupLatestVersion: {
                        await resolveNpmGlobalLatestVersion(
                            npmPath: npmPath,
                            npmPrefix: npmPrefix,
                            packageName: packageName,
                            lookupEnv: context.env,
                            env: env
                        )
                    }
                )
            }
        }

        if let homebrew = homebrewOwnershipFromCommandPath(context.realCommandPath) {
            if let whitelist = definition.homebrewFormulaWhitelist {
                guard homebrew.kind == .formula && whitelist.contains(homebrew.name) else {
                    return manual
                }
            }
            if let brewCaps = await resolveHomebrewMaintenance(
                provider: definition.provider,
                packageName: resolvedPackageName,
                ownership: homebrew,
                context: context,
                env: env
            ) {
                return brewCaps
            }
            return fallback
        }

        return fallback
    }

    private static func withFallbackLatestVersionLookup(
        capabilities: ProviderMaintenanceCapabilities,
        definition: ProviderPackageMaintenanceDefinition,
        lookupEnv: [String: String],
        env: ProviderMaintenanceEnvironment
    ) async -> ProviderMaintenanceCapabilities {
        if capabilities.latestVersion != nil && capabilities.lookupLatestVersion == nil {
            return capabilities
        }
        let primaryLookup = capabilities.lookupLatestVersion
        if let officialLookup = definition.officialLatestLookup, capabilities.update?.lockKey.contains("-native:") == true || capabilities.packageName == nil {
            var updated = capabilities
            updated.latestVersion = nil
            updated.latestVersionCacheKey = updated.latestVersionCacheKey ?? "official:\(definition.provider.rawValue)"
            updated.lookupLatestVersion = {
                if let primaryLookup, let val = await primaryLookup() {
                    return val
                }
                return await officialLookup(env)
            }
            return updated
        }

        guard let packageName = capabilities.packageName else {
            return capabilities
        }

        let npmPath = env.resolveCommand("npm", lookupEnv)
        let npmCacheDir = env.npmCacheDir
        var updated = capabilities
        updated.latestVersion = nil
        updated.latestVersionCacheKey = updated.latestVersionCacheKey ?? [
            "configured-npm",
            npmPath ?? "http-registry",
            packageName,
            environmentCacheKey(lookupEnv),
        ].joined(separator: "\0")
        updated.lookupLatestVersion = {
            if let primaryLookup, let found = await primaryLookup() {
                return found
            }
            if let npmPath {
                var probeEnv = lookupEnv
                if let npmCacheDir {
                    let pkgDirName = packageName.addingPercentEncoding(withAllowedCharacters: .alphanumerics) ?? packageName
                    probeEnv["npm_config_cache"] = (npmCacheDir as NSString).appendingPathComponent(pkgDirName)
                }
                if let out = await env.runProbe(npmPath, ["view", "--global", "--json", "\(packageName)@latest", "version"], probeEnv, [0], 10),
                   let parsed = ProviderCLIMaintenanceParser.parseNpmViewVersion(out) {
                    return parsed
                }
            }
            let encoded = packageName.addingPercentEncoding(withAllowedCharacters: .urlPathAllowed) ?? packageName
            if let url = URL(string: "https://registry.npmjs.org/\(encoded)/latest"),
               let body = await env.fetchText(url, 4.0),
               let data = body.data(using: .utf8),
               let json = try? JSONValue.decode(from: data),
               let ver = ProviderInstanceConfig.nonEmpty(json["version"]?.stringValue) {
                return ver
            }
            return nil
        }
        return updated
    }

    // MARK: Package Manager Ownership Helpers

    private static func followVitePlusSystemFirstShim(
        context: ProviderMaintenanceResolutionContext,
        env: ProviderMaintenanceEnvironment
    ) -> ProviderMaintenanceResolutionContext {
        guard isVitePlusGlobalCommandPath(context.resolvedCommandPath) else { return context }
        let shimDir = (context.resolvedCommandPath as NSString).deletingLastPathComponent
        let dataDir = (shimDir as NSString).deletingLastPathComponent
        let xdgBase = ProviderInstanceConfig.nonEmpty(context.env["XDG_CONFIG_HOME"])
            ?? (env.userHome as NSString).appendingPathComponent(".config")
        let candidates = [
            (xdgBase as NSString).appendingPathComponent("vite-plus/config.json"),
            (dataDir as NSString).appendingPathComponent("config.json"),
        ]
        var isSystemFirst = false
        for path in candidates {
            if let content = env.readFileString(path),
               let data = content.data(using: .utf8),
               let json = try? JSONValue.decode(from: data),
               json["shimMode"]?.stringValue == "system_first" {
                isSystemFirst = true
                break
            }
        }
        guard isSystemFirst else { return context }

        let shimKey = normalizeCommandPath(shimDir).trimmingCharacters(in: CharacterSet(charactersIn: "/"))
        var filteredEnv = context.env
        if let rawPath = context.env["PATH"] {
            let kept = rawPath
                .split(separator: ":")
                .map(String.init)
                .filter { normalizeCommandPath($0).trimmingCharacters(in: CharacterSet(charactersIn: "/")) != shimKey }
            filteredEnv["PATH"] = kept.joined(separator: ":")
        }
        let commandName = (context.resolvedCommandPath as NSString).lastPathComponent
        guard let nextResolved = env.resolveCommand(commandName, filteredEnv) else {
            return context
        }
        return ProviderMaintenanceResolutionContext(
            binaryPath: context.binaryPath,
            resolvedCommandPath: nextResolved,
            realCommandPath: env.realPath(nextResolved),
            env: context.env
        )
    }

    private static func resolveMiseMaintenance(
        provider: T3ProviderKind,
        packageName: String?,
        miseTool: String?,
        context: ProviderMaintenanceResolutionContext,
        env: ProviderMaintenanceEnvironment
    ) async -> ProviderMaintenanceCapabilities? {
        let commandPaths = [context.resolvedCommandPath, context.realCommandPath]
        let isShim = isMiseExecutablePath(context.realCommandPath)
        let isWrapper: Bool = {
            guard let script = env.readFileString(context.realCommandPath) else { return false }
            return script.hasPrefix("#!") && (script.contains("mise x") || script.contains("mise exec"))
        }()
        let looksMise = isShim
            || commandPaths.contains(where: { isMiseCommandPath($0, env: context.env) })
            || isWrapper

        let manual = makeManualOnlyCapabilities(
            provider: provider,
            packageName: packageName,
            installPath: context.realCommandPath
        )

        guard let miseTool else {
            return looksMise ? manual : nil
        }

        let commandName = ((context.resolvedCommandPath as NSString).lastPathComponent as NSString).deletingPathExtension.lowercased()
        if isShim && commandName != miseTool {
            return manual
        }
        guard let misePath = env.resolveCommand("mise", context.env) ?? (isShim ? context.realCommandPath : nil) else {
            return looksMise ? manual : nil
        }
        let whichOut = ProviderInstanceConfig.nonEmpty(await env.runProbe(misePath, ["which", miseTool], context.env, [0], 6))
        let resolvedBinaryPath = whichOut.map { env.realPath($0) }
        guard let binaryPath = isShim ? resolvedBinaryPath : context.realCommandPath else {
            return manual
        }
        let binaryNorm = normalizeCommandPath(binaryPath)
        let runsBinary = resolvedBinaryPath.map { normalizeCommandPath($0) == binaryNorm } ?? false

        guard let listing = await env.runProbe(misePath, ["ls", "--json", "--installed", miseTool], context.env, [0], 8) else {
            return runsBinary ? manual : (looksMise ? manual : nil)
        }
        let installs = parseMiseToolInstalls(listing: listing, miseTool: miseTool)
        let owning = installs.filter { install in
            let realInstall = normalizeCommandPath(env.realPath(install.installPath)).trimmingCharacters(in: CharacterSet(charactersIn: "/"))
            return binaryNorm.hasPrefix(realInstall + "/")
        }
        if owning.isEmpty {
            return looksMise ? manual : nil
        }
        guard runsBinary,
              let activeLatest = owning.first(where: { $0.active && $0.requestedVersion == "latest" }) else {
            return manual
        }
        if !isShim {
            let toolDir = (activeLatest.installPath as NSString).deletingLastPathComponent
            let latestDirs = [toolDir, env.realPath(toolDir)].map {
                normalizeCommandPath(($0 as NSString).appendingPathComponent("latest")).trimmingCharacters(in: CharacterSet(charactersIn: "/"))
            }
            let resolvedNorm = normalizeCommandPath(context.resolvedCommandPath)
            guard latestDirs.contains(where: { resolvedNorm.hasPrefix($0 + "/") }) else {
                return manual
            }
        }
        var configuredTool = miseTool
        if let allListing = await env.runProbe(misePath, ["ls", "--json", "--installed"], context.env, [0], 8),
           let data = allListing.data(using: .utf8),
           let json = try? JSONValue.decode(from: data),
           let obj = json.objectValue {
            for (toolKey, val) in obj {
                if val.arrayValue?.contains(where: { $0["install_path"]?.stringValue == activeLatest.installPath }) == true {
                    configuredTool = toolKey
                    break
                }
            }
        }
        return makeCapabilities(
            provider: provider,
            packageName: packageName,
            updateExecutable: misePath,
            updateArgs: ["upgrade", configuredTool],
            updateLockKey: "mise",
            updateCommand: "mise upgrade \(configuredTool)",
            env: context.env,
            latestVersion: nil,
            latestVersionCacheKey: ["mise", misePath, miseTool, environmentCacheKey(context.env)].joined(separator: "\0"),
            lookupLatestVersion: {
                guard let latest = await env.runProbe(misePath, ["latest", miseTool], context.env, [0], 10) else {
                    return nil
                }
                let trimmed = latest.trimmingCharacters(in: .whitespacesAndNewlines)
                return trimmed.isEmpty || trimmed.rangeOfCharacter(from: .whitespacesAndNewlines) != nil ? nil : trimmed
            }
        )
    }

    private struct MiseInstallRecord {
        var installPath: String
        var requestedVersion: String?
        var active: Bool
    }

    private static func parseMiseToolInstalls(listing: String, miseTool: String) -> [MiseInstallRecord] {
        guard let data = listing.data(using: .utf8),
              let json = try? JSONValue.decode(from: data) else {
            return []
        }
        let arr: [JSONValue]
        if let direct = json.arrayValue {
            arr = direct
        } else if let obj = json.objectValue, obj.keys.allSatisfy({ $0 == miseTool }) {
            arr = obj[miseTool]?.arrayValue ?? []
        } else {
            return []
        }
        return arr.compactMap { item in
            guard let installPath = ProviderInstanceConfig.nonEmpty(item["install_path"]?.stringValue) else { return nil }
            return MiseInstallRecord(
                installPath: installPath,
                requestedVersion: item["requested_version"]?.stringValue,
                active: item["active"]?.boolValue ?? false
            )
        }
    }

    private static func resolveMacPortsOwner(
        context: ProviderMaintenanceResolutionContext,
        env: ProviderMaintenanceEnvironment
    ) async -> String? {
        let commandPaths = Array(Set([context.resolvedCommandPath, context.realCommandPath]))
        var portPaths: Set<String> = []
        for path in commandPaths {
            var dir = (path as NSString).deletingLastPathComponent
            while !dir.isEmpty {
                portPaths.insert((dir as NSString).appendingPathComponent("bin/port"))
                let parent = (dir as NSString).deletingLastPathComponent
                if parent == dir { break }
                dir = parent
            }
        }
        for portPath in portPaths.sorted() where env.fileExists(portPath) {
            let prefixDir = ((portPath as NSString).deletingLastPathComponent as NSString).deletingLastPathComponent
            let prefixNorm = normalizeCommandPath(prefixDir).trimmingCharacters(in: CharacterSet(charactersIn: "/")) + "/"
            let owned = commandPaths.filter { normalizeCommandPath($0).hasPrefix(prefixNorm) }
            guard !owned.isEmpty else { continue }
            guard let output = await env.runProbe(portPath, ["provides"] + owned, context.env, [0], 8) else {
                return ""
            }
            if let range = output.range(of: "is provided by: ") {
                let tail = output[range.upperBound...]
                let name = tail.split(whereSeparator: \.isWhitespace).first.map(String.init) ?? ""
                return name
            }
        }
        return nil
    }

    private static func resolveHomebrewMaintenance(
        provider: T3ProviderKind,
        packageName: String?,
        ownership: ProviderHomebrewOwnership,
        context: ProviderMaintenanceResolutionContext,
        env: ProviderMaintenanceEnvironment
    ) async -> ProviderMaintenanceCapabilities? {
        let kegBrew = (ownership.prefix as NSString).appendingPathComponent("bin/brew")
        guard let brewPath = env.fileExists(kegBrew) ? kegBrew : env.resolveCommand("brew", context.env) else {
            return nil
        }
        guard let rawPrefix = ProviderInstanceConfig.nonEmpty(await env.runProbe(brewPath, ["--prefix"], context.env, [0], 6)) else {
            return nil
        }
        let realPrefix = env.realPath(rawPrefix)
        guard normalizeCommandPath(realPrefix) == normalizeCommandPath(ownership.prefix) else {
            return nil
        }
        let args = ownership.kind == .cask ? ["upgrade", "--cask", ownership.name] : ["upgrade", ownership.name]
        return makeCapabilities(
            provider: provider,
            packageName: packageName,
            updateExecutable: brewPath,
            updateArgs: args,
            updateLockKey: "homebrew",
            updateCommand: (["brew"] + args).joined(separator: " "),
            env: context.env,
            latestVersion: nil,
            latestVersionCacheKey: ["homebrew", brewPath, ownership.kind.rawValue, ownership.name].joined(separator: "\0"),
            lookupLatestVersion: {
                guard let info = await env.runProbe(brewPath, ["info", "--json=v2", ownership.name], context.env, [0], 10) else {
                    return nil
                }
                return ProviderCLIMaintenanceParser.parseHomebrewLatestVersion(infoJSON: info, ownership: ownership)
            }
        )
    }

    private static func resolveVitePlusLatestVersion(
        vpPath: String,
        packageName: String,
        lookupEnv: [String: String],
        env: ProviderMaintenanceEnvironment
    ) async -> String? {
        guard let current = await env.runProbe(vpPath, ["env", "current", "--json"], lookupEnv, [0], 8),
              let data = current.data(using: .utf8),
              let json = try? JSONValue.decode(from: data),
              let node = json["node"],
              node["installed"]?.boolValue == true,
              node["source"]?.stringValue != "system PATH",
              let binPath = ProviderInstanceConfig.nonEmpty(node["bin_path"]?.stringValue),
              binPath.hasPrefix("/") else {
            return nil
        }
        let npmPath = ((binPath as NSString).deletingLastPathComponent as NSString).appendingPathComponent("npm")
        guard let packed = await env.runProbe(npmPath, ["pack", "--dry-run", "--json=false", "--global", "\(packageName)@latest"], lookupEnv, [0], 10) else {
            return nil
        }
        return ProviderCLIMaintenanceParser.parseNpmPackVersion(stdout: packed, packageName: packageName)
    }

    private static func resolvePnpmGlobalLatestVersion(
        pnpmPath: String,
        packageName: String,
        lookupEnv: [String: String],
        env: ProviderMaintenanceEnvironment
    ) async -> String? {
        if let outdated = await env.runProbe(pnpmPath, ["outdated", "-g", "--reporter=silent", "--format", "json", packageName], lookupEnv, [0, 1], 10),
           let map = ProviderCLIMaintenanceParser.parseNpmOutdatedJSON(outdated),
           let latest = map[packageName] {
            return latest
        }
        if let listed = await env.runProbe(pnpmPath, ["ls", "-g", "--reporter=silent", "--depth", "0", "--json", packageName], lookupEnv, [0], 10),
           let version = ProviderCLIMaintenanceParser.parseNpmListVersion(listed, packageName: packageName) {
            return version
        }
        return nil
    }

    private static func resolveNpmGlobalLatestVersion(
        npmPath: String,
        npmPrefix: String,
        packageName: String,
        lookupEnv: [String: String],
        env: ProviderMaintenanceEnvironment
    ) async -> String? {
        var probeEnv = lookupEnv
        if let npmCacheDir = env.npmCacheDir {
            let pkgDirName = packageName.addingPercentEncoding(withAllowedCharacters: .alphanumerics) ?? packageName
            probeEnv["npm_config_cache"] = (npmCacheDir as NSString).appendingPathComponent(pkgDirName)
        }
        guard let outdated = await env.runProbe(npmPath, ["outdated", "-g", "--prefix", npmPrefix, "--json", packageName], probeEnv, [0, 1], 12),
              let map = ProviderCLIMaintenanceParser.parseNpmOutdatedJSON(outdated) else {
            // Do not mask timeouts or registry errors with `npm ls`; let the caller fall back to `npm view` / HTTP registry.
            return nil
        }
        if let latest = map[packageName] {
            return latest
        }
        if let listed = await env.runProbe(npmPath, ["ls", "-g", "--prefix", npmPrefix, "--depth", "0", "--json", packageName], probeEnv, [0, 1], 10),
           let version = ProviderCLIMaintenanceParser.parseNpmListVersion(listed, packageName: packageName) {
            return version
        }
        return nil
    }

    private static func isVoltaPackageInstall(
        context: ProviderMaintenanceResolutionContext,
        packageName: String,
        env: ProviderMaintenanceEnvironment
    ) -> Bool {
        let binDir = (context.resolvedCommandPath as NSString).deletingLastPathComponent
        let voltaHome = (binDir as NSString).deletingLastPathComponent
        var packageDir = (voltaHome as NSString).appendingPathComponent("tools/image/packages")
        for part in packageName.split(separator: "/") {
            packageDir = (packageDir as NSString).appendingPathComponent(String(part))
        }
        guard env.fileExists(packageDir) else { return false }
        let realBase = (context.realCommandPath as NSString).lastPathComponent.lowercased()
        if realBase == "volta-shim" || realBase == "volta-shim.exe" {
            return true
        }
        if let script = env.readFileString(context.realCommandPath)?.trimmingCharacters(in: .whitespacesAndNewlines),
           script.contains("volta run") {
            return true
        }
        return false
    }

    private static func codexStandaloneHome(from path: String) -> String? {
        let norm = path.replacingOccurrences(of: "\\", with: "/")
        guard let range = norm.range(of: "/packages/standalone/", options: .caseInsensitive) else {
            return nil
        }
        return String(norm[..<range.lowerBound])
    }

    private static func openCodeNativeHome(from path: String) -> String? {
        let norm = path.replacingOccurrences(of: "\\", with: "/")
        guard let range = norm.range(of: "/.opencode/bin/", options: .caseInsensitive) else {
            return nil
        }
        return String(norm[..<range.lowerBound])
    }

    private static func readClaudeAutoUpdateChannel(env: ProviderMaintenanceEnvironment) -> String {
        let settingsPath = (env.userHome as NSString).appendingPathComponent(".claude/settings.json")
        if let raw = env.readFileString(settingsPath),
           let data = raw.data(using: .utf8),
           let json = try? JSONValue.decode(from: data),
           json["autoUpdatesChannel"]?.stringValue == "stable" {
            return "stable"
        }
        return "latest"
    }

    private static func environmentCacheKey(_ env: [String: String]) -> String {
        let filtered = env
            .filter { !$0.key.hasPrefix("CLAUDE") && $0.key != "ELECTRON_RUN_AS_NODE" }
            .sorted { $0.key < $1.key }
        let payload = filtered.map { "\($0.key)=\($0.value)" }.joined(separator: "\n")
        let digest = SHA256.hash(data: Data(payload.utf8))
        return digest.map { String(format: "%02x", $0) }.joined()
    }

    static func createVersionAdvisory(
        currentVersion: String?,
        latestVersion: String?,
        capabilities: ProviderMaintenanceCapabilities,
        checkedAt: Date? = Date()
    ) -> ProviderVersionAdvisory {
        let normalizedCurrent = ProviderInstanceConfig.nonEmpty(currentVersion)
        let normalizedLatest = ProviderInstanceConfig.nonEmpty(latestVersion)
        let updateAction = resolveLatestUpdateAction(capabilities: capabilities, latestVersion: normalizedLatest)
        let canUpdate = updateAction != nil
        let canInstallVersion = normalizedLatest.flatMap {
            makeTargetedUpdateAction(capabilities: capabilities, version: $0)
        } != nil
        let updateCommand = updateAction?.command ?? capabilities.manualCommand

        guard let normalizedCurrent,
              let normalizedLatest,
              let currentSemver = SemVer.parse(normalizedCurrent),
              let latestSemver = SemVer.parse(normalizedLatest) else {
            return ProviderVersionAdvisory(
                status: .unknown,
                currentVersion: normalizedCurrent,
                latestVersion: normalizedLatest,
                updateCommand: updateCommand,
                canUpdate: canUpdate,
                canInstallVersion: canInstallVersion,
                checkedAt: checkedAt,
                message: nil
            )
        }

        if currentSemver < latestSemver {
            let message: String
            if canUpdate {
                message = L(
                    "Version \(latestSemver.description) is available. Update automatically in one click.",
                    "发现新版本 \(latestSemver.description)，支持一键自动安装更新。"
                )
            } else if let installPath = capabilities.installPath {
                message = L(
                    "Version \(latestSemver.description) is out (\(installPath)). Update it using the tool that installed it.",
                    "发现新版本 \(latestSemver.description)（\(installPath)），请使用原安装工具更新。"
                )
            } else {
                message = L(
                    "Version \(latestSemver.description) is out. Update it using the tool that installed it.",
                    "发现新版本 \(latestSemver.description)，请使用原安装工具更新。"
                )
            }
            return ProviderVersionAdvisory(
                status: .behindLatest,
                currentVersion: currentSemver.description,
                latestVersion: latestSemver.description,
                updateCommand: updateCommand,
                canUpdate: canUpdate,
                canInstallVersion: canInstallVersion,
                checkedAt: checkedAt,
                message: message
            )
        }

        return ProviderVersionAdvisory(
            status: .current,
            currentVersion: currentSemver.description,
            latestVersion: latestSemver.description,
            updateCommand: updateCommand,
            canUpdate: canUpdate,
            canInstallVersion: canInstallVersion,
            checkedAt: checkedAt,
            message: nil
        )
    }
}

// MARK: - Maintenance Service (Version Probing, Advisory Enrichment & Locked Update Execution)

actor ProviderCLIMaintenanceService {
    static let shared = ProviderCLIMaintenanceService()

    private struct BinaryVersionCacheEntry {
        var fileSize: Int64
        var modifiedAtEpoch: TimeInterval
        var version: String?
    }

    private let env: ProviderMaintenanceEnvironment
    private let latestVersionCache = ProviderLatestVersionCache()
    private var binaryVersionCache: [String: BinaryVersionCacheEntry] = [:]
    private var activeInstanceIDs: Set<String> = []
    private var activeLockKeys: [String: [CheckedContinuation<Void, Never>]] = [:]
    private var latestUpdateStateByInstanceID: [String: ProviderCLIUpdateState] = [:]

    init(environment: ProviderMaintenanceEnvironment = .live) {
        self.env = environment
    }

    // MARK: Installed CLI Version Probing

    func resolveInstalledVersion(
        for kind: T3ProviderKind,
        executablePath: String?,
        configEnvironment: [String: String] = [:]
    ) async -> String? {
        guard !AppEnvironment.isAppStore,
              !kind.isHTTPAPI,
              let rawPath = ProviderInstanceConfig.nonEmpty(executablePath),
              !rawPath.hasPrefix("http://"),
              !rawPath.hasPrefix("https://") else {
            return nil
        }

        var probeEnv = env.baseEnvironment()
        probeEnv["MISE_OFFLINE"] = "1"
        for (k, v) in configEnvironment {
            probeEnv[k] = v
        }

        guard let resolvedPath = env.resolveCommand(rawPath, probeEnv) else {
            return nil
        }
        let realPath = env.realPath(resolvedPath)

        let attrs = try? FileManager.default.attributesOfItem(atPath: realPath)
        let size = (attrs?[.size] as? NSNumber)?.int64Value ?? -1
        let mtime = (attrs?[.modificationDate] as? Date)?.timeIntervalSince1970 ?? -1

        if let cached = binaryVersionCache[realPath],
           cached.fileSize == size,
           abs(cached.modifiedAtEpoch - mtime) < 0.001 {
            return cached.version
        }

        var detected: String?
        if let stdout = await env.runProbe(resolvedPath, ["--version"], probeEnv, [0], 8.0) {
            detected = ProviderCLIMaintenanceParser.parseVersionLine(stdout)
        }
        if detected == nil, let pkgVersion = readAdjacentNpmPackageVersion(realCommandPath: realPath) {
            detected = pkgVersion
        }

        binaryVersionCache[realPath] = BinaryVersionCacheEntry(
            fileSize: size,
            modifiedAtEpoch: mtime,
            version: detected
        )
        return detected
    }

    private func readAdjacentNpmPackageVersion(realCommandPath: String) -> String? {
        let slashPath = realCommandPath.replacingOccurrences(of: "\\", with: "/")
        let parts = slashPath.split(separator: "/", omittingEmptySubsequences: false).map(String.init)
        guard let nmIdx = parts.lastIndex(of: "node_modules"), nmIdx + 1 < parts.count else {
            return nil
        }
        let pkgSpan = parts[nmIdx + 1].hasPrefix("@") ? 2 : 1
        guard nmIdx + pkgSpan < parts.count else { return nil }
        let pkgJSONPath = (parts[...(nmIdx + pkgSpan)] + ["package.json"]).joined(separator: "/")
        guard let content = env.readFileString(pkgJSONPath),
              let data = content.data(using: .utf8),
              let json = try? JSONValue.decode(from: data),
              let raw = ProviderInstanceConfig.nonEmpty(json["version"]?.stringValue) else {
            return nil
        }
        return ProviderCLIMaintenanceParser.parseVersionLine(raw)
    }

    func invalidateInstalledVersionCache(for executablePath: String?) {
        guard let rawPath = ProviderInstanceConfig.nonEmpty(executablePath) else { return }
        let baseEnv = env.baseEnvironment()
        let resolved = env.resolveCommand(rawPath, baseEnv) ?? rawPath
        let real = env.realPath(resolved)
        binaryVersionCache.removeValue(forKey: resolved)
        binaryVersionCache.removeValue(forKey: real)
    }

    func invalidateAllVersionCaches() async {
        binaryVersionCache.removeAll()
        await latestVersionCache.invalidateAll()
    }

    func currentUpdateState(for instanceID: String) -> ProviderCLIUpdateState? {
        latestUpdateStateByInstanceID[instanceID]
    }

    // MARK: Health Enrichment (Installed Version + Latest Advisory)

    func enrichHealthStatus(
        _ status: ProviderHealthStatus,
        config: ProviderInstanceConfig,
        checkUpdates: Bool,
        forceRefresh: Bool = false
    ) async -> ProviderHealthStatus {
        var enriched = status
        if let savedUpdate = latestUpdateStateByInstanceID[config.id] {
            enriched.updateState = savedUpdate
        }
        guard status.isInstalled, !config.kind.isHTTPAPI else {
            return enriched
        }

        // OpenCode can point at an external HTTP server whose executablePath is an HTTP URL.
        let cliPath: String?
        if let exe = ProviderInstanceConfig.nonEmpty(status.executablePath),
           !exe.hasPrefix("http://"),
           !exe.hasPrefix("https://") {
            cliPath = exe
        } else if config.kind == .opencode {
            cliPath = ProviderInstanceConfig.expandTildePath(config.executablePath)
                ?? env.resolveCommand("opencode", env.baseEnvironment())
        } else {
            cliPath = nil
        }

        var installedVer = ProviderInstanceConfig.nonEmpty(status.installedVersion)
            ?? (status.executablePath == cliPath ? ProviderInstanceConfig.nonEmpty(status.version) : nil)
        if installedVer == nil, let cliPath {
            installedVer = await resolveInstalledVersion(
                for: config.kind,
                executablePath: cliPath,
                configEnvironment: config.environmentOverrides
            )
        }
        if let installedVer {
            enriched.installedVersion = installedVer
            if ProviderInstanceConfig.nonEmpty(enriched.version) == nil {
                enriched.version = installedVer
            }
        }

        let capabilities = await ProviderMaintenanceResolver.resolveCapabilities(
            kind: config.kind,
            executablePath: cliPath,
            installedVersion: installedVer,
            configEnvironment: config.environmentOverrides,
            env: env
        )

        guard checkUpdates, let installedVer else {
            enriched.versionAdvisory = ProviderMaintenanceResolver.createVersionAdvisory(
                currentVersion: installedVer,
                latestVersion: nil,
                capabilities: capabilities,
                checkedAt: nil
            )
            return enriched
        }

        let cacheKey = capabilities.latestVersionCacheKey
            ?? capabilities.packageName.map { "npm:\($0)" }
            ?? "provider:\(config.kind.rawValue)"

        if forceRefresh {
            var keysToDrop = [cacheKey]
            if let pkg = capabilities.packageName {
                keysToDrop.append(pkg)
            }
            await latestVersionCache.invalidate(keys: keysToDrop)
        }

        let latestVersion: String?
        if let lookup = capabilities.lookupLatestVersion {
            latestVersion = await latestVersionCache.cached(key: cacheKey, fresh: forceRefresh, lookup: lookup)
        } else {
            latestVersion = capabilities.latestVersion
        }

        enriched.versionAdvisory = ProviderMaintenanceResolver.createVersionAdvisory(
            currentVersion: installedVer,
            latestVersion: latestVersion,
            capabilities: capabilities,
            checkedAt: Date()
        )
        return enriched
    }

    // MARK: One-Click / Automatic Update Execution

    func updateProvider(
        config: ProviderInstanceConfig,
        currentStatus: ProviderHealthStatus?,
        targetVersion: String? = nil,
        onStateChange: @escaping @Sendable (ProviderCLIUpdateState) async -> Void = { _ in }
    ) async -> ProviderCLIUpdateState {
        if activeInstanceIDs.contains(config.id) {
            return ProviderCLIUpdateState(
                status: .failed,
                startedAt: Date(),
                finishedAt: Date(),
                message: L("An update is already running for this provider.", "该 Provider 已有一个更新任务正在进行中。")
            )
        }

        let initialPath = ProviderInstanceConfig.nonEmpty(currentStatus?.executablePath)
            ?? ProviderInstanceConfig.expandTildePath(config.executablePath)
            ?? ProviderMaintenanceResolver.definition(for: config.kind).npmPackageNames.first.flatMap { _ in nil }
            ?? defaultExecutableCandidate(for: config.kind)
        let knownInstalledVersion: String?
        if let existing = currentStatus?.effectiveInstalledVersion {
            knownInstalledVersion = existing
        } else {
            knownInstalledVersion = await resolveInstalledVersion(
                for: config.kind,
                executablePath: initialPath,
                configEnvironment: config.environmentOverrides
            )
        }
        let initialCapabilities = await ProviderMaintenanceResolver.resolveCapabilities(
            kind: config.kind,
            executablePath: initialPath,
            installedVersion: knownInstalledVersion,
            configEnvironment: config.environmentOverrides,
            env: env
        )
        guard let initialAction = initialCapabilities.update else {
            let state = ProviderCLIUpdateState(
                status: .failed,
                startedAt: Date(),
                finishedAt: Date(),
                message: L(
                    "This CLI installation cannot be updated automatically. Run the manual update command instead.",
                    "当前安装方式不支持一键自动更新，请使用手动更新命令。"
                )
            )
            latestUpdateStateByInstanceID[config.id] = state
            await onStateChange(state)
            return state
        }

        activeInstanceIDs.insert(config.id)
        defer { activeInstanceIDs.remove(config.id) }

        let startedAt = Date()
        if activeLockKeys[initialAction.lockKey] != nil {
            let queued = ProviderCLIUpdateState(
                status: .queued,
                startedAt: startedAt,
                message: L("Waiting for another provider update to finish…", "正在等待同源更新任务完成…")
            )
            latestUpdateStateByInstanceID[config.id] = queued
            await onStateChange(queued)
        }

        await acquireLock(key: initialAction.lockKey)
        defer { releaseLock(key: initialAction.lockKey) }

        await recordAndEmit(
            instanceID: config.id,
            state: ProviderCLIUpdateState(
                status: .running,
                startedAt: startedAt,
                message: L("Checking latest version…", "正在检查最新版本…")
            ),
            onStateChange: onStateChange
        )

        let freshCapabilities = await ProviderMaintenanceResolver.resolveCapabilities(
            kind: config.kind,
            executablePath: initialPath,
            installedVersion: knownInstalledVersion,
            configEnvironment: config.environmentOverrides,
            env: env
        )
        guard let freshAction = freshCapabilities.update,
              freshAction.lockKey == initialAction.lockKey else {
            let failed = ProviderCLIUpdateState(
                status: .failed,
                startedAt: startedAt,
                finishedAt: Date(),
                message: L("Provider installation changed. Refresh and try again.", "Provider 安装路径发生变化，请刷新状态后重试。")
            )
            await recordAndEmit(instanceID: config.id, state: failed, onStateChange: onStateChange)
            return failed
        }

        let candidateVersion: String?
        if let targetVersion {
            candidateVersion = targetVersion
        } else if let lookup = freshCapabilities.lookupLatestVersion {
            let cacheKey = freshCapabilities.latestVersionCacheKey ?? "provider:\(config.kind.rawValue)"
            await latestVersionCache.invalidate(keys: [cacheKey])
            candidateVersion = await latestVersionCache.cached(key: cacheKey, fresh: true, lookup: lookup)
        } else {
            candidateVersion = freshCapabilities.latestVersion
        }

        let resolvedAction: ProviderMaintenanceCommandAction?
        if let targetVersion {
            if let targeted = ProviderMaintenanceResolver.makeTargetedUpdateAction(
                capabilities: freshCapabilities,
                version: targetVersion
            ) {
                resolvedAction = targeted
            } else if let targetSemver = SemVer.parse(targetVersion) {
                // Native/Homebrew/mise updaters cannot pin an arbitrary version, so allow upgrading
                // to latest when the requested target matches the current latest release.
                let latestForCheck: String?
                if let lookup = freshCapabilities.lookupLatestVersion {
                    let cacheKey = freshCapabilities.latestVersionCacheKey ?? "provider:\(config.kind.rawValue)"
                    await latestVersionCache.invalidate(keys: [cacheKey])
                    latestForCheck = await latestVersionCache.cached(key: cacheKey, fresh: true, lookup: lookup)
                } else {
                    latestForCheck = freshCapabilities.latestVersion
                }
                if let latestForCheck,
                   let latestSemver = SemVer.parse(latestForCheck),
                   targetSemver == latestSemver {
                    resolvedAction = ProviderMaintenanceResolver.resolveLatestUpdateAction(
                        capabilities: freshCapabilities,
                        latestVersion: latestForCheck
                    )
                } else {
                    resolvedAction = nil
                }
            } else {
                resolvedAction = nil
            }
        } else {
            resolvedAction = ProviderMaintenanceResolver.resolveLatestUpdateAction(
                capabilities: freshCapabilities,
                latestVersion: candidateVersion
            )
        }
        guard let commandToRun = resolvedAction else {
            let failed = ProviderCLIUpdateState(
                status: .failed,
                startedAt: startedAt,
                finishedAt: Date(),
                message: L("Could not construct an update command for this installation.", "无法为当前安装构造更新命令。")
            )
            await recordAndEmit(instanceID: config.id, state: failed, onStateChange: onStateChange)
            return failed
        }

        if targetVersion == nil,
           let candidateVersion,
           let candidateSemver = SemVer.parse(candidateVersion),
           let freshInstalled = await resolveInstalledVersion(
               for: config.kind,
               executablePath: initialPath,
               configEnvironment: config.environmentOverrides
           ),
           let installedSemver = SemVer.parse(freshInstalled),
           installedSemver >= candidateSemver {
            let already = ProviderCLIUpdateState(
                status: .succeeded,
                startedAt: startedAt,
                finishedAt: Date(),
                message: L(
                    "Already up to date (v\(freshInstalled)).",
                    "已是最新版本（v\(freshInstalled)）。"
                )
            )
            await recordAndEmit(instanceID: config.id, state: already, onStateChange: onStateChange)
            return already
        }

        await recordAndEmit(
            instanceID: config.id,
            state: ProviderCLIUpdateState(
                status: .running,
                startedAt: startedAt,
                message: L("Running \(commandToRun.shortDescription)…", "正在执行 \(commandToRun.shortDescription)…")
            ),
            onStateChange: onStateChange
        )

        let instanceID = config.id
        let result = await env.runUpdateCommand(commandToRun) { [weak self] progressLine in
            await self?.recordAndEmit(
                instanceID: instanceID,
                state: ProviderCLIUpdateState(
                    status: .running,
                    startedAt: startedAt,
                    message: progressLine
                ),
                onStateChange: onStateChange
            )
        }

        let finishedAt = Date()
        let combinedOutput = ProviderCLIMaintenanceParser.combinedCommandOutput(result)
        if result.exitCode != 0 {
            let failed = ProviderCLIUpdateState(
                status: .failed,
                startedAt: startedAt,
                finishedAt: finishedAt,
                message: ProviderCLIMaintenanceParser.failureMessage(for: result),
                output: combinedOutput
            )
            await recordAndEmit(instanceID: config.id, state: failed, onStateChange: onStateChange)
            return failed
        }

        await recordAndEmit(
            instanceID: config.id,
            state: ProviderCLIUpdateState(
                status: .running,
                startedAt: startedAt,
                message: L("Verifying installed version…", "正在验证安装后的版本…")
            ),
            onStateChange: onStateChange
        )

        invalidateInstalledVersionCache(for: initialPath)
        if let cacheKey = freshCapabilities.latestVersionCacheKey {
            await latestVersionCache.invalidate(keys: [cacheKey])
        }

        let postInstalled = await resolveInstalledVersion(
            for: config.kind,
            executablePath: initialPath,
            configEnvironment: config.environmentOverrides
        )

        guard let postInstalled else {
            let unchanged = ProviderCLIUpdateState(
                status: .unchanged,
                startedAt: startedAt,
                finishedAt: Date(),
                message: L(
                    "Update command completed, but the installed version could not be verified.",
                    "更新命令已执行完成，但暂无法验证当前版本号。"
                ),
                output: combinedOutput
            )
            await recordAndEmit(instanceID: config.id, state: unchanged, onStateChange: onStateChange)
            return unchanged
        }

        if let targetVersion,
           let targetSemver = SemVer.parse(targetVersion),
           let postSemver = SemVer.parse(postInstalled),
           postSemver < targetSemver {
            let unchanged = ProviderCLIUpdateState(
                status: .unchanged,
                startedAt: startedAt,
                finishedAt: Date(),
                message: L(
                    "Update completed, but version v\(postInstalled) is still active (expected v\(targetVersion)).",
                    "更新已执行，但当前生效版本仍为 v\(postInstalled)（期望 v\(targetVersion)）。"
                ),
                output: combinedOutput
            )
            await recordAndEmit(instanceID: config.id, state: unchanged, onStateChange: onStateChange)
            return unchanged
        }

        if let candidateVersion,
           let candSemver = SemVer.parse(candidateVersion),
           let postSemver = SemVer.parse(postInstalled),
           postSemver < candSemver {
            let unchanged = ProviderCLIUpdateState(
                status: .unchanged,
                startedAt: startedAt,
                finishedAt: Date(),
                message: L(
                    "Update completed, but v\(postInstalled) is still behind v\(candidateVersion).",
                    "更新命令已完成，但当前版本 v\(postInstalled) 仍低于 v\(candidateVersion)。"
                ),
                output: combinedOutput
            )
            await recordAndEmit(instanceID: config.id, state: unchanged, onStateChange: onStateChange)
            return unchanged
        }

        let succeeded = ProviderCLIUpdateState(
            status: .succeeded,
            startedAt: startedAt,
            finishedAt: Date(),
            message: L(
                "Updated to v\(postInstalled).",
                "已成功更新至 v\(postInstalled)。"
            ),
            output: combinedOutput
        )
        await recordAndEmit(instanceID: config.id, state: succeeded, onStateChange: onStateChange)
        return succeeded
    }

    private func recordAndEmit(
        instanceID: String,
        state: ProviderCLIUpdateState,
        onStateChange: @Sendable (ProviderCLIUpdateState) async -> Void
    ) async {
        latestUpdateStateByInstanceID[instanceID] = state
        await onStateChange(state)
    }

    private func defaultExecutableCandidate(for kind: T3ProviderKind) -> String? {
        switch kind {
        case .agy: return "agy"
        case .codex: return "codex"
        case .claude: return "claude"
        case .opencode: return "opencode"
        case .pi: return "pi"
        case .grok: return "grok"
        case .kiro: return "kiro-cli"
        case .fx: return "fx"
        case .codebuddy: return "codebuddy"
        case .acpCustom, .openAIAPI, .anthropicAPI: return nil
        }
    }

    private func acquireLock(key: String) async {
        if activeLockKeys[key] == nil {
            activeLockKeys[key] = []
            return
        }
        await withCheckedContinuation { continuation in
            activeLockKeys[key, default: []].append(continuation)
        }
    }

    private func releaseLock(key: String) {
        guard var waiters = activeLockKeys[key] else { return }
        if waiters.isEmpty {
            activeLockKeys.removeValue(forKey: key)
        } else {
            let next = waiters.removeFirst()
            activeLockKeys[key] = waiters
            next.resume()
        }
    }
}
