import Darwin
import Foundation

// MARK: - Discovery & Connection Config

private struct DiscoveryPayload: Decodable {
    var version: Int?
    var pid: Int32?
    var port: UInt16?
    var url: String
    var token: String
    var startedAt: String?
}

private struct CLIConnection {
    var baseURL: URL
    var token: String
    var callerThreadID: String?
}

private struct CLIError: Error, LocalizedError {
    var message: String
    var exitCode: Int32 = 1
    var silent: Bool = false
    var errorDescription: String? { message }
}

// MARK: - HTTP Client

private func isLoopbackHost(_ host: String?) -> Bool {
    guard let host = host?.lowercased(), !host.isEmpty else { return false }
    return host == "127.0.0.1" || host == "localhost" || host == "::1"
}

private func parseStrictHTTPURL(_ raw: String, sourceLabel: String) throws -> URL {
    guard let url = URL(string: raw),
          let scheme = url.scheme?.lowercased(),
          (scheme == "http" || scheme == "https"),
          let host = url.host, !host.isEmpty else {
        throw CLIError(message: "Invalid \(sourceLabel) URL: '\(raw)'.")
    }
    return url
}

private func isProcessAlive(_ pid: Int32) -> Bool {
    guard pid > 0 else { return false }
    if Darwin.kill(pid, 0) == 0 {
        return true
    }
    return errno == EPERM
}

private func resolveConnection(urlOverride: String?, tokenOverride: String?, asThread: String?) throws -> CLIConnection {
    let env = ProcessInfo.processInfo.environment
    let envToken = nonEmpty(env["DIF_CONTROL_TOKEN"])
    let envURLRaw = nonEmpty(env["DIF_CONTROL_URL"])
    let envThreadID = nonEmpty(env["DIF_THREAD_ID"])
    let explicitURLRaw = nonEmpty(urlOverride)
    let explicitToken = nonEmpty(tokenOverride)
    let explicitAsThread = nonEmpty(asThread)

    // Inside a DiffCode-managed agent session (scoped `dif_th_*` token), disallow overriding identity/endpoint
    // and never fall back to `cli-control.json`'s admin token.
    let isScopedAgentEnv = (envToken?.hasPrefix("dif_th_") == true)
    if isScopedAgentEnv {
        if explicitToken != nil || explicitURLRaw != nil || explicitAsThread != nil {
            throw CLIError(
                message: "Cannot override --token, --url, or --as-thread inside a DiffCode agent session.",
                exitCode: 3
            )
        }
        guard let urlRaw = envURLRaw else {
            throw CLIError(
                message: "DIF_CONTROL_URL is missing in this DiffCode agent session (refusing to fall back to admin discovery file).",
                exitCode: 3
            )
        }
        let url = try parseStrictHTTPURL(urlRaw, sourceLabel: "DIF_CONTROL_URL")
        return CLIConnection(baseURL: url, token: envToken!, callerThreadID: envThreadID)
    }

    let callerThread = explicitAsThread ?? envThreadID

    // Explicit --url must never silently exfiltrate the local cli-control.json adminToken.
    if let explicitURLRaw {
        let url = try parseStrictHTTPURL(explicitURLRaw, sourceLabel: "--url")
        guard let token = explicitToken ?? envToken else {
            throw CLIError(message: "Explicit --url requires --token (or DIF_CONTROL_TOKEN); refusing to send local discovery token to custom URL.")
        }
        return CLIConnection(baseURL: url, token: token, callerThreadID: callerThread)
    }

    // Explicit DIF_CONTROL_URL must be valid (never silently fall back on malformed URL).
    if let envURLRaw {
        let url = try parseStrictHTTPURL(envURLRaw, sourceLabel: "DIF_CONTROL_URL")
        if let token = explicitToken ?? envToken {
            return CLIConnection(baseURL: url, token: token, callerThreadID: callerThread)
        }
        throw CLIError(message: "DIF_CONTROL_URL is set without DIF_CONTROL_TOKEN or --token.")
    }

    let discoveryPath: String = {
        if let custom = nonEmpty(env["DIF_CONTROL_FILE"]) {
            return (custom as NSString).expandingTildeInPath
        }
        let home = FileManager.default.homeDirectoryForCurrentUser.path
        return (home as NSString).appendingPathComponent("Library/Application Support/DiffCode/cli-control.json")
    }()

    guard let data = try? Data(contentsOf: URL(fileURLWithPath: discoveryPath)),
          let payload = try? JSONDecoder().decode(DiscoveryPayload.self, from: data) else {
        throw CLIError(
            message: "DiffCode is not running or local CLI control server is unavailable (missing \(discoveryPath)). Open DiffCode and retry."
        )
    }

    if let pid = payload.pid, !isProcessAlive(pid) {
        throw CLIError(
            message: "DiffCode process (pid \(pid)) in \(discoveryPath) is no longer running. Reopen DiffCode and retry."
        )
    }

    let discoveryURL = try parseStrictHTTPURL(payload.url, sourceLabel: "cli-control.json")
    guard isLoopbackHost(discoveryURL.host) else {
        throw CLIError(message: "Refusing to connect to non-loopback discovery URL '\(payload.url)'.")
    }

    // Preserve explicit --token or env DIF_CONTROL_TOKEN over the discovery file token so env tokens never escalate.
    let finalToken = explicitToken ?? envToken ?? payload.token
    return CLIConnection(baseURL: discoveryURL, token: finalToken, callerThreadID: callerThread)
}

private func sendRequest(
    connection: CLIConnection,
    method: String,
    percentEncodedPath: String,
    query: [(String, String)] = [],
    jsonBody: [String: Any]? = nil,
    timeoutSeconds: TimeInterval = 30
) async throws -> Any {
    guard var components = URLComponents(url: connection.baseURL, resolvingAgainstBaseURL: false) else {
        throw CLIError(message: "Invalid DiffCode control URL.")
    }
    components.percentEncodedPath = percentEncodedPath
    if !query.isEmpty {
        components.queryItems = query.map { URLQueryItem(name: $0.0, value: $0.1) }
    }
    guard let requestURL = components.url else {
        throw CLIError(message: "Failed to construct request URL for \(percentEncodedPath).")
    }

    var req = URLRequest(url: requestURL)
    req.httpMethod = method
    req.timeoutInterval = max(timeoutSeconds, 10)
    req.setValue("Bearer \(connection.token)", forHTTPHeaderField: "Authorization")
    req.setValue("application/json", forHTTPHeaderField: "Accept")
    if let caller = connection.callerThreadID {
        req.setValue(caller, forHTTPHeaderField: "X-Dif-Caller-Thread-ID")
    }
    if let jsonBody {
        req.setValue("application/json; charset=utf-8", forHTTPHeaderField: "Content-Type")
        guard JSONSerialization.isValidJSONObject(jsonBody) else {
            throw CLIError(message: "Invalid JSON payload (contains non-finite number or unsupported value).")
        }
        req.httpBody = try JSONSerialization.data(withJSONObject: jsonBody, options: [])
    }

    let config = URLSessionConfiguration.ephemeral
    config.connectionProxyDictionary = [:]
    config.timeoutIntervalForRequest = max(timeoutSeconds, 15)
    config.timeoutIntervalForResource = max(timeoutSeconds + 15, 30)
    let session = URLSession(configuration: config)
    defer { session.invalidateAndCancel() }

    let data: Data
    let response: URLResponse
    do {
        (data, response) = try await session.data(for: req)
    } catch {
        throw CLIError(message: "Failed to connect to DiffCode (\(requestURL.absoluteString)): \(error.localizedDescription)")
    }

    let status = (response as? HTTPURLResponse)?.statusCode ?? 0
    let parsed = (try? JSONSerialization.jsonObject(with: data)) ?? [:]

    if status < 200 || status >= 300 {
        if let dict = parsed as? [String: Any],
           let err = dict["error"] as? [String: Any],
           let msg = err["message"] as? String {
            let code = (err["code"] as? String).map { "[\($0)] " } ?? ""
            throw CLIError(message: "\(code)\(msg)", exitCode: status == 403 ? 3 : 1)
        }
        let raw = String(data: data, encoding: .utf8) ?? "HTTP \(status)"
        throw CLIError(message: "DiffCode error (HTTP \(status)): \(raw)")
    }
    return parsed
}

// MARK: - Helpers & Strict Option Parsing

private func nonEmpty(_ s: String?) -> String? {
    guard let trimmed = s?.trimmingCharacters(in: .whitespacesAndNewlines), !trimmed.isEmpty else { return nil }
    return trimmed
}

private func normalizeSessionRef(_ raw: String) -> String {
    let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
    if trimmed.hasPrefix("{"), trimmed.hasSuffix("}"),
       let data = trimmed.data(using: .utf8),
       let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
       let id = obj["id"] as? String, !id.isEmpty {
        return id
    }
    return trimmed
}

private func printJSON(_ obj: Any) {
    if let data = try? JSONSerialization.data(withJSONObject: obj, options: [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]),
       let str = String(data: data, encoding: .utf8) {
        print(str)
    }
}

private func strVal(_ dict: [String: Any], _ key: String, default fallback: String = "") -> String {
    (dict[key] as? String) ?? fallback
}

private func boolVal(_ dict: [String: Any], _ key: String) -> Bool {
    (dict[key] as? Bool) ?? false
}

private func intVal(_ dict: [String: Any], _ key: String) -> Int {
    if let i = dict[key] as? Int { return i }
    if let d = dict[key] as? Double, d.isFinite { return Int(d) }
    return 0
}

private func splitOption(_ token: String) -> (flag: String, inlineValue: String?) {
    if token.hasPrefix("--"), let eq = token.firstIndex(of: "=") {
        return (String(token[..<eq]), String(token[token.index(after: eq)...]))
    }
    return (token, nil)
}

private func requireOptionValue(_ args: [String], index: inout Int, flag: String, inlineValue: String?) throws -> String {
    if let inlineValue {
        return inlineValue
    }
    guard index + 1 < args.count else {
        throw CLIError(message: "Option '\(flag)' requires a value.")
    }
    index += 1
    return args[index]
}

private func parseTimeoutSeconds(_ raw: String) throws -> Double {
    guard let value = Double(raw), value.isFinite, value > 0 else {
        throw CLIError(message: "Invalid --timeout value '\(raw)'. Expected a positive finite number of seconds (1..1800).")
    }
    return min(max(value, 1), 1800)
}

private func parseIntOption(_ raw: String, flag: String, min minVal: Int) throws -> Int {
    guard let value = Int(raw), value >= minVal else {
        throw CLIError(message: "Invalid \(flag) value '\(raw)'. Expected an integer >= \(minVal).")
    }
    return value
}

private func readPromptInput(inlineParts: [String], explicitPrompt: String?, useStdin: Bool, filePath: String?) throws -> String {
    if let explicit = nonEmpty(explicitPrompt) {
        return explicit
    }
    if let filePath = nonEmpty(filePath) {
        if filePath == "-" {
            let data = FileHandle.standardInput.readDataToEndOfFile()
            return String(data: data, encoding: .utf8)?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        }
        let expanded = (filePath as NSString).expandingTildeInPath
        return try String(contentsOfFile: expanded, encoding: .utf8).trimmingCharacters(in: .whitespacesAndNewlines)
    }
    if useStdin {
        let data = FileHandle.standardInput.readDataToEndOfFile()
        return String(data: data, encoding: .utf8)?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
    }
    return inlineParts.joined(separator: " ").trimmingCharacters(in: .whitespacesAndNewlines)
}

private let strictPathSegmentAllowed: CharacterSet = {
    var set = CharacterSet.urlPathAllowed
    set.remove(charactersIn: "/?&#%")
    return set
}()

private func urlPathSegment(_ s: String) -> String {
    s.addingPercentEncoding(withAllowedCharacters: strictPathSegmentAllowed) ?? s
}

// MARK: - Usage Help

private func printTopHelp() {
    print("""
    DiffCode CLI (`dif`) — open files/repos and control local DiffCode sessions

    Editor usage:
      dif [path[:line[:column]] ...]       Open repository or file in DiffCode (default: current directory)
      dif open <path[:line[:column]]>      Explicitly open file or directory
      -g, --goto <path[:line[:column]]>    Open file at optional 1-based line and column
      --line <n> / --column <c>            1-based line/column for target file

    Desktop & Agent Control commands (add --json to any command for JSON output):
      dif status                           Show DiffCode app status and current caller session
      dif capabilities [--provider <p>] [--query <q>]
                                           Show available providers, models, and child-session rules
      dif providers                        List configured providers and status
      dif models [--provider <p>] [--query <q>]
                                           List available models across all providers
      dif projects                         List DiffCode projects/workspaces
      dif project show <id|current>        Show project details and sessions

      dif sessions [options]               List DiffCode sessions (alias: `dif threads`)
      dif session list [options]           Filter by --project, --status active|settled|running|all,
                                           --mine, --spawned-by <id>, --query <q>, --limit <n>, --all
      dif session show <id|current>        Show session metadata, turns summary, and child sessions
      dif session messages <id|current> [--limit N] [--offset N] [--full] [--tools] [--thinking]
                                           Read conversation messages and assistant outputs
      dif session output <id|current> [--turn N]
                                           Read the latest (or Nth) turn output and changed files
      dif session diff <id|current> [--from N] [--to N]
                                           Show session git/turn diff
      dif session search <query> [--project <id|current>] [--limit N]
                                           Search sessions by title, ID, repo, or model
      dif session children [<id|current>]  List child sessions created by a session
      dif session send <id|current> <prompt> [--mode queue|steer|restart] [--provider <p>] [--model <m>] [--wait] [--timeout 300]
                                           Send a prompt to a session (supports --stdin / --file <path>)
      dif session spawn [options] [prompt] Create a DiffCode child session (alias: `create`)
                                           Options: --title, --project, --cwd, --provider, --instance,
                                           --model, --effort, --runtime-mode, --plan, --wait, --timeout,
                                           --stdin, --file
      dif session wait <id> [<id>...] [--timeout 300]
                                           Wait until session(s) finish and print latest outputs (exits 124 on timeout)
      dif session cancel <id> [--delete]   Cancel/stop a child session (aliases: `stop`, `interrupt`)
      dif session delete <id>              Delete a child session
      dif session rename <id|current> <title>
                                           Rename a session
      dif session runtime-mode <id|current> <mode>
                                           Set runtime mode (disabled|readOnly|approvalRequired|autoAcceptEdits|fullAccess)
      dif session focus <id|current>       Open/focus a session in DiffCode (local user CLI only; aliases: `switch`, `open`)

      dif vcs status [--project <id|current>] [--cwd <dir>]
      dif vcs refs [--project <id|current>] [--cwd <dir>]

      dif schedules [options]              List scheduled tasks (aliases: `dif schedule list`, `dif cron`)
                                           Options: --enabled, --disabled, --kind interval|fixedTime|once|cron,
                                           --project <ref>, --heartbeat, --query <q>
      dif schedule show <id|name>          Show scheduled task details
      dif schedule create [options] [prompt]
                                           Create a scheduled task (aliases: `add`, `new`)
                                           Options: --name/--title, --kind, --every/--interval <30m|1h|60s|mins>,
                                           --time <HH:mm>, --weekdays <mon,fri|0-6>, --at <ISO|YYYY-MM-DD HH:mm>,
                                           --cron "<expr>", --tz/--timezone <IANA>, --project <ref>, --cwd <dir>,
                                           --no-project, --thread-mode new|continue|fresh, --thread <id|current>,
                                           --provider <p>, --instance <id>, --model <m>, --effort <e>,
                                           --runtime-mode <mode>, --heartbeat, --timeout <sec>, --disabled,
                                           --prompt, --stdin, --file <path>
      dif schedule update <id|name> [options] [prompt]
                                           Update an existing scheduled task (aliases: `edit`, `set`)
                                           Same options as create plus --enabled/--disabled, --no-heartbeat,
                                           --clear-model, --clear-thread, --clear-timezone
      dif schedule enable <id|name>        Enable a scheduled task (alias: `resume`)
      dif schedule disable <id|name>       Pause/disable a scheduled task (alias: `pause`)
      dif schedule toggle <id|name>        Toggle a scheduled task between enabled and disabled
      dif schedule delete <id|name>        Delete a scheduled task (alias: `rm`)
      dif schedule run <id|name> [--timeout <sec>]
                                           Run a scheduled task immediately (aliases: `run-now`, `trigger`)

    Child-session security rules (enforced by DiffCode):
      - Only the parent session that created a child session can cancel/stop/delete, steer/restart, or override model on it.
      - Recursive child-session creation is forbidden.
      - A child session's runtimeMode can never exceed its parent session's runtimeMode.

    Environment:
      DIF_THREAD_ID       Current DiffCode session ID (auto-injected in DiffCode agent sessions)
      DIF_CONTROL_URL     Local control server URL (auto-injected or read from cli-control.json)
      DIF_CONTROL_TOKEN   Auth token (auto-injected or read from cli-control.json)
    """)
}

// MARK: - Formatting Printers

private func formatSessionLine(_ s: [String: Any]) -> String {
    let id = strVal(s, "id")
    let title = strVal(s, "title", default: "(untitled)")
    let provider = strVal(s, "provider")
    let model = strVal(s, "modelID")
    let mode = strVal(s, "runtimeMode")
    let running = boolVal(s, "isRunning") ? "RUNNING" : (boolVal(s, "isSettled") ? "settled" : "idle")
    let turns = intVal(s, "turnCount")
    let modelStr = model.isEmpty ? provider : "\(provider)/\(model)"
    let childTag = nonEmpty(s["spawnedByThreadID"] as? String) != nil ? " [child]" : ""
    return "\(id)  [\(running)]  \(title)\(childTag)  (\(modelStr), \(mode), \(turns) turns)"
}

private func printStatus(_ raw: Any) {
    guard let dict = raw as? [String: Any] else { printJSON(raw); return }
    print("DiffCode \(strVal(dict, "version")) running (pid=\(intVal(dict, "pid")), port=\(intVal(dict, "port")))")
    print("Projects: \(intVal(dict, "projectCount")) | Sessions: \(intVal(dict, "sessionCount")) (\(intVal(dict, "runningSessionCount")) running)")
    if dict["scheduleCount"] != nil {
        print("Schedules: \(intVal(dict, "scheduleCount")) (\(intVal(dict, "enabledScheduleCount")) enabled)")
    }
    if let caller = dict["caller"] as? [String: Any], boolVal(caller, "isAgentCaller") {
        print("Caller session: \(strVal(caller, "threadID")) — \(strVal(caller, "title"))")
        print("  runtimeMode: \(strVal(caller, "runtimeMode")) | isChild: \(boolVal(caller, "isChildSession")) | canSpawnChild: \(boolVal(caller, "canSpawnChild"))")
    } else {
        print("Caller: local user CLI (admin)")
    }
}

private func printCapabilities(_ raw: Any) {
    guard let dict = raw as? [String: Any] else { printJSON(raw); return }
    if let rules = dict["rules"] as? [String: Any] {
        print("Rules: canSpawnChild=\(boolVal(rules, "canSpawnChild")), maxChildRuntimeMode=\(strVal(rules, "maxChildRuntimeMode")), recursiveSpawnAllowed=false, cancelRestrictedToCreator=true")
    }
    if let providers = dict["providers"] as? [[String: Any]] {
        print("\nProviders (\(providers.count)):")
        for p in providers {
            let status = boolVal(p, "isInstalled") ? (boolVal(p, "isAuthenticated") ? "ready" : "installed") : "not-installed"
            print("- \(strVal(p, "provider")) (\(strVal(p, "displayName")), instance=\(strVal(p, "instanceID")), \(status), models=\(intVal(p, "totalModelCount")))")
            if let models = p["models"] as? [[String: Any]], !models.isEmpty {
                for m in models.prefix(12) {
                    let def = boolVal(m, "isDefault") ? " *" : ""
                    print("    \(strVal(m, "id"))\(def)  (\(strVal(m, "name")))")
                }
                if models.count > 12 {
                    print("    ... (\(models.count - 12) more; use `dif models --provider \(strVal(p, "provider"))`)")
                }
            }
        }
    }
}

private func printProviders(_ raw: Any) {
    guard let dict = raw as? [String: Any], let items = dict["providers"] as? [[String: Any]] else {
        printJSON(raw); return
    }
    if items.isEmpty { print("No providers configured."); return }
    for p in items {
        let installed = boolVal(p, "isInstalled") ? "installed" : "missing"
        let auth = boolVal(p, "isAuthenticated") ? "auth:ok" : "auth:no"
        let ver = nonEmpty(p["version"] as? String).map { " v\($0)" } ?? ""
        print("\(strVal(p, "provider"))\t\(strVal(p, "instanceID"))\t\(installed)\t\(auth)\(ver)\t\(strVal(p, "displayName"))")
    }
}

private func printModels(_ raw: Any) {
    guard let dict = raw as? [String: Any], let items = dict["models"] as? [[String: Any]] else {
        printJSON(raw); return
    }
    if items.isEmpty { print("No matching models found."); return }
    for m in items {
        let def = boolVal(m, "isDefault") ? " [default]" : ""
        let efforts = (m["reasoningEfforts"] as? [String]).flatMap { $0.isEmpty ? nil : " efforts:\($0.joined(separator: ","))" } ?? ""
        print("\(strVal(m, "provider")):\(strVal(m, "id"))\(def)  —  \(strVal(m, "name"))\(efforts)")
    }
}

private func printProjects(_ raw: Any) {
    guard let dict = raw as? [String: Any], let items = dict["projects"] as? [[String: Any]] else {
        printJSON(raw); return
    }
    if items.isEmpty { print("No projects registered in DiffCode."); return }
    for p in items {
        let mark = boolVal(p, "isCurrent") ? "* " : "  "
        print("\(mark)\(strVal(p, "id"))  \(strVal(p, "title"))  [\(intVal(p, "activeSessionCount")) active / \(intVal(p, "sessionCount")) total, \(intVal(p, "runningSessionCount")) running]  \(strVal(p, "workspaceRoot"))")
    }
}

private func printSessionsList(_ raw: Any) {
    guard let dict = raw as? [String: Any], let items = dict["sessions"] as? [[String: Any]] else {
        printJSON(raw); return
    }
    if items.isEmpty { print("No matching sessions."); return }
    for s in items {
        print(formatSessionLine(s))
    }
    let total = intVal(dict, "total")
    if total > items.count {
        print("... showing \(items.count) of \(total) sessions (pass --limit or --all for more)")
    }
}

private func printSessionShow(_ raw: Any) {
    guard let s = raw as? [String: Any] else { printJSON(raw); return }
    print("Session: \(strVal(s, "title"))")
    print("ID:      \(strVal(s, "id"))")
    print("State:   running=\(boolVal(s, "isRunning")) settled=\(boolVal(s, "isSettled")) archived=\(boolVal(s, "isArchived")) turns=\(intVal(s, "turnCount")) queued=\(intVal(s, "queuedMessageCount"))")
    print("Model:   \(strVal(s, "provider")) / \(strVal(s, "modelID", default: "(default)")) | runtimeMode=\(strVal(s, "runtimeMode")) | interaction=\(strVal(s, "interactionMode"))")
    if let root = nonEmpty(s["repoRootPath"] as? String) { print("Repo:    \(root)") }
    if let wt = nonEmpty(s["worktreePath"] as? String), wt != (s["repoRootPath"] as? String) { print("Worktree:\(wt)") }
    if let spawnedBy = nonEmpty(s["spawnedByThreadID"] as? String) { print("Parent:  \(spawnedBy) (spawned child session)") }
    print("Cancel:  canCancel=\(boolVal(s, "canCancel"))")
    if let children = s["children"] as? [[String: Any]], !children.isEmpty {
        print("\nChild Sessions (\(children.count)):")
        for c in children { print("  - \(formatSessionLine(c))") }
    }
    if let turns = s["turns"] as? [[String: Any]], !turns.isEmpty {
        print("\nRecent Turns (\(turns.count) total):")
        for t in turns.suffix(10) {
            print("  #\(intVal(t, "turnNumber")) [\(strVal(t, "status"))] User: \(strVal(t, "userPreview").replacingOccurrences(of: "\n", with: " "))")
            let asst = strVal(t, "assistantPreview").replacingOccurrences(of: "\n", with: " ")
            if !asst.isEmpty {
                print("      Assistant: \(asst)")
            }
        }
    }
}

private func printSessionMessages(_ raw: Any) {
    guard let dict = raw as? [String: Any], let turns = dict["turns"] as? [[String: Any]] else {
        printJSON(raw); return
    }
    print("Session \(strVal(dict, "sessionID")) — \(strVal(dict, "title")) (\(turns.count)/\(intVal(dict, "totalTurns")) turns, running=\(boolVal(dict, "isRunning")))")
    if turns.isEmpty { print("(no turns yet)"); return }
    for t in turns {
        print("\n=== Turn #\(intVal(t, "turnNumber")) [\(strVal(t, "status"))] ===")
        print("USER:\n\(strVal(t, "user"))")
        if let thinking = nonEmpty(t["thinking"] as? String) {
            print("\nTHINKING:\n\(thinking)")
        }
        if let tools = t["tools"] as? [[String: Any]], !tools.isEmpty {
            print("\nTOOLS (\(tools.count)):")
            for tc in tools {
                if let text = nonEmpty(tc["text"] as? String) {
                    print("  [\(strVal(tc, "kind"))] \(text)")
                } else {
                    print("  - \(strVal(tc, "title")) [\(strVal(tc, "status"))]")
                }
            }
        }
        let assistant = strVal(t, "assistant")
        if !assistant.isEmpty {
            print("\nASSISTANT:\n\(assistant)")
        }
    }
}

private func printSessionOutput(_ raw: Any) {
    guard let dict = raw as? [String: Any] else { printJSON(raw); return }
    print("Session \(strVal(dict, "sessionID")) [turn #\(intVal(dict, "turnNumber")), status=\(strVal(dict, "status", default: boolVal(dict, "isRunning") ? "running" : "idle")), running=\(boolVal(dict, "isRunning"))]")
    if let errors = dict["errors"] as? [String], !errors.isEmpty {
        print("Errors: \(errors.joined(separator: " | "))")
    }
    if let files = dict["changedFiles"] as? [[String: Any]], !files.isEmpty {
        let summary = files.map { "\(strVal($0, "path")) (+\(intVal($0, "addedLines"))/-\(intVal($0, "removedLines")))" }
        print("Changed files: \(summary.joined(separator: ", "))")
    }
    let out = strVal(dict, "output")
    if !out.isEmpty {
        print("\n\(out)")
    } else {
        print("(no assistant output yet)")
    }
}

private func printVCSStatus(_ raw: Any) {
    guard let dict = raw as? [String: Any] else { printJSON(raw); return }
    let branchName = nonEmpty(dict["refName"] as? String) ?? nonEmpty(dict["branch"] as? String)
    if let branchName {
        print("Branch: \(branchName)")
    } else if dict["isRepo"] as? Bool == false {
        print("Repo:   (not a Git repository)")
    }
    if let hasChanges = dict["hasWorkingTreeChanges"] as? Bool {
        print("Dirty:  \(hasChanges)")
    } else if let clean = dict["clean"] as? Bool {
        print("Clean:  \(clean)")
    }
    if let ahead = dict["aheadCount"] as? Int, let behind = dict["behindCount"] as? Int {
        print("Sync:   ahead=\(ahead) behind=\(behind)")
    }
    if let workingTree = dict["workingTree"] as? [String: Any],
       let files = workingTree["files"] as? [[String: Any]] {
        print("Changed files (\(files.count)):")
        for f in files.prefix(50) {
            print("  \(strVal(f, "path")) (+\(intVal(f, "insertions"))/-\(intVal(f, "deletions")))")
        }
    } else if branchName == nil && dict["clean"] == nil && dict["hasWorkingTreeChanges"] == nil && dict["isRepo"] == nil {
        printJSON(raw)
    }
}

private func printVCSRefs(_ raw: Any) {
    guard let dict = raw as? [String: Any] else { printJSON(raw); return }
    if let branches = dict["branches"] as? [[String: Any]] {
        if branches.isEmpty { print("(no branches)"); return }
        for b in branches {
            let mark = boolVal(b, "current") ? "* " : "  "
            print("\(mark)\(strVal(b, "name"))")
        }
    } else if let refs = dict["refs"] as? [[String: Any]] {
        if refs.isEmpty { print("(no refs)"); return }
        for r in refs {
            print("  \(strVal(r, "name", default: strVal(r, "ref")))")
        }
    } else {
        printJSON(raw)
    }
}

// MARK: - Command Dispatch

private func runCLI(arguments: [String]) async throws {
    var args = arguments
    var outputJSON = false
    var urlOverride: String? = nil
    var tokenOverride: String? = nil
    var asThread: String? = nil

    // Extract global flags that can appear anywhere before `--`.
    var cleaned: [String] = []
    var afterDoubleDash = false
    var i = 0
    while i < args.count {
        let tok = args[i]
        if afterDoubleDash {
            cleaned.append(tok)
            i += 1
            continue
        }
        if tok == "--" {
            afterDoubleDash = true
            cleaned.append(tok)
            i += 1
            continue
        }
        let (flag, inlineVal) = splitOption(tok)
        switch flag {
        case "--json":
            outputJSON = true
        case "--url":
            urlOverride = try requireOptionValue(args, index: &i, flag: "--url", inlineValue: inlineVal)
        case "--token":
            tokenOverride = try requireOptionValue(args, index: &i, flag: "--token", inlineValue: inlineVal)
        case "--as-thread":
            asThread = try requireOptionValue(args, index: &i, flag: "--as-thread", inlineValue: inlineVal)
        default:
            cleaned.append(tok)
        }
        i += 1
    }
    args = cleaned

    guard let cmd = args.first?.lowercased() else {
        printTopHelp()
        return
    }
    if cmd == "help" || cmd == "-h" || cmd == "--help" {
        printTopHelp()
        return
    }

    let rest = Array(args.dropFirst())
    // Short-circuit `-h`/`--help` anywhere before `--` so help works even when DiffCode is not running.
    var sawDoubleDash = false
    for tok in rest {
        if tok == "--" { sawDoubleDash = true; break }
        if !sawDoubleDash && (tok == "-h" || tok == "--help") {
            printTopHelp()
            return
        }
    }

    let conn = try resolveConnection(urlOverride: urlOverride, tokenOverride: tokenOverride, asThread: asThread)

    switch cmd {
    case "status":
        if let extra = rest.first(where: { $0.hasPrefix("-") }) {
            throw CLIError(message: "Unknown option '\(extra)' for `dif status`.")
        }
        let res = try await sendRequest(connection: conn, method: "GET", percentEncodedPath: "/api/cli/status")
        outputJSON ? printJSON(res) : printStatus(res)

    case "capabilities", "caps":
        var provider: String?
        var query: String?
        var idx = 0
        while idx < rest.count {
            let (flag, inlineVal) = splitOption(rest[idx])
            switch flag {
            case "--provider", "-p":
                provider = try requireOptionValue(rest, index: &idx, flag: flag, inlineValue: inlineVal)
            case "--query", "-q":
                query = try requireOptionValue(rest, index: &idx, flag: flag, inlineValue: inlineVal)
            case "-h", "--help":
                printTopHelp(); return
            default:
                if rest[idx].hasPrefix("-") {
                    throw CLIError(message: "Unknown option '\(rest[idx])' for `dif capabilities`.")
                }
                if query == nil { query = rest[idx] }
            }
            idx += 1
        }
        var q: [(String, String)] = []
        if let provider { q.append(("provider", provider)) }
        if let query { q.append(("query", query)) }
        let res = try await sendRequest(connection: conn, method: "GET", percentEncodedPath: "/api/cli/capabilities", query: q)
        outputJSON ? printJSON(res) : printCapabilities(res)

    case "providers":
        if let extra = rest.first(where: { $0.hasPrefix("-") }) {
            throw CLIError(message: "Unknown option '\(extra)' for `dif providers`.")
        }
        let res = try await sendRequest(connection: conn, method: "GET", percentEncodedPath: "/api/cli/providers")
        outputJSON ? printJSON(res) : printProviders(res)

    case "models":
        var provider: String?
        var instance: String?
        var query: String?
        var idx = 0
        while idx < rest.count {
            let (flag, inlineVal) = splitOption(rest[idx])
            switch flag {
            case "--provider", "-p":
                provider = try requireOptionValue(rest, index: &idx, flag: flag, inlineValue: inlineVal)
            case "--instance":
                instance = try requireOptionValue(rest, index: &idx, flag: flag, inlineValue: inlineVal)
            case "--query", "-q":
                query = try requireOptionValue(rest, index: &idx, flag: flag, inlineValue: inlineVal)
            case "-h", "--help":
                printTopHelp(); return
            default:
                if rest[idx].hasPrefix("-") {
                    throw CLIError(message: "Unknown option '\(rest[idx])' for `dif models`.")
                }
                if query == nil { query = rest[idx] }
            }
            idx += 1
        }
        var q: [(String, String)] = []
        if let provider { q.append(("provider", provider)) }
        if let instance { q.append(("instance", instance)) }
        if let query { q.append(("query", query)) }
        let res = try await sendRequest(connection: conn, method: "GET", percentEncodedPath: "/api/cli/models", query: q)
        outputJSON ? printJSON(res) : printModels(res)

    case "projects":
        if let extra = rest.first(where: { $0.hasPrefix("-") }) {
            throw CLIError(message: "Unknown option '\(extra)' for `dif projects`.")
        }
        let res = try await sendRequest(connection: conn, method: "GET", percentEncodedPath: "/api/cli/projects")
        outputJSON ? printJSON(res) : printProjects(res)

    case "project":
        let sub = rest.first?.lowercased() ?? "list"
        if sub == "-h" || sub == "--help" || sub == "help" {
            printTopHelp(); return
        }
        let subRest = Array(rest.dropFirst())
        switch sub {
        case "list", "ls":
            if let extra = subRest.first(where: { $0.hasPrefix("-") }) {
                throw CLIError(message: "Unknown option '\(extra)' for `dif project list`.")
            }
            let res = try await sendRequest(connection: conn, method: "GET", percentEncodedPath: "/api/cli/projects")
            outputJSON ? printJSON(res) : printProjects(res)
        case "current":
            if let extra = subRest.first(where: { $0.hasPrefix("-") }) {
                throw CLIError(message: "Unknown option '\(extra)' for `dif project current`.")
            }
            let res = try await sendRequest(connection: conn, method: "GET", percentEncodedPath: "/api/cli/projects/current")
            if outputJSON { printJSON(res) }
            else if let d = res as? [String: Any] {
                print("Project: \(strVal(d, "title")) (\(strVal(d, "id")))\nPath:    \(strVal(d, "workspaceRoot"))\nSessions:\(intVal(d, "sessionCount"))")
            } else {
                printJSON(res)
            }
        case "show":
            var ref: String?
            var literal = false
            for tok in subRest {
                if !literal && tok == "--" { literal = true; continue }
                if !literal && tok.hasPrefix("-") {
                    throw CLIError(message: "Unknown option '\(tok)' for `dif project show`.")
                }
                if ref == nil { ref = tok }
            }
            guard let targetRef = ref else { throw CLIError(message: "Usage: dif project show <id|path|current>") }
            let res = try await sendRequest(
                connection: conn,
                method: "GET",
                percentEncodedPath: "/api/cli/projects/show",
                query: [("ref", targetRef)]
            )
            if outputJSON { printJSON(res) }
            else if let d = res as? [String: Any] {
                print("Project: \(strVal(d, "title")) (\(strVal(d, "id")))\nPath:    \(strVal(d, "workspaceRoot"))\nSessions:\(intVal(d, "sessionCount"))")
                if let sessions = d["sessions"] as? [[String: Any]], !sessions.isEmpty {
                    for s in sessions { print("  - \(formatSessionLine(s))") }
                }
            } else {
                printJSON(res)
            }
        default:
            throw CLIError(message: "Unknown `dif project` subcommand '\(sub)'. Try: list, show, current.")
        }

    case "sessions", "threads":
        try await handleSessionsListCommand(conn: conn, args: rest, outputJSON: outputJSON)

    case "session", "thread":
        try await handleSessionCommand(conn: conn, args: rest, outputJSON: outputJSON)

    case "schedules", "cron":
        try await handleSchedulesListCommand(conn: conn, args: rest, outputJSON: outputJSON)

    case "schedule":
        try await handleScheduleCommand(conn: conn, args: rest, outputJSON: outputJSON)

    case "vcs":
        let sub = rest.first?.lowercased() ?? "status"
        if sub == "-h" || sub == "--help" || sub == "help" {
            printTopHelp(); return
        }
        var project: String?
        var cwd: String?
        var idx = 1
        while idx < rest.count {
            let (flag, inlineVal) = splitOption(rest[idx])
            switch flag {
            case "--project":
                project = try requireOptionValue(rest, index: &idx, flag: flag, inlineValue: inlineVal)
            case "--cwd":
                cwd = try requireOptionValue(rest, index: &idx, flag: flag, inlineValue: inlineVal)
            case "-h", "--help":
                printTopHelp(); return
            default:
                throw CLIError(message: "Unknown option '\(rest[idx])' for `dif vcs \(sub)`.")
            }
            idx += 1
        }
        var q: [(String, String)] = []
        if let project { q.append(("project", project)) }
        if let cwd { q.append(("cwd", cwd)) }
        switch sub {
        case "status":
            let res = try await sendRequest(connection: conn, method: "GET", percentEncodedPath: "/api/cli/vcs/status", query: q)
            outputJSON ? printJSON(res) : printVCSStatus(res)
        case "refs", "branches":
            let res = try await sendRequest(connection: conn, method: "GET", percentEncodedPath: "/api/cli/vcs/refs", query: q)
            outputJSON ? printJSON(res) : printVCSRefs(res)
        default:
            throw CLIError(message: "Unknown `dif vcs` subcommand '\(sub)'. Try: status, refs.")
        }

    default:
        throw CLIError(message: "Unknown command '\(cmd)'. Run `dif --help` for usage.")
    }
}

private func handleSessionsListCommand(conn: CLIConnection, args: [String], outputJSON: Bool) async throws {
    var q: [(String, String)] = []
    var idx = 0
    while idx < args.count {
        let (flag, inlineVal) = splitOption(args[idx])
        switch flag {
        case "-h", "--help":
            printTopHelp(); return
        case "--project":
            q.append(("project", try requireOptionValue(args, index: &idx, flag: flag, inlineValue: inlineVal)))
        case "--status":
            q.append(("status", try requireOptionValue(args, index: &idx, flag: flag, inlineValue: inlineVal)))
        case "--query", "-q":
            q.append(("query", try requireOptionValue(args, index: &idx, flag: flag, inlineValue: inlineVal)))
        case "--limit", "-n":
            let raw = try requireOptionValue(args, index: &idx, flag: flag, inlineValue: inlineVal)
            let n = try parseIntOption(raw, flag: flag, min: 1)
            q.append(("limit", "\(n)"))
        case "--all":
            q.append(("limit", "500"))
            q.append(("includeArchived", "1"))
        case "--archived", "--include-archived":
            q.append(("includeArchived", "1"))
        case "--mine", "--children":
            q.append(("mine", "1"))
        case "--spawned-by":
            let raw = try requireOptionValue(args, index: &idx, flag: flag, inlineValue: inlineVal)
            q.append(("spawnedBy", normalizeSessionRef(raw)))
        default:
            if args[idx].hasPrefix("-") {
                throw CLIError(message: "Unknown option '\(args[idx])' for `dif sessions`.")
            }
            if let num = Int(args[idx]), num >= 1 {
                q.append(("limit", "\(num)"))
            } else {
                throw CLIError(message: "Unexpected argument '\(args[idx])' for `dif sessions`.")
            }
        }
        idx += 1
    }
    let res = try await sendRequest(connection: conn, method: "GET", percentEncodedPath: "/api/cli/sessions", query: q)
    outputJSON ? printJSON(res) : printSessionsList(res)
}

private func handleSessionCommand(conn: CLIConnection, args: [String], outputJSON: Bool) async throws {
    guard let sub = args.first?.lowercased() else {
        printTopHelp(); return
    }
    if sub == "-h" || sub == "--help" || sub == "help" {
        printTopHelp(); return
    }
    let rest = Array(args.dropFirst())

    switch sub {
    case "list", "ls":
        try await handleSessionsListCommand(conn: conn, args: rest, outputJSON: outputJSON)

    case "show", "get", "info":
        var ref = "current"
        for tok in rest {
            if tok == "-h" || tok == "--help" { printTopHelp(); return }
            if tok.hasPrefix("-") { throw CLIError(message: "Unknown option '\(tok)' for `dif session show`.") }
            ref = normalizeSessionRef(tok)
        }
        let res = try await sendRequest(connection: conn, method: "GET", percentEncodedPath: "/api/cli/sessions/\(urlPathSegment(ref))")
        outputJSON ? printJSON(res) : printSessionShow(res)

    case "messages", "history", "log":
        var ref = "current"
        var q: [(String, String)] = []
        var positional: [String] = []
        var idx = 0
        while idx < rest.count {
            let (flag, inlineVal) = splitOption(rest[idx])
            switch flag {
            case "-h", "--help":
                printTopHelp(); return
            case "--limit", "-n":
                let raw = try requireOptionValue(rest, index: &idx, flag: flag, inlineValue: inlineVal)
                let n = try parseIntOption(raw, flag: flag, min: 1)
                q.append(("limit", "\(n)"))
            case "--offset":
                let raw = try requireOptionValue(rest, index: &idx, flag: flag, inlineValue: inlineVal)
                let n = try parseIntOption(raw, flag: flag, min: 0)
                q.append(("offset", "\(n)"))
            case "--full":
                q.append(("full", "1"))
            case "--tools":
                q.append(("includeTools", "1"))
            case "--thinking":
                q.append(("includeThinking", "1"))
            default:
                if rest[idx].hasPrefix("-") {
                    throw CLIError(message: "Unknown option '\(rest[idx])' for `dif session messages`.")
                }
                positional.append(rest[idx])
            }
            idx += 1
        }
        if let first = positional.first { ref = normalizeSessionRef(first) }
        if positional.count >= 2, let n = Int(positional[1]), n >= 1 { q.append(("limit", "\(n)")) }
        let res = try await sendRequest(connection: conn, method: "GET", percentEncodedPath: "/api/cli/sessions/\(urlPathSegment(ref))/messages", query: q)
        outputJSON ? printJSON(res) : printSessionMessages(res)

    case "output", "last":
        var ref = "current"
        var q: [(String, String)] = []
        var idx = 0
        while idx < rest.count {
            let (flag, inlineVal) = splitOption(rest[idx])
            switch flag {
            case "-h", "--help":
                printTopHelp(); return
            case "--turn":
                let raw = try requireOptionValue(rest, index: &idx, flag: flag, inlineValue: inlineVal)
                let n = try parseIntOption(raw, flag: flag, min: 1)
                q.append(("turn", "\(n)"))
            default:
                if rest[idx].hasPrefix("-") {
                    throw CLIError(message: "Unknown option '\(rest[idx])' for `dif session output`.")
                }
                ref = normalizeSessionRef(rest[idx])
            }
            idx += 1
        }
        let res = try await sendRequest(connection: conn, method: "GET", percentEncodedPath: "/api/cli/sessions/\(urlPathSegment(ref))/output", query: q)
        outputJSON ? printJSON(res) : printSessionOutput(res)

    case "diff":
        var ref = "current"
        var q: [(String, String)] = []
        var idx = 0
        while idx < rest.count {
            let (flag, inlineVal) = splitOption(rest[idx])
            switch flag {
            case "-h", "--help":
                printTopHelp(); return
            case "--from":
                let raw = try requireOptionValue(rest, index: &idx, flag: flag, inlineValue: inlineVal)
                let n = try parseIntOption(raw, flag: flag, min: 0)
                q.append(("fromTurn", "\(n)"))
            case "--to":
                let raw = try requireOptionValue(rest, index: &idx, flag: flag, inlineValue: inlineVal)
                let n = try parseIntOption(raw, flag: flag, min: 0)
                q.append(("toTurn", "\(n)"))
            default:
                if rest[idx].hasPrefix("-") {
                    throw CLIError(message: "Unknown option '\(rest[idx])' for `dif session diff`.")
                }
                ref = normalizeSessionRef(rest[idx])
            }
            idx += 1
        }
        let res = try await sendRequest(connection: conn, method: "GET", percentEncodedPath: "/api/cli/sessions/\(urlPathSegment(ref))/diff", query: q)
        if outputJSON {
            printJSON(res)
        } else if let d = res as? [String: Any] {
            let diff = strVal(d, "diff")
            print(diff.isEmpty ? "(no diff)" : diff)
        } else {
            printJSON(res)
        }

    case "search":
        var queryParts: [String] = []
        var q: [(String, String)] = []
        var idx = 0
        while idx < rest.count {
            let (flag, inlineVal) = splitOption(rest[idx])
            switch flag {
            case "-h", "--help":
                printTopHelp(); return
            case "--project":
                q.append(("project", try requireOptionValue(rest, index: &idx, flag: flag, inlineValue: inlineVal)))
            case "--limit", "-n":
                let raw = try requireOptionValue(rest, index: &idx, flag: flag, inlineValue: inlineVal)
                let n = try parseIntOption(raw, flag: flag, min: 1)
                q.append(("limit", "\(n)"))
            default:
                if rest[idx].hasPrefix("-") {
                    throw CLIError(message: "Unknown option '\(rest[idx])' for `dif session search`.")
                }
                queryParts.append(rest[idx])
            }
            idx += 1
        }
        let queryText = queryParts.joined(separator: " ").trimmingCharacters(in: .whitespacesAndNewlines)
        guard !queryText.isEmpty else { throw CLIError(message: "Usage: dif session search <query>") }
        q.append(("query", queryText))
        let res = try await sendRequest(connection: conn, method: "GET", percentEncodedPath: "/api/cli/sessions", query: q)
        outputJSON ? printJSON(res) : printSessionsList(res)

    case "children":
        var ref = "current"
        for tok in rest {
            if tok == "-h" || tok == "--help" { printTopHelp(); return }
            if tok.hasPrefix("-") { throw CLIError(message: "Unknown option '\(tok)' for `dif session children`.") }
            ref = normalizeSessionRef(tok)
        }
        let res = try await sendRequest(connection: conn, method: "GET", percentEncodedPath: "/api/cli/sessions/\(urlPathSegment(ref))/children")
        if outputJSON {
            printJSON(res)
        } else if let d = res as? [String: Any], let children = d["children"] as? [[String: Any]] {
            if children.isEmpty {
                print("No child sessions for \(strVal(d, "parentSessionID")).")
            } else {
                for c in children { print(formatSessionLine(c)) }
            }
        } else {
            printJSON(res)
        }

    case "send":
        guard !rest.isEmpty else { throw CLIError(message: "Usage: dif session send <id|current> <prompt> [options]") }
        var ref: String?
        var explicitPrompt: String?
        var useStdin = false
        var filePath: String?
        var mode = "queue"
        var provider: String?
        var model: String?
        var effort: String?
        var shouldWait = false
        var timeoutSec: Double = 300
        var inlinePrompt: [String] = []
        var literal = false
        var idx = 0
        while idx < rest.count {
            let tok = rest[idx]
            if literal {
                inlinePrompt.append(tok)
                idx += 1
                continue
            }
            let (flag, inlineVal) = splitOption(tok)
            switch flag {
            case "-h", "--help":
                printTopHelp(); return
            case "--":
                literal = true
            case "--prompt":
                explicitPrompt = try requireOptionValue(rest, index: &idx, flag: flag, inlineValue: inlineVal)
            case "--stdin":
                useStdin = true
            case "--file", "-f":
                filePath = try requireOptionValue(rest, index: &idx, flag: flag, inlineValue: inlineVal)
            case "--mode":
                mode = try requireOptionValue(rest, index: &idx, flag: flag, inlineValue: inlineVal)
            case "--provider", "-p":
                provider = try requireOptionValue(rest, index: &idx, flag: flag, inlineValue: inlineVal)
            case "--model", "-m":
                model = try requireOptionValue(rest, index: &idx, flag: flag, inlineValue: inlineVal)
            case "--effort":
                effort = try requireOptionValue(rest, index: &idx, flag: flag, inlineValue: inlineVal)
            case "--wait", "-w":
                shouldWait = true
            case "--timeout":
                let raw = try requireOptionValue(rest, index: &idx, flag: flag, inlineValue: inlineVal)
                timeoutSec = try parseTimeoutSeconds(raw)
            default:
                if tok.hasPrefix("-") {
                    throw CLIError(message: "Unknown option '\(tok)' for `dif session send`. Use `--` before prompt text starting with '-'.")
                }
                if ref == nil {
                    ref = normalizeSessionRef(tok)
                } else {
                    inlinePrompt.append(tok)
                }
            }
            idx += 1
        }
        guard let targetRef = ref else { throw CLIError(message: "Session ID is required.") }
        let prompt = try readPromptInput(inlineParts: inlinePrompt, explicitPrompt: explicitPrompt, useStdin: useStdin, filePath: filePath)
        guard !prompt.isEmpty else { throw CLIError(message: "Prompt cannot be empty. Pass text, --stdin, or --file <path>.") }
        var body: [String: Any] = [
            "prompt": prompt,
            "mode": mode,
            "wait": shouldWait,
            "timeoutSec": timeoutSec,
        ]
        if let provider { body["provider"] = provider }
        if let model { body["model"] = model }
        if let effort { body["effort"] = effort }

        let res = try await sendRequest(
            connection: conn,
            method: "POST",
            percentEncodedPath: "/api/cli/sessions/\(urlPathSegment(targetRef))/send",
            jsonBody: body,
            timeoutSeconds: shouldWait ? timeoutSec + 30 : 30
        )
        let timedOut = (res as? [String: Any]).map { boolVal($0, "timedOut") } ?? false
        if outputJSON {
            printJSON(res)
        } else if let d = res as? [String: Any] {
            if let s = d["session"] as? [String: Any] {
                print("Sent to session \(strVal(s, "id")) (\(strVal(s, "title")))")
            } else {
                printJSON(res)
            }
            if shouldWait, let out = d["latestOutput"] {
                if timedOut { print("WARNING: timed out waiting for session to finish.") }
                printSessionOutput(out)
            }
        } else {
            printJSON(res)
        }
        if shouldWait && timedOut {
            throw CLIError(message: "Timed out waiting for session to finish.", exitCode: 124, silent: outputJSON)
        }

    case "spawn", "create":
        var title: String?
        var project: String?
        var cwd: String?
        var provider: String?
        var instance: String?
        var model: String?
        var effort: String?
        var runtimeMode: String?
        var planMode = false
        var explicitPrompt: String?
        var useStdin = false
        var filePath: String?
        var shouldWait = false
        var timeoutSec: Double = 300
        var inlinePrompt: [String] = []
        var literal = false
        var idx = 0
        while idx < rest.count {
            let tok = rest[idx]
            if literal {
                inlinePrompt.append(tok)
                idx += 1
                continue
            }
            let (flag, inlineVal) = splitOption(tok)
            switch flag {
            case "-h", "--help":
                printTopHelp(); return
            case "--":
                literal = true
            case "--title", "-t":
                title = try requireOptionValue(rest, index: &idx, flag: flag, inlineValue: inlineVal)
            case "--project":
                project = try requireOptionValue(rest, index: &idx, flag: flag, inlineValue: inlineVal)
            case "--cwd":
                cwd = try requireOptionValue(rest, index: &idx, flag: flag, inlineValue: inlineVal)
            case "--provider", "-p":
                provider = try requireOptionValue(rest, index: &idx, flag: flag, inlineValue: inlineVal)
            case "--instance":
                instance = try requireOptionValue(rest, index: &idx, flag: flag, inlineValue: inlineVal)
            case "--model", "-m":
                model = try requireOptionValue(rest, index: &idx, flag: flag, inlineValue: inlineVal)
            case "--effort":
                effort = try requireOptionValue(rest, index: &idx, flag: flag, inlineValue: inlineVal)
            case "--runtime-mode":
                runtimeMode = try requireOptionValue(rest, index: &idx, flag: flag, inlineValue: inlineVal)
            case "--plan":
                planMode = true
            case "--prompt":
                explicitPrompt = try requireOptionValue(rest, index: &idx, flag: flag, inlineValue: inlineVal)
            case "--stdin":
                useStdin = true
            case "--file", "-f":
                filePath = try requireOptionValue(rest, index: &idx, flag: flag, inlineValue: inlineVal)
            case "--wait", "-w":
                shouldWait = true
            case "--timeout":
                let raw = try requireOptionValue(rest, index: &idx, flag: flag, inlineValue: inlineVal)
                timeoutSec = try parseTimeoutSeconds(raw)
            default:
                if tok.hasPrefix("-") {
                    throw CLIError(message: "Unknown option '\(tok)' for `dif session spawn`. Use `--` before prompt text starting with '-'.")
                }
                inlinePrompt.append(tok)
            }
            idx += 1
        }
        let prompt = try readPromptInput(inlineParts: inlinePrompt, explicitPrompt: explicitPrompt, useStdin: useStdin, filePath: filePath)
        var body: [String: Any] = [
            "plan": planMode,
            "wait": shouldWait,
            "timeoutSec": timeoutSec,
        ]
        if let title { body["title"] = title }
        if let project { body["project"] = project }
        if let cwd { body["cwd"] = cwd }
        if let provider { body["provider"] = provider }
        if let instance { body["instance"] = instance }
        if let model { body["model"] = model }
        if let effort { body["effort"] = effort }
        if let runtimeMode { body["runtimeMode"] = runtimeMode }
        if !prompt.isEmpty { body["prompt"] = prompt }

        let res = try await sendRequest(
            connection: conn,
            method: "POST",
            percentEncodedPath: "/api/cli/sessions/spawn",
            jsonBody: body,
            timeoutSeconds: shouldWait ? timeoutSec + 30 : 30
        )
        let timedOut = (res as? [String: Any]).map { boolVal($0, "timedOut") } ?? false
        if outputJSON {
            printJSON(res)
        } else if let d = res as? [String: Any], let s = d["session"] as? [String: Any] {
            print("Created session: \(strVal(s, "id"))")
            print("  \(formatSessionLine(s))")
            if shouldWait, let out = d["latestOutput"] {
                if timedOut { print("WARNING: timed out waiting for child session to finish.") }
                printSessionOutput(out)
            }
        } else {
            printJSON(res)
        }
        if shouldWait && timedOut {
            throw CLIError(message: "Timed out waiting for child session to finish.", exitCode: 124, silent: outputJSON)
        }

    case "wait":
        var ids: [String] = []
        var timeoutSec: Double = 300
        var idx = 0
        while idx < rest.count {
            let (flag, inlineVal) = splitOption(rest[idx])
            switch flag {
            case "-h", "--help":
                printTopHelp(); return
            case "--timeout":
                let raw = try requireOptionValue(rest, index: &idx, flag: flag, inlineValue: inlineVal)
                timeoutSec = try parseTimeoutSeconds(raw)
            default:
                if rest[idx].hasPrefix("-") {
                    throw CLIError(message: "Unknown option '\(rest[idx])' for `dif session wait`.")
                }
                ids.append(normalizeSessionRef(rest[idx]))
            }
            idx += 1
        }
        guard !ids.isEmpty else { throw CLIError(message: "Usage: dif session wait <id> [<id>...] [--timeout 300]") }
        let res: Any
        if ids.count == 1 {
            res = try await sendRequest(
                connection: conn,
                method: "POST",
                percentEncodedPath: "/api/cli/sessions/\(urlPathSegment(ids[0]))/wait",
                jsonBody: ["timeoutSec": timeoutSec],
                timeoutSeconds: timeoutSec + 30
            )
        } else {
            res = try await sendRequest(
                connection: conn,
                method: "POST",
                percentEncodedPath: "/api/cli/sessions/wait",
                jsonBody: ["sessionIDs": ids, "timeoutSec": timeoutSec],
                timeoutSeconds: timeoutSec + 30
            )
        }
        let timedOut = (res as? [String: Any]).map { boolVal($0, "timedOut") } ?? false
        if outputJSON {
            printJSON(res)
        } else if let d = res as? [String: Any] {
            if timedOut { print("WARNING: timed out waiting for session(s).") }
            if let results = d["results"] as? [[String: Any]] {
                for item in results {
                    if let out = item["latestOutput"] {
                        printSessionOutput(out)
                        print("---")
                    }
                }
            } else if let out = d["latestOutput"] {
                printSessionOutput(out)
            } else {
                printJSON(res)
            }
        } else {
            printJSON(res)
        }
        if timedOut {
            throw CLIError(message: "Timed out waiting for session(s) to finish.", exitCode: 124, silent: outputJSON)
        }

    case "cancel", "stop", "interrupt":
        var ref: String?
        var deleteAfter = false
        var clearQueue = true
        for tok in rest {
            switch tok {
            case "-h", "--help": printTopHelp(); return
            case "--delete": deleteAfter = true
            case "--keep-queue": clearQueue = false
            default:
                if tok.hasPrefix("-") {
                    throw CLIError(message: "Unknown option '\(tok)' for `dif session cancel`.")
                }
                if ref == nil { ref = normalizeSessionRef(tok) }
            }
        }
        guard let targetRef = ref else { throw CLIError(message: "Usage: dif session cancel <child-session-id> [--delete]") }
        let res = try await sendRequest(
            connection: conn,
            method: "POST",
            percentEncodedPath: "/api/cli/sessions/\(urlPathSegment(targetRef))/cancel",
            jsonBody: ["delete": deleteAfter, "clearQueue": clearQueue]
        )
        if outputJSON {
            printJSON(res)
        } else {
            print(deleteAfter ? "Cancelled and deleted session \(targetRef)." : "Cancelled session \(targetRef).")
        }

    case "delete", "rm":
        var ref: String?
        for tok in rest {
            if tok == "-h" || tok == "--help" { printTopHelp(); return }
            if tok.hasPrefix("-") { throw CLIError(message: "Unknown option '\(tok)' for `dif session delete`.") }
            if ref == nil { ref = normalizeSessionRef(tok) }
        }
        guard let targetRef = ref else { throw CLIError(message: "Usage: dif session delete <child-session-id>") }
        let res = try await sendRequest(connection: conn, method: "DELETE", percentEncodedPath: "/api/cli/sessions/\(urlPathSegment(targetRef))")
        if outputJSON {
            printJSON(res)
        } else {
            print("Deleted session \(targetRef).")
        }

    case "rename":
        var ref: String?
        var titleParts: [String] = []
        var literal = false
        for tok in rest {
            if !literal && tok == "--" { literal = true; continue }
            if !literal && tok.hasPrefix("-") {
                throw CLIError(message: "Unknown option '\(tok)' for `dif session rename`. Use `--` before a title starting with '-'.")
            }
            if ref == nil {
                ref = normalizeSessionRef(tok)
            } else {
                titleParts.append(tok)
            }
        }
        guard let targetRef = ref, !titleParts.isEmpty else {
            throw CLIError(message: "Usage: dif session rename <id|current> <new-title>")
        }
        let title = titleParts.joined(separator: " ")
        let res = try await sendRequest(
            connection: conn,
            method: "POST",
            percentEncodedPath: "/api/cli/sessions/\(urlPathSegment(targetRef))/rename",
            jsonBody: ["title": title]
        )
        if outputJSON {
            printJSON(res)
        } else {
            print("Renamed session \(targetRef) to \"\(title)\".")
        }

    case "runtime-mode":
        var positionals: [String] = []
        for tok in rest {
            if tok.hasPrefix("-") {
                throw CLIError(message: "Unknown option '\(tok)' for `dif session runtime-mode`.")
            }
            positionals.append(tok)
        }
        guard positionals.count >= 2 else { throw CLIError(message: "Usage: dif session runtime-mode <id|current> <mode>") }
        let targetRef = normalizeSessionRef(positionals[0])
        let mode = positionals[1]
        let res = try await sendRequest(
            connection: conn,
            method: "POST",
            percentEncodedPath: "/api/cli/sessions/\(urlPathSegment(targetRef))/runtime-mode",
            jsonBody: ["runtimeMode": mode]
        )
        if outputJSON {
            printJSON(res)
        } else {
            print("Updated runtimeMode for \(targetRef) to \(mode).")
        }

    case "focus", "switch", "open":
        var ref = "current"
        for tok in rest {
            if tok == "-h" || tok == "--help" { printTopHelp(); return }
            if tok.hasPrefix("-") { throw CLIError(message: "Unknown option '\(tok)' for `dif session focus`.") }
            ref = normalizeSessionRef(tok)
        }
        let res = try await sendRequest(connection: conn, method: "POST", percentEncodedPath: "/api/cli/sessions/\(urlPathSegment(ref))/focus")
        if outputJSON {
            printJSON(res)
        } else {
            print("Focused session \(ref) in DiffCode.")
        }

    default:
        throw CLIError(message: "Unknown `dif session` subcommand '\(sub)'. Run `dif --help` for usage.")
    }
}

// MARK: - Scheduled Task Commands

private func parseDurationSeconds(_ raw: String) throws -> Int {
    let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
    guard !trimmed.isEmpty else {
        throw CLIError(message: "Interval value cannot be empty.")
    }
    let multiplier: Int
    let numberPart: String
    switch trimmed.last {
    case "s":
        multiplier = 1
        numberPart = String(trimmed.dropLast())
    case "m":
        multiplier = 60
        numberPart = String(trimmed.dropLast())
    case "h":
        multiplier = 3600
        numberPart = String(trimmed.dropLast())
    case "d":
        multiplier = 86_400
        numberPart = String(trimmed.dropLast())
    default:
        // Bare integer defaults to minutes (matching the UI interval input).
        multiplier = 60
        numberPart = trimmed
    }
    guard let value = Int(numberPart.trimmingCharacters(in: .whitespaces)), value >= 1 else {
        throw CLIError(message: "Invalid interval '\(raw)'. Use formats like 60s, 30m, 2h, 1d, or a positive integer (minutes).")
    }
    let (seconds, overflow) = value.multipliedReportingOverflow(by: multiplier)
    let maxIntervalSeconds = 365 * 86_400
    guard !overflow, seconds <= maxIntervalSeconds else {
        throw CLIError(message: "Interval '\(raw)' is too large (maximum is 365d).")
    }
    guard seconds >= 60 else {
        throw CLIError(message: "Interval must be at least 60 seconds (1 minute).")
    }
    return seconds
}

private func requireSingleScheduleRef(
    _ args: [String],
    usage: String,
    commandLabel: String
) throws -> String {
    var ref: String?
    var literal = false
    for tok in args {
        if !literal && tok == "--" { literal = true; continue }
        if !literal && tok.hasPrefix("-") {
            throw CLIError(message: "Unknown option '\(tok)' for `\(commandLabel)`. Use `--` before a task name starting with '-'.")
        }
        if ref == nil {
            ref = tok
        } else {
            throw CLIError(message: "Unexpected extra argument '\(tok)' for `\(commandLabel)`. Usage: \(usage)")
        }
    }
    guard let ref, !ref.isEmpty else {
        throw CLIError(message: "Usage: \(usage)")
    }
    return ref
}

private func formatScheduleRule(_ s: [String: Any]) -> String {
    let kind = strVal(s, "kind")
    switch kind {
    case "interval":
        let secs = intVal(s, "intervalSeconds")
        if secs > 0, secs % 3600 == 0 {
            return "every \(secs / 3600)h"
        }
        if secs > 0, secs % 60 == 0 {
            return "every \(secs / 60)m"
        }
        return "every \(secs)s"
    case "fixedTime":
        let hhmm = strVal(s, "fixedTimeHHMM", default: "?")
        if let mask = s["weekdayMask"] as? Int, mask > 0 {
            let names = ["Sun", "Mon", "Tue", "Wed", "Thu", "Fri", "Sat"]
            let active = (0..<7).compactMap { (mask & (1 << $0)) != 0 ? names[$0] : nil }
            return "at \(hhmm) (\(active.joined(separator: ",")))"
        }
        return "daily at \(hhmm)"
    case "once":
        return "once at \(strVal(s, "onceAt", default: "?"))"
    case "cron":
        return "cron '\(strVal(s, "cronExpression", default: "?"))'"
    default:
        return kind
    }
}

private func formatScheduleLine(_ s: [String: Any]) -> String {
    let id = strVal(s, "id")
    let name = strVal(s, "name", default: "(untitled)")
    let state = boolVal(s, "isEnabled") ? "ENABLED" : "paused"
    let rule = formatScheduleRule(s)
    let mode = strVal(s, "runtimeMode")
    let hbTag = boolVal(s, "isHeartbeat") ? " [heartbeat]" : ""
    let nextStr = nonEmpty(s["nextRunAt"] as? String).map { " | next: \($0)" } ?? ""
    let statusStr = nonEmpty(s["lastStatus"] as? String).map { " | last: \($0)" } ?? ""
    return "\(id)  [\(state)]  \(name)\(hbTag)  (\(rule), \(mode))\(nextStr)\(statusStr)"
}

private func printSchedulesList(_ raw: Any) {
    guard let dict = raw as? [String: Any], let items = dict["schedules"] as? [[String: Any]] else {
        printJSON(raw); return
    }
    if items.isEmpty {
        print("No matching scheduled tasks.")
        return
    }
    for item in items {
        print(formatScheduleLine(item))
    }
}

private func printScheduleShow(_ raw: Any) {
    guard let s = raw as? [String: Any] else { printJSON(raw); return }
    print("Schedule: \(strVal(s, "name"))")
    print("ID:       \(strVal(s, "id"))")
    print("State:    enabled=\(boolVal(s, "isEnabled")) heartbeat=\(boolVal(s, "isHeartbeat"))")
    print("Rule:     \(formatScheduleRule(s)) (tz: \(strVal(s, "timeZone", default: "local")))")
    print("Thread:   mode=\(strVal(s, "threadMode"))\(nonEmpty(s["targetThreadID"] as? String).map { " target=\($0)" } ?? "")")
    if let root = nonEmpty(s["repoRootPath"] as? String) {
        let proj = nonEmpty(s["projectTitle"] as? String).map { " (\($0))" } ?? ""
        print("Project:  \(root)\(proj)")
    } else {
        print("Project:  (none / general)")
    }
    let provider = strVal(s, "provider", default: "(default)")
    let model = strVal(s, "modelID", default: "(default)")
    print("Model:    \(provider) / \(model) | runtimeMode=\(strVal(s, "runtimeMode")) | timeout=\(intVal(s, "timeoutSeconds"))s")
    if let next = nonEmpty(s["nextRunAt"] as? String) { print("Next Run: \(next)") }
    if let last = nonEmpty(s["lastRunAt"] as? String) { print("Last Run: \(last) [\(strVal(s, "lastStatus", default: "unknown"))]") }
    if let err = nonEmpty(s["lastError"] as? String) { print("Error:    \(err)") }
    print("\nPrompt:\n\(strVal(s, "prompt"))")
}

private func handleSchedulesListCommand(conn: CLIConnection, args: [String], outputJSON: Bool) async throws {
    var q: [(String, String)] = []
    var idx = 0
    while idx < args.count {
        let (flag, inlineVal) = splitOption(args[idx])
        switch flag {
        case "-h", "--help":
            printTopHelp(); return
        case "--enabled":
            q.append(("enabled", "true"))
        case "--disabled", "--paused":
            q.append(("enabled", "false"))
        case "--kind":
            q.append(("kind", try requireOptionValue(args, index: &idx, flag: flag, inlineValue: inlineVal)))
        case "--project":
            q.append(("project", try requireOptionValue(args, index: &idx, flag: flag, inlineValue: inlineVal)))
        case "--heartbeat":
            q.append(("heartbeat", "true"))
        case "--query", "-q":
            q.append(("query", try requireOptionValue(args, index: &idx, flag: flag, inlineValue: inlineVal)))
        default:
            if args[idx].hasPrefix("-") {
                throw CLIError(message: "Unknown option '\(args[idx])' for `dif schedule list`.")
            }
            q.append(("query", args[idx]))
        }
        idx += 1
    }
    let res = try await sendRequest(connection: conn, method: "GET", percentEncodedPath: "/api/cli/schedules", query: q)
    outputJSON ? printJSON(res) : printSchedulesList(res)
}

private func parseScheduleMutationBody(
    args: [String],
    commandLabel: String
) throws -> [String: Any] {
    var body: [String: Any] = [:]
    var inlinePrompt: [String] = []
    var explicitPrompt: String?
    var useStdin = false
    var filePath: String?
    var literal = false
    var idx = 0

    while idx < args.count {
        let tok = args[idx]
        if !literal && tok == "--" {
            literal = true
            idx += 1
            continue
        }
        if literal {
            inlinePrompt.append(tok)
            idx += 1
            continue
        }
        let (flag, inlineVal) = splitOption(tok)
        switch flag {
        case "--name", "--title":
            body["name"] = try requireOptionValue(args, index: &idx, flag: flag, inlineValue: inlineVal)
        case "--kind":
            body["kind"] = try requireOptionValue(args, index: &idx, flag: flag, inlineValue: inlineVal)
        case "--every", "--interval":
            let raw = try requireOptionValue(args, index: &idx, flag: flag, inlineValue: inlineVal)
            body["intervalSeconds"] = try parseDurationSeconds(raw)
        case "--time":
            body["fixedTimeHHMM"] = try requireOptionValue(args, index: &idx, flag: flag, inlineValue: inlineVal)
        case "--weekdays":
            body["weekdays"] = try requireOptionValue(args, index: &idx, flag: flag, inlineValue: inlineVal)
        case "--at", "--once-at":
            body["onceAt"] = try requireOptionValue(args, index: &idx, flag: flag, inlineValue: inlineVal)
        case "--cron":
            body["cronExpression"] = try requireOptionValue(args, index: &idx, flag: flag, inlineValue: inlineVal)
        case "--tz", "--timezone":
            body["timeZone"] = try requireOptionValue(args, index: &idx, flag: flag, inlineValue: inlineVal)
        case "--clear-timezone":
            body["clearTimeZone"] = true
        case "--project":
            body["project"] = try requireOptionValue(args, index: &idx, flag: flag, inlineValue: inlineVal)
        case "--cwd":
            body["cwd"] = try requireOptionValue(args, index: &idx, flag: flag, inlineValue: inlineVal)
        case "--no-project":
            body["noProject"] = true
        case "--thread-mode":
            body["threadMode"] = try requireOptionValue(args, index: &idx, flag: flag, inlineValue: inlineVal)
        case "--thread":
            body["targetThreadID"] = normalizeSessionRef(try requireOptionValue(args, index: &idx, flag: flag, inlineValue: inlineVal))
        case "--clear-thread":
            body["clearTargetThread"] = true
        case "--provider", "-p":
            body["provider"] = try requireOptionValue(args, index: &idx, flag: flag, inlineValue: inlineVal)
        case "--instance":
            body["instanceID"] = try requireOptionValue(args, index: &idx, flag: flag, inlineValue: inlineVal)
        case "--model", "-m":
            body["modelID"] = try requireOptionValue(args, index: &idx, flag: flag, inlineValue: inlineVal)
        case "--effort":
            body["reasoningEffort"] = try requireOptionValue(args, index: &idx, flag: flag, inlineValue: inlineVal)
        case "--clear-model":
            body["clearModel"] = true
        case "--runtime-mode":
            body["runtimeMode"] = try requireOptionValue(args, index: &idx, flag: flag, inlineValue: inlineVal)
        case "--heartbeat":
            body["isHeartbeat"] = true
        case "--no-heartbeat":
            body["isHeartbeat"] = false
        case "--timeout":
            let raw = try requireOptionValue(args, index: &idx, flag: flag, inlineValue: inlineVal)
            body["timeoutSeconds"] = try parseIntOption(raw, flag: flag, min: 1)
        case "--enabled":
            body["isEnabled"] = true
        case "--disabled", "--paused":
            body["isEnabled"] = false
        case "--prompt":
            explicitPrompt = try requireOptionValue(args, index: &idx, flag: flag, inlineValue: inlineVal)
        case "--stdin":
            useStdin = true
        case "--file", "-f":
            filePath = try requireOptionValue(args, index: &idx, flag: flag, inlineValue: inlineVal)
        default:
            if tok.hasPrefix("-") {
                throw CLIError(message: "Unknown option '\(tok)' for `\(commandLabel)`. Use `--` before prompt text starting with '-'.")
            }
            inlinePrompt.append(tok)
        }
        idx += 1
    }

    let hasPromptInput = explicitPrompt != nil || useStdin || filePath != nil || !inlinePrompt.isEmpty
    if hasPromptInput {
        let prompt = try readPromptInput(inlineParts: inlinePrompt, explicitPrompt: explicitPrompt, useStdin: useStdin, filePath: filePath)
        guard !prompt.isEmpty else {
            throw CLIError(message: "Prompt cannot be empty for `\(commandLabel)`.")
        }
        body["prompt"] = prompt
    }
    return body
}

private func handleScheduleCommand(conn: CLIConnection, args: [String], outputJSON: Bool) async throws {
    guard let sub = args.first?.lowercased() else {
        try await handleSchedulesListCommand(conn: conn, args: [], outputJSON: outputJSON)
        return
    }
    if sub == "-h" || sub == "--help" || sub == "help" {
        printTopHelp(); return
    }
    let rest = Array(args.dropFirst())

    switch sub {
    case "list", "ls":
        try await handleSchedulesListCommand(conn: conn, args: rest, outputJSON: outputJSON)

    case "show", "get", "info":
        let targetRef = try requireSingleScheduleRef(
            rest,
            usage: "dif schedule show <id|name>",
            commandLabel: "dif schedule show"
        )
        let res = try await sendRequest(connection: conn, method: "GET", percentEncodedPath: "/api/cli/schedules/\(urlPathSegment(targetRef))")
        outputJSON ? printJSON(res) : printScheduleShow(res)

    case "create", "add", "new":
        let body = try parseScheduleMutationBody(args: rest, commandLabel: "dif schedule create")
        guard body["name"] != nil else {
            throw CLIError(message: "Usage: dif schedule create --name \"<name>\" [schedule options] \"<prompt>\"")
        }
        guard body["prompt"] != nil else {
            throw CLIError(message: "Usage: dif schedule create --name \"<name>\" [schedule options] \"<prompt>\" (or pass --stdin / --file)")
        }
        let res = try await sendRequest(
            connection: conn,
            method: "POST",
            percentEncodedPath: "/api/cli/schedules",
            jsonBody: body
        )
        if outputJSON {
            printJSON(res)
        } else if let d = res as? [String: Any], let s = d["schedule"] as? [String: Any] {
            print("Created scheduled task: \(strVal(s, "id"))")
            print("  \(formatScheduleLine(s))")
        } else {
            printJSON(res)
        }

    case "update", "edit", "set":
        let targetRef: String
        let optionArgs: [String]
        if rest.first == "--", rest.count >= 2 {
            targetRef = rest[1]
            optionArgs = Array(rest.dropFirst(2))
        } else if let first = rest.first, !first.hasPrefix("-") {
            targetRef = first
            optionArgs = Array(rest.dropFirst())
        } else {
            throw CLIError(message: "Usage: dif schedule update <id|name> [options] [prompt]")
        }
        let body = try parseScheduleMutationBody(args: optionArgs, commandLabel: "dif schedule update")
        guard !body.isEmpty else {
            throw CLIError(message: "No fields provided to update. Pass at least one option (e.g. --name, --cron, --every, --enabled, --prompt).")
        }
        let res = try await sendRequest(
            connection: conn,
            method: "PATCH",
            percentEncodedPath: "/api/cli/schedules/\(urlPathSegment(targetRef))",
            jsonBody: body
        )
        if outputJSON {
            printJSON(res)
        } else if let d = res as? [String: Any], let s = d["schedule"] as? [String: Any] {
            print("Updated scheduled task: \(strVal(s, "id"))")
            print("  \(formatScheduleLine(s))")
        } else {
            printJSON(res)
        }

    case "enable", "resume", "disable", "pause", "toggle":
        let action: String
        let label: String
        switch sub {
        case "enable", "resume":
            action = "enable"
            label = "Enabled"
        case "disable", "pause":
            action = "disable"
            label = "Paused"
        default:
            action = "toggle"
            label = "Toggled"
        }
        let ref = try requireSingleScheduleRef(
            rest,
            usage: "dif schedule \(action) <id|name>",
            commandLabel: "dif schedule \(action)"
        )
        let res = try await sendRequest(
            connection: conn,
            method: "POST",
            percentEncodedPath: "/api/cli/schedules/\(urlPathSegment(ref))/\(action)"
        )
        if outputJSON {
            printJSON(res)
        } else if let d = res as? [String: Any], let s = d["schedule"] as? [String: Any] {
            print("\(label) scheduled task: \(formatScheduleLine(s))")
        } else {
            printJSON(res)
        }

    case "delete", "rm":
        let ref = try requireSingleScheduleRef(
            rest,
            usage: "dif schedule delete <id|name>",
            commandLabel: "dif schedule delete"
        )
        let res = try await sendRequest(connection: conn, method: "DELETE", percentEncodedPath: "/api/cli/schedules/\(urlPathSegment(ref))")
        if outputJSON {
            printJSON(res)
        } else {
            print("Deleted scheduled task \(ref).")
        }

    case "run", "run-now", "trigger":
        var ref: String?
        var timeoutSec: TimeInterval = 600
        var literal = false
        var idx = 0
        while idx < rest.count {
            let tok = rest[idx]
            if !literal && tok == "--" {
                literal = true
                idx += 1
                continue
            }
            if !literal {
                let (flag, inlineVal) = splitOption(tok)
                if flag == "--timeout" {
                    let raw = try requireOptionValue(rest, index: &idx, flag: flag, inlineValue: inlineVal)
                    timeoutSec = try parseTimeoutSeconds(raw)
                    idx += 1
                    continue
                }
                if tok.hasPrefix("-") {
                    throw CLIError(message: "Unknown option '\(tok)' for `dif schedule run`. Use `--` before a task name starting with '-'.")
                }
            }
            if ref == nil {
                ref = tok
            } else {
                throw CLIError(message: "Unexpected extra argument '\(tok)' for `dif schedule run`. Usage: dif schedule run <id|name> [--timeout <sec>]")
            }
            idx += 1
        }
        guard let targetRef = ref, !targetRef.isEmpty else {
            throw CLIError(message: "Usage: dif schedule run <id|name> [--timeout <sec>]")
        }
        let res = try await sendRequest(
            connection: conn,
            method: "POST",
            percentEncodedPath: "/api/cli/schedules/\(urlPathSegment(targetRef))/run",
            timeoutSeconds: timeoutSec
        )
        if outputJSON {
            printJSON(res)
        } else if let d = res as? [String: Any] {
            if let s = d["schedule"] as? [String: Any] {
                print("Executed scheduled task: \(strVal(s, "name")) (\(strVal(s, "id")))")
            }
            if let o = d["outcome"] as? [String: Any] {
                print("Status: \(strVal(o, "statusLabel")) (succeeded=\(boolVal(o, "succeeded")))")
                if let tid = nonEmpty(o["threadID"] as? String) {
                    print("Thread: \(tid)")
                }
                if let err = nonEmpty(o["errorMessage"] as? String) {
                    print("Error:  \(err)")
                }
                let out = strVal(o, "outputText")
                if !out.isEmpty {
                    print("\n\(out)")
                }
            }
        } else {
            printJSON(res)
        }

    default:
        throw CLIError(message: "Unknown `dif schedule` subcommand '\(sub)'. Run `dif --help` for usage.")
    }
}

// MARK: - Entry Point

@main
enum DifCLIApp {
    static func main() async {
        do {
            try await runCLI(arguments: Array(CommandLine.arguments.dropFirst()))
        } catch let cliError as CLIError {
            if !cliError.silent {
                FileHandle.standardError.write(Data("error: \(cliError.message)\n".utf8))
            }
            exit(cliError.exitCode)
        } catch {
            FileHandle.standardError.write(Data("error: \(error.localizedDescription)\n".utf8))
            exit(1)
        }
    }
}
