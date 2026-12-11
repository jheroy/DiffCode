import Foundation

/// Pure-Swift OpenAI-compatible HTTP API driver supporting both Chat Completions (`/v1/chat/completions`)
/// and OpenAI Responses (`/v1/responses` including reasoning models) plus `/v1/models` discovery.
struct OpenAICompatibleAPIDriver: StructuredOutputSupportingDriver {
    static let defaultBaseURL = URL(string: "https://api.openai.com/v1")!

    let kind: T3ProviderKind = .openAIAPI
    let transportKind: ProviderTransportKind = .httpSse

    func probeHealth(config: ProviderInstanceConfig) async -> ProviderHealthStatus {
        HTTPModelAPIDriverEngine.probeHealth(config: config, provider: .openAIAPI, defaultBaseURL: Self.defaultBaseURL)
    }

    func listModels(config: ProviderInstanceConfig, cwd: URL?) async throws -> [ProviderModelDescriptor] {
        try await HTTPModelAPIDriverEngine.listModels(config: config, provider: .openAIAPI, defaultBaseURL: Self.defaultBaseURL)
    }

    func startSession(
        config: ProviderInstanceConfig,
        cwd: URL,
        resumeSessionID: String?,
        runtimeMode: RuntimeMode,
        modelSelection: ModelSelection?
    ) async throws -> any T3ProviderSession {
        try await startSession(
            config: config,
            cwd: cwd,
            resumeSessionID: resumeSessionID,
            runtimeMode: runtimeMode,
            modelSelection: modelSelection,
            jsonSchema: nil
        )
    }

    func startSession(
        config: ProviderInstanceConfig,
        cwd: URL,
        resumeSessionID: String?,
        runtimeMode: RuntimeMode,
        modelSelection: ModelSelection?,
        jsonSchema: String?
    ) async throws -> any T3ProviderSession {
        try HTTPModelAPIDriverEngine.startSession(
            config: config,
            provider: .openAIAPI,
            defaultBaseURL: Self.defaultBaseURL,
            resumeSessionID: resumeSessionID,
            modelSelection: modelSelection,
            jsonSchema: jsonSchema
        )
    }

    // MARK: Testable Protocol Helpers

    static func resolvedBaseURL(for config: ProviderInstanceConfig) -> URL {
        HTTPModelAPIDriverEngine.normalizedBaseURL(from: config.endpointURL, defaultBaseURL: defaultBaseURL)
    }

    static func buildModelsURL(baseURL: URL) -> URL {
        HTTPModelAPIDriverEngine.endpointURL(baseURL: baseURL, leafPath: "models")
    }

    static func buildEndpointURL(baseURL: URL, wireProtocol: ProviderAPIWireProtocol) -> URL {
        switch wireProtocol {
        case .openAIResponses:
            return HTTPModelAPIDriverEngine.endpointURL(baseURL: baseURL, leafPath: "responses")
        case .openAIDecisions:
            return HTTPModelAPIDriverEngine.decisionsEndpointURL(baseURL: baseURL)
        case .openAIChat, .auto, .anthropicMessages:
            return HTTPModelAPIDriverEngine.endpointURL(baseURL: baseURL, leafPath: "chat/completions")
        }
    }

    static func buildDecisionsBody(
        modelID: String,
        messages: [HTTPModelAPIMessage]
    ) -> JSONValue {
        HTTPModelAPIDriverEngine.buildOpenAIDecisionsBody(modelID: modelID, messages: messages).body
    }

    static func parseDecisionsResponse(_ data: Data) throws -> (text: String, usage: MessageTraceUsage?) {
        try HTTPModelAPIDriverEngine.parseOpenAIDecisionsResponse(data, rawEnvelopeMode: false)
    }

    static func buildChatCompletionsBody(
        modelID: String,
        messages: [HTTPModelAPIMessage],
        reasoningEffort: String?,
        imageCache: ProviderEncodedImageCache? = nil,
        jsonSchema: String? = nil
    ) -> JSONValue {
        HTTPModelAPIDriverEngine.buildOpenAIChatBody(
            modelID: modelID,
            messages: messages,
            reasoningEffort: reasoningEffort,
            imageCache: imageCache,
            jsonSchema: jsonSchema
        )
    }

    static func buildResponsesBody(
        modelID: String,
        messages: [HTTPModelAPIMessage],
        reasoningEffort: String?,
        imageCache: ProviderEncodedImageCache? = nil,
        jsonSchema: String? = nil
    ) -> JSONValue {
        HTTPModelAPIDriverEngine.buildOpenAIResponsesBody(
            modelID: modelID,
            messages: messages,
            reasoningEffort: reasoningEffort,
            imageCache: imageCache,
            jsonSchema: jsonSchema
        )
    }

    struct ParsedDecisionAnswer: Equatable, Sendable {
        var boolValue: Bool?
        var probabilityTrue: Double?
        var choiceValue: String?
        var confidence: Double?
        var probabilities: [String: Double]
    }

    static func buildDecisionsEnvelopePrompt(state: JSONValue, questions: JSONValue) -> String? {
        let envelope: JSONValue = .object([
            HTTPModelAPIDriverEngine.decisionsEnvelopeKey: .bool(true),
            "state": state,
            "questions": questions,
        ])
        guard let data = try? envelope.encodedData() else { return nil }
        return String(decoding: data, as: UTF8.self)
    }

    static func parseDecisionsAnswers(from rawJSON: String) -> [String: ParsedDecisionAnswer]? {
        guard let data = rawJSON.data(using: .utf8) else { return nil }
        return HTTPModelAPIDriverEngine.parseDecisionsAnswers(from: data)
    }

    static func parseAskQuestionToolCall(_ rawArguments: String, fallbackID: String = "ask-question") -> (title: String?, questions: [UserInputQuestion])? {
        HTTPModelAPIDriverEngine.parseAskQuestionToolArguments(rawArguments, fallbackID: fallbackID)
    }

    static func parseOpenAIModelsResponse(_ data: Data) throws -> [ProviderModelDescriptor] {
        try HTTPModelAPIDriverEngine.parseModelsResponse(data, provider: .openAIAPI)
    }

    static func parseOpenAISSEData(_ payload: String, wireProtocol: ProviderAPIWireProtocol, eventName: String? = nil) -> [ProviderStreamDelta] {
        HTTPModelAPIDriverEngine.parseOpenAISSEData(payload, wireProtocol: wireProtocol, eventName: eventName)
    }
}

/// Pure-Swift Anthropic Messages API driver supporting `/v1/messages` (with extended `thinking` + text SSE streaming)
/// and `/v1/models` discovery.
struct AnthropicAPIDriver: StructuredOutputSupportingDriver {
    static let defaultBaseURL = URL(string: "https://api.anthropic.com/v1")!

    let kind: T3ProviderKind = .anthropicAPI
    let transportKind: ProviderTransportKind = .httpSse

    func probeHealth(config: ProviderInstanceConfig) async -> ProviderHealthStatus {
        HTTPModelAPIDriverEngine.probeHealth(config: config, provider: .anthropicAPI, defaultBaseURL: Self.defaultBaseURL)
    }

    func listModels(config: ProviderInstanceConfig, cwd: URL?) async throws -> [ProviderModelDescriptor] {
        try await HTTPModelAPIDriverEngine.listModels(config: config, provider: .anthropicAPI, defaultBaseURL: Self.defaultBaseURL)
    }

    func startSession(
        config: ProviderInstanceConfig,
        cwd: URL,
        resumeSessionID: String?,
        runtimeMode: RuntimeMode,
        modelSelection: ModelSelection?
    ) async throws -> any T3ProviderSession {
        try await startSession(
            config: config,
            cwd: cwd,
            resumeSessionID: resumeSessionID,
            runtimeMode: runtimeMode,
            modelSelection: modelSelection,
            jsonSchema: nil
        )
    }

    func startSession(
        config: ProviderInstanceConfig,
        cwd: URL,
        resumeSessionID: String?,
        runtimeMode: RuntimeMode,
        modelSelection: ModelSelection?,
        jsonSchema: String?
    ) async throws -> any T3ProviderSession {
        try HTTPModelAPIDriverEngine.startSession(
            config: config,
            provider: .anthropicAPI,
            defaultBaseURL: Self.defaultBaseURL,
            resumeSessionID: resumeSessionID,
            modelSelection: modelSelection,
            jsonSchema: jsonSchema
        )
    }

    // MARK: Testable Protocol Helpers

    static func buildMessagesURL(baseURL: URL) -> URL {
        HTTPModelAPIDriverEngine.endpointURL(baseURL: baseURL, leafPath: "messages")
    }

    static func buildMessagesBody(
        modelID: String,
        messages: [HTTPModelAPIMessage],
        reasoningEffort: String?,
        imageCache: ProviderEncodedImageCache? = nil,
        jsonSchema: String? = nil
    ) -> JSONValue {
        HTTPModelAPIDriverEngine.buildAnthropicMessagesBody(
            modelID: modelID,
            messages: messages,
            reasoningEffort: reasoningEffort,
            imageCache: imageCache,
            jsonSchema: jsonSchema
        )
    }

    static func parseAnthropicModelsResponse(_ data: Data) throws -> [ProviderModelDescriptor] {
        try HTTPModelAPIDriverEngine.parseModelsResponse(data, provider: .anthropicAPI)
    }

    static func parseAnthropicSSEFrame(eventName: String?, data: String) -> [ProviderStreamDelta] {
        HTTPModelAPIDriverEngine.parseAnthropicSSEData(data, eventName: eventName)
    }
}

// MARK: - Shared HTTP / SSE Conversation Engine

struct HTTPModelAPIToolCall: Equatable, Sendable {
    var id: String
    var name: String
    var argumentsJSON: String
}

struct HTTPModelAPIThinkingBlock: Equatable, Sendable {
    var thinking: String
    var signature: String?
}

struct HTTPModelAPIMessage: Equatable, Sendable {
    enum Role: String, Equatable, Sendable {
        case user
        case assistant
        case tool
    }

    var role: Role
    var text: String
    var attachments: [ChatAttachment] = []
    var toolCalls: [HTTPModelAPIToolCall] = []
    var toolCallID: String? = nil
    var thinkingBlocks: [HTTPModelAPIThinkingBlock] = []
}

private enum HTTPModelAPIDriverEngine {
    static let anthropicAPIVersion = "2023-06-01"
    static let askQuestionToolName = "ask_question"

    static var askQuestionParametersSchema: JSONValue {
        .object([
            "type": .string("object"),
            "properties": .object([
                "title": .object([
                    "type": .string("string"),
                    "description": .string("Short heading for the interactive question card."),
                ]),
                "questions": .object([
                    "type": .string("array"),
                    "minItems": .int(1),
                    "items": .object([
                        "type": .string("object"),
                        "properties": .object([
                            "id": .object(["type": .string("string")]),
                            "header": .object(["type": .string("string")]),
                            "question": .object(["type": .string("string")]),
                            "is_multi_select": .object([
                                "type": .string("boolean"),
                                "description": .string("true for multi-select checkboxes, false for single-choice radio options."),
                            ]),
                            "options": .object([
                                "type": .string("array"),
                                "items": .object([
                                    "type": .string("object"),
                                    "properties": .object([
                                        "id": .object(["type": .string("string")]),
                                        "label": .object(["type": .string("string")]),
                                        "description": .object(["type": .string("string")]),
                                    ]),
                                    "required": .array([.string("label")]),
                                ]),
                            ]),
                        ]),
                        "required": .array([.string("question")]),
                    ]),
                ]),
            ]),
            "required": .array([.string("questions")]),
        ])
    }

    static func parseAskQuestionToolArguments(_ rawArguments: String, fallbackID: String = "ask-question") -> (title: String?, questions: [UserInputQuestion])? {
        guard let data = rawArguments.data(using: .utf8),
              let json = try? JSONValue.decode(from: data) else {
            return nil
        }
        let cardTitle = ProviderInstanceConfig.nonEmpty(json["title"]?.stringValue)
        let rawQuestions: [JSONValue]
        if let arr = json["questions"]?.arrayValue, !arr.isEmpty {
            rawQuestions = arr
        } else if ProviderInstanceConfig.nonEmpty(json["question"]?.stringValue) != nil {
            rawQuestions = [json]
        } else {
            return nil
        }

        var parsed: [UserInputQuestion] = []
        for (idx, item) in rawQuestions.enumerated() {
            guard let qText = ProviderInstanceConfig.nonEmpty(item["question"]?.stringValue)
                ?? ProviderInstanceConfig.nonEmpty(item["prompt"]?.stringValue) else {
                continue
            }
            let qID = ProviderInstanceConfig.nonEmpty(item["id"]?.stringValue)
                ?? ProviderInstanceConfig.nonEmpty(item["key"]?.stringValue)
                ?? "\(fallbackID)-q\(idx + 1)"
            let header = ProviderInstanceConfig.nonEmpty(item["header"]?.stringValue)
                ?? ProviderInstanceConfig.nonEmpty(item["title"]?.stringValue)
            let isMulti = item["is_multi_select"]?.boolValue
                ?? item["isMultiSelect"]?.boolValue
                ?? item["multiSelect"]?.boolValue
                ?? item["multi_select"]?.boolValue
                ?? false
            let opts: [UserInputQuestion.Option] = (item["options"]?.arrayValue ?? []).compactMap { entry in
                if let textOpt = ProviderInstanceConfig.nonEmpty(entry.stringValue) {
                    return UserInputQuestion.Option(id: textOpt, label: textOpt, description: nil)
                }
                guard let label = ProviderInstanceConfig.nonEmpty(entry["label"]?.stringValue)
                    ?? ProviderInstanceConfig.nonEmpty(entry["title"]?.stringValue)
                    ?? ProviderInstanceConfig.nonEmpty(entry["value"]?.stringValue) else {
                    return nil
                }
                let optID = ProviderInstanceConfig.nonEmpty(entry["id"]?.stringValue)
                    ?? ProviderInstanceConfig.nonEmpty(entry["value"]?.stringValue)
                    ?? label
                let desc = ProviderInstanceConfig.nonEmpty(entry["description"]?.stringValue)
                return UserInputQuestion.Option(id: optID, label: label, description: desc)
            }
            parsed.append(UserInputQuestion(
                id: qID,
                header: header,
                question: qText,
                isMultiSelect: isMulti,
                isSecret: false,
                options: opts,
                allowCustomAnswer: true,
                isRequired: false
            ))
        }
        guard !parsed.isEmpty else { return nil }
        return (cardTitle, parsed)
    }

    static func resolvedAPIKey(config: ProviderInstanceConfig, provider: T3ProviderKind) -> String? {
        if let explicit = ProviderInstanceConfig.nonEmpty(config.apiKey) {
            return explicit
        }
        let envKeys: [String] = provider == .anthropicAPI
            ? ["ANTHROPIC_API_KEY"]
            : ["OPENAI_API_KEY"]
        for key in envKeys {
            if let v = ProviderInstanceConfig.nonEmpty(config.environmentOverrides[key]) {
                return v
            }
        }
        return nil
    }

    static func isLocalHostURL(_ url: URL) -> Bool {
        guard let host = url.host?.lowercased() else { return false }
        return host == "127.0.0.1" || host == "localhost" || host == "::1" || host.hasSuffix(".local")
    }

    static func normalizedBaseURL(from configured: URL?, defaultBaseURL: URL) -> URL {
        guard let configured else { return defaultBaseURL }
        var raw = configured.absoluteString.trimmingCharacters(in: .whitespacesAndNewlines)
        while raw.hasSuffix("/") {
            raw.removeLast()
        }
        for knownLeaf in ["/chat/completions", "/responses", "/messages", "/decisions", "/models"] {
            if raw.lowercased().hasSuffix(knownLeaf) {
                raw = String(raw.dropLast(knownLeaf.count))
                break
            }
        }
        return URL(string: raw) ?? defaultBaseURL
    }

    /// Appends `/v1/<leafPath>` when `baseURL` has no path version segment, or `/<leafPath>` if `baseURL` already ends with `/v...`.
    static func endpointURL(baseURL: URL, leafPath: String) -> URL {
        var raw = baseURL.absoluteString.trimmingCharacters(in: .whitespacesAndNewlines)
        while raw.hasSuffix("/") {
            raw.removeLast()
        }
        let lower = raw.lowercased()
        let normalizedLeaf = leafPath.trimmingCharacters(in: CharacterSet(charactersIn: "/"))
        if lower.hasSuffix("/\(normalizedLeaf)") {
            return URL(string: raw) ?? baseURL
        }
        for suffix in ["/chat/completions", "/responses", "/messages", "/decisions", "/models"] where lower.hasSuffix(suffix) {
            raw = String(raw.dropLast(suffix.count))
            break
        }
        let pathComponents = URL(string: raw)?.pathComponents.filter { $0 != "/" } ?? []
        let hasVersionSegment = pathComponents.last.map { seg in
            seg.count >= 2 && seg.first == "v" && seg.dropFirst().allSatisfy(\.isNumber)
        } ?? false
        let full = hasVersionSegment ? "\(raw)/\(normalizedLeaf)" : "\(raw)/v1/\(normalizedLeaf)"
        return URL(string: full) ?? baseURL.appendingPathComponent(normalizedLeaf)
    }

    /// Resolves the Decisions API endpoint for Inception (`/v1/decisions`), OpenRouter (`/api/alpha/decisions`),
    /// or OpenAI-compatible gateways.
    static func decisionsEndpointURL(baseURL: URL) -> URL {
        var raw = baseURL.absoluteString.trimmingCharacters(in: .whitespacesAndNewlines)
        while raw.hasSuffix("/") {
            raw.removeLast()
        }
        let lowerInitial = raw.lowercased()
        for suffix in ["/chat/completions", "/responses", "/messages", "/decisions", "/models"] where lowerInitial.hasSuffix(suffix) {
            raw = String(raw.dropLast(suffix.count))
            break
        }
        let host = URL(string: raw)?.host?.lowercased() ?? ""
        if host == "openrouter.ai" || host.hasSuffix(".openrouter.ai") {
            let lower = raw.lowercased()
            if lower.hasSuffix("/api/alpha") || lower.hasSuffix("/alpha") {
                return URL(string: "\(raw)/decisions") ?? baseURL
            }
            if lower.hasSuffix("/api/v1") || lower.hasSuffix("/v1") {
                let prefix = String(raw.dropLast("/v1".count))
                return URL(string: "\(prefix)/alpha/decisions") ?? baseURL
            }
            if lower.hasSuffix("/api") {
                return URL(string: "\(raw)/alpha/decisions") ?? baseURL
            }
            return URL(string: "\(raw)/api/alpha/decisions") ?? baseURL
        }
        return endpointURL(baseURL: URL(string: raw) ?? baseURL, leafPath: "decisions")
    }

    static func probeHealth(
        config: ProviderInstanceConfig,
        provider: T3ProviderKind,
        defaultBaseURL: URL
    ) -> ProviderHealthStatus {
        guard !AppEnvironment.isAppStore else {
            return ProviderHealthStatus(
                provider: provider,
                instanceID: config.id,
                isInstalled: false,
                isAuthenticated: false,
                transportKind: .httpSse,
                activeAuthMethod: config.authMethod,
                detail: ProviderDriverError.unavailableInAppStore.errorDescription
            )
        }
        let baseURL = normalizedBaseURL(from: config.endpointURL, defaultBaseURL: defaultBaseURL)
        let hasKey = resolvedAPIKey(config: config, provider: provider) != nil
        let allowNoKey = config.authMethod == .none || isLocalHostURL(baseURL)
        let isAuthed = hasKey || allowNoKey
        let protoLabel: String = switch config.resolvedAPIProtocol {
        case .openAIChat: "Chat Completions"
        case .openAIResponses: "Responses (Reasoning)"
        case .openAIDecisions: "Decisions (/v1/decisions)"
        case .anthropicMessages: "Anthropic Messages"
        case .auto: "HTTP API"
        }
        let detail = isAuthed
            ? "\(protoLabel) · \(baseURL.host ?? baseURL.absoluteString)"
            : "Configure API key for \(baseURL.host ?? baseURL.absoluteString)."
        return ProviderHealthStatus(
            provider: provider,
            instanceID: config.id,
            isInstalled: true,
            isAuthenticated: isAuthed,
            executablePath: baseURL.absoluteString,
            transportKind: .httpSse,
            activeAuthMethod: config.authMethod,
            detail: detail
        )
    }

    static func listModels(
        config: ProviderInstanceConfig,
        provider: T3ProviderKind,
        defaultBaseURL: URL
    ) async throws -> [ProviderModelDescriptor] {
        guard !AppEnvironment.isAppStore else {
            throw ProviderDriverError.unavailableInAppStore
        }
        let baseURL = normalizedBaseURL(from: config.endpointURL, defaultBaseURL: defaultBaseURL)
        let apiKey = resolvedAPIKey(config: config, provider: provider)
        if apiKey == nil && config.authMethod != .none && !isLocalHostURL(baseURL) {
            throw ProviderDriverError.authenticationRequired(provider, detail: "API key is required to fetch models.")
        }

        let modelsURL = endpointURL(baseURL: baseURL, leafPath: "models")
        var req = URLRequest(url: modelsURL)
        req.httpMethod = "GET"
        req.setValue("application/json", forHTTPHeaderField: "Accept")
        applyAuthHeaders(to: &req, provider: provider, apiKey: apiKey)

        let session = makeURLSession(timeout: 25)
        defer { session.finishTasksAndInvalidate() }
        let (data, response) = try await session.data(for: req)
        guard let http = response as? HTTPURLResponse else {
            throw ProviderDriverError.protocolError(provider, detail: "Invalid HTTP response")
        }
        guard (200..<300).contains(http.statusCode) else {
            let msg = extractErrorMessage(from: data) ?? "HTTP \(http.statusCode)"
            if http.statusCode == 401 || http.statusCode == 403 {
                throw ProviderDriverError.authenticationRequired(provider, detail: msg)
            }
            throw ProviderDriverError.protocolError(provider, detail: msg)
        }
        return try parseModelsResponse(data, provider: provider)
    }

    static func parseModelsResponse(_ data: Data, provider: T3ProviderKind) throws -> [ProviderModelDescriptor] {
        let json = try JSONValue.decode(from: data)
        let entries = json["data"]?.arrayValue ?? json["models"]?.arrayValue ?? json.arrayValue ?? []
        var descriptors: [ProviderModelDescriptor] = []
        var seen: Set<String> = []
        for entry in entries {
            guard let id = entry["id"]?.stringValue, !id.isEmpty, seen.insert(id).inserted else { continue }
            let displayName = entry["display_name"]?.stringValue ?? entry["name"]?.stringValue ?? id
            let contextWindow = entry["context_window"]?.intValue
                ?? entry["max_context_length"]?.intValue
                ?? ProviderRegistry.defaultContextWindow(for: provider, modelID: id)
            let efforts: [String] = defaultReasoningEfforts(for: id, wireProtocol: provider == .anthropicAPI ? .anthropicMessages : .openAIResponses)
            descriptors.append(ProviderModelDescriptor(
                id: id,
                name: displayName.isEmpty ? id : displayName,
                provider: provider,
                isDefault: descriptors.isEmpty,
                supportedReasoningEfforts: efforts,
                defaultReasoningEffort: efforts.isEmpty ? nil : "medium",
                contextWindow: contextWindow
            ))
        }
        return descriptors
    }

    private static func defaultReasoningEfforts(for modelID: String, wireProtocol: ProviderAPIWireProtocol) -> [String] {
        let lower = modelID.lowercased()
        if wireProtocol == .anthropicMessages {
            if lower.contains("claude-3-7") || lower.contains("claude-4") || lower.contains("claude-sonnet-4")
                || lower.contains("claude-opus-4") || lower.contains("claude-opus-5") || lower.contains("claude-sonnet-5") {
                return ["low", "medium", "high"]
            }
            return []
        }
        if lower.hasPrefix("o1") || lower.hasPrefix("o3") || lower.hasPrefix("o4") || lower.contains("gpt-5") || lower.contains("reason") {
            return ["low", "medium", "high", "xhigh"]
        }
        return []
    }

    static func startSession(
        config: ProviderInstanceConfig,
        provider: T3ProviderKind,
        defaultBaseURL: URL,
        resumeSessionID: String?,
        modelSelection: ModelSelection?,
        jsonSchema: String? = nil
    ) throws -> HTTPModelAPISession {
        guard !AppEnvironment.isAppStore else {
            throw ProviderDriverError.unavailableInAppStore
        }
        let baseURL = normalizedBaseURL(from: config.endpointURL, defaultBaseURL: defaultBaseURL)
        let apiKey = resolvedAPIKey(config: config, provider: provider)
        if apiKey == nil && config.authMethod != .none && !isLocalHostURL(baseURL) {
            throw ProviderDriverError.authenticationRequired(provider, detail: "API key is not configured.")
        }
        return HTTPModelAPISession(
            provider: provider,
            config: config,
            baseURL: baseURL,
            apiKey: apiKey,
            sessionID: ProviderInstanceConfig.nonEmpty(resumeSessionID) ?? UUID().uuidString,
            initialModelSelection: modelSelection,
            jsonSchema: jsonSchema
        )
    }

    static func applyAuthHeaders(to request: inout URLRequest, provider: T3ProviderKind, apiKey: String?) {
        if let apiKey = ProviderInstanceConfig.nonEmpty(apiKey) {
            if provider == .anthropicAPI {
                request.setValue(apiKey, forHTTPHeaderField: "x-api-key")
            } else {
                request.setValue("Bearer \(apiKey)", forHTTPHeaderField: "Authorization")
            }
        }
        if provider == .anthropicAPI {
            request.setValue(anthropicAPIVersion, forHTTPHeaderField: "anthropic-version")
        }
    }

    static func makeURLSession(timeout: TimeInterval = 180) -> URLSession {
        let cfg = URLSessionConfiguration.ephemeral
        cfg.timeoutIntervalForRequest = timeout
        cfg.timeoutIntervalForResource = max(timeout, 300)
        return URLSession(configuration: cfg)
    }

    static func extractErrorMessage(from data: Data) -> String? {
        if let json = try? JSONValue.decode(from: data) {
            if let msg = json["error"]?["message"]?.stringValue ?? json["message"]?.stringValue {
                return msg
            }
        }
        let text = String(decoding: data, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
        return text.isEmpty ? nil : String(text.prefix(400))
    }

    // MARK: Request Builders

    private static func parsedJSONSchemaObject(_ raw: String?) -> JSONValue? {
        guard let trimmed = ProviderInstanceConfig.nonEmpty(raw),
              let data = trimmed.data(using: .utf8),
              let decoded = try? JSONValue.decode(from: data),
              case .object = decoded else {
            return nil
        }
        return decoded
    }

    static func buildOpenAIChatBody(
        modelID: String,
        messages: [HTTPModelAPIMessage],
        reasoningEffort: String?,
        includeAskQuestionTool: Bool = false,
        imageCache: ProviderEncodedImageCache? = nil,
        jsonSchema: String? = nil
    ) -> JSONValue {
        var encodedMessages: [JSONValue] = []
        for msg in messages {
            switch msg.role {
            case .tool:
                encodedMessages.append(.object([
                    "role": .string("tool"),
                    "tool_call_id": .string(msg.toolCallID ?? ""),
                    "content": .string(msg.text),
                ]))
            case .assistant:
                var assistantObj: [String: JSONValue] = [
                    "role": .string("assistant"),
                    "content": msg.text.isEmpty && !msg.toolCalls.isEmpty ? .null : buildOpenAIChatContent(text: msg.text, attachments: msg.attachments, imageCache: imageCache),
                ]
                if !msg.toolCalls.isEmpty {
                    assistantObj["tool_calls"] = .array(msg.toolCalls.map { tc in
                        .object([
                            "id": .string(tc.id),
                            "type": .string("function"),
                            "function": .object([
                                "name": .string(tc.name),
                                "arguments": .string(tc.argumentsJSON),
                            ]),
                        ])
                    })
                }
                encodedMessages.append(.object(assistantObj))
            case .user:
                let content = buildOpenAIChatContent(text: msg.text, attachments: msg.attachments, imageCache: imageCache)
                encodedMessages.append(.object([
                    "role": .string("user"),
                    "content": content,
                ]))
            }
        }
        var obj: [String: JSONValue] = [
            "model": .string(modelID),
            "stream": .bool(true),
            "stream_options": .object(["include_usage": .bool(true)]),
            "messages": .array(encodedMessages),
        ]
        if let effort = normalizedReasoningEffort(reasoningEffort) {
            obj["reasoning_effort"] = .string(effort)
        }
        if let schemaObj = parsedJSONSchemaObject(jsonSchema) {
            obj["response_format"] = .object([
                "type": .string("json_schema"),
                "json_schema": .object([
                    "name": .string("structured_output"),
                    "strict": .bool(true),
                    "schema": schemaObj,
                ]),
            ])
        } else if includeAskQuestionTool {
            obj["tools"] = .array([
                .object([
                    "type": .string("function"),
                    "function": .object([
                        "name": .string(askQuestionToolName),
                        "description": .string("Ask the user clarifying single-select or multi-select questions in an interactive card where they can choose preset options or enter a custom response."),
                        "parameters": askQuestionParametersSchema,
                    ]),
                ]),
            ])
        }
        return .object(obj)
    }

    static func buildOpenAIResponsesBody(
        modelID: String,
        messages: [HTTPModelAPIMessage],
        reasoningEffort: String?,
        includeAskQuestionTool: Bool = false,
        imageCache: ProviderEncodedImageCache? = nil,
        jsonSchema: String? = nil
    ) -> JSONValue {
        var inputItems: [JSONValue] = []
        for msg in messages {
            switch msg.role {
            case .tool:
                inputItems.append(.object([
                    "type": .string("function_call_output"),
                    "call_id": .string(msg.toolCallID ?? ""),
                    "output": .string(msg.text),
                ]))
            case .assistant:
                if !msg.text.isEmpty || msg.toolCalls.isEmpty {
                    let contentParts = buildOpenAIResponsesContentParts(role: .assistant, text: msg.text, attachments: msg.attachments, imageCache: imageCache)
                    inputItems.append(.object([
                        "role": .string("assistant"),
                        "content": .array(contentParts),
                    ]))
                }
                for tc in msg.toolCalls {
                    inputItems.append(.object([
                        "type": .string("function_call"),
                        "call_id": .string(tc.id),
                        "name": .string(tc.name),
                        "arguments": .string(tc.argumentsJSON),
                    ]))
                }
            case .user:
                let contentParts = buildOpenAIResponsesContentParts(role: .user, text: msg.text, attachments: msg.attachments, imageCache: imageCache)
                inputItems.append(.object([
                    "role": .string("user"),
                    "content": .array(contentParts),
                ]))
            }
        }
        var obj: [String: JSONValue] = [
            "model": .string(modelID),
            "stream": .bool(true),
            "input": .array(inputItems),
        ]
        if let effort = normalizedReasoningEffort(reasoningEffort) {
            obj["reasoning"] = .object([
                "effort": .string(effort),
                "summary": .string("auto"),
            ])
        }
        if let schemaObj = parsedJSONSchemaObject(jsonSchema) {
            obj["text"] = .object([
                "format": .object([
                    "type": .string("json_schema"),
                    "name": .string("structured_output"),
                    "strict": .bool(true),
                    "schema": schemaObj,
                ]),
            ])
        } else if includeAskQuestionTool {
            obj["tools"] = .array([
                .object([
                    "type": .string("function"),
                    "name": .string(askQuestionToolName),
                    "description": .string("Ask the user clarifying single-select or multi-select questions in an interactive card where they can choose preset options or enter a custom response."),
                    "parameters": askQuestionParametersSchema,
                ]),
            ])
        }
        return .object(obj)
    }

    static func buildAnthropicMessagesBody(
        modelID: String,
        messages: [HTTPModelAPIMessage],
        reasoningEffort: String?,
        includeAskQuestionTool: Bool = false,
        imageCache: ProviderEncodedImageCache? = nil,
        jsonSchema: String? = nil
    ) -> JSONValue {
        var encodedMessages: [JSONValue] = []
        var idx = 0
        while idx < messages.count {
            let msg = messages[idx]
            switch msg.role {
            case .tool:
                var toolResultBlocks: [JSONValue] = []
                while idx < messages.count, messages[idx].role == .tool {
                    let toolMsg = messages[idx]
                    toolResultBlocks.append(.object([
                        "type": .string("tool_result"),
                        "tool_use_id": .string(toolMsg.toolCallID ?? ""),
                        "content": .string(toolMsg.text),
                    ]))
                    idx += 1
                }
                encodedMessages.append(.object([
                    "role": .string("user"),
                    "content": .array(toolResultBlocks),
                ]))
                continue
            case .assistant:
                var blocks: [JSONValue] = []
                for thinking in msg.thinkingBlocks {
                    if let signature = thinking.signature, !signature.isEmpty {
                        blocks.append(.object([
                            "type": .string("thinking"),
                            "thinking": .string(thinking.thinking),
                            "signature": .string(signature),
                        ]))
                    }
                }
                if !msg.text.isEmpty || msg.toolCalls.isEmpty {
                    blocks.append(contentsOf: buildAnthropicContentBlocks(text: msg.text, attachments: msg.attachments, imageCache: imageCache))
                }
                for tc in msg.toolCalls {
                    let inputVal: JSONValue
                    if let data = tc.argumentsJSON.data(using: .utf8),
                       let parsed = try? JSONValue.decode(from: data),
                       case .object = parsed {
                        inputVal = parsed
                    } else {
                        inputVal = .object([:])
                    }
                    blocks.append(.object([
                        "type": .string("tool_use"),
                        "id": .string(tc.id),
                        "name": .string(tc.name),
                        "input": inputVal,
                    ]))
                }
                encodedMessages.append(.object([
                    "role": .string("assistant"),
                    "content": .array(blocks),
                ]))
            case .user:
                let parts = buildAnthropicContentBlocks(text: msg.text, attachments: msg.attachments, imageCache: imageCache)
                encodedMessages.append(.object([
                    "role": .string("user"),
                    "content": .array(parts),
                ]))
            }
            idx += 1
        }
        var obj: [String: JSONValue] = [
            "model": .string(modelID),
            "max_tokens": .int(16384),
            "stream": .bool(true),
            "messages": .array(encodedMessages),
        ]
        if let effort = normalizedReasoningEffort(reasoningEffort) {
            let budget: Int = switch effort {
            case "low": 2048
            case "medium": 6000
            case "xhigh", "max": 12000
            default: 9000
            }
            obj["thinking"] = .object([
                "type": .string("enabled"),
                "budget_tokens": .int(budget),
            ])
        }
        if let trimmedSchema = ProviderInstanceConfig.nonEmpty(jsonSchema) {
            obj["system"] = .string(
                "Return ONLY valid JSON conforming strictly to this JSON Schema (no markdown fences or commentary):\n\(trimmedSchema)"
            )
        } else if includeAskQuestionTool {
            obj["tools"] = .array([
                .object([
                    "name": .string(askQuestionToolName),
                    "description": .string("Ask the user clarifying single-select or multi-select questions in an interactive card where they can choose preset options or enter a custom response."),
                    "input_schema": askQuestionParametersSchema,
                ]),
            ])
        }
        return .object(obj)
    }

    static let decisionsEnvelopeKey = "__dif_decisions_v1"

    /// Builds a `/v1/decisions` request payload, honoring an explicit structured envelope when provided
    /// and otherwise wrapping free-form input state with a default binary `noul` evaluation question.
    static func buildOpenAIDecisionsBody(
        modelID: String,
        messages: [HTTPModelAPIMessage]
    ) -> (body: JSONValue, isStructuredEnvelope: Bool) {
        if let lastUser = messages.last(where: { $0.role == .user }),
           let data = lastUser.text.data(using: .utf8),
           let decoded = try? JSONValue.decode(from: data),
           decoded[decisionsEnvelopeKey]?.boolValue == true,
           let state = decoded["state"],
           case .object = decoded["questions"] {
            let body: JSONValue = .object([
                "model": .string(modelID),
                "state": state,
                "questions": decoded["questions"] ?? .object([:]),
            ])
            return (body, true)
        }

        let stateText: String = {
            if messages.count <= 1, let only = messages.last {
                return enrichedUserText(text: only.text, attachments: only.attachments)
            }
            return messages.compactMap { msg -> String? in
                let content = msg.role == .user
                    ? enrichedUserText(text: msg.text, attachments: msg.attachments)
                    : msg.text.trimmingCharacters(in: .whitespacesAndNewlines)
                guard !content.isEmpty else { return nil }
                switch msg.role {
                case .user: return "User: \(content)"
                case .assistant: return "Assistant: \(content)"
                case .tool: return "Tool: \(content)"
                }
            }.joined(separator: "\n\n")
        }()

        let body: JSONValue = .object([
            "model": .string(modelID),
            "state": .string(stateText),
            "questions": .object([
                "decision": .object([
                    "type": .string("noul"),
                    "instructions": .string("Evaluate whether the request, statement, or condition in the state is affirmative, valid, or should be approved."),
                ]),
            ]),
        ])
        return (body, false)
    }

    /// Parses a JSON response from `/v1/decisions`, throwing on API error payloads and formatting
    /// structured probabilities cleanly when not requested in raw envelope mode.
    static func parseOpenAIDecisionsResponse(
        _ data: Data,
        rawEnvelopeMode: Bool
    ) throws -> (text: String, usage: MessageTraceUsage?) {
        let json = try JSONValue.decode(from: data)
        if let errMsg = json["error"]?["message"]?.stringValue
            ?? json["error"]?.stringValue
            ?? json["detail"]?.stringValue {
            throw ProviderDriverError.protocolError(.openAIAPI, detail: errMsg)
        }
        let usage = parseOpenAIUsage(json["usage"])
        if rawEnvelopeMode {
            let rawText = String(decoding: data, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
            return (rawText, usage)
        }

        let answersObj = json["answers"]?.objectValue ?? json["decisions"]?.objectValue ?? [:]
        guard !answersObj.isEmpty else {
            let fallback = String(decoding: data, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
            return (fallback, usage)
        }

        var lines: [String] = []
        for key in answersObj.keys.sorted() {
            guard let entry = answersObj[key] else { continue }
            lines.append(formatSingleDecisionAnswer(key: key, entry: entry))
        }
        return (lines.joined(separator: "\n"), usage)
    }

    private static func formatSingleDecisionAnswer(key: String, entry: JSONValue) -> String {
        let type = entry["type"]?.stringValue ?? ""
        if type == "noul" || entry.doubleValue != nil || entry["probability"]?.doubleValue != nil || entry["noul"] != nil {
            let pTrue = extractNoulTrueProbability(from: entry)
            let boolAns = entry["noul"]?.boolValue ?? entry["value"]?.boolValue ?? (pTrue.map { $0 >= 0.5 })
            let label = boolAns.map { $0 ? "true" : "false" } ?? "unknown"
            if let pTrue {
                return "\(key): \(label) (\(Int((pTrue * 100).rounded()))%)"
            }
            return "\(key): \(label)"
        }
        let chosen = entry["choice"]?.stringValue
            ?? entry["value"]?.stringValue
            ?? entry["answer"]?.stringValue
            ?? entry["score"]?.intValue.map(String.init)
            ?? entry["score"]?.stringValue
            ?? entry["text"]?.stringValue
        let conf = entry["confidence"]?.doubleValue
            ?? (chosen.flatMap { entry["probabilities"]?[$0]?.doubleValue })
        if let chosen, let conf {
            return "\(key): \(chosen) (\(Int((conf * 100).rounded()))%)"
        }
        if let chosen {
            return "\(key): \(chosen)"
        }
        if let encoded = try? entry.encodedData() {
            return "\(key): \(String(decoding: encoded, as: UTF8.self))"
        }
        return "\(key): (empty)"
    }

    static func parseDecisionsAnswers(from data: Data) -> [String: OpenAICompatibleAPIDriver.ParsedDecisionAnswer]? {
        guard let json = try? JSONValue.decode(from: data),
              json["error"] == nil,
              let answersObj = json["answers"]?.objectValue ?? json["decisions"]?.objectValue,
              !answersObj.isEmpty else {
            return nil
        }
        var parsed: [String: OpenAICompatibleAPIDriver.ParsedDecisionAnswer] = [:]
        for (key, entry) in answersObj {
            var probs: [String: Double] = [:]
            if let probsObj = entry["probabilities"]?.objectValue {
                for (k, v) in probsObj {
                    if let d = v.doubleValue {
                        probs[k] = min(1.0, max(0.0, d))
                    }
                }
            }
            let pTrue = extractNoulTrueProbability(from: entry)
            let boolVal = entry["noul"]?.boolValue ?? entry["value"]?.boolValue ?? (pTrue.map { $0 >= 0.5 })
            let choiceVal = entry["choice"]?.stringValue
                ?? entry["value"]?.stringValue
                ?? entry["answer"]?.stringValue
                ?? entry["score"]?.intValue.map(String.init)
                ?? entry["score"]?.stringValue
                ?? entry["text"]?.stringValue
            let conf = entry["confidence"]?.doubleValue.map { min(1.0, max(0.0, $0)) }
                ?? choiceVal.flatMap { probs[$0] }
                ?? pTrue.map { boolVal == false ? (1.0 - $0) : $0 }
            parsed[key] = OpenAICompatibleAPIDriver.ParsedDecisionAnswer(
                boolValue: boolVal,
                probabilityTrue: pTrue,
                choiceValue: choiceVal,
                confidence: conf,
                probabilities: probs
            )
        }
        return parsed
    }

    static func extractNoulTrueProbability(from entry: JSONValue) -> Double? {
        if let p = entry.doubleValue {
            return min(1.0, max(0.0, p))
        }
        if let p = entry["probabilities"]?["true"]?.doubleValue {
            return min(1.0, max(0.0, p))
        }
        if let p = entry["noul"]?.doubleValue {
            return min(1.0, max(0.0, p))
        }
        if let p = entry["probability"]?.doubleValue {
            return min(1.0, max(0.0, p))
        }
        if let b = entry["noul"]?.boolValue ?? entry["value"]?.boolValue {
            if let conf = entry["confidence"]?.doubleValue {
                let clamped = min(1.0, max(0.0, conf))
                return b ? clamped : (1.0 - clamped)
            }
            return b ? 1.0 : 0.0
        }
        return nil
    }

    private static func normalizedReasoningEffort(_ raw: String?) -> String? {
        guard let trimmed = ProviderInstanceConfig.nonEmpty(raw)?.lowercased() else { return nil }
        if trimmed == "none" || trimmed == "off" || trimmed == "default" {
            return nil
        }
        return trimmed
    }

    private static func formatNonImageAttachment(_ att: ChatAttachment) -> String? {
        if let inline = ProviderInstanceConfig.nonEmpty(att.inlineText) {
            return "[\(att.name)]\n\(inline)"
        }
        if let path = ProviderInstanceConfig.nonEmpty(att.path) {
            if let fileText = ProviderAttachmentEncoder.readBoundedTextFile(at: path, maxBytes: 64_000) {
                return "[\(att.name)]\n\(fileText)"
            }
            return "[Attached file: \(path)]"
        }
        return nil
    }

    private static func enrichedUserText(text: String, attachments: [ChatAttachment]) -> String {
        let extraBlocks = attachments.filter { $0.kind != .image }.compactMap(formatNonImageAttachment)
        guard !extraBlocks.isEmpty else { return text }
        let joined = extraBlocks.joined(separator: "\n\n")
        return text.isEmpty ? joined : "\(text)\n\n\(joined)"
    }

    private static func encodedImage(
        for attachment: ChatAttachment,
        imageCache: ProviderEncodedImageCache?
    ) -> ProviderEncodedImage? {
        try? ProviderAttachmentEncoder.encodeImage(for: attachment, cache: imageCache)
    }

    private static func buildOpenAIChatContent(
        text: String,
        attachments: [ChatAttachment],
        imageCache: ProviderEncodedImageCache?
    ) -> JSONValue {
        if ImageReferenceCodec.containsImageReferences(in: text) {
            let items = ImageReferenceCodec.buildInterleavedPromptItems(prompt: text, attachments: attachments)
            var parts: [JSONValue] = []
            for item in items {
                switch item {
                case .text(let chunk):
                    if !chunk.isEmpty {
                        parts.append(.object(["type": .string("text"), "text": .string(chunk)]))
                    }
                case .attachment(let att):
                    if let img = encodedImage(for: att, imageCache: imageCache) {
                        parts.append(.object([
                            "type": .string("image_url"),
                            "image_url": .object(["url": .string(img.dataURI)]),
                        ]))
                    } else if att.kind != .image, let nonImg = formatNonImageAttachment(att) {
                        parts.append(.object(["type": .string("text"), "text": .string(nonImg)]))
                    }
                }
            }
            return parts.isEmpty ? .string(text) : .array(parts)
        }

        let effectiveText = enrichedUserText(text: text, attachments: attachments)
        let images = attachments.compactMap { encodedImage(for: $0, imageCache: imageCache) }
        guard !images.isEmpty else {
            return .string(effectiveText)
        }
        var parts: [JSONValue] = []
        if !effectiveText.isEmpty {
            parts.append(.object(["type": .string("text"), "text": .string(effectiveText)]))
        }
        for img in images {
            parts.append(.object([
                "type": .string("image_url"),
                "image_url": .object(["url": .string(img.dataURI)]),
            ]))
        }
        return .array(parts)
    }

    private static func buildOpenAIResponsesContentParts(
        role: HTTPModelAPIMessage.Role,
        text: String,
        attachments: [ChatAttachment],
        imageCache: ProviderEncodedImageCache?
    ) -> [JSONValue] {
        let textType = role == .assistant ? "output_text" : "input_text"
        if role == .user, ImageReferenceCodec.containsImageReferences(in: text) {
            let items = ImageReferenceCodec.buildInterleavedPromptItems(prompt: text, attachments: attachments)
            var parts: [JSONValue] = []
            for item in items {
                switch item {
                case .text(let chunk):
                    if !chunk.isEmpty {
                        parts.append(.object(["type": .string(textType), "text": .string(chunk)]))
                    }
                case .attachment(let att):
                    if let img = encodedImage(for: att, imageCache: imageCache) {
                        parts.append(.object([
                            "type": .string("input_image"),
                            "image_url": .string(img.dataURI),
                        ]))
                    } else if att.kind != .image, let nonImg = formatNonImageAttachment(att) {
                        parts.append(.object(["type": .string(textType), "text": .string(nonImg)]))
                    }
                }
            }
            return parts.isEmpty ? [.object(["type": .string(textType), "text": .string(text)])] : parts
        }

        let effectiveText = enrichedUserText(text: text, attachments: attachments)
        var parts: [JSONValue] = []
        if !effectiveText.isEmpty || attachments.isEmpty {
            parts.append(.object(["type": .string(textType), "text": .string(effectiveText)]))
        }
        if role == .user {
            for att in attachments {
                if let img = encodedImage(for: att, imageCache: imageCache) {
                    parts.append(.object([
                        "type": .string("input_image"),
                        "image_url": .string(img.dataURI),
                    ]))
                }
            }
        }
        return parts
    }

    private static func buildAnthropicContentBlocks(
        text: String,
        attachments: [ChatAttachment],
        imageCache: ProviderEncodedImageCache?
    ) -> [JSONValue] {
        if ImageReferenceCodec.containsImageReferences(in: text) {
            let items = ImageReferenceCodec.buildInterleavedPromptItems(prompt: text, attachments: attachments)
            var parts: [JSONValue] = []
            for item in items {
                switch item {
                case .text(let chunk):
                    if !chunk.isEmpty {
                        parts.append(.object(["type": .string("text"), "text": .string(chunk)]))
                    }
                case .attachment(let att):
                    if let img = encodedImage(for: att, imageCache: imageCache) {
                        parts.append(.object([
                            "type": .string("image"),
                            "source": .object([
                                "type": .string("base64"),
                                "media_type": .string(img.mimeType),
                                "data": .string(img.base64),
                            ]),
                        ]))
                    } else if att.kind != .image, let nonImg = formatNonImageAttachment(att) {
                        parts.append(.object(["type": .string("text"), "text": .string(nonImg)]))
                    }
                }
            }
            return parts.isEmpty ? [.object(["type": .string("text"), "text": .string(text)])] : parts
        }

        let effectiveText = enrichedUserText(text: text, attachments: attachments)
        var parts: [JSONValue] = []
        for att in attachments {
            if let img = encodedImage(for: att, imageCache: imageCache) {
                parts.append(.object([
                    "type": .string("image"),
                    "source": .object([
                        "type": .string("base64"),
                        "media_type": .string(img.mimeType),
                        "data": .string(img.base64),
                    ]),
                ]))
            }
        }
        if !effectiveText.isEmpty || parts.isEmpty {
            parts.append(.object(["type": .string("text"), "text": .string(effectiveText)]))
        }
        return parts
    }

    // MARK: SSE Parsers

    static func parseOpenAISSEData(
        _ payload: String,
        wireProtocol: ProviderAPIWireProtocol,
        eventName: String? = nil
    ) -> [ProviderStreamDelta] {
        let trimmed = payload.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, trimmed != "[DONE]",
              let data = trimmed.data(using: .utf8),
              let json = try? JSONValue.decode(from: data) else {
            return []
        }

        if let errorMsg = json["error"]?["message"]?.stringValue ?? json["response"]?["error"]?["message"]?.stringValue {
            return [.turnFailed(errorMsg)]
        }

        if wireProtocol == .openAIResponses {
            let type = json["type"]?.stringValue ?? eventName ?? ""
            switch type {
            case "response.output_text.delta":
                if let delta = json["delta"]?.stringValue, !delta.isEmpty {
                    return [.messageDelta(delta)]
                }
            case "response.reasoning_text.delta", "response.reasoning_summary_text.delta":
                if let delta = json["delta"]?.stringValue, !delta.isEmpty {
                    return [.thinkingDelta(delta)]
                }
            case "response.completed", "response.done":
                var deltas: [ProviderStreamDelta] = []
                if let usage = parseOpenAIUsage(json["response"]?["usage"] ?? json["usage"]) {
                    deltas.append(.usageUpdated(usage))
                }
                deltas.append(.turnCompleted(stopReason: json["response"]?["status"]?.stringValue ?? "completed"))
                return deltas
            case "response.failed":
                let msg = json["response"]?["error"]?["message"]?.stringValue ?? "OpenAI Responses failed"
                return [.turnFailed(msg)]
            default:
                break
            }
            return []
        }

        // OpenAI Chat Completions schema
        var deltas: [ProviderStreamDelta] = []
        if let firstChoice = json["choices"]?.arrayValue?.first {
            if let delta = firstChoice["delta"] {
                if let reasoning = delta["reasoning_content"]?.stringValue ?? delta["reasoning"]?.stringValue, !reasoning.isEmpty {
                    deltas.append(.thinkingDelta(reasoning))
                }
                if let content = delta["content"]?.stringValue, !content.isEmpty {
                    deltas.append(.messageDelta(content))
                }
            }
            if let finishReason = firstChoice["finish_reason"]?.stringValue, !finishReason.isEmpty {
                deltas.append(.turnCompleted(stopReason: finishReason))
            }
        }
        if let usage = parseOpenAIUsage(json["usage"]) {
            deltas.append(.usageUpdated(usage))
        }
        return deltas
    }

    static func parseAnthropicSSEData(_ payload: String, eventName: String?) -> [ProviderStreamDelta] {
        let trimmed = payload.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, trimmed != "[DONE]",
              let data = trimmed.data(using: .utf8),
              let json = try? JSONValue.decode(from: data) else {
            return []
        }
        let type = json["type"]?.stringValue ?? eventName ?? ""
        switch type {
        case "content_block_delta":
            let delta = json["delta"]
            let deltaType = delta?["type"]?.stringValue ?? ""
            if deltaType == "thinking_delta", let thinking = delta?["thinking"]?.stringValue, !thinking.isEmpty {
                return [.thinkingDelta(thinking)]
            }
            if deltaType == "text_delta", let text = delta?["text"]?.stringValue, !text.isEmpty {
                return [.messageDelta(text)]
            }
            return []
        case "message_start":
            if let usage = parseAnthropicUsage(json["message"]?["usage"]) {
                return [.usageUpdated(usage)]
            }
            return []
        case "message_delta":
            var deltas: [ProviderStreamDelta] = []
            if let usage = parseAnthropicUsage(json["usage"]) {
                deltas.append(.usageUpdated(usage))
            }
            return deltas
        case "message_stop":
            return [.turnCompleted(stopReason: "end_turn")]
        case "error":
            let msg = json["error"]?["message"]?.stringValue ?? json["message"]?.stringValue ?? "Anthropic API error"
            return [.turnFailed(msg)]
        default:
            return []
        }
    }

    private static func parseOpenAIUsage(_ usage: JSONValue?) -> MessageTraceUsage? {
        guard let usage, !usage.isNull else { return nil }
        let input = usage["prompt_tokens"]?.intValue ?? usage["input_tokens"]?.intValue
        let output = usage["completion_tokens"]?.intValue ?? usage["output_tokens"]?.intValue
        let total = usage["total_tokens"]?.intValue
        let cached = usage["prompt_tokens_details"]?["cached_tokens"]?.intValue
            ?? usage["input_tokens_details"]?["cached_tokens"]?.intValue
        let reasoning = usage["completion_tokens_details"]?["reasoning_tokens"]?.intValue
            ?? usage["output_tokens_details"]?["reasoning_tokens"]?.intValue
        guard input != nil || output != nil || total != nil else { return nil }
        return MessageTraceUsage(
            inputTokens: input,
            outputTokens: output,
            cachedInputTokens: cached,
            reasoningTokens: reasoning,
            totalTokens: total,
            usedContextTokens: total,
            inputIncludesCachedTokens: true
        )
    }

    private static func parseAnthropicUsage(_ usage: JSONValue?) -> MessageTraceUsage? {
        guard let usage, !usage.isNull else { return nil }
        let input = usage["input_tokens"]?.intValue
        let output = usage["output_tokens"]?.intValue
        let cachedRead = usage["cache_read_input_tokens"]?.intValue
        let cacheWrite = usage["cache_creation_input_tokens"]?.intValue
        guard input != nil || output != nil || cachedRead != nil || cacheWrite != nil else { return nil }
        let hasContextInput = input != nil || cachedRead != nil || cacheWrite != nil
        let contextTokens = (input ?? 0) + (cachedRead ?? 0) + (cacheWrite ?? 0)
        let total = contextTokens + (output ?? 0)
        return MessageTraceUsage(
            inputTokens: input,
            outputTokens: output,
            cachedInputTokens: cachedRead,
            cacheWriteInputTokens: cacheWrite,
            totalTokens: (hasContextInput && total > 0) ? total : nil,
            usedContextTokens: hasContextInput ? contextTokens : nil,
            inputIncludesCachedTokens: false
        )
    }
}

final class HTTPModelAPISession: T3ProviderSession, @unchecked Sendable {
    let sessionID: String
    let provider: T3ProviderKind
    private let actor: HTTPModelAPISessionActor

    init(
        provider: T3ProviderKind,
        config: ProviderInstanceConfig,
        baseURL: URL,
        apiKey: String?,
        sessionID: String,
        initialModelSelection: ModelSelection?,
        jsonSchema: String? = nil
    ) {
        self.sessionID = sessionID
        self.provider = provider
        self.actor = HTTPModelAPISessionActor(
            provider: provider,
            config: config,
            baseURL: baseURL,
            apiKey: apiKey,
            sessionID: sessionID,
            initialModelSelection: initialModelSelection,
            jsonSchema: jsonSchema
        )
    }

    func imageCacheStats() async -> (hits: Int, misses: Int) {
        await actor.imageCacheStats()
    }

    func sendPrompt(
        _ prompt: String,
        attachments: [ChatAttachment],
        interactionMode: InteractionMode,
        runtimeMode: RuntimeMode,
        modelSelection: ModelSelection?,
        onDelta: @escaping @Sendable (ProviderStreamDelta) -> Void
    ) async throws {
        try await actor.sendPrompt(
            prompt,
            attachments: attachments,
            modelSelection: modelSelection,
            onDelta: onDelta
        )
    }

    func steer(_ prompt: String) async throws {
        throw ProviderDriverError.protocolError(provider, detail: "Interrupt and re-send to steer HTTP API turns.")
    }

    func interrupt() async throws {
        await actor.interrupt()
    }

    func respondToPermission(requestID: String, decision: RuntimeRequestDecision) async throws {}
    func respondToUserInput(requestID: String, answers: [String: [String]]) async throws {
        await actor.respondToUserInput(requestID: requestID, answers: answers)
    }

    func updateModelSelection(_ selection: ModelSelection) async throws {
        await actor.updateModelSelection(selection)
    }

    func close() async {
        await actor.close()
    }
}

private struct HTTPStreamRoundOutcome: Sendable {
    var replyText: String
    var toolCalls: [HTTPModelAPIToolCall]
    var thinkingBlocks: [HTTPModelAPIThinkingBlock]
    var didFail: Bool
    var didComplete: Bool
}

struct HTTPStreamToolCallAccumulator: Sendable {
    var openAIChatByIndex: [Int: (id: String, name: String, args: String)] = [:]
    var openAIResponsesByItemID: [String: (callID: String, name: String, args: String)] = [:]
    var openAIResponsesOrder: [String] = []
    var anthropicBlockByIndex: [Int: (type: String, id: String, name: String, buffer: String, signature: String)] = [:]
    var finalizedAnthropicThinking: [HTTPModelAPIThinkingBlock] = []
    var finalizedAnthropicToolCalls: [HTTPModelAPIToolCall] = []

    /// Deduplicates full-name repetitions emitted by OpenAI-compatible proxies (e.g. DeepSeek/OpenRouter/vLLM)
    /// while preserving standard incremental chunk streaming.
    static func mergeStreamedFunctionName(existing: String, incoming: String) -> String {
        guard !incoming.isEmpty else { return existing }
        if existing.isEmpty { return incoming }
        if incoming == existing { return existing }
        if incoming.count > existing.count && incoming.hasPrefix(existing) {
            return incoming
        }
        return existing + incoming
    }

    mutating func ingestOpenAIFrame(
        payload: String,
        wireProtocol: ProviderAPIWireProtocol,
        eventName: String?
    ) -> [ProviderStreamDelta] {
        let trimmed = payload.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, trimmed != "[DONE]",
              let data = trimmed.data(using: .utf8),
              let json = try? JSONValue.decode(from: data) else {
            return []
        }

        if wireProtocol == .openAIResponses {
            let type = json["type"]?.stringValue ?? eventName ?? ""
            switch type {
            case "response.output_item.added":
                if let item = json["item"], item["type"]?.stringValue == "function_call" {
                    let itemID = item["id"]?.stringValue ?? item["call_id"]?.stringValue ?? "fc-\(openAIResponsesOrder.count)"
                    let callID = item["call_id"]?.stringValue ?? itemID
                    let name = item["name"]?.stringValue ?? ""
                    let args = item["arguments"]?.stringValue ?? ""
                    if openAIResponsesByItemID[itemID] == nil {
                        openAIResponsesOrder.append(itemID)
                    }
                    openAIResponsesByItemID[itemID] = (callID, name, args)
                }
            case "response.function_call_arguments.delta":
                if let itemID = json["item_id"]?.stringValue,
                   let delta = json["delta"]?.stringValue,
                   var existing = openAIResponsesByItemID[itemID] {
                    existing.args += delta
                    openAIResponsesByItemID[itemID] = existing
                }
            case "response.function_call_arguments.done":
                if let itemID = json["item_id"]?.stringValue,
                   let fullArgs = json["arguments"]?.stringValue,
                   var existing = openAIResponsesByItemID[itemID] {
                    existing.args = fullArgs
                    openAIResponsesByItemID[itemID] = existing
                }
            case "response.output_item.done":
                if let item = json["item"], item["type"]?.stringValue == "function_call" {
                    let itemID = item["id"]?.stringValue ?? item["call_id"]?.stringValue ?? ""
                    let callID = item["call_id"]?.stringValue ?? itemID
                    let name = item["name"]?.stringValue ?? ""
                    let args = item["arguments"]?.stringValue ?? ""
                    if !itemID.isEmpty {
                        if openAIResponsesByItemID[itemID] == nil {
                            openAIResponsesOrder.append(itemID)
                        }
                        openAIResponsesByItemID[itemID] = (callID, name, args)
                    }
                }
            default:
                break
            }
            return HTTPModelAPIDriverEngine.parseOpenAISSEData(payload, wireProtocol: wireProtocol, eventName: eventName)
        }

        if let firstChoice = json["choices"]?.arrayValue?.first,
           let tcDeltas = firstChoice["delta"]?["tool_calls"]?.arrayValue {
            for tcDelta in tcDeltas {
                let idx = tcDelta["index"]?.intValue ?? 0
                var entry = openAIChatByIndex[idx] ?? (id: "call-\(idx)", name: "", args: "")
                if let tcID = tcDelta["id"]?.stringValue, !tcID.isEmpty {
                    entry.id = tcID
                }
                if let fnName = tcDelta["function"]?["name"]?.stringValue, !fnName.isEmpty {
                    entry.name = Self.mergeStreamedFunctionName(existing: entry.name, incoming: fnName)
                }
                if let fnArgs = tcDelta["function"]?["arguments"]?.stringValue {
                    entry.args += fnArgs
                }
                openAIChatByIndex[idx] = entry
            }
        }
        return HTTPModelAPIDriverEngine.parseOpenAISSEData(payload, wireProtocol: wireProtocol, eventName: eventName)
    }

    mutating func ingestAnthropicFrame(payload: String, eventName: String?) -> [ProviderStreamDelta] {
        let trimmed = payload.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, trimmed != "[DONE]",
              let data = trimmed.data(using: .utf8),
              let json = try? JSONValue.decode(from: data) else {
            return []
        }
        let type = json["type"]?.stringValue ?? eventName ?? ""
        switch type {
        case "content_block_start":
            let idx = json["index"]?.intValue ?? 0
            if let block = json["content_block"], let blockType = block["type"]?.stringValue {
                let id = block["id"]?.stringValue ?? "tool-\(idx)"
                let name = block["name"]?.stringValue ?? ""
                let initialInput: String = {
                    if let inputObj = block["input"], case .object(let dict) = inputObj, !dict.isEmpty,
                       let d = try? inputObj.encodedData() {
                        return String(decoding: d, as: UTF8.self)
                    }
                    return ""
                }()
                anthropicBlockByIndex[idx] = (type: blockType, id: id, name: name, buffer: initialInput, signature: block["signature"]?.stringValue ?? "")
            }
        case "content_block_delta":
            let idx = json["index"]?.intValue ?? 0
            let delta = json["delta"]
            let dType = delta?["type"]?.stringValue ?? ""
            if dType == "input_json_delta", let partial = delta?["partial_json"]?.stringValue {
                if var entry = anthropicBlockByIndex[idx] {
                    entry.buffer += partial
                    anthropicBlockByIndex[idx] = entry
                }
            } else if dType == "thinking_delta", let thinking = delta?["thinking"]?.stringValue {
                if var entry = anthropicBlockByIndex[idx] {
                    entry.buffer += thinking
                    anthropicBlockByIndex[idx] = entry
                }
            } else if dType == "signature_delta", let sig = delta?["signature"]?.stringValue {
                if var entry = anthropicBlockByIndex[idx] {
                    entry.signature += sig
                    anthropicBlockByIndex[idx] = entry
                }
            }
        case "content_block_stop":
            let idx = json["index"]?.intValue ?? 0
            if let entry = anthropicBlockByIndex.removeValue(forKey: idx) {
                if entry.type == "tool_use", !entry.name.isEmpty {
                    finalizedAnthropicToolCalls.append(HTTPModelAPIToolCall(
                        id: entry.id,
                        name: entry.name,
                        argumentsJSON: entry.buffer.isEmpty ? "{}" : entry.buffer
                    ))
                } else if entry.type == "thinking", !entry.buffer.isEmpty {
                    finalizedAnthropicThinking.append(HTTPModelAPIThinkingBlock(
                        thinking: entry.buffer,
                        signature: entry.signature.isEmpty ? nil : entry.signature
                    ))
                }
            }
        default:
            break
        }
        return HTTPModelAPIDriverEngine.parseAnthropicSSEData(payload, eventName: eventName)
    }

    func collectedToolCalls(for wireProtocol: ProviderAPIWireProtocol) -> [HTTPModelAPIToolCall] {
        switch wireProtocol {
        case .anthropicMessages:
            var calls = finalizedAnthropicToolCalls
            for (_, entry) in anthropicBlockByIndex.sorted(by: { $0.key < $1.key }) where entry.type == "tool_use" && !entry.name.isEmpty {
                calls.append(HTTPModelAPIToolCall(id: entry.id, name: entry.name, argumentsJSON: entry.buffer.isEmpty ? "{}" : entry.buffer))
            }
            return calls
        case .openAIResponses:
            return openAIResponsesOrder.compactMap { itemID in
                guard let entry = openAIResponsesByItemID[itemID], !entry.name.isEmpty else { return nil }
                return HTTPModelAPIToolCall(
                    id: entry.callID,
                    name: entry.name,
                    argumentsJSON: entry.args.isEmpty ? "{}" : entry.args
                )
            }
        case .openAIChat, .auto, .openAIDecisions:
            return openAIChatByIndex.keys.sorted().compactMap { idx in
                guard let entry = openAIChatByIndex[idx], !entry.name.isEmpty else { return nil }
                return HTTPModelAPIToolCall(id: entry.id, name: entry.name, argumentsJSON: entry.args.isEmpty ? "{}" : entry.args)
            }
        }
    }
}

private actor HTTPModelAPISessionActor {
    private let provider: T3ProviderKind
    private let config: ProviderInstanceConfig
    private let baseURL: URL
    private let apiKey: String?
    private let sessionID: String
    private let jsonSchema: String?
    private var modelSelection: ModelSelection?
    private var history: [HTTPModelAPIMessage] = []
    private let imageCache = ProviderEncodedImageCache()
    private var activeRequestID: UUID?
    private var activeTask: Task<HTTPStreamRoundOutcome, Error>?
    private var pendingReplies = ProviderPendingReplyStore()
    private var supportsAskQuestionTool = true
    private var supportsStructuredResponseFormat = true
    private var isClosed = false
    private var activeStreamCancel: (@Sendable () -> Void)?

    init(
        provider: T3ProviderKind,
        config: ProviderInstanceConfig,
        baseURL: URL,
        apiKey: String?,
        sessionID: String,
        initialModelSelection: ModelSelection?,
        jsonSchema: String? = nil
    ) {
        self.provider = provider
        self.config = config
        self.baseURL = baseURL
        self.apiKey = apiKey
        self.sessionID = sessionID
        self.jsonSchema = jsonSchema
        self.modelSelection = initialModelSelection
    }

    func imageCacheStats() -> (hits: Int, misses: Int) {
        imageCache.stats
    }

    func updateModelSelection(_ selection: ModelSelection) {
        self.modelSelection = selection
    }

    func respondToUserInput(requestID: String, answers: [String: [String]]) {
        pendingReplies.resolveUserInput(id: requestID, answers: answers)
    }

    private func cancelPendingUserInput(requestID: String) {
        pendingReplies.cancel(id: requestID)
    }

    private func registerActiveStreamCancel(requestID: UUID, cancel: @escaping @Sendable () -> Void) {
        if isClosed || activeRequestID != requestID {
            cancel()
        } else {
            activeStreamCancel = cancel
        }
    }

    func interrupt() {
        activeTask?.cancel()
        activeTask = nil
        activeRequestID = nil
        if let cancel = activeStreamCancel {
            activeStreamCancel = nil
            cancel()
        }
        pendingReplies.drainAll()
    }

    func close() {
        isClosed = true
        interrupt()
        imageCache.clear()
    }

    func sendPrompt(
        _ prompt: String,
        attachments: [ChatAttachment],
        modelSelection: ModelSelection?,
        onDelta: @escaping @Sendable (ProviderStreamDelta) -> Void
    ) async throws {
        interrupt()
        guard !isClosed else {
            throw CancellationError()
        }
        if let modelSelection {
            self.modelSelection = modelSelection
        }
        let activeSelection = modelSelection ?? self.modelSelection
        let resolvedModelID = ProviderInstanceConfig.nonEmpty(activeSelection?.modelID)
            ?? config.customModelIDs.first(where: { config.isModelEnabled($0) })
            ?? (provider == .anthropicAPI ? "claude-sonnet-4-6" : "gpt-5")
        let wireProtocol = config.resolvedAPIProtocol(forModelID: resolvedModelID)

        onDelta(.sessionStarted(sessionID: sessionID, metadata: ["protocol": wireProtocol.rawValue]))

        let userMessage = HTTPModelAPIMessage(role: .user, text: prompt, attachments: attachments)
        var turnMessages = history
        turnMessages.append(userMessage)

        if wireProtocol == .openAIDecisions {
            let outcome = try await runDecisionsRound(
                modelID: resolvedModelID,
                messages: turnMessages,
                onDelta: onDelta
            )
            if !outcome.didFail, !outcome.replyText.isEmpty {
                history.append(userMessage)
                history.append(HTTPModelAPIMessage(role: .assistant, text: outcome.replyText))
            }
            return
        }

        var finalReplyParts: [String] = []
        var anyFailed = false
        var emittedTerminalTurnEvent = false
        var terminalStopReason: String?
        let maxToolRounds = 6
        let hasJSONSchema = ProviderInstanceConfig.nonEmpty(jsonSchema) != nil

        for _ in 0..<maxToolRounds {
            try Task.checkCancellation()
            guard !isClosed else { throw CancellationError() }
            let effectiveSchema = (hasJSONSchema && supportsStructuredResponseFormat) ? jsonSchema : nil
            let shouldIncludeAskQuestion = !hasJSONSchema && supportsAskQuestionTool
            var outcome: HTTPStreamRoundOutcome
            do {
                outcome = try await runSingleStreamRound(
                    modelID: resolvedModelID,
                    wireProtocol: wireProtocol,
                    messages: turnMessages,
                    reasoningEffort: activeSelection?.reasoningEffort,
                    includeAskQuestionTool: shouldIncludeAskQuestion,
                    jsonSchema: effectiveSchema,
                    onDelta: onDelta
                )
            } catch let ProviderDriverError.protocolError(_, detail)
                where effectiveSchema != nil
                    && (detail.lowercased().contains("response_format") || detail.lowercased().contains("json_schema") || detail.lowercased().contains("unsupported")) {
                try Task.checkCancellation()
                guard !isClosed else { throw CancellationError() }
                supportsStructuredResponseFormat = false
                outcome = try await runSingleStreamRound(
                    modelID: resolvedModelID,
                    wireProtocol: wireProtocol,
                    messages: turnMessages,
                    reasoningEffort: activeSelection?.reasoningEffort,
                    includeAskQuestionTool: false,
                    jsonSchema: nil,
                    onDelta: onDelta
                )
            } catch let ProviderDriverError.protocolError(_, detail)
                where shouldIncludeAskQuestion
                    && (detail.lowercased().contains("tool") || detail.lowercased().contains("function") || detail.lowercased().contains("unsupported")) {
                try Task.checkCancellation()
                guard !isClosed else { throw CancellationError() }
                // Gracefully degrade when an OpenAI-compatible third-party proxy does not support `tools`.
                supportsAskQuestionTool = false
                outcome = try await runSingleStreamRound(
                    modelID: resolvedModelID,
                    wireProtocol: wireProtocol,
                    messages: turnMessages,
                    reasoningEffort: activeSelection?.reasoningEffort,
                    includeAskQuestionTool: false,
                    jsonSchema: nil,
                    onDelta: onDelta
                )
            }

            if !outcome.replyText.isEmpty {
                finalReplyParts.append(outcome.replyText)
            }
            if outcome.didFail {
                anyFailed = true
                emittedTerminalTurnEvent = true
                break
            }

            let askCalls = outcome.toolCalls.filter { $0.name == HTTPModelAPIDriverEngine.askQuestionToolName }
            if askCalls.isEmpty {
                emittedTerminalTurnEvent = true
                if outcome.didComplete {
                    onDelta(.turnCompleted(stopReason: terminalStopReason ?? "end_turn"))
                } else {
                    onDelta(.turnCompleted(stopReason: "end_turn"))
                }
                break
            }

            turnMessages.append(HTTPModelAPIMessage(
                role: .assistant,
                text: outcome.replyText,
                toolCalls: outcome.toolCalls,
                thinkingBlocks: outcome.thinkingBlocks
            ))

            for call in outcome.toolCalls {
                if call.name == HTTPModelAPIDriverEngine.askQuestionToolName,
                   let parsed = HTTPModelAPIDriverEngine.parseAskQuestionToolArguments(call.argumentsJSON, fallbackID: call.id) {
                    onDelta(.toolCallStarted(
                        id: call.id,
                        title: "ask_question",
                        kind: "ask_question",
                        input: call.argumentsJSON,
                        segmentKey: "question"
                    ))
                    onDelta(.userInputRequested(
                        id: call.id,
                        title: parsed.title ?? L("Question", "交互提问"),
                        questions: parsed.questions
                    ))
                    let answers: [String: [String]] = await withTaskCancellationHandler {
                        await withCheckedContinuation { cont in
                            pendingReplies.registerUserInput(id: call.id, continuation: cont)
                        }
                    } onCancel: {
                        Task { [weak self] in
                            await self?.cancelPendingUserInput(requestID: call.id)
                        }
                    }
                    try Task.checkCancellation()

                    let responsePayload: String
                    if answers.isEmpty {
                        onDelta(.toolCallUpdated(id: call.id, title: nil, status: .outputDenied, input: nil, output: "User cancelled"))
                        responsePayload = "{\"cancelled\":true,\"answers\":{}}"
                    } else {
                        var answerJSON: [String: JSONValue] = [:]
                        var summaryLines: [String] = []
                        for q in parsed.questions {
                            let vals = (answers[q.id] ?? [])
                                .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
                                .filter { !$0.isEmpty }
                            if !vals.isEmpty {
                                let labels = vals.map { raw in
                                    q.options.first(where: { $0.id == raw })?.label ?? raw
                                }
                                answerJSON[q.id] = q.isMultiSelect ? .array(vals.map { .string($0) }) : .string(vals.joined(separator: ", "))
                                summaryLines.append("\(q.header ?? q.question): \(labels.joined(separator: ", "))")
                            }
                        }
                        let encoded = (try? JSONValue.object(["cancelled": .bool(false), "answers": .object(answerJSON)]).encodedData())
                            .map { String(decoding: $0, as: UTF8.self) } ?? "{\"cancelled\":false}"
                        onDelta(.toolCallUpdated(
                            id: call.id,
                            title: nil,
                            status: .outputAvailable,
                            input: nil,
                            output: summaryLines.isEmpty ? encoded : summaryLines.joined(separator: "\n")
                        ))
                        responsePayload = encoded
                    }
                    turnMessages.append(HTTPModelAPIMessage(
                        role: .tool,
                        text: responsePayload,
                        toolCallID: call.id
                    ))
                } else {
                    turnMessages.append(HTTPModelAPIMessage(
                        role: .tool,
                        text: "{\"error\":\"Unsupported local tool: \(call.name)\"}",
                        toolCallID: call.id
                    ))
                }
            }
            terminalStopReason = nil
        }

        if !emittedTerminalTurnEvent && !anyFailed {
            onDelta(.turnCompleted(stopReason: "max_tool_rounds"))
        }

        let joinedReply = finalReplyParts.joined()
        if !anyFailed, !joinedReply.isEmpty {
            history.append(userMessage)
            history.append(HTTPModelAPIMessage(role: .assistant, text: joinedReply))
        }
    }

    private func runSingleStreamRound(
        modelID: String,
        wireProtocol: ProviderAPIWireProtocol,
        messages: [HTTPModelAPIMessage],
        reasoningEffort: String?,
        includeAskQuestionTool: Bool,
        jsonSchema: String?,
        onDelta: @escaping @Sendable (ProviderStreamDelta) -> Void
    ) async throws -> HTTPStreamRoundOutcome {
        let bodyJSON: JSONValue = switch wireProtocol {
        case .anthropicMessages:
            HTTPModelAPIDriverEngine.buildAnthropicMessagesBody(
                modelID: modelID,
                messages: messages,
                reasoningEffort: reasoningEffort,
                includeAskQuestionTool: includeAskQuestionTool,
                imageCache: imageCache,
                jsonSchema: jsonSchema
            )
        case .openAIResponses:
            HTTPModelAPIDriverEngine.buildOpenAIResponsesBody(
                modelID: modelID,
                messages: messages,
                reasoningEffort: reasoningEffort,
                includeAskQuestionTool: includeAskQuestionTool,
                imageCache: imageCache,
                jsonSchema: jsonSchema
            )
        case .openAIChat, .auto, .openAIDecisions:
            HTTPModelAPIDriverEngine.buildOpenAIChatBody(
                modelID: modelID,
                messages: messages,
                reasoningEffort: reasoningEffort,
                includeAskQuestionTool: includeAskQuestionTool,
                imageCache: imageCache,
                jsonSchema: jsonSchema
            )
        }

        let endpoint: URL = switch wireProtocol {
        case .anthropicMessages:
            HTTPModelAPIDriverEngine.endpointURL(baseURL: baseURL, leafPath: "messages")
        case .openAIResponses:
            HTTPModelAPIDriverEngine.endpointURL(baseURL: baseURL, leafPath: "responses")
        case .openAIDecisions:
            HTTPModelAPIDriverEngine.decisionsEndpointURL(baseURL: baseURL)
        case .openAIChat, .auto:
            HTTPModelAPIDriverEngine.endpointURL(baseURL: baseURL, leafPath: "chat/completions")
        }

        var request = URLRequest(url: endpoint)
        request.httpMethod = "POST"
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.setValue("text/event-stream", forHTTPHeaderField: "Accept")
        HTTPModelAPIDriverEngine.applyAuthHeaders(to: &request, provider: provider, apiKey: apiKey)
        request.httpBody = try bodyJSON.encodedData()

        try Task.checkCancellation()
        guard !isClosed else { throw CancellationError() }

        let providerKind = self.provider
        let reqID = UUID()
        self.activeRequestID = reqID
        self.activeStreamCancel = nil
        let streamTask = Task<HTTPStreamRoundOutcome, Error> { [weak self] in
            try Task.checkCancellation()
            let opened = try await HTTPChunkStreamSession.open(
                request: request,
                timeoutIntervalForRequest: 240,
                timeoutIntervalForResource: 300
            )
            defer { opened.cancel() }
            await self?.registerActiveStreamCancel(requestID: reqID, cancel: opened.cancel)

            let http = opened.httpResponse
            guard (200..<300).contains(http.statusCode) else {
                throw await self?.makeHTTPError(from: opened.chunks, statusCode: http.statusCode, providerKind: providerKind)
                    ?? ProviderDriverError.protocolError(providerKind, detail: "HTTP \(http.statusCode)")
            }

            var sse = SSEFrameParser()
            var accumulator = HTTPStreamToolCallAccumulator()
            var assistantChunks: [String] = []
            var didComplete = false
            var didFail = false
            var thinkingTimer = ProviderThinkingTimer()

            func processFrame(_ frame: SSEFrameParser.Frame) {
                let deltas: [ProviderStreamDelta] = switch wireProtocol {
                case .anthropicMessages:
                    accumulator.ingestAnthropicFrame(payload: frame.data, eventName: frame.event)
                case .openAIResponses, .openAIChat, .openAIDecisions, .auto:
                    accumulator.ingestOpenAIFrame(payload: frame.data, wireProtocol: wireProtocol, eventName: frame.event)
                }
                for delta in deltas {
                    switch delta {
                    case .thinkingDelta:
                        thinkingTimer.noteThinkingDelta()
                        onDelta(delta)
                    case .messageDelta(let text):
                        thinkingTimer.finishIfNeeded(onDelta: onDelta)
                        assistantChunks.append(text)
                        onDelta(delta)
                    case .turnCompleted:
                        thinkingTimer.finishIfNeeded(onDelta: onDelta)
                        didComplete = true
                    case .turnFailed:
                        thinkingTimer.finishIfNeeded(onDelta: onDelta)
                        didFail = true
                        onDelta(delta)
                    default:
                        onDelta(delta)
                    }
                }
            }

            for try await chunk in opened.chunks {
                try Task.checkCancellation()
                for frame in sse.append(chunk) {
                    processFrame(frame)
                }
            }
            for frame in sse.finish() {
                processFrame(frame)
            }

            thinkingTimer.finishIfNeeded(onDelta: onDelta)
            return HTTPStreamRoundOutcome(
                replyText: assistantChunks.joined(),
                toolCalls: accumulator.collectedToolCalls(for: wireProtocol),
                thinkingBlocks: accumulator.finalizedAnthropicThinking,
                didFail: didFail,
                didComplete: didComplete
            )
        }

        self.activeTask = streamTask
        defer {
            if self.activeRequestID == reqID {
                self.activeTask = nil
                self.activeRequestID = nil
                self.activeStreamCancel = nil
            }
        }

        return try await withTaskCancellationHandler {
            try await streamTask.value
        } onCancel: {
            streamTask.cancel()
            Task { [weak self] in
                await self?.interrupt()
            }
        }
    }

    private func runDecisionsRound(
        modelID: String,
        messages: [HTTPModelAPIMessage],
        onDelta: @escaping @Sendable (ProviderStreamDelta) -> Void
    ) async throws -> HTTPStreamRoundOutcome {
        let built = HTTPModelAPIDriverEngine.buildOpenAIDecisionsBody(modelID: modelID, messages: messages)
        let endpoint = HTTPModelAPIDriverEngine.decisionsEndpointURL(baseURL: baseURL)

        var request = URLRequest(url: endpoint)
        request.httpMethod = "POST"
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.setValue("application/json", forHTTPHeaderField: "Accept")
        HTTPModelAPIDriverEngine.applyAuthHeaders(to: &request, provider: provider, apiKey: apiKey)
        request.httpBody = try built.body.encodedData()

        try Task.checkCancellation()
        guard !isClosed else { throw CancellationError() }

        let providerKind = self.provider
        let reqID = UUID()
        self.activeRequestID = reqID
        self.activeStreamCancel = nil
        let roundTask = Task<HTTPStreamRoundOutcome, Error> { [weak self] in
            try Task.checkCancellation()
            let opened = try await HTTPChunkStreamSession.open(
                request: request,
                timeoutIntervalForRequest: 120,
                timeoutIntervalForResource: 180
            )
            defer { opened.cancel() }
            await self?.registerActiveStreamCancel(requestID: reqID, cancel: opened.cancel)

            let http = opened.httpResponse
            guard (200..<300).contains(http.statusCode) else {
                throw await self?.makeHTTPError(from: opened.chunks, statusCode: http.statusCode, providerKind: providerKind)
                    ?? ProviderDriverError.protocolError(providerKind, detail: "HTTP \(http.statusCode)")
            }

            var responseBytes = Data()
            for try await chunk in opened.chunks {
                try Task.checkCancellation()
                responseBytes.append(chunk)
                if responseBytes.count > 2_097_152 { break }
            }

            let parsed = try HTTPModelAPIDriverEngine.parseOpenAIDecisionsResponse(
                responseBytes,
                rawEnvelopeMode: built.isStructuredEnvelope
            )
            if let usage = parsed.usage {
                onDelta(.usageUpdated(usage))
            }
            if !parsed.text.isEmpty {
                onDelta(.messageDelta(parsed.text))
            }
            onDelta(.turnCompleted(stopReason: "stop"))
            return HTTPStreamRoundOutcome(
                replyText: parsed.text,
                toolCalls: [],
                thinkingBlocks: [],
                didFail: false,
                didComplete: true
            )
        }

        self.activeTask = roundTask
        defer {
            if self.activeRequestID == reqID {
                self.activeTask = nil
                self.activeRequestID = nil
                self.activeStreamCancel = nil
            }
        }

        return try await withTaskCancellationHandler {
            try await roundTask.value
        } onCancel: {
            roundTask.cancel()
            Task { [weak self] in
                await self?.interrupt()
            }
        }
    }

    private func makeHTTPError(
        from chunks: AsyncThrowingStream<Data, Error>,
        statusCode: Int,
        providerKind: T3ProviderKind
    ) async -> ProviderDriverError {
        var errorBytes = Data()
        do {
            for try await chunk in chunks {
                errorBytes.append(chunk)
                if errorBytes.count > 16_384 { break }
            }
        } catch {}
        let detail = HTTPModelAPIDriverEngine.extractErrorMessage(from: errorBytes) ?? "HTTP \(statusCode)"
        if statusCode == 401 || statusCode == 403 {
            return ProviderDriverError.authenticationRequired(providerKind, detail: detail)
        }
        return ProviderDriverError.protocolError(providerKind, detail: detail)
    }
}
