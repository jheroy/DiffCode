import Darwin
import Foundation

// MARK: - OpenCode v2 Driver (HTTP REST + SSE)

/// Pure-Swift driver targeting OpenCode v2 (`opencode serve --hostname=127.0.0.1 --port=<ephemeralPort>`
/// + `OPENCODE_SERVER_PASSWORD` HTTP Basic auth + `URLSession` REST & SSE stream).
final class OpenCodeDriver: T3ProviderDriver, @unchecked Sendable {
    let kind: T3ProviderKind = .opencode
    let transportKind: ProviderTransportKind = .httpSse
    var nativeCapabilities: ProviderNativeCapabilities {
        ProviderNativeCapabilities(
            supportsNativeFork: true,
            supportsNativeForkFromTurn: true,
            supportsNativeRollback: true,
            supportsForkWhileRunning: false
        )
    }

    private let searchPathsOverride: [String]?

    init(searchPaths: [String]? = nil) {
        self.searchPathsOverride = searchPaths
    }

    func resolveExecutablePath(config: ProviderInstanceConfig) -> String? {
        guard !AppEnvironment.isAppStore else { return nil }
        if let explicit = ProviderInstanceConfig.expandTildePath(config.executablePath) {
            return FileManager.default.isExecutableFile(atPath: explicit) ? explicit : nil
        }
        return LocalAgentEnvironment.resolve(executable: "opencode", searchPaths: searchPathsOverride)
    }

    func probeHealth(config: ProviderInstanceConfig) async -> ProviderHealthStatus {
        guard !AppEnvironment.isAppStore else {
            return ProviderHealthStatus(
                provider: .opencode,
                instanceID: config.id,
                isInstalled: false,
                isAuthenticated: false,
                transportKind: .httpSse,
                activeAuthMethod: config.authMethod,
                detail: ProviderDriverError.unavailableInAppStore.errorDescription
            )
        }
        if let endpoint = config.endpointURL {
            return ProviderHealthStatus(
                provider: .opencode,
                instanceID: config.id,
                isInstalled: true,
                isAuthenticated: true,
                executablePath: endpoint.absoluteString,
                transportKind: .httpSse,
                activeAuthMethod: config.authMethod,
                detail: "External OpenCode server configured."
            )
        }
        guard let exe = resolveExecutablePath(config: config) else {
            return ProviderHealthStatus(
                provider: .opencode,
                instanceID: config.id,
                isInstalled: false,
                isAuthenticated: false,
                transportKind: .httpSse,
                activeAuthMethod: config.authMethod,
                detail: "OpenCode CLI (opencode) was not found in PATH."
            )
        }
        return ProviderHealthStatus(
            provider: .opencode,
            instanceID: config.id,
            isInstalled: true,
            isAuthenticated: true,
            executablePath: exe,
            transportKind: .httpSse,
            activeAuthMethod: config.authMethod
        )
    }

    func listModels(config: ProviderInstanceConfig, cwd: URL?) async throws -> [ProviderModelDescriptor] {
        guard !AppEnvironment.isAppStore else {
            throw ProviderDriverError.unavailableInAppStore
        }
        let workDir = cwd ?? FileManager.default.temporaryDirectory

        // OpenCode v2.4+ CLI exposes slugs via `opencode models`, while `opencode api model.list`
        // and `/api/model` expose full model metadata including reasoning `variants`.
        var merged: [ProviderModelDescriptor] = []
        var seen: Set<String> = []
        if config.endpointURL == nil,
           config.environmentOverrides.isEmpty,
           let exe = resolveExecutablePath(config: config),
           let apiModels = try? await listModelsViaAPI(executable: exe, config: config, cwd: workDir),
           !apiModels.isEmpty {
            for model in apiModels where seen.insert(model.id).inserted {
                merged.append(model)
            }
        }

        if merged.isEmpty {
            let conn = try await connectOrSpawnServer(config: config, cwd: workDir)
            defer {
                Task { await conn.close() }
            }
            let query = [URLQueryItem(name: "location[directory]", value: workDir.path)]
            // A freshly spawned local `opencode serve` initializes its provider/model catalog asynchronously (~0.5–1.5s).
            let maxModelAttempts = (config.endpointURL == nil) ? 8 : 1
            for attempt in 0..<maxModelAttempts {
                if let data = try? await conn.get(path: "/api/model", queryItems: query),
                   let json = try? JSONValue.decode(from: data) {
                    let parsed = Self.parseProviderModels(from: json)
                    if !parsed.isEmpty {
                        for model in parsed where seen.insert(model.id).inserted {
                            merged.append(model)
                        }
                        break
                    }
                }
                if attempt + 1 < maxModelAttempts {
                    try? await Task.sleep(nanoseconds: 250_000_000)
                }
            }
            for apiPath in ["/api/provider", "/api/config"] {
                if let data = try? await conn.get(path: apiPath, queryItems: query),
                   let json = try? JSONValue.decode(from: data) {
                    for model in Self.parseProviderModels(from: json) where seen.insert(model.id).inserted {
                        merged.append(model)
                    }
                }
            }
            // Do not fall back to local `opencode models` CLI when pointing at a remote gateway endpoint.
            if config.endpointURL == nil, let exe = resolveExecutablePath(config: config),
               let cliModels = try? await listModelsViaCLI(executable: exe, config: config, cwd: workDir) {
                for model in cliModels where seen.insert(model.id).inserted {
                    merged.append(model)
                }
            }
        }

        return merged
    }

    private func listModelsViaAPI(
        executable: String,
        config: ProviderInstanceConfig,
        cwd: URL
    ) async throws -> [ProviderModelDescriptor] {
        guard let output = try await runOneShotCLI(
            executable: executable,
            arguments: ["api", "model.list", "--param", "location[directory]=\(cwd.path)"],
            config: config,
            cwd: cwd,
            timeoutSeconds: 5,
            operationName: "opencode api model.list"
        ),
              let data = output.data(using: .utf8),
              let json = try? JSONValue.decode(from: data) else {
            return []
        }
        return Self.parseProviderModels(from: json)
    }

    private func listModelsViaCLI(
        executable: String,
        config: ProviderInstanceConfig,
        cwd: URL
    ) async throws -> [ProviderModelDescriptor] {
        guard let joined = try await runOneShotCLI(
            executable: executable,
            arguments: ["models"],
            config: config,
            cwd: cwd,
            timeoutSeconds: 10,
            operationName: "opencode models"
        ) else {
            return []
        }
        return Self.parseCLIModelsOutput(joined)
    }

    private func runOneShotCLI(
        executable: String,
        arguments: [String],
        config: ProviderInstanceConfig,
        cwd: URL,
        timeoutSeconds: UInt64,
        operationName: String
    ) async throws -> String? {
        let env = Self.buildEnvironment(config: config, serverPassword: config.serverPassword)
        let proc = try InteractiveLineProcess(
            executable: executable,
            arguments: arguments,
            environment: env,
            workingDirectory: cwd
        )
        proc.closeStdin()

        return try await withThrowingTaskGroup(of: String?.self) { group in
            group.addTask {
                var rawLines: [String] = []
                for await data in proc.lines {
                    rawLines.append(String(decoding: data, as: UTF8.self))
                }
                guard proc.terminationStatus == 0 else {
                    return nil
                }
                return rawLines.joined(separator: "\n")
            }
            group.addTask {
                try await Task.sleep(nanoseconds: timeoutSeconds * 1_000_000_000)
                proc.terminate()
                throw ProviderDriverError.timedOut(.opencode, operation: operationName)
            }
            defer {
                group.cancelAll()
                proc.terminate()
            }
            return try await group.next() ?? nil
        }
    }

    func listSlashCommands(config: ProviderInstanceConfig, cwd: URL?) async -> [ProviderSlashCommandDescriptor] {
        guard !AppEnvironment.isAppStore else { return [] }
        let realHome = URL(fileURLWithPath: Sandbox.realHome, isDirectory: true)
        var commandDirs: [URL] = [realHome.appendingPathComponent(".config/opencode/commands", isDirectory: true)]
        var skillDirs: [URL] = [
            realHome.appendingPathComponent(".config/opencode/skills", isDirectory: true),
            realHome.appendingPathComponent(".agents/skills", isDirectory: true),
        ]
        if let cwd {
            commandDirs.append(cwd.appendingPathComponent(".opencode/commands", isDirectory: true))
            skillDirs.append(cwd.appendingPathComponent(".opencode/skills", isDirectory: true))
            skillDirs.append(cwd.appendingPathComponent(".agents/skills", isDirectory: true))
        }

        var remoteCommands: [ProviderSlashCommandDescriptor] = []
        if let endpoint = config.endpointURL {
            let password = Self.resolvedServerPassword(config: config, generateIfMissing: false) ?? ""
            let conn = OpenCodeServerConnection(baseURL: endpoint, password: password, ownedProcess: nil)
            for path in ["/command", "/api/command"] {
                guard let data = try? await conn.get(path: path),
                      let json = try? JSONDecoder().decode(JSONValue.self, from: data),
                      let arr = json.arrayValue else { continue }
                for entry in arr {
                    if let name = entry["name"]?.stringValue, !name.isEmpty {
                        remoteCommands.append(ProviderSlashCommandDescriptor(
                            name: name,
                            description: entry["description"]?.stringValue ?? "",
                            source: .providerCommand
                        ))
                    }
                }
                if !remoteCommands.isEmpty { break }
            }
            await conn.close()
        }

        let dirCommands = ProviderRegistry.ProviderCommandDiscovery.scanMarkdownCommands(in: commandDirs)
        let dirSkills = ProviderRegistry.ProviderCommandDiscovery.scanSkillDirectories(skillDirs)
        let builtins: [ProviderSlashCommandDescriptor] = [
            ProviderSlashCommandDescriptor(name: "compact", description: "Compact OpenCode session history"),
            ProviderSlashCommandDescriptor(name: "clear", description: "Start a fresh OpenCode context"),
            ProviderSlashCommandDescriptor(name: "undo", description: "Undo last OpenCode message and file edits"),
            ProviderSlashCommandDescriptor(name: "redo", description: "Redo last undone OpenCode action"),
        ]
        return ProviderRegistry.ProviderCommandDiscovery.merge([remoteCommands, dirCommands, dirSkills, builtins])
    }

    func startSession(
        config: ProviderInstanceConfig,
        cwd: URL,
        resumeSessionID: String?,
        runtimeMode: RuntimeMode,
        modelSelection: ModelSelection?
    ) async throws -> any T3ProviderSession {
        guard !AppEnvironment.isAppStore else {
            throw ProviderDriverError.unavailableInAppStore
        }
        let conn = try await connectOrSpawnServer(config: config, cwd: cwd)
        let session = OpenCodeSession(
            connection: conn,
            cwd: cwd,
            initialRuntimeMode: runtimeMode,
            initialModelSelection: modelSelection
        )
        do {
            try await session.initializeSession(resumeSessionID: resumeSessionID)
            return session
        } catch {
            await session.close()
            throw error
        }
    }

    func forkSession(
        config: ProviderInstanceConfig,
        cwd: URL,
        sourceSessionID: String,
        boundaryTurnID: String?,
        boundaryAssistantMessageID: String?,
        nextUserMessageID: String?,
        runtimeMode: RuntimeMode,
        modelSelection: ModelSelection?
    ) async throws -> (any T3ProviderSession)? {
        switch try await forkThreadSession(
            config: config,
            cwd: cwd,
            sourceSessionID: sourceSessionID,
            boundaryTurnID: boundaryTurnID,
            boundaryAssistantMessageID: boundaryAssistantMessageID,
            nextUserMessageID: nextUserMessageID,
            isForkingFromEarlierTurn: false,
            turnsAfterBoundaryCount: 0,
            isSourceRunning: false,
            runtimeMode: runtimeMode,
            modelSelection: modelSelection
        ) {
        case .session(let session):
            return session
        case .deferredResumeFork, .unsupported:
            return nil
        }
    }

    func forkThreadSession(
        config: ProviderInstanceConfig,
        cwd: URL,
        sourceSessionID: String,
        boundaryTurnID: String?,
        boundaryAssistantMessageID: String?,
        nextUserMessageID: String?,
        isForkingFromEarlierTurn: Bool,
        turnsAfterBoundaryCount: Int,
        isSourceRunning: Bool,
        runtimeMode: RuntimeMode,
        modelSelection: ModelSelection?
    ) async throws -> ProviderNativeForkOutcome {
        guard !AppEnvironment.isAppStore, !isSourceRunning else { return .unsupported }
        let normalizedBefore = TurnHandoverInfo.normalizedNonEmpty(nextUserMessageID)
        if isForkingFromEarlierTurn && turnsAfterBoundaryCount > 0 && normalizedBefore == nil {
            return .unsupported
        }
        let conn = try await connectOrSpawnServer(config: config, cwd: cwd)
        let session = OpenCodeSession(
            connection: conn,
            cwd: cwd,
            initialRuntimeMode: runtimeMode,
            initialModelSelection: modelSelection
        )
        do {
            try await session.initializeFork(
                sourceSessionID: sourceSessionID,
                beforeMessageID: isForkingFromEarlierTurn ? normalizedBefore : nil,
                requireBoundary: isForkingFromEarlierTurn && turnsAfterBoundaryCount > 0
            )
            return .session(session)
        } catch {
            await session.close()
            throw error
        }
    }

    func rollbackSession(
        config: ProviderInstanceConfig,
        cwd: URL,
        sessionID: String,
        beforeTurnID: String?,
        upToAssistantMessageID: String?,
        keptTurnCount: Int,
        totalTurnCount: Int,
        runtimeMode: RuntimeMode,
        modelSelection: ModelSelection?
    ) async throws -> ProviderNativeRollbackOutcome {
        guard keptTurnCount > 0 else {
            return .succeeded(updatedSessionID: nil)
        }
        guard !AppEnvironment.isAppStore,
              let targetMessageID = beforeTurnID?.trimmingCharacters(in: .whitespacesAndNewlines),
              !targetMessageID.isEmpty else {
            return .unsupported
        }
        let conn = try await connectOrSpawnServer(config: config, cwd: cwd)
        let session = OpenCodeSession(
            connection: conn,
            cwd: cwd,
            initialRuntimeMode: runtimeMode,
            initialModelSelection: modelSelection
        )
        let outcome = await session.performRollback(sessionID: sessionID, beforeMessageID: targetMessageID)
        await session.close()
        return outcome
    }

    func deleteSession(
        config: ProviderInstanceConfig,
        sessionID: String,
        childSessionIDs: [String]
    ) async {
        guard !AppEnvironment.isAppStore else { return }
        var seen = Set<String>()
        let targetIDs = ([sessionID] + childSessionIDs).compactMap { raw -> String? in
            let id = raw.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !id.isEmpty,
                  !id.contains("/"),
                  !id.contains("\\"),
                  !id.contains(".."),
                  id != ".",
                  seen.insert(id).inserted else {
                return nil
            }
            return id
        }
        guard !targetIDs.isEmpty else { return }

        let conn: OpenCodeServerConnection
        if let endpoint = config.endpointURL {
            let password = Self.resolvedServerPassword(config: config, generateIfMissing: false) ?? ""
            conn = OpenCodeServerConnection(baseURL: endpoint, password: password, ownedProcess: nil)
        } else {
            guard resolveExecutablePath(config: config) != nil,
                  let spawned = try? await connectOrSpawnServer(
                    config: config,
                    cwd: FileManager.default.temporaryDirectory
                  ) else {
                return
            }
            conn = spawned
        }
        for id in targetIDs {
            let encoded = id.addingPercentEncoding(withAllowedCharacters: .urlPathAllowed) ?? id
            _ = try? await conn.delete(path: "/api/session/\(encoded)")
        }
        await conn.close()
    }

    private func connectOrSpawnServer(config: ProviderInstanceConfig, cwd: URL) async throws -> OpenCodeServerConnection {
        if let endpoint = config.endpointURL {
            let password = Self.resolvedServerPassword(config: config, generateIfMissing: false) ?? ""
            let conn = OpenCodeServerConnection(baseURL: endpoint, password: password, ownedProcess: nil)
            do {
                try await conn.verifyServer()
                return conn
            } catch {
                await conn.close()
                throw error
            }
        }

        guard let exe = resolveExecutablePath(config: config) else {
            throw ProviderDriverError.notInstalled(.opencode, detail: "opencode not found")
        }
        let port = try Self.allocateEphemeralPort()
        let password = Self.resolvedServerPassword(config: config, generateIfMissing: true) ?? Self.generateServerPassword()
        let env = Self.buildEnvironment(config: config, serverPassword: password)

        var args = Self.makeServeArguments(port: port)
        args.append(contentsOf: config.customArguments)
        let proc = try InteractiveLineProcess(
            executable: exe,
            arguments: args,
            environment: env,
            workingDirectory: cwd
        )

        let baseURL: URL
        do {
            baseURL = try await Self.waitForListeningURL(process: proc, fallbackPort: port)
        } catch {
            proc.terminate()
            throw error
        }
        let conn = OpenCodeServerConnection(baseURL: baseURL, password: password, ownedProcess: proc)
        do {
            try await conn.verifyServer()
            return conn
        } catch {
            await conn.close()
            throw error
        }
    }

    static func resolvedServerPassword(config: ProviderInstanceConfig, generateIfMissing: Bool = false) -> String? {
        if let envPass = ProviderInstanceConfig.nonEmpty(config.environmentOverrides["OPENCODE_SERVER_PASSWORD"])
            ?? ProviderInstanceConfig.nonEmpty(config.environmentOverrides["OPENCODE_PASSWORD"]) {
            return envPass
        }
        if let configured = ProviderInstanceConfig.nonEmpty(config.serverPassword) {
            return configured
        }
        return generateIfMissing ? generateServerPassword() : nil
    }

    static func buildEnvironment(config: ProviderInstanceConfig, serverPassword: String? = nil) -> [String: String] {
        var env = LocalAgentEnvironment.environment()
        if let password = ProviderInstanceConfig.nonEmpty(serverPassword)
            ?? ProviderInstanceConfig.nonEmpty(config.serverPassword) {
            env["OPENCODE_SERVER_PASSWORD"] = password
            env["OPENCODE_PASSWORD"] = password
        }
        for (k, v) in config.environmentOverrides {
            env[k] = v
        }
        return env
    }

    private static func waitForListeningURL(process: InteractiveLineProcess, fallbackPort: UInt16) async throws -> URL {
        let fallbackURL = URL(string: "http://127.0.0.1:\(fallbackPort)")!
        return try await withThrowingTaskGroup(of: URL.self) { group in
            group.addTask {
                for await lineData in process.lines {
                    let line = String(decoding: lineData, as: UTF8.self)
                    if let parsed = parseListeningURL(from: line) {
                        return parsed
                    }
                }
                let tail = process.stderrTail
                throw ProviderDriverError.transportClosed(.opencode, tail.isEmpty ? "opencode serve exited before listening" : tail)
            }
            group.addTask {
                try await Task.sleep(nanoseconds: 10_000_000_000)
                return fallbackURL
            }
            let winner = try await group.next()!
            group.cancelAll()
            return winner
        }
    }

    // MARK: Pure OpenCode v2 Helpers (Unit-Testable)

    static func makeServeArguments(port: UInt16) -> [String] {
        ["serve", "--hostname=127.0.0.1", "--port=\(port)"]
    }

    static func makeBasicAuthHeader(password: String) -> String {
        let raw = Data("opencode:\(password)".utf8)
        return "Basic \(raw.base64EncodedString())"
    }

    static func generateServerPassword() -> String {
        var bytes = [UInt8](repeating: 0, count: 24)
        for i in bytes.indices {
            bytes[i] = UInt8.random(in: 0...255)
        }
        return Data(bytes).base64EncodedString()
            .replacingOccurrences(of: "+", with: "-")
            .replacingOccurrences(of: "/", with: "_")
            .replacingOccurrences(of: "=", with: "")
    }

    static func allocateEphemeralPort() throws -> UInt16 {
        let sock = Darwin.socket(AF_INET, SOCK_STREAM, 0)
        guard sock >= 0 else {
            throw ProviderDriverError.protocolError(.opencode, detail: "Unable to allocate socket for ephemeral port")
        }
        defer { Darwin.close(sock) }
        var addr = sockaddr_in()
        addr.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        addr.sin_family = sa_family_t(AF_INET)
        addr.sin_port = 0
        addr.sin_addr = in_addr(s_addr: inet_addr("127.0.0.1"))
        let bindResult = withUnsafePointer(to: &addr) { ptr in
            ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) { sockPtr in
                Darwin.bind(sock, sockPtr, socklen_t(MemoryLayout<sockaddr_in>.size))
            }
        }
        guard bindResult == 0 else {
            throw ProviderDriverError.protocolError(.opencode, detail: "Unable to bind ephemeral port")
        }
        var len = socklen_t(MemoryLayout<sockaddr_in>.size)
        let nameResult = withUnsafeMutablePointer(to: &addr) { ptr in
            ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) { sockPtr in
                Darwin.getsockname(sock, sockPtr, &len)
            }
        }
        guard nameResult == 0 else {
            throw ProviderDriverError.protocolError(.opencode, detail: "Unable to read bound ephemeral port")
        }
        return UInt16(bigEndian: addr.sin_port)
    }

    private static let listeningURLRegex = try! NSRegularExpression(pattern: #"https?://\S+"#)

    static func parseListeningURL(from line: String) -> URL? {
        let trimmed = line.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty,
              let match = listeningURLRegex.firstMatch(in: trimmed, range: NSRange(trimmed.startIndex..., in: trimmed)),
              let range = Range(match.range, in: trimmed) else {
            return nil
        }
        return URL(string: String(trimmed[range]))
    }

    static func makeModelRef(from selection: ModelSelection?) -> JSONValue? {
        guard let rawInput = ProviderInstanceConfig.nonEmpty(selection?.modelID) else {
            return nil
        }
        let hashSplit = rawInput.split(separator: "#", maxSplits: 1).map(String.init)
        let raw = hashSplit[0].trimmingCharacters(in: .whitespacesAndNewlines)
        guard !raw.isEmpty else { return nil }
        let inlineVariant = hashSplit.count == 2 ? ProviderInstanceConfig.nonEmpty(hashSplit[1]) : nil

        let split = raw.split(separator: "/", maxSplits: 1).map(String.init)
        var obj: [String: JSONValue]
        if split.count == 2 {
            obj = [
                "providerID": .string(split[0]),
                "id": .string(split[1]),
            ]
        } else {
            obj = ["id": .string(raw)]
        }
        if let effort = ProviderInstanceConfig.nonEmpty(selection?.reasoningEffort) ?? inlineVariant {
            obj["variant"] = .string(effort)
        }
        return .object(obj)
    }

    static func makeSessionCreateBody(
        cwd: URL,
        modelSelection: ModelSelection?,
        runtimeMode: RuntimeMode
    ) -> JSONValue {
        var obj: [String: JSONValue] = [
            "location": .object(["directory": .string(cwd.path)]),
            "permissions": .array([
                .object([
                    "action": .string("*"),
                    "resource": .string("*"),
                    "effect": .string(runtimeMode == .fullAccess ? "allow" : "ask"),
                ]),
            ]),
        ]
        if let modelRef = makeModelRef(from: modelSelection) {
            obj["model"] = modelRef
        }
        return .object(obj)
    }

    static func makePromptRequestBody(
        prompt: String,
        attachments: [ChatAttachment] = [],
        modelSelection _: ModelSelection? = nil,
        interactionMode _: InteractionMode = .default,
        delivery: String? = nil
    ) -> JSONValue {
        var textSegments: [String] = []
        let trimmedPrompt = prompt.trimmingCharacters(in: .newlines)
        if !trimmedPrompt.isEmpty {
            textSegments.append(trimmedPrompt)
        }

        var files: [JSONValue] = []
        for att in attachments {
            if let path = att.path, !path.isEmpty {
                if FileManager.default.fileExists(atPath: path) {
                    files.append(.object([
                        "uri": .string(URL(fileURLWithPath: path).absoluteString),
                        "name": .string(att.name),
                    ]))
                }
            } else if let inline = att.inlineText, !inline.isEmpty {
                textSegments.append("[\(att.name)]\n\(inline)")
            }
        }

        var body: [String: JSONValue] = [
            "text": .string(textSegments.joined(separator: "\n\n")),
        ]
        if !files.isEmpty {
            body["files"] = .array(files)
        }
        if let delivery, !delivery.isEmpty {
            body["delivery"] = .string(delivery)
        }
        return .object(body)
    }

    private static let variantSortOrder: [String: Int] = [
        "off": 0,
        "none": 0,
        "minimal": 1,
        "min": 1,
        "low": 2,
        "medium": 3,
        "med": 3,
        "high": 4,
        "xhigh": 5,
        "very_high": 5,
        "very-high": 5,
        "veryhigh": 5,
        "max": 6,
    ]

    static func extractModelVariants(from modelObj: JSONValue) -> [String] {
        var result: [String] = []
        var seen: Set<String> = []
        func appendVariant(_ raw: String?) {
            guard let trimmed = ProviderInstanceConfig.nonEmpty(raw) else { return }
            let lower = trimmed.lowercased()
            if seen.insert(lower).inserted {
                result.append(trimmed)
            }
        }

        if let arr = modelObj["variants"]?.arrayValue {
            for item in arr {
                appendVariant(item["id"]?.stringValue ?? item.stringValue)
            }
        } else if let dict = modelObj["variants"]?.objectValue {
            let sortedKeys = dict.keys.sorted { lhs, rhs in
                let lRank = variantSortOrder[lhs.lowercased()] ?? Int.max
                let rRank = variantSortOrder[rhs.lowercased()] ?? Int.max
                if lRank != rRank { return lRank < rRank }
                return lhs.localizedCaseInsensitiveCompare(rhs) == .orderedAscending
            }
            for key in sortedKeys {
                appendVariant(key)
            }
        }

        if result.isEmpty,
           let effortArr = modelObj["capabilities"]?["reasoning"]?["effort"]?.arrayValue {
            for item in effortArr {
                appendVariant(item.stringValue)
            }
        }
        return result
    }

    private static func preferredDefaultVariant(from variants: [String]) -> String? {
        guard !variants.isEmpty else { return nil }
        if let medium = variants.first(where: { $0.caseInsensitiveCompare("medium") == .orderedSame }) {
            return medium
        }
        if let high = variants.first(where: { $0.caseInsensitiveCompare("high") == .orderedSame }) {
            return high
        }
        return variants.first
    }

    static func parseProviderModels(from json: JSONValue) -> [ProviderModelDescriptor] {
        var descriptors: [ProviderModelDescriptor] = []
        var seen: Set<String> = []

        func formattedDisplayName(rawName: String?, providerID: String?, fullID: String) -> String {
            guard let cleanName = ProviderInstanceConfig.nonEmpty(rawName) else {
                return fullID
            }
            if let pid = ProviderInstanceConfig.nonEmpty(providerID),
               !cleanName.lowercased().hasPrefix("\(pid.lowercased())/") {
                return "\(pid)/\(cleanName)"
            }
            return cleanName
        }

        func appendDescriptor(id rawID: String, providerID: String?, modelObj: JSONValue) {
            if modelObj["enabled"]?.boolValue == false {
                return
            }
            if let modelType = modelObj["type"]?.stringValue,
               !modelType.isEmpty,
               modelType.caseInsensitiveCompare("chat") != .orderedSame {
                return
            }
            let fullID = (rawID.contains("/") || providerID == nil || providerID!.isEmpty)
                ? rawID
                : "\(providerID!)/\(rawID)"
            guard !fullID.isEmpty, seen.insert(fullID).inserted else { return }
            let variants = extractModelVariants(from: modelObj)
            let displayName = formattedDisplayName(
                rawName: modelObj["name"]?.stringValue,
                providerID: providerID,
                fullID: fullID
            )
            descriptors.append(ProviderModelDescriptor(
                id: fullID,
                name: displayName,
                provider: .opencode,
                isDefault: descriptors.isEmpty,
                supportedReasoningEfforts: variants,
                defaultReasoningEffort: preferredDefaultVariant(from: variants),
                contextWindow: modelObj["limit"]?["context"]?.intValue
                    ?? ProviderRegistry.defaultContextWindow(for: .opencode, modelID: fullID)
            ))
        }

        func ingestProviderDict(_ dict: [String: JSONValue]) {
            for key in dict.keys.sorted() {
                guard let entry = dict[key]?.objectValue else { continue }
                let pid = entry["id"]?.stringValue ?? key
                if let modelsDict = entry["models"]?.objectValue {
                    for mKey in modelsDict.keys.sorted() {
                        guard let modelObj = modelsDict[mKey] else { continue }
                        let modelID = modelObj["id"]?.stringValue ?? mKey
                        appendDescriptor(id: modelID, providerID: pid, modelObj: modelObj)
                    }
                }
            }
        }

        let entries = json["data"]?.arrayValue ?? json["all"]?.arrayValue ?? json.arrayValue ?? []
        for entry in entries {
            // /api/config returns document entries wrapping `info.providers`.
            if let infoProviders = entry["info"]?["providers"]?.objectValue {
                ingestProviderDict(infoProviders)
            }
            if let infoProvider = entry["info"]?["provider"]?.objectValue {
                ingestProviderDict(infoProvider)
            }
            // /api/model returns flat model entries `{id, providerID, name, variants, limit}`.
            if let pid = entry["providerID"]?.stringValue, let mid = entry["id"]?.stringValue {
                appendDescriptor(id: mid, providerID: pid, modelObj: entry)
            }
            // Legacy/v1 provider objects wrapping `models`.
            if let modelsDict = entry["models"]?.objectValue {
                let providerID = entry["id"]?.stringValue ?? "opencode"
                for key in modelsDict.keys.sorted() {
                    guard let modelObj = modelsDict[key] else { continue }
                    let modelID = modelObj["id"]?.stringValue ?? key
                    appendDescriptor(id: modelID, providerID: providerID, modelObj: modelObj)
                }
            }
        }

        if let providerDict = (json["provider"] ?? json["providers"])?.objectValue {
            ingestProviderDict(providerDict)
        }
        return descriptors
    }

    /// Parses newline-delimited `provider/model` slugs produced by `opencode models`.
    static func parseCLIModelsOutput(_ raw: String) -> [ProviderModelDescriptor] {
        var descriptors: [ProviderModelDescriptor] = []
        var seen: Set<String> = []
        for rawLine in raw.components(separatedBy: .newlines) {
            let trimmed = rawLine.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmed.isEmpty,
                  !trimmed.hasPrefix("DESCRIPTION"),
                  !trimmed.hasPrefix("USAGE"),
                  !trimmed.hasPrefix("GLOBAL"),
                  !trimmed.hasPrefix("/"),
                  !trimmed.hasPrefix("."),
                  !trimmed.hasPrefix("~"),
                  !trimmed.hasPrefix("-"),
                  !trimmed.contains("://"),
                  !trimmed.contains("\\"),
                  trimmed.rangeOfCharacter(from: .whitespacesAndNewlines) == nil,
                  trimmed.contains("/"),
                  let firstScalar = trimmed.unicodeScalars.first,
                  CharacterSet.alphanumerics.contains(firstScalar) else {
                continue
            }
            let segments = trimmed.split(separator: "/", omittingEmptySubsequences: false)
            guard segments.count >= 2,
                  segments.allSatisfy({ !$0.isEmpty }),
                  seen.insert(trimmed).inserted else {
                continue
            }
            descriptors.append(ProviderModelDescriptor(
                id: trimmed,
                name: trimmed,
                provider: .opencode,
                isDefault: descriptors.isEmpty,
                contextWindow: ProviderRegistry.defaultContextWindow(for: .opencode, modelID: trimmed)
            ))
        }
        return descriptors
    }

    /// Parses one OpenCode v2 SSE JSON payload into `(sessionID, deltas)`.
    static func parseSSEEventPayload(
        _ json: JSONValue,
        knownToolNamesByID: [String: String] = [:],
        knownToolInputsByID: [String: JSONValue] = [:]
    ) -> (sessionID: String?, deltas: [ProviderStreamDelta]) {
        let type = json["type"]?.stringValue ?? ""
        let data = json["data"] ?? json["properties"] ?? json
        let sid = data["sessionID"]?.stringValue
            ?? data["part"]?["sessionID"]?.stringValue
            ?? data["form"]?["sessionID"]?.stringValue

        switch type {
        // OpenCode v2.x native text & reasoning events
        case "session.text.delta":
            let deltaText = data["delta"]?.stringValue ?? ""
            return (sid, deltaText.isEmpty ? [] : [.messageDelta(deltaText)])

        case "session.text.ended":
            let text = data["text"]?.stringValue ?? ""
            return (sid, text.isEmpty ? [] : [.messageDelta(text)])

        case "session.reasoning.delta":
            let deltaText = data["delta"]?.stringValue ?? ""
            return (sid, deltaText.isEmpty ? [] : [.thinkingDelta(deltaText)])

        case "session.reasoning.ended":
            let text = data["text"]?.stringValue ?? ""
            return (sid, text.isEmpty ? [] : [.thinkingDelta(text)])

        case "session.tool.input.started":
            let id = data["id"]?.stringValue ?? "oc-tool-\(UUID().uuidString)"
            let name = data["name"]?.stringValue ?? "tool"
            let formatted = CommandToolFormatter.formatProviderToolCall(rawTitle: name, rawKind: nil, rawInput: nil)
            return (sid, [.toolCallStarted(
                id: id,
                title: formatted.title.isEmpty ? name : formatted.title,
                kind: formatted.kind,
                input: formatted.input,
                segmentKey: formatted.kind
            )])

        case "session.tool.called":
            let id = data["id"]?.stringValue ?? "oc-tool-\(UUID().uuidString)"
            let name = data["name"]?.stringValue ?? knownToolNamesByID[id]
            let formatted = CommandToolFormatter.formatProviderToolCall(rawTitle: name ?? "", rawKind: nil, rawInput: data["input"])
            let resolvedTitle = formatted.title.isEmpty ? name : formatted.title
            return (sid, [.toolCallUpdated(id: id, title: resolvedTitle, status: .inputAvailable, input: formatted.input, output: nil)])

        case "session.tool.success":
            let id = data["id"]?.stringValue ?? "oc-tool-\(UUID().uuidString)"
            let contentOutput = Self.extractV2ContentText(data["content"]) ?? data["output"]?.compactText()
            let knownName = data["name"]?.stringValue ?? knownToolNamesByID[id]
            let knownInput = data["input"] ?? knownToolInputsByID[id]
            let enrichedTitle: String? = {
                guard let knownName, !knownName.isEmpty else { return nil }
                let formatted = CommandToolFormatter.formatProviderToolCall(
                    rawTitle: knownName,
                    rawKind: nil,
                    rawInput: knownInput,
                    rawOutputText: contentOutput,
                    rawResultDetails: data["metadata"],
                    isError: false
                )
                return (formatted.title.isEmpty || CommandToolFormatter.isGenericToolName(formatted.title)) ? nil : formatted.title
            }()
            return (sid, [.toolCallUpdated(id: id, title: enrichedTitle, status: .outputAvailable, input: nil, output: contentOutput)])

        case "session.tool.failed":
            let id = data["id"]?.stringValue ?? "oc-tool-\(UUID().uuidString)"
            let errText = data["error"]?["message"]?.stringValue ?? data["error"]?.compactText()
            return (sid, [.toolCallUpdated(id: id, title: nil, status: .outputError, input: nil, output: errText)])

        case "question.asked":
            let reqID = data["id"]?.stringValue ?? "oc-question-\(UUID().uuidString)"
            let rawQuestions = data["questions"]?.arrayValue ?? []
            let questions: [UserInputQuestion] = rawQuestions.enumerated().compactMap { idx, q in
                guard let qText = ProviderInstanceConfig.nonEmpty(q["question"]?.stringValue) else { return nil }
                let header = ProviderInstanceConfig.nonEmpty(q["header"]?.stringValue) ?? "Question \(idx + 1)"
                let opts = (q["options"]?.arrayValue ?? []).compactMap { opt -> UserInputQuestion.Option? in
                    guard let oLabel = ProviderInstanceConfig.nonEmpty(opt["label"]?.stringValue) else { return nil }
                    return UserInputQuestion.Option(
                        id: oLabel,
                        label: oLabel,
                        description: ProviderInstanceConfig.nonEmpty(opt["description"]?.stringValue)
                    )
                }
                let qID = ProviderInstanceConfig.nonEmpty(q["id"]?.stringValue) ?? "\(header):\(idx)"
                return UserInputQuestion(
                    id: qID,
                    header: header,
                    question: qText,
                    isMultiSelect: q["multiple"]?.boolValue ?? false,
                    isSecret: false,
                    options: opts,
                    allowCustomAnswer: q["custom"]?.boolValue ?? true,
                    isRequired: false
                )
            }
            guard !questions.isEmpty else { return (sid, []) }
            let title = questions.first?.header ?? L("Question", "交互提问")
            return (sid, [.userInputRequested(id: reqID, title: title, questions: questions)])

        case "form.created":
            let form = data["form"] ?? data
            let formID = form["id"]?.stringValue ?? "oc-form-\(UUID().uuidString)"
            let formTitle = form["title"]?.stringValue
            let fields = form["fields"]?.arrayValue ?? []
            let questions: [UserInputQuestion] = fields.compactMap { field in
                guard let key = field["key"]?.stringValue, !key.isEmpty else { return nil }
                let label = field["label"]?.stringValue ?? key
                let fieldType = field["type"]?.stringValue ?? "text"
                let opts: [UserInputQuestion.Option] = (field["options"]?.arrayValue ?? []).compactMap { opt in
                    guard let oLabel = opt["label"]?.stringValue ?? opt["value"]?.stringValue else { return nil }
                    return UserInputQuestion.Option(
                        id: opt["value"]?.stringValue ?? oLabel,
                        label: oLabel,
                        description: opt["description"]?.stringValue
                    )
                }
                return UserInputQuestion(
                    id: key,
                    header: formTitle,
                    question: label,
                    isMultiSelect: fieldType == "multiselect",
                    options: opts
                )
            }
            guard !questions.isEmpty else { return (sid, []) }
            return (sid, [.userInputRequested(id: formID, title: formTitle, questions: questions)])

        // OpenCode v1 fallback events
        case "message.part.delta":
            let deltaText = data["delta"]?.stringValue ?? ""
            let partType = data["partType"]?.stringValue ?? data["field"]?.stringValue ?? "text"
            if partType == "reasoning" {
                return (sid, deltaText.isEmpty ? [] : [.thinkingDelta(deltaText)])
            }
            return (sid, deltaText.isEmpty ? [] : [.messageDelta(deltaText)])

        case "message.part.updated":
            let part = data["part"] ?? data
            let pType = part["type"]?.stringValue ?? ""
            if pType == "tool" {
                let id = part["callID"]?.stringValue ?? part["id"]?.stringValue ?? "oc-tool-\(UUID().uuidString)"
                let name = part["tool"]?.stringValue ?? "tool"
                let state = part["state"]
                let rawStatus = state?["status"]?.stringValue ?? "running"
                let inputObj = state?["input"]
                let output = (state?["output"] ?? state?["error"])?.compactText()
                let status: ToolCallStatus
                switch rawStatus {
                case "completed": status = .outputAvailable
                case "error": status = .outputError
                case "pending": status = .inputStreaming
                default: status = .inputAvailable
                }
                if name.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() == "task" {
                    let meta = state?["metadata"]
                    let childSID = meta?["sessionId"]?.stringValue ?? meta?["sessionID"]?.stringValue
                    let role = inputObj?["subagent_type"]?.stringValue?.trimmingCharacters(in: .whitespacesAndNewlines)
                    let desc = inputObj?["description"]?.stringValue?.trimmingCharacters(in: .whitespacesAndNewlines)
                    let promptText = inputObj?["prompt"]?.stringValue?.trimmingCharacters(in: .whitespacesAndNewlines)
                    let modelText = inputObj?["model"]?["modelID"]?.stringValue
                        ?? inputObj?["model"]?.stringValue
                        ?? meta?["model"]?.stringValue
                    let subStatus: AgentSubagentStatus = {
                        switch rawStatus {
                        case "completed": return .completed
                        case "error": return .failed
                        case "pending": return .pending
                        default: return .running
                        }
                    }()
                    let title = AgentThreadRecord.resolvedSubagentFallbackTitle(
                        title: desc,
                        role: role,
                        prompt: promptText,
                        agentType: role ?? "opencode-task"
                    ).title
                    return (sid, [.subagentUpdated(SubagentUpdatePayload(
                        subagentID: id,
                        parentToolCallID: id,
                        childSessionID: childSID,
                        title: title,
                        role: role,
                        agentType: role ?? "task",
                        modelID: modelText,
                        status: subStatus,
                        prompt: promptText,
                        resultText: subStatus == .completed ? output : nil,
                        errorMessage: subStatus == .failed ? output : nil
                    ))])
                }
                let formatted = CommandToolFormatter.formatProviderToolCall(
                    rawTitle: name,
                    rawKind: nil,
                    rawInput: inputObj,
                    rawOutputText: output,
                    rawResultDetails: state?["metadata"],
                    isError: status == .outputError
                )
                let resolvedTitle = formatted.title.isEmpty ? name : formatted.title
                if rawStatus == "pending" || rawStatus == "running" {
                    return (sid, [.toolCallStarted(
                        id: id,
                        title: resolvedTitle,
                        kind: formatted.kind,
                        input: formatted.input,
                        segmentKey: formatted.kind
                    )])
                }
                return (sid, [.toolCallUpdated(id: id, title: resolvedTitle, status: status, input: formatted.input, output: output)])
            }
            return (sid, [])

        case "permission.asked", "permission.requested":
            let reqID = data["id"]?.stringValue ?? "oc-perm-\(UUID().uuidString)"
            let action = data["action"]?.stringValue ?? data["permission"]?.stringValue ?? data["title"]?.stringValue ?? "Permission"
            let targets = ((data["resources"]?.arrayValue ?? data["patterns"]?.arrayValue) ?? []).compactMap(\.stringValue)
            return (sid, [.permissionRequested(
                id: reqID,
                title: action,
                kind: action,
                detail: targets.isEmpty ? nil : targets.joined(separator: "\n"),
                rawCommand: nil,
                targetPaths: targets
            )])

        case "session.step.ended", "session.step.failed":
            if let tokens = data["tokens"] {
                let rawInput = tokens["input"]?.intValue ?? tokens["inputTokens"]?.intValue
                let cachedRead = tokens["cache"]?["read"]?.intValue ?? tokens["cachedReadTokens"]?.intValue
                let cacheWrite = tokens["cache"]?["write"]?.intValue ?? tokens["cachedWriteTokens"]?.intValue
                let used = data["used"]?.intValue ?? tokens["used"]?.intValue ?? {
                    guard rawInput != nil || cachedRead != nil || cacheWrite != nil else { return nil }
                    return (rawInput ?? 0) + (cachedRead ?? 0) + (cacheWrite ?? 0)
                }()
                let usage = MessageTraceUsage(
                    inputTokens: rawInput,
                    outputTokens: tokens["output"]?.intValue ?? tokens["outputTokens"]?.intValue,
                    cachedInputTokens: cachedRead,
                    cacheWriteInputTokens: cacheWrite,
                    reasoningTokens: tokens["reasoning"]?.intValue ?? tokens["thoughtTokens"]?.intValue,
                    totalTokens: tokens["total"]?.intValue ?? tokens["totalTokens"]?.intValue,
                    contextWindowTokens: data["size"]?.intValue ?? data["contextWindow"]?.intValue ?? tokens["size"]?.intValue ?? tokens["contextWindow"]?.intValue,
                    usedContextTokens: used,
                    inputIncludesCachedTokens: false
                )
                return (sid, [.usageUpdated(usage)])
            }
            return (sid, [])

        case "session.execution.succeeded", "session.idle":
            return (sid, [.turnCompleted(stopReason: "end_turn")])

        case "session.execution.interrupted":
            return (sid, [.turnCompleted(stopReason: "cancelled")])

        case "session.execution.failed":
            let msg = data["error"]?["message"]?.stringValue
                ?? data["error"]?["response"]?["body"]?.stringValue
                ?? data["message"]?.stringValue
                ?? "OpenCode execution failed"
            return (sid, [.turnFailed(msg)])

        default:
            return (sid, [])
        }
    }

    private static func extractV2ContentText(_ content: JSONValue?) -> String? {
        if let arr = content?.arrayValue {
            let texts = arr.compactMap { part -> String? in
                if part["type"]?.stringValue == "text", let text = part["text"]?.stringValue {
                    return text
                }
                return nil
            }
            let joined = texts.joined(separator: "\n").trimmingCharacters(in: .whitespacesAndNewlines)
            return joined.isEmpty ? nil : joined
        }
        return content?.compactText()
    }
}

/// Pure LF-delimited SSE frame accumulator (`event:` + `data:` blocks separated by blank lines)
/// with bounded line/event buffering and linear-time chunk scanning.
struct SSEFrameParser: Sendable {
    static let defaultMaxLineBytes = 4 * 1024 * 1024
    static let defaultMaxEventDataBytes = 16 * 1024 * 1024

    struct Frame: Equatable, Sendable {
        var event: String?
        var data: String
    }

    private let maxLineBytes: Int
    private let maxEventDataBytes: Int
    private var lineBuffer = Data()
    private var discardingOversizedLine = false
    private var currentEvent: String?
    private var currentDataLines: [String] = []
    private var currentDataBytes = 0

    init(
        maxLineBytes: Int = SSEFrameParser.defaultMaxLineBytes,
        maxEventDataBytes: Int = SSEFrameParser.defaultMaxEventDataBytes
    ) {
        self.maxLineBytes = max(1024, maxLineBytes)
        self.maxEventDataBytes = max(4096, maxEventDataBytes)
    }

    mutating func append(_ chunk: Data) -> [Frame] {
        guard !chunk.isEmpty else { return [] }
        var frames: [Frame] = []

        if discardingOversizedLine {
            if let nlInChunk = chunk.firstIndex(of: 0x0A) {
                discardingOversizedLine = false
                let after = chunk.index(after: nlInChunk)
                if after < chunk.endIndex {
                    lineBuffer.append(chunk[after...])
                }
            } else {
                return []
            }
        } else {
            lineBuffer.append(chunk)
        }

        var scanStart = lineBuffer.startIndex
        while let nlIndex = lineBuffer[scanStart...].firstIndex(of: 0x0A) {
            var rawLine = lineBuffer[scanStart..<nlIndex]
            scanStart = lineBuffer.index(after: nlIndex)
            if rawLine.last == 0x0D { rawLine = rawLine.dropLast() }
            if rawLine.count <= maxLineBytes {
                let line = String(decoding: rawLine, as: UTF8.self)
                if let emitted = processLine(line) {
                    frames.append(emitted)
                }
            }
        }

        if scanStart > lineBuffer.startIndex {
            if scanStart == lineBuffer.endIndex {
                lineBuffer.removeAll(keepingCapacity: true)
            } else {
                lineBuffer.removeSubrange(lineBuffer.startIndex..<scanStart)
            }
        }

        if lineBuffer.count > maxLineBytes {
            lineBuffer.removeAll(keepingCapacity: false)
            discardingOversizedLine = true
        }
        return frames
    }

    mutating func finish() -> [Frame] {
        var frames: [Frame] = []
        if !discardingOversizedLine && !lineBuffer.isEmpty && lineBuffer.count <= maxLineBytes {
            var tail = lineBuffer[...]
            if tail.last == 0x0D { tail = tail.dropLast() }
            let line = String(decoding: tail, as: UTF8.self)
            lineBuffer.removeAll()
            if let emitted = processLine(line) {
                frames.append(emitted)
            }
        } else {
            lineBuffer.removeAll()
            discardingOversizedLine = false
        }
        if let emitted = processLine("") {
            frames.append(emitted)
        }
        return frames
    }

    private mutating func processLine(_ line: String) -> Frame? {
        if line.isEmpty {
            guard !currentDataLines.isEmpty else {
                currentEvent = nil
                currentDataBytes = 0
                return nil
            }
            let frame = Frame(event: currentEvent, data: currentDataLines.joined(separator: "\n"))
            currentEvent = nil
            currentDataLines.removeAll(keepingCapacity: true)
            currentDataBytes = 0
            return frame
        }
        if line.hasPrefix(":") { return nil }
        if line.hasPrefix("event:") {
            currentEvent = String(line.dropFirst(6)).trimmingCharacters(in: .whitespaces)
        } else if line.hasPrefix("data:") {
            var val = String(line.dropFirst(5))
            if val.hasPrefix(" ") { val.removeFirst() }
            let cost = val.utf8.count + (currentDataLines.isEmpty ? 0 : 1)
            if currentDataBytes + cost <= maxEventDataBytes {
                currentDataLines.append(val)
                currentDataBytes += cost
            }
        }
        return nil
    }
}

/// Chunk-level `URLSessionDataDelegate` stream delivering kernel-sized `Data` buffers directly to SSE parsers
/// without per-byte `AsyncBytes` suspension overhead or `URLSession` invalidation races.
final class HTTPChunkStreamSession: NSObject, URLSessionDataDelegate, @unchecked Sendable {
    struct OpenedStream: Sendable {
        let httpResponse: HTTPURLResponse
        let chunks: AsyncThrowingStream<Data, Error>
        let cancel: @Sendable () -> Void
    }

    private let lock = NSLock()
    private var session: URLSession?
    private var dataTask: URLSessionDataTask?
    private var responseContinuation: CheckedContinuation<HTTPURLResponse, Error>?
    private var streamContinuation: AsyncThrowingStream<Data, Error>.Continuation?
    private var cancelled = false
    private var finished = false
    private var invalidated = false

    static func open(
        request: URLRequest,
        timeoutIntervalForRequest: TimeInterval,
        timeoutIntervalForResource: TimeInterval
    ) async throws -> OpenedStream {
        try Task.checkCancellation()
        let delegate = HTTPChunkStreamSession()
        let config = URLSessionConfiguration.ephemeral
        config.timeoutIntervalForRequest = timeoutIntervalForRequest
        config.timeoutIntervalForResource = max(timeoutIntervalForRequest, timeoutIntervalForResource)
        let urlSession = URLSession(configuration: config, delegate: delegate, delegateQueue: nil)

        var streamContRef: AsyncThrowingStream<Data, Error>.Continuation?
        let stream = AsyncThrowingStream<Data, Error> { cont in
            streamContRef = cont
        }
        guard let streamCont = streamContRef else {
            urlSession.invalidateAndCancel()
            throw CancellationError()
        }

        let response: HTTPURLResponse = try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { cont in
                delegate.start(session: urlSession, request: request, responseCont: cont, streamCont: streamCont)
            }
        } onCancel: {
            delegate.cancel()
        }

        streamCont.onTermination = { _ in
            delegate.cancel()
        }

        return OpenedStream(
            httpResponse: response,
            chunks: stream,
            cancel: { delegate.cancel() }
        )
    }

    private func start(
        session: URLSession,
        request: URLRequest,
        responseCont: CheckedContinuation<HTTPURLResponse, Error>,
        streamCont: AsyncThrowingStream<Data, Error>.Continuation
    ) {
        lock.lock()
        if cancelled || Task.isCancelled {
            cancelled = true
            finished = true
            invalidated = true
            lock.unlock()
            session.invalidateAndCancel()
            streamCont.finish(throwing: CancellationError())
            responseCont.resume(throwing: CancellationError())
            return
        }
        self.session = session
        self.responseContinuation = responseCont
        self.streamContinuation = streamCont
        let task = session.dataTask(with: request)
        self.dataTask = task
        lock.unlock()
        task.resume()
    }

    func cancel() {
        lock.lock()
        cancelled = true
        let respCont = responseContinuation
        responseContinuation = nil
        let streamCont = streamContinuation
        streamContinuation = nil
        let task = dataTask
        dataTask = nil
        let sess = invalidated ? nil : session
        invalidated = true
        session = nil
        finished = true
        lock.unlock()

        task?.cancel()
        sess?.invalidateAndCancel()
        respCont?.resume(throwing: CancellationError())
        streamCont?.finish(throwing: CancellationError())
    }

    func urlSession(
        _ session: URLSession,
        dataTask: URLSessionDataTask,
        didReceive response: URLResponse,
        completionHandler: @escaping (URLSession.ResponseDisposition) -> Void
    ) {
        lock.lock()
        if cancelled || finished {
            lock.unlock()
            completionHandler(.cancel)
            return
        }
        let respCont = responseContinuation
        responseContinuation = nil
        lock.unlock()

        if let http = response as? HTTPURLResponse {
            respCont?.resume(returning: http)
            completionHandler(.allow)
        } else {
            respCont?.resume(throwing: URLError(.badServerResponse))
            completionHandler(.cancel)
        }
    }

    func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive data: Data) {
        guard !data.isEmpty else { return }
        lock.lock()
        let streamCont = (cancelled || finished) ? nil : streamContinuation
        lock.unlock()
        streamCont?.yield(data)
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
        lock.lock()
        finished = true
        let wasCancelled = cancelled
        let respCont = responseContinuation
        responseContinuation = nil
        let streamCont = streamContinuation
        streamContinuation = nil
        dataTask = nil
        let sess = invalidated ? nil : self.session
        invalidated = true
        self.session = nil
        lock.unlock()

        sess?.invalidateAndCancel()
        if let error {
            let mapped: Error = wasCancelled ? CancellationError() : error
            respCont?.resume(throwing: mapped)
            streamCont?.finish(throwing: mapped)
        } else {
            respCont?.resume(throwing: URLError(.badServerResponse))
            streamCont?.finish()
        }
    }
}

fileprivate actor OpenCodeServerConnection {
    let baseURL: URL
    let password: String
    private let ownedProcess: InteractiveLineProcess?
    private let urlSession: URLSession
    private var isClosed = false
    private var inFlightRequests = 0
    private var activeStreamCancels: [UUID: @Sendable () -> Void] = [:]

    init(baseURL: URL, password: String, ownedProcess: InteractiveLineProcess?) {
        self.baseURL = baseURL
        self.password = password
        self.ownedProcess = ownedProcess
        let config = URLSessionConfiguration.ephemeral
        config.timeoutIntervalForRequest = 30
        self.urlSession = URLSession(configuration: config)
    }

    func verifyServer() async throws {
        var lastError: Error?
        for _ in 0..<25 {
            try Task.checkCancellation()
            if let proc = ownedProcess, !proc.isRunning {
                let tail = proc.stderrTail
                throw ProviderDriverError.transportClosed(
                    .opencode,
                    tail.isEmpty ? "opencode serve exited before becoming ready" : tail
                )
            }
            for probePath in ["/api/info", "/api/provider"] {
                try Task.checkCancellation()
                do {
                    let data = try await get(path: probePath)
                    let text = String(decoding: data, as: UTF8.self)
                    if text.trimmingCharacters(in: .whitespacesAndNewlines).hasPrefix("<") {
                        throw ProviderDriverError.protocolError(.opencode, detail: "Server returned HTML instead of OpenCode v2 JSON")
                    }
                    return
                } catch is CancellationError {
                    throw CancellationError()
                } catch {
                    if Task.isCancelled {
                        throw CancellationError()
                    }
                    lastError = error
                }
            }
            try await Task.sleep(nanoseconds: 150_000_000)
        }
        throw lastError ?? ProviderDriverError.timedOut(.opencode, operation: "server readiness")
    }

    func makeRequest(method: String, path: String, queryItems: [URLQueryItem] = [], body: Data? = nil, accept: String = "application/json") -> URLRequest {
        let trimmedPath = path.trimmingCharacters(in: CharacterSet(charactersIn: "/"))
        let targetBase = baseURL.appendingPathComponent(trimmedPath)
        var url = targetBase
        if var components = URLComponents(url: targetBase, resolvingAgainstBaseURL: false) {
            if !queryItems.isEmpty {
                components.queryItems = queryItems
            }
            if let composed = components.url {
                url = composed
            }
        }
        var req = URLRequest(url: url)
        req.httpMethod = method
        if !password.isEmpty {
            req.setValue(OpenCodeDriver.makeBasicAuthHeader(password: password), forHTTPHeaderField: "Authorization")
        }
        req.setValue(accept, forHTTPHeaderField: "Accept")
        if let body {
            req.httpBody = body
            req.setValue("application/json", forHTTPHeaderField: "Content-Type")
        }
        return req
    }

    private func acquireURLSession() throws -> URLSession {
        guard !isClosed else { throw CancellationError() }
        inFlightRequests += 1
        return urlSession
    }

    private func releaseURLSession() {
        inFlightRequests = max(0, inFlightRequests - 1)
        if isClosed && inFlightRequests == 0 {
            urlSession.invalidateAndCancel()
        }
    }

    func get(path: String, queryItems: [URLQueryItem] = []) async throws -> Data {
        let session = try acquireURLSession()
        defer { releaseURLSession() }
        let req = makeRequest(method: "GET", path: path, queryItems: queryItems)
        let (data, resp) = try await session.data(for: req)
        try validateHTTP(resp, data: data)
        return data
    }

    func post(path: String, queryItems: [URLQueryItem] = [], json: JSONValue? = nil) async throws -> Data {
        let session = try acquireURLSession()
        defer { releaseURLSession() }
        let body = try json?.encodedData()
        let req = makeRequest(method: "POST", path: path, queryItems: queryItems, body: body)
        let (data, resp) = try await session.data(for: req)
        try validateHTTP(resp, data: data)
        return data
    }

    func delete(path: String, queryItems: [URLQueryItem] = []) async throws -> Data {
        let session = try acquireURLSession()
        defer { releaseURLSession() }
        let req = makeRequest(method: "DELETE", path: path, queryItems: queryItems)
        let (data, resp) = try await session.data(for: req)
        try validateHTTP(resp, data: data)
        return data
    }

    func streamSSE(path: String) async throws -> (id: UUID, stream: HTTPChunkStreamSession.OpenedStream) {
        guard !isClosed else { throw CancellationError() }
        var req = makeRequest(method: "GET", path: path, accept: "text/event-stream")
        req.timeoutInterval = 3600
        let opened = try await HTTPChunkStreamSession.open(
            request: req,
            timeoutIntervalForRequest: 3600,
            timeoutIntervalForResource: 3600
        )
        if isClosed {
            opened.cancel()
            throw CancellationError()
        }
        if !(200...299).contains(opened.httpResponse.statusCode) {
            var errData = Data()
            do {
                for try await chunk in opened.chunks {
                    errData.append(chunk)
                    if errData.count >= 1024 { break }
                }
            } catch {}
            opened.cancel()
            try validateHTTP(opened.httpResponse, data: errData)
        }
        let streamID = UUID()
        activeStreamCancels[streamID] = opened.cancel
        return (streamID, opened)
    }

    func releaseSSEStream(id: UUID) {
        if let cancel = activeStreamCancels.removeValue(forKey: id) {
            cancel()
        }
    }

    private func validateHTTP(_ response: URLResponse, data: Data) throws {
        guard let http = response as? HTTPURLResponse else { return }
        guard (200...299).contains(http.statusCode) else {
            let msg = String(decoding: data.prefix(512), as: UTF8.self)
            throw ProviderDriverError.protocolError(.opencode, detail: "HTTP \(http.statusCode): \(msg)")
        }
    }

    func close() {
        isClosed = true
        let cancels = activeStreamCancels.values
        activeStreamCancels.removeAll()
        for cancel in cancels {
            cancel()
        }
        urlSession.getAllTasks { tasks in
            for task in tasks {
                task.cancel()
            }
        }
        if inFlightRequests == 0 {
            urlSession.invalidateAndCancel()
        }
        ownedProcess?.terminate()
    }
}

final class OpenCodeSession: T3ProviderSession, @unchecked Sendable {
    let provider: T3ProviderKind = .opencode
    var sessionID: String { sessionIDBox.get() }

    private struct StreamTurnTracker {
        var streamedTextKeys: Set<String> = []
        var streamedReasoningKeys: Set<String> = []
        var toolNamesByID: [String: String] = [:]
        var toolInputsByID: [String: JSONValue] = [:]
        var thinkingTimer = ProviderThinkingTimer()
    }

    private let sessionIDBox = LockedSessionIDBox()
    private let connection: OpenCodeServerConnection
    private let cwd: URL
    private var runtimeMode: RuntimeMode
    private var modelSelection: ModelSelection?
    private var appliedModelSelection: ModelSelection?
    private var appliedInteractionMode: InteractionMode = .default
    private var formMultiSelectFieldsByID: [String: Set<String>] = [:]
    private var questionKeysByRequestID: [String: [String]] = [:]
    private var childSubagentBySessionID: [String: SubagentUpdatePayload] = [:]
    private let lock = NSLock()

    fileprivate init(
        connection: OpenCodeServerConnection,
        cwd: URL,
        initialRuntimeMode: RuntimeMode,
        initialModelSelection: ModelSelection?
    ) {
        self.connection = connection
        self.cwd = cwd
        self.runtimeMode = initialRuntimeMode
        self.modelSelection = initialModelSelection
        self.appliedModelSelection = initialModelSelection
    }

    private func beginPromptState(runtimeMode: RuntimeMode, modelSelection: ModelSelection?) -> (
        selection: ModelSelection?,
        modelChanged: Bool,
        appliedInteractionMode: InteractionMode
    ) {
        lock.lock()
        defer { lock.unlock() }
        self.runtimeMode = runtimeMode
        let previousApplied = self.appliedModelSelection
        if let modelSelection {
            self.modelSelection = modelSelection
        }
        let target = self.modelSelection
        let modelChanged = target != previousApplied && OpenCodeDriver.makeModelRef(from: target) != nil
        return (target, modelChanged, self.appliedInteractionMode)
    }

    private func currentRuntimeMode() -> RuntimeMode {
        lock.lock()
        defer { lock.unlock() }
        return runtimeMode
    }

    private func markAppliedModel(_ selection: ModelSelection?) {
        lock.lock()
        self.appliedModelSelection = selection
        lock.unlock()
    }

    private func markAppliedInteractionMode(_ mode: InteractionMode) {
        lock.lock()
        self.appliedInteractionMode = mode
        lock.unlock()
    }

    private func setModelSelection(_ selection: ModelSelection) {
        lock.lock()
        self.modelSelection = selection
        lock.unlock()
    }

    private func currentModelSelection() -> ModelSelection? {
        lock.lock()
        defer { lock.unlock() }
        return modelSelection
    }

    private func recordFormMultiSelectFields(formID: String, fields: Set<String>) {
        lock.lock()
        formMultiSelectFieldsByID[formID] = fields
        lock.unlock()
    }

    private func takeFormMultiSelectFields(formID: String) -> Set<String> {
        lock.lock()
        defer { lock.unlock() }
        return formMultiSelectFieldsByID.removeValue(forKey: formID) ?? []
    }

    private func recordQuestionKeys(requestID: String, keys: [String]) {
        lock.lock()
        questionKeysByRequestID[requestID] = keys
        lock.unlock()
    }

    private func takeQuestionKeys(requestID: String) -> [String]? {
        lock.lock()
        defer { lock.unlock() }
        return questionKeysByRequestID.removeValue(forKey: requestID)
    }

    private func upsertChildSubagent(_ payload: SubagentUpdatePayload) {
        guard let childSID = payload.childSessionID, !childSID.isEmpty else { return }
        lock.lock()
        childSubagentBySessionID[childSID] = payload
        lock.unlock()
    }

    private func childSubagent(forChildSessionID childSessionID: String) -> SubagentUpdatePayload? {
        lock.lock()
        defer { lock.unlock() }
        return childSubagentBySessionID[childSessionID]
    }

    private func convergeRunningChildSubagents(
        status: AgentSubagentStatus,
        onDelta: @Sendable (ProviderStreamDelta) -> Void
    ) {
        lock.lock()
        var pending: [SubagentUpdatePayload] = []
        for key in childSubagentBySessionID.keys.sorted() {
            guard var payload = childSubagentBySessionID[key], !payload.status.isTerminal else { continue }
            payload.status = status
            childSubagentBySessionID[key] = payload
            pending.append(payload)
        }
        lock.unlock()
        for payload in pending {
            onDelta(.subagentUpdated(payload))
        }
    }

    func initializeSession(resumeSessionID: String?) async throws {
        if let resume = resumeSessionID?.trimmingCharacters(in: .whitespacesAndNewlines), !resume.isEmpty {
            sessionIDBox.set(resume)
            // Clear applied model tracking so the next prompt ensures any model/variant edits made offline are synced.
            markAppliedModel(nil)
            return
        }
        let body = OpenCodeDriver.makeSessionCreateBody(
            cwd: cwd,
            modelSelection: currentModelSelection(),
            runtimeMode: currentRuntimeMode()
        )
        let data = try await connection.post(path: "/api/session", json: body)
        let json = try JSONValue.decode(from: data)
        let sid = json["data"]?["id"]?.stringValue ?? json["id"]?.stringValue ?? ""
        guard !sid.isEmpty else {
            throw ProviderDriverError.protocolError(.opencode, detail: "POST /api/session returned no id")
        }
        sessionIDBox.set(sid)
        markAppliedModel(currentModelSelection())
    }

    func initializeFork(sourceSessionID: String, beforeMessageID: String?, requireBoundary: Bool = false) async throws {
        var payloads: [JSONValue] = []
        if let before = beforeMessageID?.trimmingCharacters(in: .whitespacesAndNewlines), !before.isEmpty {
            payloads.append(.object(["messageID": .string(before)]))
            payloads.append(.object(["before": .string(before)]))
        } else if requireBoundary {
            throw ProviderDriverError.protocolError(
                .opencode,
                detail: "OpenCode fork from earlier turn requires next user message ID boundary"
            )
        } else {
            payloads.append(.object([:]))
        }
        var forkedID: String?
        var lastError: Error?
        for body in payloads {
            do {
                let data = try await connection.post(
                    path: "/api/session/\(sourceSessionID)/fork",
                    json: body
                )
                let json = try JSONValue.decode(from: data)
                let sid = json["data"]?["id"]?.stringValue ?? json["id"]?.stringValue ?? ""
                if !sid.isEmpty && sid != sourceSessionID {
                    forkedID = sid
                    break
                }
            } catch {
                lastError = error
            }
        }
        guard let sid = forkedID else {
            throw lastError ?? ProviderDriverError.protocolError(.opencode, detail: "POST /api/session/\(sourceSessionID)/fork returned no id")
        }
        sessionIDBox.set(sid)
        markAppliedModel(currentModelSelection())
    }

    func performRollback(sessionID targetID: String, beforeMessageID: String) async -> ProviderNativeRollbackOutcome {
        // 1. Try OpenCode v2 two-stage revert (`revert/stage` with `files: false` + `revert/commit`).
        do {
            _ = try await connection.post(
                path: "/api/session/\(targetID)/revert/stage",
                json: .object([
                    "messageID": .string(beforeMessageID),
                    "files": .bool(false),
                ])
            )
            _ = try await connection.post(
                path: "/api/session/\(targetID)/revert/commit",
                json: .object([:])
            )
            return .succeeded(updatedSessionID: targetID)
        } catch {
            _ = try? await connection.post(path: "/api/session/\(targetID)/revert/clear", json: .object([:]))
        }

        // 2. Fallback to OpenCode v1 session.fork truncation producing a clean replacement session ID.
        if let data = try? await connection.post(
            path: "/api/session/\(targetID)/fork",
            json: .object(["messageID": .string(beforeMessageID)])
        ),
           let json = try? JSONValue.decode(from: data),
           let newID = json["data"]?["id"]?.stringValue ?? json["id"]?.stringValue,
           !newID.isEmpty {
            return .succeeded(updatedSessionID: newID)
        }
        return .unsupported
    }

    func sendPrompt(
        _ prompt: String,
        attachments: [ChatAttachment],
        interactionMode: InteractionMode,
        runtimeMode: RuntimeMode,
        modelSelection: ModelSelection?,
        onDelta: @escaping @Sendable (ProviderStreamDelta) -> Void
    ) async throws {
        let state = beginPromptState(runtimeMode: runtimeMode, modelSelection: modelSelection)
        let sid = sessionID
        onDelta(.sessionStarted(sessionID: sid, metadata: [:]))

        let (streamID, sseStream) = try await connection.streamSSE(path: "/api/event")
        defer {
            sseStream.cancel()
            Task { [connection] in
                await connection.releaseSSEStream(id: streamID)
            }
        }

        if state.modelChanged, let modelRef = OpenCodeDriver.makeModelRef(from: state.selection) {
            _ = try? await connection.post(
                path: "/api/session/\(sid)/model",
                json: .object(["model": modelRef])
            )
            markAppliedModel(state.selection)
        }
        if interactionMode != state.appliedInteractionMode {
            _ = try? await connection.post(
                path: "/api/session/\(sid)/agent",
                json: .object(["agent": .string(interactionMode == .plan ? "plan" : "build")])
            )
            markAppliedInteractionMode(interactionMode)
        }

        let body = OpenCodeDriver.makePromptRequestBody(
            prompt: prompt,
            attachments: attachments,
            modelSelection: state.selection,
            interactionMode: interactionMode,
            delivery: nil
        )
        let promptResp = try await connection.post(path: "/api/session/\(sid)/prompt", json: body)
        if let respJSON = try? JSONValue.decode(from: promptResp),
           let msgID = respJSON["info"]?["id"]?.stringValue
            ?? respJSON["data"]?["info"]?["id"]?.stringValue
            ?? respJSON["id"]?.stringValue,
           !msgID.isEmpty {
            onDelta(.turnCursor(turnID: msgID, assistantMessageID: nil))
        }

        var parser = SSEFrameParser()
        var tracker = StreamTurnTracker()

        do {
            for try await chunk in sseStream.chunks {
                try Task.checkCancellation()
                for frame in parser.append(chunk) {
                    if let done = try processSSEFrame(frame, sessionID: sid, tracker: &tracker, onDelta: onDelta), done {
                        return
                    }
                }
            }
            for frame in parser.finish() {
                if let done = try processSSEFrame(frame, sessionID: sid, tracker: &tracker, onDelta: onDelta), done {
                    return
                }
            }
            try Task.checkCancellation()
            convergeRunningChildSubagents(status: .failed, onDelta: onDelta)
            throw ProviderDriverError.transportClosed(.opencode, "OpenCode SSE stream closed before turn completed")
        } catch {
            let isCancel = Task.isCancelled || (error is CancellationError)
            convergeRunningChildSubagents(status: isCancel ? .cancelled : .failed, onDelta: onDelta)
            throw error
        }
    }

    private func processSSEFrame(
        _ frame: SSEFrameParser.Frame,
        sessionID: String,
        tracker: inout StreamTurnTracker,
        onDelta: @Sendable (ProviderStreamDelta) -> Void
    ) throws -> Bool? {
        guard let json = try? JSONValue.decode(from: Data(frame.data.utf8)) else { return nil }
        let type = json["type"]?.stringValue ?? ""
        let data = json["data"] ?? json["properties"] ?? json
        if type == "session.tool.input.started",
           let toolID = data["id"]?.stringValue,
           let toolName = data["name"]?.stringValue {
            tracker.toolNamesByID[toolID] = toolName
        } else if type == "session.tool.called",
                  let toolID = data["id"]?.stringValue {
            if let toolName = data["name"]?.stringValue {
                tracker.toolNamesByID[toolID] = toolName
            }
            if let toolInput = data["input"] {
                tracker.toolInputsByID[toolID] = toolInput
            }
        }
        let parsed = OpenCodeDriver.parseSSEEventPayload(
            json,
            knownToolNamesByID: tracker.toolNamesByID,
            knownToolInputsByID: tracker.toolInputsByID
        )
        if (type == "session.tool.success" || type == "session.tool.failed"),
           let toolID = data["id"]?.stringValue {
            tracker.toolNamesByID.removeValue(forKey: toolID)
            tracker.toolInputsByID.removeValue(forKey: toolID)
        }
        if type == "session.created",
           let info = data["info"] ?? data.objectValue.map({ _ in data }),
           let createdID = info["id"]?.stringValue, !createdID.isEmpty,
           let parentID = info["parentID"]?.stringValue, parentID == sessionID {
            let subID = "oc-child:\(createdID)"
            let childTitle = info["title"]?.stringValue
            let payload = SubagentUpdatePayload(
                subagentID: subID,
                childSessionID: createdID,
                title: childTitle,
                agentType: "opencode-session",
                status: .running
            )
            upsertChildSubagent(payload)
            onDelta(.subagentUpdated(payload))
            return false
        }
        if let eventSID = parsed.sessionID, eventSID != sessionID {
            if var trackedChild = childSubagent(forChildSessionID: eventSID) {
                for delta in parsed.deltas {
                    switch delta {
                    case .turnCompleted(let reason):
                        trackedChild.status = (reason?.lowercased() == "cancelled") ? .cancelled : .completed
                        upsertChildSubagent(trackedChild)
                        onDelta(.subagentUpdated(trackedChild))
                    case .turnFailed(let detail):
                        trackedChild.status = .failed
                        trackedChild.errorMessage = detail
                        upsertChildSubagent(trackedChild)
                        onDelta(.subagentUpdated(trackedChild))
                    default:
                        if let childEvent = delta.subagentChildEvent {
                            onDelta(.subagentChildEvent(subagentID: trackedChild.subagentID, childSessionID: eventSID, event: childEvent))
                        }
                    }
                }
            }
            return false
        }

        // Deduplicate block-ended text/reasoning when streaming deltas already delivered the content.
        if type == "session.text.delta",
           let msgID = data["assistantMessageID"]?.stringValue {
            let ordinal = data["ordinal"]?.intValue ?? 0
            tracker.streamedTextKeys.insert("\(msgID):\(ordinal)")
        } else if type == "session.text.ended",
                  let msgID = data["assistantMessageID"]?.stringValue {
            let ordinal = data["ordinal"]?.intValue ?? 0
            if tracker.streamedTextKeys.contains("\(msgID):\(ordinal)") {
                return false
            }
        } else if type == "session.reasoning.delta",
                  let msgID = data["assistantMessageID"]?.stringValue {
            let ordinal = data["ordinal"]?.intValue ?? 0
            tracker.streamedReasoningKeys.insert("\(msgID):\(ordinal)")
        } else if type == "session.reasoning.ended",
                  let msgID = data["assistantMessageID"]?.stringValue {
            let ordinal = data["ordinal"]?.intValue ?? 0
            if tracker.streamedReasoningKeys.contains("\(msgID):\(ordinal)") {
                tracker.thinkingTimer.finishIfNeeded(onDelta: onDelta)
                return false
            }
        }

        if type == "message.updated",
           let info = data["info"] ?? data.objectValue.map({ _ in data }),
           info["role"]?.stringValue == "user",
           let msgID = info["id"]?.stringValue, !msgID.isEmpty {
            onDelta(.turnCursor(turnID: msgID, assistantMessageID: nil))
        }

        if type == "form.created" {
            let form = data["form"] ?? data
            if let formID = form["id"]?.stringValue {
                let multiKeys = Set((form["fields"]?.arrayValue ?? []).compactMap { field -> String? in
                    guard field["type"]?.stringValue == "multiselect" else { return nil }
                    return field["key"]?.stringValue
                })
                recordFormMultiSelectFields(formID: formID, fields: multiKeys)
            }
        }

        for delta in parsed.deltas {
            if case let .subagentUpdated(payload) = delta,
               let childSID = payload.childSessionID, !childSID.isEmpty {
                upsertChildSubagent(payload)
            }
            if case let .userInputRequested(reqID, _, questions) = delta, type == "question.asked" {
                recordQuestionKeys(requestID: reqID, keys: questions.map(\.id))
            }
            switch delta {
            case .thinkingDelta:
                tracker.thinkingTimer.noteThinkingDelta()
                onDelta(delta)
                if type == "session.reasoning.ended" {
                    tracker.thinkingTimer.finishIfNeeded(onDelta: onDelta)
                }
            case .messageDelta, .toolCallStarted:
                tracker.thinkingTimer.finishIfNeeded(onDelta: onDelta)
                onDelta(delta)
            case .turnCompleted(let reason):
                tracker.thinkingTimer.finishIfNeeded(onDelta: onDelta)
                convergeRunningChildSubagents(status: reason?.lowercased() == "cancelled" ? .cancelled : .completed, onDelta: onDelta)
                onDelta(delta)
                return true
            case .turnFailed(let detail):
                tracker.thinkingTimer.finishIfNeeded(onDelta: onDelta)
                convergeRunningChildSubagents(status: .failed, onDelta: onDelta)
                onDelta(delta)
                throw ProviderDriverError.protocolError(.opencode, detail: detail)
            default:
                onDelta(delta)
            }
        }
        return false
    }

    func steer(_ prompt: String) async throws {
        let body = OpenCodeDriver.makePromptRequestBody(
            prompt: prompt,
            modelSelection: currentModelSelection(),
            interactionMode: .default,
            delivery: "steer"
        )
        _ = try await connection.post(path: "/api/session/\(sessionID)/prompt", json: body)
    }

    func interrupt() async throws {
        _ = try? await connection.post(path: "/api/session/\(sessionID)/interrupt")
    }

    func respondToPermission(requestID: String, decision: RuntimeRequestDecision) async throws {
        let decisionValue: String
        switch decision {
        case .allowOnce, .allowAlways, .submitAnswers:
            decisionValue = "once"
        case .denyOnce, .denyAlways, .cancel:
            decisionValue = "reject"
        }
        _ = try await connection.post(
            path: "/api/session/\(sessionID)/permission/\(requestID)/reply",
            json: .object(["decision": .string(decisionValue)])
        )
    }

    func respondToUserInput(requestID: String, answers: [String: [String]]) async throws {
        if let questionKeys = takeQuestionKeys(requestID: requestID) {
            let answerLists: [JSONValue] = questionKeys.map { qKey in
                let cleaned = (answers[qKey] ?? [])
                    .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
                    .filter { !$0.isEmpty }
                return .array(cleaned.map { .string($0) })
            }
            let body = JSONValue.object(["answers": .array(answerLists)])
            do {
                _ = try await connection.post(path: "/api/question/\(requestID)/reply", json: body)
            } catch {
                _ = try await connection.post(path: "/question/\(requestID)/reply", json: body)
            }
            return
        }
        let multiFields = takeFormMultiSelectFields(formID: requestID)
        var answerObj: [String: JSONValue] = [:]
        for (key, vals) in answers {
            let trimmed = vals.map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }.filter { !$0.isEmpty }
            if multiFields.contains(key) {
                answerObj[key] = .array(trimmed.map { .string($0) })
            } else if !trimmed.isEmpty {
                answerObj[key] = .string(trimmed.joined(separator: ", "))
            }
        }
        _ = try await connection.post(
            path: "/api/session/\(sessionID)/form/\(requestID)/reply",
            json: .object(["answer": .object(answerObj)])
        )
    }

    func updateModelSelection(_ selection: ModelSelection) async throws {
        setModelSelection(selection)
        guard !sessionID.isEmpty, let modelRef = OpenCodeDriver.makeModelRef(from: selection) else { return }
        _ = try await connection.post(
            path: "/api/session/\(sessionID)/model",
            json: .object(["model": modelRef])
        )
        markAppliedModel(selection)
    }

    func close() async {
        await connection.close()
    }
}

// MARK: - Pi RPC Driver (LF-Delimited JSONL)

/// Pure-Swift driver for Pi (`pi --mode rpc`) using LF-delimited JSONL over stdio.
final class PiRPCDriver: T3ProviderDriver, @unchecked Sendable {
    let kind: T3ProviderKind = .pi
    let transportKind: ProviderTransportKind = .jsonlRpc
    var nativeCapabilities: ProviderNativeCapabilities {
        ProviderNativeCapabilities(
            supportsNativeFork: true,
            supportsNativeForkFromTurn: false,
            supportsNativeRollback: false,
            supportsForkWhileRunning: false
        )
    }

    private let searchPathsOverride: [String]?

    init(searchPaths: [String]? = nil) {
        self.searchPathsOverride = searchPaths
    }

    func resolveExecutablePath(config: ProviderInstanceConfig) -> String? {
        guard !AppEnvironment.isAppStore else { return nil }
        if let explicit = ProviderInstanceConfig.expandTildePath(config.executablePath) {
            return FileManager.default.isExecutableFile(atPath: explicit) ? explicit : nil
        }
        return LocalAgentEnvironment.resolve(executable: "pi", searchPaths: searchPathsOverride)
    }

    func probeHealth(config: ProviderInstanceConfig) async -> ProviderHealthStatus {
        guard !AppEnvironment.isAppStore else {
            return ProviderHealthStatus(
                provider: .pi,
                instanceID: config.id,
                isInstalled: false,
                isAuthenticated: false,
                transportKind: .jsonlRpc,
                activeAuthMethod: config.authMethod,
                detail: ProviderDriverError.unavailableInAppStore.errorDescription
            )
        }
        guard let exe = resolveExecutablePath(config: config) else {
            return ProviderHealthStatus(
                provider: .pi,
                instanceID: config.id,
                isInstalled: false,
                isAuthenticated: false,
                transportKind: .jsonlRpc,
                activeAuthMethod: config.authMethod,
                detail: "Pi CLI (pi) was not found in PATH."
            )
        }
        return ProviderHealthStatus(
            provider: .pi,
            instanceID: config.id,
            isInstalled: true,
            isAuthenticated: true,
            executablePath: exe,
            transportKind: .jsonlRpc,
            activeAuthMethod: config.authMethod
        )
    }

    func listModels(config: ProviderInstanceConfig, cwd: URL?) async throws -> [ProviderModelDescriptor] {
        guard !AppEnvironment.isAppStore else {
            throw ProviderDriverError.unavailableInAppStore
        }
        guard let exe = resolveExecutablePath(config: config) else {
            throw ProviderDriverError.notInstalled(.pi, detail: "pi not found")
        }
        let workDir = cwd ?? FileManager.default.temporaryDirectory
        var env = LocalAgentEnvironment.environment()
        for (k, v) in config.environmentOverrides { env[k] = v }

        let proc = try InteractiveLineProcess(
            executable: exe,
            arguments: ["--mode", "rpc"] + config.customArguments,
            environment: env,
            workingDirectory: workDir
        )
        defer { proc.terminate() }

        let reqID = "pi-models-1"
        try proc.sendJSON(Self.makeCommandFrame(id: reqID, type: "get_available_models"))

        return try await withTaskCancellationHandler {
            try await withThrowingTaskGroup(of: [ProviderModelDescriptor].self) { group in
                group.addTask {
                    for await lineData in proc.lines {
                        try Task.checkCancellation()
                        guard let json = try? JSONValue.decode(from: lineData) else { continue }
                        if json["type"]?.stringValue == "response", json["id"]?.stringValue == reqID {
                            if json["success"]?.boolValue == true {
                                return Self.parseAvailableModels(from: json["data"])
                            } else {
                                let err = json["error"]?.stringValue ?? "get_available_models failed"
                                throw ProviderDriverError.protocolError(.pi, detail: err)
                            }
                        }
                    }
                    throw ProviderDriverError.transportClosed(.pi, "pi closed before returning models")
                }
                group.addTask {
                    try await Task.sleep(nanoseconds: 15_000_000_000)
                    proc.terminate()
                    throw ProviderDriverError.timedOut(.pi, operation: "get_available_models")
                }
                defer {
                    group.cancelAll()
                    proc.terminate()
                }
                guard let result = try await group.next() else {
                    throw ProviderDriverError.transportClosed(.pi, "pi closed before returning models")
                }
                return result
            }
        } onCancel: {
            proc.terminate()
        }
    }

    func startSession(
        config: ProviderInstanceConfig,
        cwd: URL,
        resumeSessionID: String?,
        runtimeMode: RuntimeMode,
        modelSelection: ModelSelection?
    ) async throws -> any T3ProviderSession {
        guard !AppEnvironment.isAppStore else {
            throw ProviderDriverError.unavailableInAppStore
        }
        guard let exe = resolveExecutablePath(config: config) else {
            throw ProviderDriverError.notInstalled(.pi, detail: "pi not found")
        }
        var env = LocalAgentEnvironment.environment()
        for (k, v) in config.environmentOverrides { env[k] = v }

        var args = ["--mode", "rpc"]
        if let resume = resumeSessionID?.trimmingCharacters(in: .whitespacesAndNewlines), !resume.isEmpty {
            args += ["--session", resume]
        }
        args.append(contentsOf: config.customArguments)

        let session = PiRPCSession(
            executable: exe,
            arguments: args,
            environment: env,
            cwd: cwd,
            initialModelSelection: modelSelection
        )
        do {
            try await session.connect()
            return session
        } catch {
            await session.close()
            throw error
        }
    }

    func forkSession(
        config: ProviderInstanceConfig,
        cwd: URL,
        sourceSessionID: String,
        boundaryTurnID: String?,
        boundaryAssistantMessageID: String?,
        nextUserMessageID: String?,
        runtimeMode: RuntimeMode,
        modelSelection: ModelSelection?
    ) async throws -> (any T3ProviderSession)? {
        guard !AppEnvironment.isAppStore,
              let exe = resolveExecutablePath(config: config) else {
            return nil
        }
        let sourceFile = sourceSessionID.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !sourceFile.isEmpty,
              (sourceFile.contains("/") || sourceFile.hasSuffix(".jsonl")),
              FileManager.default.fileExists(atPath: sourceFile) else {
            return nil
        }
        var env = LocalAgentEnvironment.environment()
        for (k, v) in config.environmentOverrides { env[k] = v }

        let args = ["--mode", "rpc", "--fork", sourceFile] + config.customArguments
        let session = PiRPCSession(
            executable: exe,
            arguments: args,
            environment: env,
            cwd: cwd,
            initialModelSelection: modelSelection
        )
        do {
            try await session.connectFork(sourceSessionFile: sourceFile)
            return session
        } catch {
            await session.close()
            return nil
        }
    }

    // MARK: Pure Pi RPC Frame Helpers (Unit-Testable)

    static func makeCommandFrame(id: String, type: String, payload: [String: JSONValue] = [:]) -> JSONValue {
        var obj = payload
        obj["id"] = .string(id)
        obj["type"] = .string(type)
        return .object(obj)
    }

    static func resolveModelSlug(_ slug: String) -> (provider: String, modelID: String)? {
        let trimmed = slug.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let slashIdx = trimmed.firstIndex(of: "/"),
              slashIdx > trimmed.startIndex,
              trimmed.index(after: slashIdx) < trimmed.endIndex else {
            return nil
        }
        return (String(trimmed[..<slashIdx]), String(trimmed[trimmed.index(after: slashIdx)...]))
    }

    static func parseAvailableModels(from data: JSONValue?) -> [ProviderModelDescriptor] {
        let list = data?["models"]?.arrayValue ?? data?.arrayValue ?? []
        var result: [ProviderModelDescriptor] = []
        var seen: Set<String> = []
        for item in list {
            guard let providerName = item["provider"]?.stringValue,
                  let modelID = item["id"]?.stringValue,
                  !modelID.isEmpty else { continue }
            let slug = "\(providerName)/\(modelID)"
            guard seen.insert(slug).inserted else { continue }
            let name = item["name"]?.stringValue ?? slug
            result.append(ProviderModelDescriptor(
                id: slug,
                name: name,
                provider: .pi,
                isDefault: result.isEmpty,
                supportedReasoningEfforts: ["low", "medium", "high"],
                contextWindow: item["contextWindow"]?.intValue
            ))
        }
        return result
    }

    static func parseEventDeltas(
        _ frame: JSONValue,
        knownToolNamesByID: [String: String] = [:],
        knownToolArgsByID: [String: JSONValue] = [:]
    ) -> [ProviderStreamDelta] {
        guard let type = frame["type"]?.stringValue else { return [] }
        switch type {
        case "message_update":
            guard let ev = frame["assistantMessageEvent"],
                  let evType = ev["type"]?.stringValue else { return [] }
            var deltas: [ProviderStreamDelta] = []
            if evType == "text_delta", let delta = ev["delta"]?.stringValue {
                deltas.append(.messageDelta(delta))
            } else if evType == "thinking_delta", let delta = ev["delta"]?.stringValue {
                deltas.append(.thinkingDelta(delta))
            }
            if let usage = AntigravityDriver.parseUsage(from: frame["usage"]),
               (usage.effectiveTotalTokens ?? 0) > 0 || (usage.cachedInputTokens ?? 0) > 0 {
                deltas.append(.usageUpdated(usage))
            }
            return deltas
        case "tool_execution_start":
            let id = frame["toolCallId"]?.stringValue ?? "pi-tool-\(UUID().uuidString)"
            let name = frame["toolName"]?.stringValue ?? "tool"
            let formatted = CommandToolFormatter.formatProviderToolCall(rawTitle: name, rawKind: nil, rawInput: frame["args"])
            return [.toolCallStarted(
                id: id,
                title: formatted.title.isEmpty ? name : formatted.title,
                kind: formatted.kind,
                input: formatted.input,
                segmentKey: formatted.kind
            )]
        case "tool_execution_update":
            let id = frame["toolCallId"]?.stringValue ?? ""
            guard !id.isEmpty else { return [] }
            return [.toolCallUpdated(
                id: id,
                title: nil,
                status: .inputAvailable,
                input: nil,
                output: extractResultText(frame["partialResult"])
            )]
        case "tool_execution_end":
            let id = frame["toolCallId"]?.stringValue ?? ""
            guard !id.isEmpty else { return [] }
            let isErr = frame["isError"]?.boolValue ?? false
            let resultText = extractResultText(frame["result"])
            let name = frame["toolName"]?.stringValue ?? knownToolNamesByID[id]
            let args = frame["args"] ?? knownToolArgsByID[id]
            let resolvedTitle: String? = {
                guard let name, !name.isEmpty else { return nil }
                let formatted = CommandToolFormatter.formatProviderToolCall(
                    rawTitle: name,
                    rawKind: nil,
                    rawInput: args,
                    rawOutputText: resultText,
                    rawResultDetails: frame["result"]?["details"],
                    isError: isErr
                )
                return (formatted.title.isEmpty || CommandToolFormatter.isGenericToolName(formatted.title)) ? nil : formatted.title
            }()
            return [.toolCallUpdated(
                id: id,
                title: resolvedTitle,
                status: isErr ? .outputError : .outputAvailable,
                input: nil,
                output: resultText
            )]
        case "turn_end", "message_end":
            if let usage = AntigravityDriver.parseUsage(from: frame["usage"] ?? frame["message"]?["usage"]) {
                return [.usageUpdated(usage)]
            }
            return []
        case "agent_end":
            var deltas: [ProviderStreamDelta] = []
            let fallbackAssistantUsage: JSONValue? = frame["messages"]?.arrayValue?.last(where: {
                $0["role"]?.stringValue == "assistant" && $0["usage"] != nil
            })?["usage"]
            if let usage = AntigravityDriver.parseUsage(from: frame["usage"] ?? fallbackAssistantUsage) {
                deltas.append(.usageUpdated(usage))
            }
            deltas.append(.turnCompleted(stopReason: "end_turn"))
            return deltas
        default:
            return []
        }
    }

    private static func extractResultText(_ result: JSONValue?) -> String? {
        guard let result, !result.isNull else { return nil }
        if let arr = result["content"]?.arrayValue {
            let texts = arr.compactMap { part -> String? in
                if part["type"]?.stringValue == "text", let text = part["text"]?.stringValue, !text.isEmpty {
                    return text
                }
                return nil
            }
            if !texts.isEmpty {
                return texts.joined(separator: "\n").trimmingCharacters(in: .newlines)
            }
        }
        return result.compactText()
    }
}

final class PiRPCSession: T3ProviderSession, @unchecked Sendable {
    let provider: T3ProviderKind = .pi
    var sessionID: String { sessionIDBox.get() }

    private let sessionIDBox: LockedSessionIDBox
    private let stateActor: PiRPCSessionActor

    init(
        executable: String,
        arguments: [String],
        environment: [String: String],
        cwd: URL,
        initialModelSelection: ModelSelection?
    ) {
        self.sessionIDBox = LockedSessionIDBox(UUID().uuidString)
        self.stateActor = PiRPCSessionActor(
            executable: executable,
            arguments: arguments,
            environment: environment,
            cwd: cwd,
            modelSelection: initialModelSelection
        )
    }

    func connect() async throws {
        if let resolvedFile = try await stateActor.connect(requireDistinctSessionFileFrom: nil) {
            sessionIDBox.set(resolvedFile)
        }
    }

    func connectFork(sourceSessionFile: String) async throws {
        guard let resolvedFile = try await stateActor.connect(requireDistinctSessionFileFrom: sourceSessionFile) else {
            throw ProviderDriverError.protocolError(.pi, detail: "Pi fork did not create a distinct session file")
        }
        sessionIDBox.set(resolvedFile)
    }

    func sendPrompt(
        _ prompt: String,
        attachments: [ChatAttachment],
        interactionMode: InteractionMode,
        runtimeMode: RuntimeMode,
        modelSelection: ModelSelection?,
        onDelta: @escaping @Sendable (ProviderStreamDelta) -> Void
    ) async throws {
        let sid = sessionID
        if !sid.isEmpty {
            onDelta(.sessionStarted(sessionID: sid, metadata: [:]))
        }
        try await stateActor.sendPrompt(prompt, attachments: attachments, modelSelection: modelSelection, onDelta: onDelta)
    }

    func steer(_ prompt: String) async throws {
        try await stateActor.steer(prompt)
    }

    func interrupt() async throws {
        try await stateActor.interrupt()
    }

    func respondToPermission(requestID: String, decision: RuntimeRequestDecision) async throws {}
    func respondToUserInput(requestID: String, answers: [String: [String]]) async throws {}

    func updateModelSelection(_ selection: ModelSelection) async throws {
        try await stateActor.applyModelSelection(selection)
    }

    func close() async {
        await stateActor.close()
    }
}

private actor PiRPCSessionActor {
    private let executable: String
    private let arguments: [String]
    private let environment: [String: String]
    private let cwd: URL
    private var modelSelection: ModelSelection?
    private var process: InteractiveLineProcess?
    private var isClosed = false
    private var nextID: Int = 1
    private var pendingRequests: [String: CheckedContinuation<JSONValue, Error>] = [:]
    private var cancelledRequests: Set<String> = []
    private var readerTask: Task<Void, Never>?
    private var activeDeltaHandler: (@Sendable (ProviderStreamDelta) -> Void)?
    private var turnGate = ProviderTurnCompletionGate<Void>()

    init(
        executable: String,
        arguments: [String],
        environment: [String: String],
        cwd: URL,
        modelSelection: ModelSelection?
    ) {
        self.executable = executable
        self.arguments = arguments
        self.environment = environment
        self.cwd = cwd
        self.modelSelection = modelSelection
    }

    func connect(requireDistinctSessionFileFrom sourceSessionFile: String?) async throws -> String? {
        let proc = try InteractiveLineProcess(
            executable: executable,
            arguments: arguments,
            environment: environment,
            workingDirectory: cwd
        )
        self.process = proc
        self.isClosed = false
        self.readerTask = Task { [weak self] in
            await self?.readLoop(stream: proc.lines)
        }
        do {
            if let modelSelection {
                try await applyModelSelection(modelSelection)
            }
            let stateData = try? await request(type: "get_state", payload: [:])
            let sessionFile = stateData?["sessionFile"]?.stringValue?.trimmingCharacters(in: .whitespacesAndNewlines)
            if let sourceSessionFile {
                let canonicalSource = URL(fileURLWithPath: sourceSessionFile).standardizedFileURL.resolvingSymlinksInPath().path
                let canonicalForked = sessionFile.map {
                    URL(fileURLWithPath: $0).standardizedFileURL.resolvingSymlinksInPath().path
                }
                guard let sessionFile,
                      !sessionFile.isEmpty,
                      let canonicalForked,
                      canonicalForked != canonicalSource else {
                    throw ProviderDriverError.protocolError(.pi, detail: "Pi fork did not create a distinct session file")
                }
                return sessionFile
            }
            return (sessionFile?.isEmpty == false) ? sessionFile : nil
        } catch {
            close()
            throw error
        }
    }

    func sendPrompt(
        _ prompt: String,
        attachments: [ChatAttachment],
        modelSelection: ModelSelection?,
        onDelta: @escaping @Sendable (ProviderStreamDelta) -> Void
    ) async throws {
        self.activeDeltaHandler = onDelta
        if let modelSelection, modelSelection != self.modelSelection {
            try await applyModelSelection(modelSelection)
        }
        var fullPrompt = prompt
        for att in attachments {
            if let path = att.path {
                fullPrompt += "\n@\(path)"
            } else if let inline = att.inlineText, !inline.isEmpty {
                fullPrompt += "\n[\(att.name)]\n\(inline)"
            }
        }
        // Arm the turn completion gate BEFORE sending `"prompt"` so an early `agent_end` event
        // arriving before `withCheckedThrowingContinuation` is buffered rather than lost.
        turnGate.beginTurn()
        defer { turnGate.reset() }
        _ = try await request(type: "prompt", payload: ["message": .string(fullPrompt)])
        try Task.checkCancellation()
        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { (cont: CheckedContinuation<Void, Error>) in
                self.turnGate.register(cont)
            }
        } onCancel: {
            Task { [weak self] in
                await self?.cancelActiveTurn()
            }
        }
    }

    private func cancelActiveTurn() async {
        turnGate.cancel()
        try? await interrupt()
    }

    func steer(_ prompt: String) async throws {
        _ = try await request(type: "steer", payload: ["message": .string(prompt)])
    }

    func interrupt() async throws {
        _ = try? await request(type: "abort", payload: [:])
    }

    func applyModelSelection(_ selection: ModelSelection) async throws {
        self.modelSelection = selection
        if let slug = selection.modelID, let resolved = PiRPCDriver.resolveModelSlug(slug) {
            _ = try? await request(type: "set_model", payload: [
                "provider": .string(resolved.provider),
                "modelId": .string(resolved.modelID),
            ])
        }
        if let effort = selection.reasoningEffort, !effort.isEmpty {
            _ = try? await request(type: "set_thinking_level", payload: ["level": .string(effort)])
        }
    }

    func close() {
        isClosed = true
        readerTask?.cancel()
        readerTask = nil
        process?.terminate()
        process = nil
        turnGate.reset()
        cancelledRequests.removeAll()
        let pending = pendingRequests
        pendingRequests.removeAll()
        for (_, cont) in pending {
            cont.resume(throwing: CancellationError())
        }
    }

    private func request(type: String, payload: [String: JSONValue]) async throws -> JSONValue {
        guard !isClosed, let process else {
            throw ProviderDriverError.sessionNotStarted(.pi)
        }
        try Task.checkCancellation()
        let id = "dif-pi-\(nextID)"
        nextID += 1
        let frame = PiRPCDriver.makeCommandFrame(id: id, type: type, payload: payload)
        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { cont in
                if isClosed {
                    cancelledRequests.remove(id)
                    cont.resume(throwing: ProviderDriverError.transportClosed(.pi, "pi session closed"))
                    return
                }
                if cancelledRequests.remove(id) != nil || Task.isCancelled {
                    cont.resume(throwing: CancellationError())
                    return
                }
                pendingRequests[id] = cont
                do {
                    try process.sendJSON(frame)
                } catch {
                    pendingRequests.removeValue(forKey: id)
                    cont.resume(throwing: ProviderDriverError.transportClosed(.pi, error.localizedDescription))
                }
            }
        } onCancel: {
            Task { [weak self] in
                await self?.cancelPendingRequest(id: id)
            }
        }
    }

    private func cancelPendingRequest(id: String) {
        if let cont = pendingRequests.removeValue(forKey: id) {
            cont.resume(throwing: CancellationError())
        } else if !isClosed {
            cancelledRequests.insert(id)
        }
    }

    private func readLoop(stream: AsyncStream<Data>) async {
        var toolNamesByID: [String: String] = [:]
        var toolArgsByID: [String: JSONValue] = [:]
        for await lineData in stream {
            if Task.isCancelled || isClosed { break }
            guard let json = try? JSONValue.decode(from: lineData) else { continue }
            if json["type"]?.stringValue == "response", let id = json["id"]?.stringValue {
                cancelledRequests.remove(id)
                if let cont = pendingRequests.removeValue(forKey: id) {
                    if json["success"]?.boolValue == true {
                        cont.resume(returning: json["data"] ?? .null)
                    } else {
                        let detail = json["error"]?.stringValue ?? "Pi RPC request failed"
                        cont.resume(throwing: ProviderDriverError.protocolError(.pi, detail: detail))
                    }
                }
                continue
            }
            let frameType = json["type"]?.stringValue
            if frameType == "tool_execution_start",
               let toolID = json["toolCallId"]?.stringValue, !toolID.isEmpty {
                if let name = json["toolName"]?.stringValue {
                    toolNamesByID[toolID] = name
                }
                if let args = json["args"] {
                    toolArgsByID[toolID] = args
                }
            }
            for delta in PiRPCDriver.parseEventDeltas(
                json,
                knownToolNamesByID: toolNamesByID,
                knownToolArgsByID: toolArgsByID
            ) {
                activeDeltaHandler?(delta)
                if case .turnCompleted = delta {
                    toolNamesByID.removeAll(keepingCapacity: true)
                    toolArgsByID.removeAll(keepingCapacity: true)
                    turnGate.complete(.success(()))
                } else if case .turnFailed(let detail) = delta {
                    toolNamesByID.removeAll(keepingCapacity: true)
                    toolArgsByID.removeAll(keepingCapacity: true)
                    turnGate.complete(.failure(ProviderDriverError.protocolError(.pi, detail: detail)))
                }
            }
            if frameType == "tool_execution_end",
               let toolID = json["toolCallId"]?.stringValue, !toolID.isEmpty {
                toolNamesByID.removeValue(forKey: toolID)
                toolArgsByID.removeValue(forKey: toolID)
            }
        }
        isClosed = true
        let err = ProviderDriverError.transportClosed(.pi, "pi process exited")
        let pending = pendingRequests
        pendingRequests.removeAll()
        cancelledRequests.removeAll()
        for (_, cont) in pending { cont.resume(throwing: err) }
        turnGate.complete(.failure(err))
    }
}

// MARK: - ACP Registry Manifests & Generic ACP Driver

/// Manifest models decoded from `https://cdn.agentclientprotocol.com/registry/v1/latest/registry.json`.
struct ACPRegistryIndex: Codable, Equatable, Sendable {
    var version: String
    var agents: [ACPRegistryAgent]
}

struct ACPRegistryAgent: Identifiable, Codable, Equatable, Sendable {
    struct BinaryTarget: Codable, Equatable, Sendable {
        var archive: String
        var cmd: String
        var sha256: String?
        var args: [String]?
        var env: [String: String]?
    }

    struct PackageDistribution: Codable, Equatable, Sendable {
        var package: String
        var args: [String]?
        var env: [String: String]?
    }

    struct Distribution: Codable, Equatable, Sendable {
        var binary: [String: BinaryTarget]?
        var npx: PackageDistribution?
        var uvx: PackageDistribution?
    }

    var id: String
    var name: String
    var version: String
    var description: String
    var website: String?
    var repository: String?
    var icon: String?
    var distribution: Distribution
}

/// Fetches and validates ACP Registry manifests from `cdn.agentclientprotocol.com`.
enum ACPRegistryClient {
    static let registryURL = URL(string: "https://cdn.agentclientprotocol.com/registry/v1/latest/registry.json")!

    static var currentPlatformKey: String {
        #if arch(arm64)
        return "darwin-aarch64"
        #else
        return "darwin-x86_64"
        #endif
    }

    static func decodeIndex(from data: Data) throws -> ACPRegistryIndex {
        let index = try JSONDecoder().decode(ACPRegistryIndex.self, from: data)
        return ACPRegistryIndex(
            version: index.version,
            agents: index.agents.filter { isSafeHTTPS($0.icon) && isSafeHTTPS($0.website) }
        )
    }

    private static func isSafeHTTPS(_ raw: String?) -> Bool {
        guard let raw, !raw.isEmpty else { return true }
        guard let url = URL(string: raw),
              url.scheme?.lowercased() == "https",
              url.user == nil,
              url.password == nil else {
            return false
        }
        return true
    }

    static func fetchRegistry(using session: URLSession = .shared) async throws -> ACPRegistryIndex {
        guard !AppEnvironment.isAppStore else {
            throw ProviderDriverError.unavailableInAppStore
        }
        let (data, response) = try await session.data(from: registryURL)
        if let http = response as? HTTPURLResponse, !(200...299).contains(http.statusCode) {
            throw ProviderDriverError.protocolError(.acpCustom, detail: "ACP registry returned HTTP \(http.statusCode)")
        }
        return try decodeIndex(from: data)
    }
}

/// Pure-Swift generic ACP driver supporting `.grok`, `.kiro`, `.fx`, `.codebuddy`, and `.acpCustom`
/// (plus `cdn.agentclientprotocol.com` registry resolution).
final class GenericACPDriver: T3ProviderDriver, @unchecked Sendable {
    let kind: T3ProviderKind
    let transportKind: ProviderTransportKind = .acp
    var nativeCapabilities: ProviderNativeCapabilities {
        ProviderNativeCapabilities(
            supportsNativeFork: true,
            supportsNativeForkFromTurn: false,
            supportsNativeRollback: false,
            supportsForkWhileRunning: false
        )
    }

    private let searchPathsOverride: [String]?

    init(kind: T3ProviderKind, searchPaths: [String]? = nil) {
        self.kind = kind
        self.searchPathsOverride = searchPaths
    }

    static func defaultExecutableName(for kind: T3ProviderKind) -> String? {
        switch kind {
        case .grok: return "grok"
        case .kiro: return "kiro-cli"
        case .fx: return "fx"
        case .codebuddy: return "codebuddy"
        case .acpCustom, .openAIAPI, .anthropicAPI: return nil
        case .agy: return "agy"
        case .codex: return "codex-acp"
        case .claude: return "claude-agent-acp"
        case .opencode: return "opencode"
        case .pi: return "pi"
        }
    }

    static func defaultArguments(for kind: T3ProviderKind, runtimeMode: RuntimeMode = .approvalRequired) -> [String] {
        switch kind {
        case .grok:
            switch runtimeMode {
            case .fullAccess:
                return ["agent", "--always-approve", "stdio"]
            case .autoAcceptEdits:
                return ["--permission-mode", "auto", "agent", "stdio"]
            case .disabled, .readOnly, .approvalRequired:
                return ["--permission-mode", "default", "agent", "stdio"]
            }
        case .kiro:
            return ["acp", "--agent-engine=v3", "--auth-method=cli"]
        case .fx:
            return ["acp"]
        case .codebuddy:
            switch runtimeMode {
            case .autoAcceptEdits:
                return ["--acp", "--permission-mode", "acceptEdits"]
            case .disabled, .readOnly, .approvalRequired, .fullAccess:
                return ["--acp"]
            }
        case .acpCustom:
            return []
        case .agy:
            return ["acp", "--stdio"]
        default:
            return []
        }
    }

    static func isRegistrySource(_ config: ProviderInstanceConfig) -> Bool {
        if let source = ProviderInstanceConfig.nonEmpty(config.acpSource)?.lowercased() {
            return source == "registry"
        }
        return ProviderInstanceConfig.nonEmpty(config.acpRegistryAgentID) != nil
    }

    static func resolvedRegistryAgentID(for config: ProviderInstanceConfig) -> String? {
        guard isRegistrySource(config) else { return nil }
        return ProviderInstanceConfig.nonEmpty(config.acpRegistryAgentID)
    }

    static func resolvedAuthMethodID(configured: String?, initializeResult: JSONValue? = nil) -> String? {
        if let explicit = ProviderInstanceConfig.nonEmpty(configured) {
            return explicit
        }
        if let methods = initializeResult?["authMethods"]?.arrayValue {
            for method in methods {
                if let id = ProviderInstanceConfig.nonEmpty(method["id"]?.stringValue) {
                    return id
                }
            }
        }
        return nil
    }

    static func buildEnvironment(
        config: ProviderInstanceConfig,
        registryEnvironment: [String: String] = [:]
    ) -> [String: String] {
        var env = LocalAgentEnvironment.environment()
        for (k, v) in registryEnvironment {
            env[k] = v
        }
        if config.kind == .codebuddy,
           config.authMethod == .apiKey,
           let apiKey = ProviderInstanceConfig.nonEmpty(config.apiKey) {
            env["CODEBUDDY_API_KEY"] = apiKey
        }
        for (k, v) in config.environmentOverrides {
            env[k] = v
        }
        return env
    }

    func resolveExecutablePath(config: ProviderInstanceConfig) -> String? {
        guard !AppEnvironment.isAppStore else { return nil }
        if let explicit = ProviderInstanceConfig.expandTildePath(config.executablePath) {
            if explicit.contains("/") {
                return FileManager.default.isExecutableFile(atPath: explicit) ? explicit : nil
            }
            return LocalAgentEnvironment.resolve(executable: explicit, searchPaths: searchPathsOverride)
        }
        if let agentID = Self.resolvedRegistryAgentID(for: config),
           let agentExe = LocalAgentEnvironment.resolve(executable: agentID, searchPaths: searchPathsOverride) {
            return agentExe
        }
        guard let defaultName = Self.defaultExecutableName(for: kind) else { return nil }
        return LocalAgentEnvironment.resolve(executable: defaultName, searchPaths: searchPathsOverride)
    }

    func resolveLaunchSpec(
        config: ProviderInstanceConfig,
        runtimeMode: RuntimeMode = .approvalRequired,
        registryIndex: ACPRegistryIndex? = nil
    ) -> (executable: String, arguments: [String], environment: [String: String])? {
        guard !AppEnvironment.isAppStore else { return nil }
        if let exe = resolveExecutablePath(config: config) {
            let args = config.customArguments.isEmpty
                ? Self.defaultArguments(for: kind, runtimeMode: runtimeMode)
                : config.customArguments
            return (exe, args, Self.buildEnvironment(config: config))
        }

        if let agentID = Self.resolvedRegistryAgentID(for: config),
           let agent = registryIndex?.agents.first(where: { $0.id == agentID }) {
            if let binary = agent.distribution.binary?[ACPRegistryClient.currentPlatformKey],
               let cmd = ProviderInstanceConfig.expandTildePath(binary.cmd) {
                let resolvedCmd = cmd.contains("/")
                    ? (FileManager.default.isExecutableFile(atPath: cmd) ? cmd : nil)
                    : LocalAgentEnvironment.resolve(executable: cmd, searchPaths: searchPathsOverride)
                if let resolvedCmd {
                    let args = config.customArguments.isEmpty ? (binary.args ?? []) : config.customArguments
                    return (resolvedCmd, args, Self.buildEnvironment(config: config, registryEnvironment: binary.env ?? [:]))
                }
            }
            if let npx = agent.distribution.npx,
               let npxPath = LocalAgentEnvironment.resolve(executable: "npx", searchPaths: searchPathsOverride) {
                let args = ["-y", npx.package] + (npx.args ?? []) + config.customArguments
                return (npxPath, args, Self.buildEnvironment(config: config, registryEnvironment: npx.env ?? [:]))
            }
            if let uvx = agent.distribution.uvx,
               let uvxPath = LocalAgentEnvironment.resolve(executable: "uvx", searchPaths: searchPathsOverride) {
                let args = [uvx.package] + (uvx.args ?? []) + config.customArguments
                return (uvxPath, args, Self.buildEnvironment(config: config, registryEnvironment: uvx.env ?? [:]))
            }
        }
        return nil
    }

    func probeHealth(config: ProviderInstanceConfig) async -> ProviderHealthStatus {
        guard !AppEnvironment.isAppStore else {
            return ProviderHealthStatus(
                provider: kind,
                instanceID: config.id,
                isInstalled: false,
                isAuthenticated: false,
                transportKind: .acp,
                activeAuthMethod: config.authMethod,
                detail: ProviderDriverError.unavailableInAppStore.errorDescription
            )
        }
        if Self.isRegistrySource(config), Self.resolvedRegistryAgentID(for: config) == nil {
            return ProviderHealthStatus(
                provider: kind,
                instanceID: config.id,
                isInstalled: false,
                isAuthenticated: false,
                transportKind: .acp,
                activeAuthMethod: config.authMethod,
                detail: "ACP Registry agent ID is required."
            )
        }
        guard let exe = resolveExecutablePath(config: config) else {
            let expected = Self.resolvedRegistryAgentID(for: config)
                ?? Self.defaultExecutableName(for: kind)
                ?? "custom ACP executable"
            return ProviderHealthStatus(
                provider: kind,
                instanceID: config.id,
                isInstalled: false,
                isAuthenticated: false,
                transportKind: .acp,
                activeAuthMethod: config.authMethod,
                detail: "\(expected) was not found."
            )
        }
        return ProviderHealthStatus(
            provider: kind,
            instanceID: config.id,
            isInstalled: true,
            isAuthenticated: true,
            executablePath: exe,
            transportKind: .acp,
            activeAuthMethod: config.authMethod
        )
    }

    func listModels(config: ProviderInstanceConfig, cwd: URL?) async throws -> [ProviderModelDescriptor] {
        guard !AppEnvironment.isAppStore else {
            throw ProviderDriverError.unavailableInAppStore
        }
        let spec: (executable: String, arguments: [String], environment: [String: String])
        if let localSpec = resolveLaunchSpec(config: config) {
            spec = localSpec
        } else if Self.resolvedRegistryAgentID(for: config) != nil,
                  let fetched = try? await ACPRegistryClient.fetchRegistry(),
                  let registrySpec = resolveLaunchSpec(config: config, registryIndex: fetched) {
            spec = registrySpec
        } else {
            throw ProviderDriverError.notInstalled(kind, detail: "Executable not found")
        }

        let workDir = cwd ?? FileManager.default.temporaryDirectory
        let proc = try InteractiveLineProcess(
            executable: spec.executable,
            arguments: spec.arguments,
            environment: spec.environment,
            workingDirectory: workDir
        )
        let rpc = JSONRPCConnection(provider: kind, process: proc)
        defer { Task { await rpc.close() } }

        let initResult = try await rpc.request(method: "initialize", params: AntigravityDriver.makeInitializeParams())
        if let explicitAuth = ProviderInstanceConfig.nonEmpty(config.acpAuthMethodID) {
            _ = try? await rpc.request(method: "authenticate", params: .object(["methodId": .string(explicitAuth)]))
        }
        let sessionResult: JSONValue
        do {
            sessionResult = try await rpc.request(
                method: "session/new",
                params: .object(["cwd": .string(workDir.path), "mcpServers": .array([])])
            )
        } catch {
            if let fallbackAuth = Self.resolvedAuthMethodID(configured: config.acpAuthMethodID, initializeResult: initResult) {
                _ = try? await rpc.request(method: "authenticate", params: .object(["methodId": .string(fallbackAuth)]))
                sessionResult = try await rpc.request(
                    method: "session/new",
                    params: .object(["cwd": .string(workDir.path), "mcpServers": .array([])])
                )
            } else {
                throw error
            }
        }
        if let sid = sessionResult["sessionId"]?.stringValue {
            _ = try? await rpc.request(method: "session/close", params: .object(["sessionId": .string(sid)]))
        }
        return AntigravityDriver.parseModelDescriptors(from: sessionResult).map {
            var item = $0
            item.provider = kind
            return item
        }
    }

    func listSlashCommands(config: ProviderInstanceConfig, cwd: URL?) async -> [ProviderSlashCommandDescriptor] {
        guard !AppEnvironment.isAppStore, kind == .codebuddy else { return [] }
        let realHome = URL(fileURLWithPath: Sandbox.realHome, isDirectory: true)
        var commandDirs: [URL] = [realHome.appendingPathComponent(".codebuddy/commands", isDirectory: true)]
        var skillDirs: [URL] = [
            realHome.appendingPathComponent(".codebuddy/skills", isDirectory: true),
            realHome.appendingPathComponent(".agents/skills", isDirectory: true),
        ]
        if let cwd {
            commandDirs.append(cwd.appendingPathComponent(".codebuddy/commands", isDirectory: true))
            skillDirs.append(cwd.appendingPathComponent(".codebuddy/skills", isDirectory: true))
            skillDirs.append(cwd.appendingPathComponent(".agents/skills", isDirectory: true))
        }
        let dirCommands = ProviderRegistry.ProviderCommandDiscovery.scanMarkdownCommands(in: commandDirs)
        let dirSkills = ProviderRegistry.ProviderCommandDiscovery.scanSkillDirectories(skillDirs)
        var acpCommands: [ProviderSlashCommandDescriptor] = []
        if let spec = resolveLaunchSpec(config: config) {
            acpCommands = await Self.probeACPAvailableCommands(spec: spec, cwd: cwd ?? FileManager.default.temporaryDirectory, provider: kind)
        }
        return ProviderRegistry.ProviderCommandDiscovery.merge([acpCommands, dirCommands, dirSkills])
    }

    private actor ACPCommandCollector {
        private var commands: [ProviderSlashCommandDescriptor] = []
        func update(_ next: [ProviderSlashCommandDescriptor]) {
            commands = next
        }
        func snapshot() -> [ProviderSlashCommandDescriptor] {
            commands
        }
    }

    private static func probeACPAvailableCommands(
        spec: (executable: String, arguments: [String], environment: [String: String]),
        cwd: URL,
        provider: T3ProviderKind
    ) async -> [ProviderSlashCommandDescriptor] {
        guard let proc = try? InteractiveLineProcess(
            executable: spec.executable,
            arguments: spec.arguments,
            environment: spec.environment,
            workingDirectory: cwd
        ) else {
            return []
        }
        let collector = ACPCommandCollector()
        let rpc = JSONRPCConnection(provider: provider, process: proc)
        await rpc.setHandlers(
            onNotification: { method, params in
                guard method == "session/update",
                      let update = params?["update"],
                      update["sessionUpdate"]?.stringValue == "available_commands_update" else {
                    return
                }
                let parsed = AntigravityDriver.parseAvailableCommands(from: params)
                if !parsed.isEmpty {
                    await collector.update(parsed)
                }
            },
            onServerRequest: nil
        )
        defer { Task { await rpc.close() } }
        guard let _ = try? await rpc.request(method: "initialize", params: AntigravityDriver.makeInitializeParams(), timeout: 8.0),
              let session = try? await rpc.request(
                  method: "session/new",
                  params: .object(["cwd": .string(cwd.path), "mcpServers": .array([])]),
                  timeout: 8.0
              ) else {
            return []
        }
        try? await Task.sleep(nanoseconds: 500_000_000)
        if let sid = session["sessionId"]?.stringValue {
            _ = try? await rpc.request(method: "session/close", params: .object(["sessionId": .string(sid)]), timeout: 1.0)
        }
        return await collector.snapshot()
    }

    func startSession(
        config: ProviderInstanceConfig,
        cwd: URL,
        resumeSessionID: String?,
        runtimeMode: RuntimeMode,
        modelSelection: ModelSelection?
    ) async throws -> any T3ProviderSession {
        guard !AppEnvironment.isAppStore else {
            throw ProviderDriverError.unavailableInAppStore
        }
        let spec: (executable: String, arguments: [String], environment: [String: String])
        if let localSpec = resolveLaunchSpec(config: config, runtimeMode: runtimeMode) {
            spec = localSpec
        } else if Self.resolvedRegistryAgentID(for: config) != nil,
                  let fetched = try? await ACPRegistryClient.fetchRegistry(),
                  let registrySpec = resolveLaunchSpec(config: config, runtimeMode: runtimeMode, registryIndex: fetched) {
            spec = registrySpec
        } else {
            throw ProviderDriverError.notInstalled(kind, detail: "Executable not found")
        }

        let session = GenericACPSession(
            provider: kind,
            executable: spec.executable,
            arguments: spec.arguments,
            environment: spec.environment,
            cwd: cwd,
            runtimeMode: runtimeMode,
            modelSelection: modelSelection,
            authMethodID: ProviderInstanceConfig.nonEmpty(config.acpAuthMethodID)
        )
        do {
            try await session.connect(resumeSessionID: resumeSessionID)
            return session
        } catch {
            await session.close()
            throw error
        }
    }

    func forkSession(
        config: ProviderInstanceConfig,
        cwd: URL,
        sourceSessionID: String,
        boundaryTurnID: String?,
        boundaryAssistantMessageID: String?,
        nextUserMessageID: String?,
        runtimeMode: RuntimeMode,
        modelSelection: ModelSelection?
    ) async throws -> (any T3ProviderSession)? {
        guard !AppEnvironment.isAppStore else { return nil }
        let spec: (executable: String, arguments: [String], environment: [String: String])
        if let localSpec = resolveLaunchSpec(config: config, runtimeMode: runtimeMode) {
            spec = localSpec
        } else if Self.resolvedRegistryAgentID(for: config) != nil,
                  let fetched = try? await ACPRegistryClient.fetchRegistry(),
                  let registrySpec = resolveLaunchSpec(config: config, runtimeMode: runtimeMode, registryIndex: fetched) {
            spec = registrySpec
        } else {
            return nil
        }

        let session = GenericACPSession(
            provider: kind,
            executable: spec.executable,
            arguments: spec.arguments,
            environment: spec.environment,
            cwd: cwd,
            runtimeMode: runtimeMode,
            modelSelection: modelSelection,
            authMethodID: ProviderInstanceConfig.nonEmpty(config.acpAuthMethodID)
        )
        do {
            let forked = try await session.connectFork(sourceSessionID: sourceSessionID)
            if !forked {
                await session.close()
                return nil
            }
            return session
        } catch {
            await session.close()
            throw error
        }
    }
}

/// Reusable interactive ACP JSON-RPC session shared by `.grok`, `.kiro`, `.fx`, `.codebuddy`, `.acpCustom`, and ACP fallbacks.
final class GenericACPSession: T3ProviderSession, @unchecked Sendable {
    let provider: T3ProviderKind
    var sessionID: String { sessionIDBox.get() }

    private let sessionIDBox = LockedSessionIDBox()
    private let stateActor: GenericACPSessionActor

    init(
        provider: T3ProviderKind,
        executable: String,
        arguments: [String],
        environment: [String: String],
        cwd: URL,
        runtimeMode: RuntimeMode,
        modelSelection: ModelSelection?,
        authMethodID: String? = nil
    ) {
        self.provider = provider
        self.stateActor = GenericACPSessionActor(
            provider: provider,
            executable: executable,
            arguments: arguments,
            environment: environment,
            cwd: cwd,
            runtimeMode: runtimeMode,
            modelSelection: modelSelection,
            authMethodID: authMethodID
        )
    }

    func connect(resumeSessionID: String?) async throws {
        let sid = try await stateActor.connect(resumeSessionID: resumeSessionID)
        sessionIDBox.set(sid)
    }

    func connectFork(sourceSessionID: String) async throws -> Bool {
        if let sid = try await stateActor.connectFork(sourceSessionID: sourceSessionID) {
            sessionIDBox.set(sid)
            return true
        }
        return false
    }

    func sendPrompt(
        _ prompt: String,
        attachments: [ChatAttachment],
        interactionMode: InteractionMode,
        runtimeMode: RuntimeMode,
        modelSelection: ModelSelection?,
        onDelta: @escaping @Sendable (ProviderStreamDelta) -> Void
    ) async throws {
        try await stateActor.sendPrompt(
            prompt,
            attachments: attachments,
            interactionMode: interactionMode,
            runtimeMode: runtimeMode,
            modelSelection: modelSelection,
            onDelta: onDelta
        )
    }

    func steer(_ prompt: String) async throws {
        try await stateActor.steer(prompt, attachments: [])
    }

    func steer(_ prompt: String, attachments: [ChatAttachment]) async throws {
        try await stateActor.steer(prompt, attachments: attachments)
    }

    func interrupt() async throws {
        await stateActor.interrupt()
    }

    func respondToPermission(requestID: String, decision: RuntimeRequestDecision) async throws {
        await stateActor.respondToPermission(requestID: requestID, decision: decision)
    }

    func respondToUserInput(requestID: String, answers: [String: [String]]) async throws {
        await stateActor.respondToUserInput(requestID: requestID, answers: answers)
    }

    func updateModelSelection(_ selection: ModelSelection) async throws {
        await stateActor.updateModelSelection(selection)
    }

    func close() async {
        await stateActor.close()
    }

    var handlesReadOnlyDenialRecoveryInternally: Bool { true }

    static func buildPromptBlocks(
        prompt: String,
        attachments: [ChatAttachment],
        supportsImages: Bool = true
    ) -> [JSONValue] {
        GenericACPSessionActor.buildPromptBlocks(
            prompt: prompt,
            attachments: attachments,
            supportsImages: supportsImages
        )
    }

    static func makeSteerParams(sessionID: String, blocks: [JSONValue]) -> JSONValue {
        GenericACPSessionActor.makeSteerParams(sessionID: sessionID, blocks: blocks)
    }
}

private actor GenericACPSessionActor {
    private let provider: T3ProviderKind
    private let executable: String
    private let arguments: [String]
    private let environment: [String: String]
    private let cwd: URL
    private var runtimeMode: RuntimeMode
    private var modelSelection: ModelSelection?
    private var appliedInteractionMode: InteractionMode = .default
    private var defaultModeID: String = "default"
    private let authMethodID: String?
    private var sessionID: String?
    private var rpc: JSONRPCConnection?
    private var supportsImagePromptBlock = true
    private var activeDeltaHandler: (@Sendable (ProviderStreamDelta) -> Void)?
    private var pendingReplies = ProviderPendingReplyStore()
    private var thinkingTimer = ProviderThinkingTimer()
    private var promptGeneration: UInt64 = 0
    private var activePromptSlot: (generation: UInt64, task: Task<Result<JSONValue, Error>, Never>)?
    private var turnCancelled = false
    private var suppressedTaskStepToolCallIDs: Set<String> = []
    private var activeChildSubagents: [String: SubagentUpdatePayload] = [:]
    private var readOnlyAttemptTracker = ACPReadOnlyAttemptTracker()
    private var usageAccumulator = ACPTurnUsageAccumulator()

    init(
        provider: T3ProviderKind,
        executable: String,
        arguments: [String],
        environment: [String: String],
        cwd: URL,
        runtimeMode: RuntimeMode,
        modelSelection: ModelSelection?,
        authMethodID: String?
    ) {
        self.provider = provider
        self.executable = executable
        self.arguments = arguments
        self.environment = environment
        self.cwd = cwd
        self.runtimeMode = runtimeMode
        self.modelSelection = modelSelection
        self.authMethodID = authMethodID
    }

    func connect(resumeSessionID: String?) async throws -> String {
        let proc = try InteractiveLineProcess(
            executable: executable,
            arguments: arguments,
            environment: environment,
            workingDirectory: cwd
        )
        let conn = JSONRPCConnection(provider: provider, process: proc)
        await conn.setHandlers(
            onNotification: { [weak self] method, params in
                await self?.handleNotification(method: method, params: params)
            },
            onServerRequest: { [weak self] id, method, params in
                await self?.handleServerRequest(id: id, method: method, params: params)
            },
            onDisconnect: { [weak self] _ in
                Task { await self?.drainPendingPermissions() }
            }
        )
        self.rpc = conn

        do {
            let initResult = try await conn.request(method: "initialize", params: AntigravityDriver.makeInitializeParams())
            if let imageCap = initResult["agentCapabilities"]?["promptCapabilities"]?["image"]?.boolValue {
                supportsImagePromptBlock = imageCap
            }
            if let explicitAuth = ProviderInstanceConfig.nonEmpty(authMethodID) {
                _ = try? await conn.request(method: "authenticate", params: .object(["methodId": .string(explicitAuth)]))
            }

            func openSession() async throws -> (sid: String, response: JSONValue) {
                if let resume = resumeSessionID?.trimmingCharacters(in: .whitespacesAndNewlines), !resume.isEmpty {
                    if let resumed = try? await conn.request(
                        method: "session/resume",
                        params: .object(["sessionId": .string(resume), "cwd": .string(cwd.path), "mcpServers": .array([])])
                    ) {
                        return (resumed["sessionId"]?.stringValue ?? resume, resumed)
                    }
                    let loaded = try await conn.request(
                        method: "session/load",
                        params: .object(["sessionId": .string(resume), "cwd": .string(cwd.path), "mcpServers": .array([])])
                    )
                    return (loaded["sessionId"]?.stringValue ?? resume, loaded)
                }
                let created = try await conn.request(
                    method: "session/new",
                    params: .object(["cwd": .string(cwd.path), "mcpServers": .array([])])
                )
                guard let newID = created["sessionId"]?.stringValue, !newID.isEmpty else {
                    throw ProviderDriverError.protocolError(provider, detail: "session/new returned no sessionId")
                }
                return (newID, created)
            }

            let opened: (sid: String, response: JSONValue)
            do {
                opened = try await openSession()
            } catch {
                if let fallbackAuth = GenericACPDriver.resolvedAuthMethodID(configured: authMethodID, initializeResult: initResult) {
                    _ = try? await conn.request(method: "authenticate", params: .object(["methodId": .string(fallbackAuth)]))
                    opened = try await openSession()
                } else {
                    throw error
                }
            }
            self.sessionID = opened.sid
            if let mode = ProviderInstanceConfig.nonEmpty(opened.response["modes"]?["currentModeId"]?.stringValue),
               mode.lowercased() != "plan" {
                self.defaultModeID = mode
            }
            self.appliedInteractionMode = .default

            await applyModelAndOptions(modelSelection, to: conn, sessionID: opened.sid)
            return opened.sid
        } catch {
            await close()
            throw error
        }
    }

    func connectFork(sourceSessionID: String) async throws -> String? {
        let proc = try InteractiveLineProcess(
            executable: executable,
            arguments: arguments,
            environment: environment,
            workingDirectory: cwd
        )
        let conn = JSONRPCConnection(provider: provider, process: proc)
        await conn.setHandlers(
            onNotification: { [weak self] method, params in
                await self?.handleNotification(method: method, params: params)
            },
            onServerRequest: { [weak self] id, method, params in
                await self?.handleServerRequest(id: id, method: method, params: params)
            },
            onDisconnect: { [weak self] _ in
                Task { await self?.drainPendingPermissions() }
            }
        )
        self.rpc = conn

        do {
            let initResult = try await conn.request(method: "initialize", params: AntigravityDriver.makeInitializeParams())
            if let imageCap = initResult["agentCapabilities"]?["promptCapabilities"]?["image"]?.boolValue {
                supportsImagePromptBlock = imageCap
            }
            if let explicitAuth = ProviderInstanceConfig.nonEmpty(authMethodID) {
                _ = try? await conn.request(method: "authenticate", params: .object(["methodId": .string(explicitAuth)]))
            } else if let fallbackAuth = GenericACPDriver.resolvedAuthMethodID(configured: authMethodID, initializeResult: initResult) {
                _ = try? await conn.request(method: "authenticate", params: .object(["methodId": .string(fallbackAuth)]))
            }

            let forkCap = initResult["agentCapabilities"]?["sessionCapabilities"]?["fork"]
            guard let forkCap, !forkCap.isNull else {
                await close()
                return nil
            }

            guard let forked = try? await conn.request(
                method: "session/fork",
                params: .object([
                    "sessionId": .string(sourceSessionID),
                    "cwd": .string(cwd.path),
                    "mcpServers": .array([]),
                ])
            ),
            let rawSID = forked["sessionId"]?.stringValue,
            let sid = ProviderInstanceConfig.nonEmpty(rawSID),
            sid != sourceSessionID else {
                await close()
                return nil
            }
            self.sessionID = sid
            if let mode = ProviderInstanceConfig.nonEmpty(forked["modes"]?["currentModeId"]?.stringValue),
               mode.lowercased() != "plan" {
                self.defaultModeID = mode
            }
            self.appliedInteractionMode = .default
            await applyModelAndOptions(modelSelection, to: conn, sessionID: sid)
            return sid
        } catch {
            await close()
            throw error
        }
    }

    func sendPrompt(
        _ prompt: String,
        attachments: [ChatAttachment],
        interactionMode: InteractionMode,
        runtimeMode: RuntimeMode,
        modelSelection: ModelSelection?,
        onDelta: @escaping @Sendable (ProviderStreamDelta) -> Void
    ) async throws {
        guard let rpc, let sessionID else {
            throw ProviderDriverError.sessionNotStarted(provider)
        }
        self.runtimeMode = runtimeMode
        self.activeDeltaHandler = onDelta
        self.thinkingTimer.reset()
        onDelta(.sessionStarted(sessionID: sessionID, metadata: [:]))

        if let modelSelection, modelSelection != self.modelSelection {
            self.modelSelection = modelSelection
            await applyModelAndOptions(modelSelection, to: rpc, sessionID: sessionID)
        }
        if interactionMode != appliedInteractionMode {
            let modeID = interactionMode == .plan ? "plan" : defaultModeID
            _ = try? await rpc.request(
                method: "session/set_mode",
                params: .object(["sessionId": .string(sessionID), "modeId": .string(modeID)])
            )
            appliedInteractionMode = interactionMode
        }
        if provider == .kiro {
            let autopilot = runtimeMode == .fullAccess ? "on" : "off"
            _ = try? await rpc.request(
                method: "session/set_config_option",
                params: .object(["sessionId": .string(sessionID), "configId": .string("autopilot"), "value": .string(autopilot)])
            )
        }

        let promptBlocks = Self.buildPromptBlocks(
            prompt: prompt,
            attachments: attachments,
            supportsImages: supportsImagePromptBlock
        )

        turnCancelled = false
        readOnlyAttemptTracker.reset()
        usageAccumulator.reset()
        promptGeneration &+= 1
        let initialGeneration = promptGeneration
        let initialTask = Task<Result<JSONValue, Error>, Never> { [weak self] in
            guard let self else { return .failure(CancellationError()) }
            return await self.executeSessionPromptTask(
                rpc: rpc,
                sessionID: sessionID,
                promptBlocks: promptBlocks,
                generation: initialGeneration,
                signal: nil
            )
        }
        activePromptSlot = (initialGeneration, initialTask)

        let resp: JSONValue
        do {
            resp = try await withTaskCancellationHandler {
                defer { drainPendingPermissions() }
                var recoveryCount = 0
                while let current = activePromptSlot {
                    let result = await current.task.value
                    if turnCancelled || Task.isCancelled {
                        activePromptSlot = nil
                        throw CancellationError()
                    }
                    if promptGeneration != current.generation {
                        // Superseded by an in-flight steer prompt; keep turn open for the replacement prompt.
                        recoveryCount = 0
                        continue
                    }
                    activePromptSlot = nil
                    switch result {
                    case .success(let value):
                        let stopReason = value["stopReason"]?.stringValue
                        if let activeRPC = self.rpc,
                           readOnlyAttemptTracker.shouldRecover(
                               runtimeMode: self.runtimeMode,
                               stopReason: stopReason,
                               recoveryCount: recoveryCount
                           ),
                           let latestDenial = readOnlyAttemptTracker.denials.last {
                            let blocked = readOnlyAttemptTracker.denials
                            recoveryCount += 1
                            readOnlyAttemptTracker.reset()
                            onDelta(.statusNote(ACPReadOnlyAttemptTracker.recoveryStatusNote(
                                reason: latestDenial.reason,
                                attempt: recoveryCount
                            )))
                            let recoveryPrompt = ACPTransport.makePermissionDeniedRecoveryPrompt(blocked: blocked)
                            let recoveryBlocks = Self.buildPromptBlocks(
                                prompt: recoveryPrompt,
                                attachments: [],
                                supportsImages: supportsImagePromptBlock
                            )
                            if turnCancelled || Task.isCancelled {
                                throw CancellationError()
                            }
                            promptGeneration &+= 1
                            let recoveryGeneration = promptGeneration
                            let recoveryTask = Task<Result<JSONValue, Error>, Never> { [weak self] in
                                guard let self else { return .failure(CancellationError()) }
                                return await self.executeSessionPromptTask(
                                    rpc: activeRPC,
                                    sessionID: sessionID,
                                    promptBlocks: recoveryBlocks,
                                    generation: recoveryGeneration,
                                    signal: nil
                                )
                            }
                            activePromptSlot = (recoveryGeneration, recoveryTask)
                            continue
                        }
                        return value
                    case .failure(let error):
                        throw error
                    }
                }
                throw CancellationError()
            } onCancel: {
                Task { [weak self] in
                    await self?.cancelActiveTurn()
                }
            }
        } catch {
            let wasCancelled = turnCancelled || Task.isCancelled || (error is CancellationError)
            thinkingTimer.finishIfNeeded(onDelta: onDelta)
            convergeRunningChildSubagents(status: wasCancelled ? .cancelled : .failed, onDelta: onDelta)
            throw error
        }
        thinkingTimer.finishIfNeeded(onDelta: onDelta)
        let stopReason = resp["stopReason"]?.stringValue
        let wasCancelled = turnCancelled || stopReason?.lowercased() == "cancelled"
        convergeRunningChildSubagents(status: wasCancelled ? .cancelled : .completed, onDelta: onDelta)
        let resultUsageRaw = (resp["usage"]?.isNull == false) ? resp["usage"] : resp["_meta"]?["usage"]
        var finalCredits: Double? = nil
        if let usage = AntigravityDriver.parseUsage(from: resultUsageRaw) {
            let finalUsage = usageAccumulator.ingest(update: resp, parsed: usage)
            finalCredits = finalUsage.creditsUsed
            onDelta(.usageUpdated(finalUsage))
        }
        if provider == .codebuddy {
            let quotaReading = AntigravityDriver.parseCodeBuddyQuota(from: resp)
            if quotaReading != nil || finalCredits != nil {
                let homePath = Self.resolvedCodeBuddyHome(from: environment)
                let currentModel = modelSelection?.modelID
                let turnID = "\(sessionID)#\(promptGeneration)"
                Task {
                    await ProviderQuotaService.shared.recordCodeBuddyRuntimeUsage(
                        codebuddyHomePath: homePath,
                        activeModelID: currentModel,
                        quota: quotaReading,
                        turnID: turnID,
                        turnCredits: finalCredits
                    )
                }
            }
        }
        onDelta(.turnCompleted(stopReason: stopReason))
    }

    func steer(_ prompt: String, attachments: [ChatAttachment]) async throws {
        if provider == .codebuddy {
            try await steerRunningTurn(prompt, attachments: attachments)
            return
        }
        try await restartTurnWithSteerPrompt(prompt)
    }

    /// Hands the message to the running turn through the agent's own steering request.
    /// The turn keeps its tools, subagents, and context; nothing is cancelled here.
    private func steerRunningTurn(_ prompt: String, attachments: [ChatAttachment]) async throws {
        guard let rpc, let sessionID else {
            throw ProviderDriverError.sessionNotStarted(provider)
        }
        guard activePromptSlot != nil, !turnCancelled else {
            throw ProviderDriverError.protocolError(
                provider,
                detail: L(
                    "the turn already finished",
                    "当前回合已经结束"
                )
            )
        }
        let blocks = Self.buildPromptBlocks(
            prompt: prompt,
            attachments: attachments,
            supportsImages: supportsImagePromptBlock
        )
        let response: JSONValue
        do {
            response = try await rpc.request(
                method: "session/steer",
                params: Self.makeSteerParams(sessionID: sessionID, blocks: blocks)
            )
        } catch {
            throw ProviderDriverError.protocolError(
                provider,
                detail: L(
                    "this agent does not accept messages mid-turn",
                    "该 agent 暂不支持回合内插话"
                )
            )
        }
        if response["steered"]?.boolValue == true { return }
        let reason = response["reason"]?.stringValue
        let detail: String
        switch reason?.lowercased() {
        case "idle":
            detail = L("the agent is no longer working on this turn", "agent 已不在这一回合中工作")
        case "stale":
            detail = L("the turn moved on before the message arrived", "消息到达时回合已经推进")
        default:
            detail = L("the agent kept the message out of this turn", "agent 未接收这条回合内消息")
        }
        throw ProviderDriverError.protocolError(provider, detail: detail)
    }

    private func restartTurnWithSteerPrompt(_ prompt: String) async throws {
        guard let rpc, let sessionID else {
            throw ProviderDriverError.sessionNotStarted(provider)
        }
        guard let previousSlot = activePromptSlot, !turnCancelled else {
            throw ProviderDriverError.protocolError(provider, detail: "Turn already completed before steer could be delivered.")
        }
        promptGeneration &+= 1
        let steerGen = promptGeneration
        let promptBlocks: [JSONValue] = [.object(["type": .string("text"), "text": .string(prompt)])]

        let signal = ACPDispatchOnceSignal()
        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { (cont: CheckedContinuation<Void, Error>) in
                signal.attach(cont)
                if Task.isCancelled {
                    signal.fail(CancellationError())
                    return
                }
                self.readOnlyAttemptTracker.reset()
                previousSlot.task.cancel()
                let steerTask = Task<Result<JSONValue, Error>, Never> { [weak self] in
                    guard let self else {
                        signal.fail(CancellationError())
                        return .failure(CancellationError())
                    }
                    await self.interrupt()
                    return await self.executeSessionPromptTask(
                        rpc: rpc,
                        sessionID: sessionID,
                        promptBlocks: promptBlocks,
                        generation: steerGen,
                        signal: signal
                    )
                }
                self.activePromptSlot = (steerGen, steerTask)
            }
        } onCancel: {
            signal.fail(CancellationError())
        }
    }

    static func makeSteerParams(sessionID: String, blocks: [JSONValue]) -> JSONValue {
        .object([
            "sessionId": .string(sessionID),
            "contentBlocks": .array(blocks),
        ])
    }

    private func applyModelAndOptions(
        _ selection: ModelSelection?,
        to rpc: JSONRPCConnection,
        sessionID: String
    ) async {
        guard let selection else { return }
        if let modelID = ProviderInstanceConfig.nonEmpty(selection.modelID) {
            _ = try? await rpc.request(
                method: "session/set_model",
                params: .object(["sessionId": .string(sessionID), "modelId": .string(modelID)])
            )
        }
        let thoughtLevel = ProviderInstanceConfig.nonEmpty(selection.reasoningEffort)
            ?? ProviderInstanceConfig.nonEmpty(selection.options.first(where: { $0.optionID == "thought_level" })?.value)
        if let thoughtLevel {
            _ = try? await rpc.request(
                method: "session/set_config_option",
                params: .object([
                    "sessionId": .string(sessionID),
                    "configId": .string("thought_level"),
                    "value": .string(thoughtLevel),
                ])
            )
        }
        for opt in selection.options where opt.optionID != "model" && opt.optionID != "thought_level" {
            guard let val = ProviderInstanceConfig.nonEmpty(opt.value) else { continue }
            _ = try? await rpc.request(
                method: "session/set_config_option",
                params: .object([
                    "sessionId": .string(sessionID),
                    "configId": .string(opt.optionID),
                    "value": .string(val),
                ])
            )
        }
    }

    private func isPromptGenerationActive(_ generation: UInt64) -> Bool {
        !turnCancelled && promptGeneration == generation
    }

    private func cancelActiveTurn() async {
        turnCancelled = true
        let slotTask = activePromptSlot?.task
        activePromptSlot = nil
        slotTask?.cancel()
        await interrupt()
        drainPendingPermissions()
    }

    private func executeSessionPromptTask(
        rpc: JSONRPCConnection,
        sessionID: String,
        promptBlocks: [JSONValue],
        generation: UInt64,
        signal: ACPDispatchOnceSignal?
    ) async -> Result<JSONValue, Error> {
        await ACPSharedHelpers.executePromptWithBusyRetry(
            rpc: rpc,
            sessionID: sessionID,
            promptBlocks: promptBlocks,
            signal: signal,
            isStillActive: { [weak self] in
                guard let self else { return false }
                return await self.isPromptGenerationActive(generation)
            }
        )
    }

    func interrupt() async {
        guard let rpc, let sessionID else { return }
        _ = try? await rpc.notify(method: "session/cancel", params: .object(["sessionId": .string(sessionID)]))
    }

    func respondToPermission(requestID: String, decision: RuntimeRequestDecision) {
        pendingReplies.resolvePermission(id: requestID, decision: decision)
    }

    func respondToUserInput(requestID: String, answers: [String: [String]]) {
        pendingReplies.resolveUserInput(id: requestID, answers: answers)
    }

    private func cancelPendingReply(id: String) {
        pendingReplies.cancel(id: id)
    }

    func updateModelSelection(_ selection: ModelSelection) {
        self.modelSelection = selection
    }

    func close() async {
        drainPendingPermissions()
        if let rpc, let sessionID {
            _ = try? await rpc.request(method: "session/close", params: .object(["sessionId": .string(sessionID)]), timeout: 1.0)
        }
        await rpc?.close()
        self.rpc = nil
    }

    private func drainPendingPermissions() {
        pendingReplies.drainAll()
    }

    private func convergeRunningChildSubagents(
        status: AgentSubagentStatus,
        onDelta: @Sendable (ProviderStreamDelta) -> Void
    ) {
        for key in activeChildSubagents.keys.sorted() {
            guard var payload = activeChildSubagents[key], !payload.status.isTerminal else { continue }
            payload.status = status
            activeChildSubagents[key] = payload
            onDelta(.subagentUpdated(payload))
        }
    }

    private func handleNotification(method: String, params: JSONValue?) {
        guard method == "session/update", let onDelta = activeDeltaHandler else { return }
        if let notifSID = params?["sessionId"]?.stringValue,
           let rootSID = sessionID,
           !notifSID.isEmpty,
           notifSID != rootSID {
            let subID = "acp-child:\(notifSID)"
            if activeChildSubagents[notifSID] == nil {
                let payload = SubagentUpdatePayload(
                    subagentID: subID,
                    childSessionID: notifSID,
                    agentType: provider.rawValue,
                    status: .running
                )
                activeChildSubagents[notifSID] = payload
                onDelta(.subagentUpdated(payload))
            }
            for delta in AntigravityDriver.parseSessionUpdate(params) {
                switch delta {
                case .turnCompleted(let reason):
                    if var payload = activeChildSubagents[notifSID] {
                        payload.status = (reason?.lowercased() == "cancelled") ? .cancelled : .completed
                        activeChildSubagents[notifSID] = payload
                        onDelta(.subagentUpdated(payload))
                    }
                case .turnFailed(let detail):
                    if var payload = activeChildSubagents[notifSID] {
                        payload.status = .failed
                        payload.errorMessage = detail
                        activeChildSubagents[notifSID] = payload
                        onDelta(.subagentUpdated(payload))
                    }
                default:
                    if let childEvent = delta.subagentChildEvent {
                        onDelta(.subagentChildEvent(subagentID: subID, childSessionID: notifSID, event: childEvent))
                    }
                }
            }
            return
        }
        let rawUpdate = params?["update"] ?? params
        let isUsageUpdate = rawUpdate?["sessionUpdate"]?.stringValue == "usage_update"
        for delta in AntigravityDriver.parseSessionUpdate(params, knownTaskStepToolCallIDs: &suppressedTaskStepToolCallIDs) {
            switch delta {
            case .thinkingDelta:
                thinkingTimer.noteThinkingDelta()
                onDelta(delta)
            case .messageDelta(let chunk):
                readOnlyAttemptTracker.noteMessageDelta(chunk)
                thinkingTimer.finishIfNeeded(onDelta: onDelta)
                onDelta(delta)
            case .toolCallStarted, .taskStepsUpdated:
                thinkingTimer.finishIfNeeded(onDelta: onDelta)
                onDelta(delta)
            case .subagentUpdated(let payload):
                activeChildSubagents[payload.subagentID] = payload
                onDelta(delta)
            case .usageUpdated(let parsedUsage):
                let accumulated = isUsageUpdate
                    ? usageAccumulator.ingest(update: rawUpdate, parsed: parsedUsage)
                    : parsedUsage
                onDelta(.usageUpdated(accumulated))
                if provider == .codebuddy {
                    let quotaReading = AntigravityDriver.parseCodeBuddyQuota(from: rawUpdate)
                    if quotaReading != nil || accumulated.creditsUsed != nil || accumulated.originalCredits != nil {
                        let homePath = Self.resolvedCodeBuddyHome(from: environment)
                        let currentModel = modelSelection?.modelID
                        let turnCredits = accumulated.creditsUsed
                        let turnOrigCredits = accumulated.originalCredits
                        let turnID = "\(sessionID ?? "session")#\(promptGeneration)"
                        Task {
                            await ProviderQuotaService.shared.recordCodeBuddyRuntimeUsage(
                                codebuddyHomePath: homePath,
                                activeModelID: currentModel,
                                quota: quotaReading,
                                turnID: turnID,
                                turnCredits: turnCredits,
                                turnOriginalCredits: turnOrigCredits
                            )
                        }
                    }
                }
            default:
                onDelta(delta)
            }
        }
        // Fallback: surface CodeBuddy quota updates even if a minimal frame omits token counts.
        if isUsageUpdate,
           provider == .codebuddy,
           let quotaReading = AntigravityDriver.parseCodeBuddyQuota(from: rawUpdate) {
            let homePath = Self.resolvedCodeBuddyHome(from: environment)
            let currentModel = modelSelection?.modelID
            Task {
                await ProviderQuotaService.shared.recordCodeBuddyRuntimeUsage(
                    codebuddyHomePath: homePath,
                    activeModelID: currentModel,
                    quota: quotaReading
                )
            }
        }
    }

    private static func resolvedCodeBuddyHome(from environment: [String: String]) -> String {
        if let explicit = ProviderInstanceConfig.expandTildePath(
            environment["CODEBUDDY_HOME"],
            homeDirectory: Sandbox.realHome
        ) {
            return explicit
        }
        let baseHome = ProviderInstanceConfig.expandTildePath(
            environment["HOME"],
            homeDirectory: Sandbox.realHome
        ) ?? Sandbox.realHome
        return URL(fileURLWithPath: baseHome, isDirectory: true)
            .appendingPathComponent(".codebuddy", isDirectory: true)
            .path
    }

    private func handleServerRequest(id: JSONValue, method: String, params: JSONValue?) async -> JSONValue? {
        switch method {
        case "fs/read_text_file":
            let raw = ACPTransport.makeReadTextFileReply(id: id.foundationValue, params: params?.foundationObject, repoRoot: cwd)
            return JSONValue.fromAny(raw)
        case "session/request_permission":
            if let interaction = AntigravityDriver.extractInteractionUserInput(from: params) {
                let requestID = interaction.requestID
                activeDeltaHandler?(.userInputRequested(id: requestID, title: interaction.title, questions: interaction.questions))
                let answers: [String: [String]] = await withTaskCancellationHandler {
                    await withCheckedContinuation { cont in
                        pendingReplies.registerUserInput(id: requestID, continuation: cont)
                    }
                } onCancel: {
                    Task { [weak self] in
                        await self?.cancelPendingReply(id: requestID)
                    }
                }
                return ACPSharedHelpers.resolveInteractionSelectionOutcome(
                    requestID: requestID,
                    answers: answers,
                    params: params
                )
            }
            let options = params?["options"]?.arrayValue ?? []
            if runtimeMode == .fullAccess {
                return ACPSharedHelpers.selectPermissionOutcome(options: options, preferredKinds: ["allow_once", "allow_always"], allow: true)
            }
            if runtimeMode == .readOnly {
                let decision = ACPTransport.evaluateReadOnlyPermission(params: params?.foundationObject, repoRoot: cwd)
                if case .deny(let summary, let reason) = decision {
                    readOnlyAttemptTracker.recordDenial(summary: summary, reason: reason)
                    let toolCall = params?["toolCall"]
                    let reqID = toolCall?["toolCallId"]?.stringValue ?? "ro-denied-\(UUID().uuidString)"
                    let title = toolCall?["title"]?.stringValue ?? summary
                    activeDeltaHandler?(.toolCallUpdated(
                        id: reqID,
                        title: title,
                        status: .permissionDenied,
                        input: toolCall?["rawInput"]?.compactText(maxChars: 800),
                        output: "Read-only policy rejected (\(summary)): \(reason)"
                    ))
                    activeDeltaHandler?(.statusNote("Read-only policy rejected (\(summary)): \(reason)"))
                }
                return ACPSharedHelpers.selectPermissionOutcome(
                    options: options,
                    preferredKinds: decision.isAllowed ? ["allow_once", "allow_always"] : ["reject_once", "reject_always"],
                    allow: decision.isAllowed
                )
            }
            if runtimeMode == .disabled {
                return ACPSharedHelpers.selectPermissionOutcome(options: options, preferredKinds: ["reject_once", "reject_always"], allow: false)
            }
            let toolCall = params?["toolCall"]
            let reqID = toolCall?["toolCallId"]?.stringValue ?? "acp-perm-\(UUID().uuidString)"
            let title = toolCall?["title"]?.stringValue ?? "Permission Required"
            activeDeltaHandler?(.permissionRequested(
                id: reqID,
                title: title,
                kind: toolCall?["kind"]?.stringValue,
                detail: toolCall?["rawInput"]?.compactText(),
                rawCommand: toolCall?["rawInput"]?["command"]?.stringValue,
                targetPaths: []
            ))
            let decision: RuntimeRequestDecision = await withTaskCancellationHandler {
                await withCheckedContinuation { cont in
                    pendingReplies.registerPermission(id: reqID, continuation: cont)
                }
            } onCancel: {
                Task { [weak self] in
                    await self?.cancelPendingReply(id: reqID)
                }
            }
            let allow = decision == .allowOnce || decision == .allowAlways || decision == .submitAnswers
            return ACPSharedHelpers.selectPermissionOutcome(
                options: options,
                preferredKinds: allow ? ["allow_once", "allow_always"] : ["reject_once", "reject_always"],
                allow: allow
            )

        case "elicitation/create":
            guard let form = AntigravityDriver.parseAskQuestionElicitationForm(from: params) else {
                return .object(["action": .string("cancel")])
            }
            let requestID = "elicit-\(UUID().uuidString)"
            activeDeltaHandler?(.userInputRequested(id: requestID, title: form.title, questions: form.questions))
            let answers: [String: [String]] = await withTaskCancellationHandler {
                await withCheckedContinuation { cont in
                    pendingReplies.registerUserInput(id: requestID, continuation: cont)
                }
            } onCancel: {
                Task { [weak self] in
                    await self?.cancelPendingReply(id: requestID)
                }
            }
            if answers.isEmpty {
                return .object(["action": .string("cancel")])
            }
            return AntigravityDriver.buildAskQuestionElicitationResponse(form: form, answers: answers)

        default:
            return nil
        }
    }

    static func buildPromptBlocks(
        prompt: String,
        attachments: [ChatAttachment],
        supportsImages: Bool = true
    ) -> [JSONValue] {
        (try? ProviderAttachmentEncoder.buildACPPromptBlocks(
            prompt: prompt,
            attachments: attachments,
            supportsImages: supportsImages,
            strictImageErrors: false,
            provider: .acpCustom
        )) ?? [.object(["type": .string("text"), "text": .string(prompt)])]
    }
}
