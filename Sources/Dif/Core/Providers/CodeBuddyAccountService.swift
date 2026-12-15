import CryptoKit
import Darwin
import Foundation

/// Region choices for CodeBuddy / WorkBuddy OAuth sign-in.
enum CodeBuddyAuthRegion: String, CaseIterable, Codable, Identifiable, Sendable {
    case cn
    case globalWorkBuddy = "global_workbuddy"
    case globalCodeBuddy = "global_codebuddy"

    var id: String { rawValue }

    var displayName: String {
        switch self {
        case .cn:
            return L("China (codebuddy.cn)", "国内版 (codebuddy.cn)")
        case .globalWorkBuddy:
            return L("Global (workbuddy.ai)", "国际版 (workbuddy.ai)")
        case .globalCodeBuddy:
            return L("Global (codebuddy.ai)", "国际版 (codebuddy.ai)")
        }
    }

    var billingBaseURL: String {
        switch self {
        case .cn: return "https://www.codebuddy.cn"
        case .globalWorkBuddy: return "https://www.workbuddy.ai"
        case .globalCodeBuddy: return "https://www.codebuddy.ai"
        }
    }
}

/// Persisted OAuth credential for a CodeBuddy provider instance, stored in a `0600` private file.
struct CodeBuddyOAuthCredential: Codable, Equatable, Sendable {
    var accessToken: String
    var refreshToken: String
    var expiresAtMs: Int64
    var refreshExpiresAtMs: Int64?
    var domain: String
    var uid: String
    var nickname: String?
    var uin: String?
    var enterpriseId: String?
    var updatedAt: Date

    var displayAccountName: String {
        if let nickname = ProviderInstanceConfig.nonEmpty(nickname) {
            return nickname
        }
        if let uin = ProviderInstanceConfig.nonEmpty(uin) {
            return uin
        }
        return uid
    }

    var isEnterprise: Bool {
        ProviderInstanceConfig.nonEmpty(enterpriseId) != nil
    }
}

/// One credit package returned by the personal or enterprise billing endpoint.
struct CodeBuddyCreditPackage: Codable, Equatable, Sendable {
    var packageName: String
    var remain: Double
    var size: Double
    var isMonthly: Bool
    var refreshAt: Date?
    var expiresAt: Date?
}

/// Authoritative remote credit balance summary for a CodeBuddy account.
struct CodeBuddyCreditsSummary: Codable, Equatable, Sendable {
    var total: Double
    var expiringSoon: Double
    var packages: [CodeBuddyCreditPackage]
    var fetchedAt: Date
    var isEnterprise: Bool
}

/// Daily wall-clock promotion window (e.g. `23:00` to `07:50` in `Asia/Shanghai`).
struct CodeBuddyPromoDailyWindow: Equatable, Sendable {
    var startMinutes: Int
    var endMinutes: Int
}

/// Parsed promotion or tier badge attached to one or more models from `/v3/config`.
struct CodeBuddyModelPromotion: Equatable, Sendable {
    var id: String
    var modelIDs: Set<String>
    var labelZh: String
    var labelEn: String
    var priority: Int
    var timeZoneID: String
    var validFrom: Date?
    var validUntil: Date?
    var dailyWindows: [CodeBuddyPromoDailyWindow]
}

struct CodeBuddyOAuthStartResult: Equatable, Sendable {
    var loginID: String
    var verificationURI: URL
    var expiresInSeconds: Int
}

/// Persisted daily check-in preference and latest result for one CodeBuddy instance.
struct CodeBuddyDailyCheckInState: Codable, Equatable, Sendable {
    var autoCheckInEnabled: Bool
    var lastAttemptDateKey: String?
    var lastAttemptAt: Date?
    var lastCheckedInDateKey: String?
    var lastClaimedAt: Date?
    var lastRewardCredits: Double?
    var streakDays: Int?
    var lastStatusMessage: String?
    var lastSucceeded: Bool
    var authFailureBlocked: Bool

    init(
        autoCheckInEnabled: Bool = false,
        lastAttemptDateKey: String? = nil,
        lastAttemptAt: Date? = nil,
        lastCheckedInDateKey: String? = nil,
        lastClaimedAt: Date? = nil,
        lastRewardCredits: Double? = nil,
        streakDays: Int? = nil,
        lastStatusMessage: String? = nil,
        lastSucceeded: Bool = false,
        authFailureBlocked: Bool = false
    ) {
        self.autoCheckInEnabled = autoCheckInEnabled
        self.lastAttemptDateKey = lastAttemptDateKey
        self.lastAttemptAt = lastAttemptAt
        self.lastCheckedInDateKey = lastCheckedInDateKey
        self.lastClaimedAt = lastClaimedAt
        self.lastRewardCredits = lastRewardCredits
        self.streakDays = streakDays
        self.lastStatusMessage = lastStatusMessage
        self.lastSucceeded = lastSucceeded
        self.authFailureBlocked = authFailureBlocked
    }

    private enum CodingKeys: String, CodingKey {
        case autoCheckInEnabled
        case lastAttemptDateKey
        case lastAttemptAt
        case lastCheckedInDateKey
        case lastClaimedAt
        case lastRewardCredits
        case streakDays
        case lastStatusMessage
        case lastSucceeded
        case authFailureBlocked
    }

    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        autoCheckInEnabled = try container.decodeIfPresent(Bool.self, forKey: .autoCheckInEnabled) ?? false
        lastAttemptDateKey = try container.decodeIfPresent(String.self, forKey: .lastAttemptDateKey)
        lastAttemptAt = try container.decodeIfPresent(Date.self, forKey: .lastAttemptAt)
        lastCheckedInDateKey = try container.decodeIfPresent(String.self, forKey: .lastCheckedInDateKey)
        lastClaimedAt = try container.decodeIfPresent(Date.self, forKey: .lastClaimedAt)
        lastRewardCredits = try container.decodeIfPresent(Double.self, forKey: .lastRewardCredits)
        streakDays = try container.decodeIfPresent(Int.self, forKey: .streakDays)
        lastStatusMessage = try container.decodeIfPresent(String.self, forKey: .lastStatusMessage)
        lastSucceeded = try container.decodeIfPresent(Bool.self, forKey: .lastSucceeded) ?? false
        authFailureBlocked = try container.decodeIfPresent(Bool.self, forKey: .authFailureBlocked) ?? false
    }

    func isClaimedToday(now: Date = Date()) -> Bool {
        lastCheckedInDateKey == CodeBuddyAccountService.dailyCheckInDateKey(for: now)
    }

    func hasVisibleError(now: Date = Date()) -> Bool {
        guard !lastSucceeded,
              let msg = lastStatusMessage,
              !msg.isEmpty else {
            return false
        }
        if authFailureBlocked {
            return true
        }
        return lastAttemptDateKey == CodeBuddyAccountService.dailyCheckInDateKey(for: now)
    }

    func resolvedSubtitle(instanceID: String = "", accountUID: String = "", now: Date = Date()) -> String {
        if hasVisibleError(now: now), let msg = lastStatusMessage {
            return msg
        }
        if isClaimedToday(now: now) {
            let claimedTodayAt = lastClaimedAt.map { CodeBuddyAccountService.dailyCheckInDateKey(for: $0) == lastCheckedInDateKey } ?? false
            if claimedTodayAt {
                return CodeBuddyAccountService.formatDailyCheckInMessage(.claimed(credits: lastRewardCredits, streakDays: streakDays))
            }
            return CodeBuddyAccountService.formatDailyCheckInMessage(.alreadyCheckedIn(streakDays: streakDays))
        }
        if autoCheckInEnabled && !authFailureBlocked && !instanceID.isEmpty {
            let todayKey = CodeBuddyAccountService.dailyCheckInDateKey(for: now)
            let scheduledSec = CodeBuddyAccountService.dailyCheckInScheduledSecondsInDay(
                instanceID: instanceID,
                accountUID: accountUID,
                dateKey: todayKey
            )
            let currentSec = CodeBuddyAccountService.beijingSecondsSinceMidnight(for: now)
            if currentSec < scheduledSec {
                let timeLabel = CodeBuddyAccountService.dailyCheckInScheduledTimeLabel(
                    instanceID: instanceID,
                    accountUID: accountUID,
                    now: now
                )
                return L(
                    "Scheduled today at \(timeLabel) (Beijing time, random 09:00-10:00).",
                    "今日预计北京时间 \(timeLabel) 自动领取（09:00-10:00 随机）。"
                )
            }
        }
        return L(
            "Automatically claims WorkBuddy daily credits once per day at a random time between 09:00 and 10:00 (Beijing time).",
            "每天北京时间 09:00-10:00 随机时间自动领取一次 WorkBuddy 每日积分。"
        )
    }
}

/// Result returned by a manual or automatic WorkBuddy daily check-in call.
struct CodeBuddyDailyCheckInResult: Equatable, Sendable {
    enum Status: Equatable, Sendable {
        case claimed(credits: Double?, streakDays: Int?)
        case alreadyCheckedIn(streakDays: Int?)
    }

    var status: Status
    var state: CodeBuddyDailyCheckInState
    var message: String

    var didClaimNewCredits: Bool {
        if case .claimed = status { return true }
        return false
    }
}

enum CodeBuddyOAuthPollResult: Equatable, Sendable {
    case pending
    case succeeded(CodeBuddyOAuthCredential)
    case failed(String)
}

enum CodeBuddyAccountError: LocalizedError, Sendable {
    case notAuthenticated
    case networkFailure(String)
    case invalidResponse(String)
    case tokenExpired(String)

    var errorDescription: String? {
        switch self {
        case .notAuthenticated:
            return L("CodeBuddy account is not authorized yet.", "尚未授权 CodeBuddy 账号。")
        case .networkFailure(let detail):
            return detail
        case .invalidResponse(let detail):
            return detail
        case .tokenExpired(let detail):
            return detail
        }
    }
}

/// Manages CodeBuddy OAuth sign-in, `0600` private credential persistence, and on-demand credit & promotion fetching.
/// Never starts background timers; remote fetches only happen on explicit startup/manual requests.
actor CodeBuddyAccountService {
    static let shared = CodeBuddyAccountService()

    private static let appVersion = "5.8.3"
    private static let apiPrefix = "/v2/plugin"
    private static let cnBillingBase = "https://www.codebuddy.cn"
    private static let cnChatBase = "https://copilot.tencent.com"
    private static let globalWorkBuddyBase = "https://www.workbuddy.ai"
    private static let globalCodeBuddyBase = "https://www.codebuddy.ai"
    private static let loginTimeoutSeconds = 600
    private static let soonWindowSeconds: TimeInterval = 3 * 24 * 3600

    private struct PersistedStore: Codable {
        var deviceID: String
        var credentialsByInstanceID: [String: CodeBuddyOAuthCredential]
        var dailyCheckInByInstanceID: [String: CodeBuddyDailyCheckInState]?
    }

    private struct InFlightLoginSession {
        var region: CodeBuddyAuthRegion
        var baseURL: String
        var state: String
        var expiresAt: Date
    }

    private struct InFlightDailyCheckIn {
        var id: UUID
        var task: Task<CodeBuddyDailyCheckInResult, Error>
    }

    private let storeURLOverride: URL?
    private let session: URLSession
    private var cachedStore: PersistedStore?
    private var loginSessions: [String: InFlightLoginSession] = [:]
    private var cachedPromotionsByInstanceID: [String: [CodeBuddyModelPromotion]] = [:]
    private var inFlightDailyCheckInTasks: [String: InFlightDailyCheckIn] = [:]

    init(storeURL: URL? = nil, session: URLSession = .shared) {
        self.storeURLOverride = storeURL
        self.session = session
    }

    // MARK: - Private 0600 Storage

    private func resolvedStoreURL() -> URL {
        if let storeURLOverride {
            return storeURLOverride
        }
        let appSupport = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
            ?? FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Library/Application Support", isDirectory: true)
        return appSupport
            .appendingPathComponent("DiffCode", isDirectory: true)
            .appendingPathComponent("codebuddy-oauth.json", isDirectory: false)
    }

    private func loadStore() -> PersistedStore {
        if let cachedStore {
            return cachedStore
        }
        let url = resolvedStoreURL()
        if let data = try? Data(contentsOf: url),
           let decoded = try? JSONDecoder().decode(PersistedStore.self, from: data) {
            cachedStore = decoded
            return decoded
        }
        let fresh = PersistedStore(deviceID: UUID().uuidString.lowercased(), credentialsByInstanceID: [:])
        cachedStore = fresh
        return fresh
    }

    private func saveStore(_ store: PersistedStore) throws {
        let url = resolvedStoreURL()
        let dir = url.deletingLastPathComponent()
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        let data = try encoder.encode(store)

        let tmpURL = dir.appendingPathComponent(".\(url.lastPathComponent).tmp.\(UUID().uuidString)")
        let fd = Darwin.open(tmpURL.path, O_WRONLY | O_CREAT | O_TRUNC, S_IRUSR | S_IWUSR)
        guard fd >= 0 else {
            throw CodeBuddyAccountError.invalidResponse("Failed to open private credential file")
        }
        _ = Darwin.fchmod(fd, S_IRUSR | S_IWUSR)
        let writeOK: Bool = data.withUnsafeBytes { rawBuffer in
            guard let base = rawBuffer.baseAddress else { return true }
            var offset = 0
            while offset < rawBuffer.count {
                let written = Darwin.write(fd, base.advanced(by: offset), rawBuffer.count - offset)
                if written <= 0 { return false }
                offset += written
            }
            return true
        }
        Darwin.close(fd)
        guard writeOK else {
            try? FileManager.default.removeItem(at: tmpURL)
            throw CodeBuddyAccountError.invalidResponse("Failed to write private credential file")
        }
        if FileManager.default.fileExists(atPath: url.path) {
            _ = try FileManager.default.replaceItemAt(url, withItemAt: tmpURL)
        } else {
            try FileManager.default.moveItem(at: tmpURL, to: url)
        }
        cachedStore = store
    }

    func credential(for instanceID: String) -> CodeBuddyOAuthCredential? {
        loadStore().credentialsByInstanceID[instanceID]
    }

    func saveCredential(_ credential: CodeBuddyOAuthCredential, for instanceID: String) throws {
        var store = loadStore()
        let previousUID = store.credentialsByInstanceID[instanceID]?.uid
        let uidChanged = previousUID != nil && previousUID != credential.uid
        if uidChanged {
            inFlightDailyCheckInTasks.removeValue(forKey: instanceID)?.task.cancel()
        }
        store.credentialsByInstanceID[instanceID] = credential
        if var existingState = store.dailyCheckInByInstanceID?[instanceID] {
            if uidChanged {
                existingState = CodeBuddyDailyCheckInState(autoCheckInEnabled: existingState.autoCheckInEnabled)
            } else {
                existingState.authFailureBlocked = false
                if !existingState.lastSucceeded {
                    existingState.lastStatusMessage = nil
                }
            }
            store.dailyCheckInByInstanceID?[instanceID] = existingState
        }
        try saveStore(store)
    }

    func removeCredential(for instanceID: String) throws {
        inFlightDailyCheckInTasks.removeValue(forKey: instanceID)?.task.cancel()
        var store = loadStore()
        store.credentialsByInstanceID.removeValue(forKey: instanceID)
        store.dailyCheckInByInstanceID?.removeValue(forKey: instanceID)
        cachedPromotionsByInstanceID.removeValue(forKey: instanceID)
        try saveStore(store)
    }

    func dailyCheckInState(for instanceID: String) -> CodeBuddyDailyCheckInState {
        loadStore().dailyCheckInByInstanceID?[instanceID] ?? CodeBuddyDailyCheckInState()
    }

    @discardableResult
    func setAutoDailyCheckInEnabled(_ enabled: Bool, for instanceID: String) throws -> CodeBuddyDailyCheckInState {
        var store = loadStore()
        var map = store.dailyCheckInByInstanceID ?? [:]
        var state = map[instanceID] ?? CodeBuddyDailyCheckInState()
        state.autoCheckInEnabled = enabled
        map[instanceID] = state
        store.dailyCheckInByInstanceID = map
        try saveStore(store)
        return state
    }

    func authenticatedInstanceIDsWithAutoCheckInEnabled() -> [String] {
        let store = loadStore()
        let states = store.dailyCheckInByInstanceID ?? [:]
        return store.credentialsByInstanceID.keys.filter { instanceID in
            states[instanceID]?.autoCheckInEnabled == true
        }.sorted()
    }

    func cachedPromotions(for instanceID: String) -> [CodeBuddyModelPromotion] {
        cachedPromotionsByInstanceID[instanceID] ?? []
    }

    func activePromotionLabel(for modelID: String, instanceID: String, at now: Date = Date()) -> String? {
        let promos = cachedPromotionsByInstanceID[instanceID] ?? []
        return Self.activePromotionLabel(for: modelID, in: promos, at: now, preferChinese: Locale.preferredLanguages.first?.hasPrefix("zh") ?? true)
    }

    // MARK: - OAuth Login Flow

    func startOAuthLogin(region: CodeBuddyAuthRegion) async throws -> CodeBuddyOAuthStartResult {
        let baseURL = region.billingBaseURL
        guard let url = URL(string: "\(baseURL)\(Self.apiPrefix)/auth/state?platform=workbuddy") else {
            throw CodeBuddyAccountError.invalidResponse("Invalid auth state URL")
        }
        var request = URLRequest(url: url)
        request.httpMethod = "POST"
        request.timeoutInterval = 20
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.setValue("application/json", forHTTPHeaderField: "Accept")
        request.httpBody = Data("{}".utf8)

        let (data, response) = try await performRequest(request)
        guard let http = response as? HTTPURLResponse,
              let root = try? JSONDecoder().decode(JSONValue.self, from: data) else {
            throw CodeBuddyAccountError.invalidResponse(L("Failed to start CodeBuddy login.", "无法发起 CodeBuddy 登录。"))
        }
        let payload = Self.envelopeData(from: root)
        guard let state = Self.firstNonEmptyString(in: payload, keys: ["state", "State"]) else {
            throw CodeBuddyAccountError.invalidResponse(L("Sign-in service did not return login state (HTTP \(http.statusCode)).", "登录服务未返回有效状态码（HTTP \(http.statusCode)）。"))
        }
        let authURLString = Self.firstNonEmptyString(in: payload, keys: ["authUrl", "auth_url", "url", "Url"])
            ?? "\(baseURL)/login?state=\(state.addingPercentEncoding(withAllowedCharacters: .urlQueryAllowed) ?? state)"
        guard let authURL = URL(string: authURLString) else {
            throw CodeBuddyAccountError.invalidResponse("Invalid auth URL")
        }

        let loginID = "cbo_\(UUID().uuidString.replacingOccurrences(of: "-", with: ""))"
        loginSessions[loginID] = InFlightLoginSession(
            region: region,
            baseURL: baseURL,
            state: state,
            expiresAt: Date().addingTimeInterval(TimeInterval(Self.loginTimeoutSeconds))
        )
        return CodeBuddyOAuthStartResult(
            loginID: loginID,
            verificationURI: authURL,
            expiresInSeconds: Self.loginTimeoutSeconds
        )
    }

    func pollOAuthLogin(loginID: String, instanceID: String) async -> CodeBuddyOAuthPollResult {
        guard let inFlight = loginSessions[loginID] else {
            return .failed(L("Sign-in session expired. Please start again.", "登录会话不存在或已过期，请重新发起。"))
        }
        if Date() > inFlight.expiresAt {
            loginSessions.removeValue(forKey: loginID)
            return .failed(L("Sign-in timed out. Please try again.", "登录超时，请重试。"))
        }

        guard let encodedState = inFlight.state.addingPercentEncoding(withAllowedCharacters: .urlQueryAllowed),
              let url = URL(string: "\(inFlight.baseURL)\(Self.apiPrefix)/auth/token?state=\(encodedState)") else {
            return .failed("Invalid poll URL")
        }
        var request = URLRequest(url: url)
        request.httpMethod = "GET"
        request.timeoutInterval = 15
        request.setValue("application/json", forHTTPHeaderField: "Accept")

        guard let (data, _) = try? await performRequest(request),
              let root = try? JSONDecoder().decode(JSONValue.self, from: data) else {
            return .pending
        }
        let code = root["code"]?.intValue ?? -1
        guard code == 0 || code == 200 else {
            return .pending
        }
        let tokenData = Self.envelopeData(from: root)
        guard let accessToken = Self.firstNonEmptyString(in: tokenData, keys: ["accessToken", "access_token", "AccessToken"]) else {
            return .pending
        }

        loginSessions.removeValue(forKey: loginID)
        let credential = await assembleCredential(
            baseURL: inFlight.baseURL,
            region: inFlight.region,
            accessToken: accessToken,
            tokenData: tokenData
        )
        do {
            try saveCredential(credential, for: instanceID)
            return .succeeded(credential)
        } catch {
            return .failed(error.localizedDescription)
        }
    }

    func cancelOAuthLogin(loginID: String) {
        loginSessions.removeValue(forKey: loginID)
    }

    private func assembleCredential(
        baseURL: String,
        region: CodeBuddyAuthRegion,
        accessToken: String,
        tokenData: JSONValue
    ) async -> CodeBuddyOAuthCredential {
        let domain = Self.firstNonEmptyString(in: tokenData, keys: ["domain", "Domain"])
            ?? (URL(string: baseURL)?.host ?? (region == .cn ? "codebuddy.cn" : "workbuddy.ai"))
        let refreshToken = Self.firstNonEmptyString(in: tokenData, keys: ["refreshToken", "refresh_token", "RefreshToken"]) ?? ""
        let expiresIn = tokenData["expiresIn"]?.doubleValue ?? tokenData["expires_in"]?.doubleValue ?? 0
        let expiresAtMs: Int64 = expiresIn > 0
            ? Int64((Date().timeIntervalSince1970 + expiresIn) * 1000)
            : 0
        let refreshExpiresIn = tokenData["refreshExpiresIn"]?.doubleValue ?? tokenData["refresh_expires_in"]?.doubleValue
        let refreshExpiresAtMs: Int64? = refreshExpiresIn.flatMap { $0 > 0 ? Int64((Date().timeIntervalSince1970 + $0) * 1000) : nil }

        var profile: JSONValue = .null
        for path in ["\(Self.apiPrefix)/account", "\(Self.apiPrefix)/login/account"] {
            guard let url = URL(string: "\(baseURL)\(path)") else { continue }
            var req = URLRequest(url: url)
            req.httpMethod = "GET"
            req.timeoutInterval = 15
            req.setValue("Bearer \(accessToken)", forHTTPHeaderField: "Authorization")
            req.setValue("application/json", forHTTPHeaderField: "Accept")
            req.setValue(domain, forHTTPHeaderField: "X-Domain")
            if let (data, _) = try? await performRequest(req),
               let root = try? JSONDecoder().decode(JSONValue.self, from: data) {
                let candidate = Self.envelopeData(from: root)
                if Self.firstNonEmptyString(in: candidate, keys: ["uid", "Uid", "userId", "UserID"]) != nil {
                    profile = candidate
                    break
                }
            }
        }

        let jwtClaims = Self.decodeJWTClaims(accessToken)
        let uid = Self.firstNonEmptyString(in: profile, keys: ["uid", "Uid", "userId", "UserID"])
            ?? Self.firstNonEmptyString(in: tokenData, keys: ["uid", "Uid", "userId", "UserID"])
            ?? jwtClaims.sub
            ?? "unknown"
        let nickname = Self.firstNonEmptyString(in: profile, keys: ["nickname", "nickName", "NickName", "name", "Name"])
            ?? jwtClaims.nickname
            ?? jwtClaims.preferredUsername
        let uin = Self.firstNonEmptyString(in: profile, keys: ["uin", "Uin"]) ?? jwtClaims.uin
        let enterpriseId = Self.firstNonEmptyString(in: profile, keys: ["enterpriseId", "enterprise_id", "EnterpriseId"])
            ?? Self.firstNonEmptyString(in: tokenData, keys: ["enterpriseId", "enterprise_id", "EnterpriseId"])

        return CodeBuddyOAuthCredential(
            accessToken: accessToken,
            refreshToken: refreshToken,
            expiresAtMs: expiresAtMs,
            refreshExpiresAtMs: refreshExpiresAtMs,
            domain: domain,
            uid: uid,
            nickname: nickname,
            uin: uin,
            enterpriseId: enterpriseId,
            updatedAt: Date()
        )
    }

    // MARK: - On-Demand Remote Fetch (Credits + Promotions)

    func fetchRemoteCreditsAndPromotions(
        for instanceID: String,
        now: Date = Date()
    ) async throws -> (credits: CodeBuddyCreditsSummary, promotions: [CodeBuddyModelPromotion]) {
        guard var cred = credential(for: instanceID) else {
            throw CodeBuddyAccountError.notAuthenticated
        }

        if Self.shouldRefreshToken(cred, now: now), !cred.refreshToken.isEmpty {
            if let refreshed = try? await refreshAccessToken(cred, now: now) {
                cred = refreshed
                try? saveCredential(refreshed, for: instanceID)
            }
        }

        let finalCred = cred
        let deviceID = loadStore().deviceID
        async let creditsTask = fetchCredits(credential: finalCred, deviceID: deviceID, now: now)
        async let promosTask = fetchPromotionsBestEffort(credential: finalCred, deviceID: deviceID)

        let credits = try await creditsTask
        let promotions = await promosTask
        cachedPromotionsByInstanceID[instanceID] = promotions
        return (credits, promotions)
    }

    // MARK: - WorkBuddy Daily Credits Check-In

    /// Automatically claims WorkBuddy daily credits at most once per Beijing calendar day
    /// when auto check-in is enabled and the instance is authenticated.
    func performAutoDailyCheckInIfNeeded(
        for instanceID: String,
        now: Date = Date()
    ) async -> CodeBuddyDailyCheckInResult? {
        guard let cred = credential(for: instanceID) else { return nil }
        let state = dailyCheckInState(for: instanceID)
        guard Self.shouldAttemptAutoDailyCheckIn(
            state: state,
            instanceID: instanceID,
            accountUID: cred.uid,
            now: now
        ) else { return nil }
        return try? await performDailyCheckIn(for: instanceID, now: now)
    }

    /// Claims WorkBuddy daily credits via `POST /v2/billing/meter/daily-checkin`.
    /// Deduplicates concurrent calls for the same `instanceID` via an in-flight task table.
    func performDailyCheckIn(
        for instanceID: String,
        now: Date = Date()
    ) async throws -> CodeBuddyDailyCheckInResult {
        if let existing = inFlightDailyCheckInTasks[instanceID] {
            return try await existing.task.value
        }
        guard credential(for: instanceID) != nil else {
            throw CodeBuddyAccountError.notAuthenticated
        }

        let taskID = UUID()
        let task = Task<CodeBuddyDailyCheckInResult, Error> {
            try await self.runDailyCheckIn(for: instanceID, now: now)
        }
        inFlightDailyCheckInTasks[instanceID] = InFlightDailyCheckIn(id: taskID, task: task)
        defer {
            if inFlightDailyCheckInTasks[instanceID]?.id == taskID {
                inFlightDailyCheckInTasks.removeValue(forKey: instanceID)
            }
        }
        return try await task.value
    }

    private func runDailyCheckIn(
        for instanceID: String,
        now: Date
    ) async throws -> CodeBuddyDailyCheckInResult {
        guard var cred = credential(for: instanceID) else {
            throw CodeBuddyAccountError.notAuthenticated
        }
        let originalUID = cred.uid

        if Self.shouldRefreshToken(cred, now: now), !cred.refreshToken.isEmpty {
            if let refreshed = try? await refreshAccessToken(cred, now: now) {
                if saveRefreshedCredentialIfStillCurrent(refreshed, originalUID: originalUID, for: instanceID) {
                    cred = refreshed
                } else {
                    throw CodeBuddyAccountError.notAuthenticated
                }
            }
        }

        let todayKey = Self.dailyCheckInDateKey(for: now)
        let deviceID = loadStore().deviceID

        do {
            let parsed = try await executeDailyCheckInRequest(
                credential: cred,
                originalUID: originalUID,
                instanceID: instanceID,
                deviceID: deviceID,
                now: now,
                allowTokenRefreshRetry: true
            )
            let message = Self.formatDailyCheckInMessage(parsed)
            guard let updatedState = updateDailyCheckInStateIfStillCurrent(
                originalUID: originalUID,
                for: instanceID,
                mutate: { state in
                    state.lastAttemptDateKey = todayKey
                    state.lastAttemptAt = now
                    state.lastCheckedInDateKey = todayKey
                    state.lastSucceeded = true
                    state.authFailureBlocked = false
                    state.lastStatusMessage = message
                    switch parsed {
                    case let .claimed(credits, streakDays):
                        state.lastClaimedAt = now
                        if let credits { state.lastRewardCredits = credits }
                        if let streakDays { state.streakDays = streakDays }
                    case let .alreadyCheckedIn(streakDays):
                        if let streakDays { state.streakDays = streakDays }
                    }
                }
            ) else {
                throw CodeBuddyAccountError.notAuthenticated
            }
            return CodeBuddyDailyCheckInResult(status: parsed, state: updatedState, message: message)
        } catch {
            let isAuthExpired: Bool
            if case CodeBuddyAccountError.tokenExpired = error {
                isAuthExpired = true
            } else {
                isAuthExpired = false
            }
            _ = updateDailyCheckInStateIfStillCurrent(
                originalUID: originalUID,
                for: instanceID,
                mutate: { state in
                    state.lastAttemptDateKey = todayKey
                    state.lastAttemptAt = now
                    state.lastSucceeded = false
                    if isAuthExpired {
                        state.authFailureBlocked = true
                    }
                    state.lastStatusMessage = error.localizedDescription
                }
            )
            throw error
        }
    }

    private func saveRefreshedCredentialIfStillCurrent(
        _ refreshed: CodeBuddyOAuthCredential,
        originalUID: String,
        for instanceID: String
    ) -> Bool {
        var store = loadStore()
        guard let current = store.credentialsByInstanceID[instanceID],
              current.uid == originalUID else {
            return false
        }
        store.credentialsByInstanceID[instanceID] = refreshed
        try? saveStore(store)
        return true
    }

    private func updateDailyCheckInStateIfStillCurrent(
        originalUID: String,
        for instanceID: String,
        mutate: (inout CodeBuddyDailyCheckInState) -> Void
    ) -> CodeBuddyDailyCheckInState? {
        var store = loadStore()
        guard let current = store.credentialsByInstanceID[instanceID],
              current.uid == originalUID else {
            return nil
        }
        var map = store.dailyCheckInByInstanceID ?? [:]
        var state = map[instanceID] ?? CodeBuddyDailyCheckInState()
        mutate(&state)
        map[instanceID] = state
        store.dailyCheckInByInstanceID = map
        try? saveStore(store)
        return state
    }

    private func executeDailyCheckInRequest(
        credential: CodeBuddyOAuthCredential,
        originalUID: String,
        instanceID: String,
        deviceID: String,
        now: Date,
        allowTokenRefreshRetry: Bool
    ) async throws -> CodeBuddyDailyCheckInResult.Status {
        let base = Self.billingBase(for: credential.domain)
        guard let url = URL(string: "\(base)/v2/billing/meter/daily-checkin") else {
            throw CodeBuddyAccountError.invalidResponse("Invalid daily check-in URL")
        }
        var request = URLRequest(url: url)
        request.httpMethod = "POST"
        request.timeoutInterval = 20
        Self.applyBillingHeaders(to: &request, credential: credential, deviceID: deviceID)
        request.httpBody = Data("{}".utf8)

        let (data, response) = try await performRequest(request)
        guard let http = response as? HTTPURLResponse else {
            throw CodeBuddyAccountError.invalidResponse(L("Invalid daily check-in response.", "每日积分领取接口响应格式无效。"))
        }

        if http.statusCode == 401 {
            if allowTokenRefreshRetry, !credential.refreshToken.isEmpty,
               let refreshed = try? await refreshAccessToken(credential, now: now) {
                guard saveRefreshedCredentialIfStillCurrent(refreshed, originalUID: originalUID, for: instanceID) else {
                    throw CodeBuddyAccountError.notAuthenticated
                }
                return try await executeDailyCheckInRequest(
                    credential: refreshed,
                    originalUID: originalUID,
                    instanceID: instanceID,
                    deviceID: deviceID,
                    now: now,
                    allowTokenRefreshRetry: false
                )
            }
            throw CodeBuddyAccountError.tokenExpired(L("CodeBuddy authorization expired. Please sign in again.", "CodeBuddy 授权已过期，请重新登录。"))
        }

        guard let root = try? JSONDecoder().decode(JSONValue.self, from: data) else {
            throw CodeBuddyAccountError.invalidResponse(
                L("Invalid daily check-in response (HTTP \(http.statusCode)).", "每日积分领取接口响应格式无效（HTTP \(http.statusCode)）。")
            )
        }

        if root["code"]?.intValue == 401 {
            if allowTokenRefreshRetry, !credential.refreshToken.isEmpty,
               let refreshed = try? await refreshAccessToken(credential, now: now) {
                guard saveRefreshedCredentialIfStillCurrent(refreshed, originalUID: originalUID, for: instanceID) else {
                    throw CodeBuddyAccountError.notAuthenticated
                }
                return try await executeDailyCheckInRequest(
                    credential: refreshed,
                    originalUID: originalUID,
                    instanceID: instanceID,
                    deviceID: deviceID,
                    now: now,
                    allowTokenRefreshRetry: false
                )
            }
            throw CodeBuddyAccountError.tokenExpired(L("CodeBuddy authorization expired. Please sign in again.", "CodeBuddy 授权已过期，请重新登录。"))
        }

        return try Self.parseDailyCheckInResponse(from: root, statusCode: http.statusCode)
    }

    private func refreshAccessToken(_ cred: CodeBuddyOAuthCredential, now: Date) async throws -> CodeBuddyOAuthCredential {
        let base = Self.chatBase(for: cred.domain)
        guard let url = URL(string: "\(base)\(Self.apiPrefix)/auth/token/refresh") else {
            throw CodeBuddyAccountError.invalidResponse("Invalid refresh URL")
        }
        var request = URLRequest(url: url)
        request.httpMethod = "POST"
        request.timeoutInterval = 20
        request.setValue("Bearer \(cred.accessToken)", forHTTPHeaderField: "Authorization")
        request.setValue("application/json", forHTTPHeaderField: "Accept")
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.setValue(cred.refreshToken, forHTTPHeaderField: "X-Refresh-Token")
        request.setValue("workbuddy", forHTTPHeaderField: "X-Auth-Refresh-Source")
        if !cred.uid.isEmpty { request.setValue(cred.uid, forHTTPHeaderField: "X-User-Id") }
        if !cred.domain.isEmpty { request.setValue(cred.domain, forHTTPHeaderField: "X-Domain") }
        if let enterpriseId = ProviderInstanceConfig.nonEmpty(cred.enterpriseId) {
            request.setValue(enterpriseId, forHTTPHeaderField: "X-Enterprise-Id")
        }

        let (data, response) = try await performRequest(request)
        guard let http = response as? HTTPURLResponse,
              (200..<300).contains(http.statusCode),
              let root = try? JSONDecoder().decode(JSONValue.self, from: data),
              root["code"]?.intValue == 0 else {
            throw CodeBuddyAccountError.tokenExpired(L("CodeBuddy session expired. Please sign in again.", "CodeBuddy 授权已失效，请重新登录。"))
        }
        let payload = Self.envelopeData(from: root)
        guard let newToken = Self.firstNonEmptyString(in: payload, keys: ["accessToken", "access_token"]) else {
            throw CodeBuddyAccountError.tokenExpired(L("CodeBuddy token refresh failed. Please sign in again.", "CodeBuddy 令牌刷新失败，请重新登录。"))
        }
        var updated = cred
        updated.accessToken = newToken
        if let nextRefresh = Self.firstNonEmptyString(in: payload, keys: ["refreshToken", "refresh_token"]) {
            updated.refreshToken = nextRefresh
        }
        if let expiresIn = payload["expiresIn"]?.doubleValue, expiresIn > 0 {
            updated.expiresAtMs = Int64((now.timeIntervalSince1970 + expiresIn) * 1000)
        }
        if let nextDomain = Self.firstNonEmptyString(in: payload, keys: ["domain"]) {
            updated.domain = nextDomain
        }
        updated.updatedAt = now
        return updated
    }

    private func fetchCredits(
        credential: CodeBuddyOAuthCredential,
        deviceID: String,
        now: Date
    ) async throws -> CodeBuddyCreditsSummary {
        let base = Self.billingBase(for: credential.domain)
        if credential.isEnterprise {
            guard let url = URL(string: "\(base)/billing/meter/get-enterprise-user-usage") else {
                throw CodeBuddyAccountError.invalidResponse("Invalid enterprise billing URL")
            }
            var request = URLRequest(url: url)
            request.httpMethod = "POST"
            request.timeoutInterval = 20
            Self.applyBillingHeaders(to: &request, credential: credential, deviceID: deviceID)
            request.httpBody = Data("{}".utf8)

            let (data, response) = try await performRequest(request)
            guard let http = response as? HTTPURLResponse,
                  let root = try? JSONDecoder().decode(JSONValue.self, from: data) else {
                throw CodeBuddyAccountError.invalidResponse(L("Invalid enterprise credit response.", "企业积分接口响应格式无效。"))
            }
            if http.statusCode == 401 || root["code"]?.intValue == 401 {
                throw CodeBuddyAccountError.tokenExpired(L("CodeBuddy authorization expired. Please sign in again.", "CodeBuddy 授权已过期，请重新登录。"))
            }
            guard (200..<300).contains(http.statusCode), root["code"]?.intValue == 0,
                  let summary = Self.parseEnterpriseCredits(from: root, now: now) else {
                let msg = root["message"]?.stringValue ?? root["msg"]?.stringValue ?? "HTTP \(http.statusCode)"
                throw CodeBuddyAccountError.networkFailure(L("Enterprise credits query failed: \(msg)", "企业积分查询失败：\(msg)"))
            }
            return summary
        } else {
            guard let url = URL(string: "\(base)/v2/billing/meter/get-user-resource") else {
                throw CodeBuddyAccountError.invalidResponse("Invalid personal billing URL")
            }
            var request = URLRequest(url: url)
            request.httpMethod = "POST"
            request.timeoutInterval = 20
            Self.applyBillingHeaders(to: &request, credential: credential, deviceID: deviceID)

            let formatter = DateFormatter()
            formatter.locale = Locale(identifier: "en_US_POSIX")
            formatter.dateFormat = "yyyy-MM-dd HH:mm:ss"
            let begin = formatter.string(from: now)
            let end = formatter.string(from: now.addingTimeInterval(365 * 101 * 24 * 3600))
            let bodyDict: [String: Any] = [
                "PageNumber": 1,
                "PageSize": 100,
                "ProductCode": "p_tcaca",
                "Status": [0, 3],
                "PackageEndTimeRangeBegin": begin,
                "PackageEndTimeRangeEnd": end,
            ]
            request.httpBody = try? JSONSerialization.data(withJSONObject: bodyDict)

            let (data, response) = try await performRequest(request)
            guard let http = response as? HTTPURLResponse,
                  let root = try? JSONDecoder().decode(JSONValue.self, from: data) else {
                throw CodeBuddyAccountError.invalidResponse(L("Invalid personal credit response.", "个人积分接口响应格式无效。"))
            }
            if http.statusCode == 401 || root["code"]?.intValue == 401 {
                throw CodeBuddyAccountError.tokenExpired(L("CodeBuddy authorization expired. Please sign in again.", "CodeBuddy 授权已过期，请重新登录。"))
            }
            guard (200..<300).contains(http.statusCode), root["code"]?.intValue == 0 else {
                let msg = root["message"]?.stringValue ?? root["msg"]?.stringValue ?? "HTTP \(http.statusCode)"
                throw CodeBuddyAccountError.networkFailure(L("Credits query failed: \(msg)", "积分查询失败：\(msg)"))
            }
            return Self.parsePersonalCredits(from: root, now: now)
        }
    }

    private func fetchPromotionsBestEffort(
        credential: CodeBuddyOAuthCredential,
        deviceID: String
    ) async -> [CodeBuddyModelPromotion] {
        let base = Self.billingBase(for: credential.domain)
        guard let url = URL(string: "\(base)/v3/config") else { return [] }
        var request = URLRequest(url: url)
        request.httpMethod = "GET"
        request.timeoutInterval = 15
        request.setValue("Bearer \(credential.accessToken)", forHTTPHeaderField: "Authorization")
        request.setValue("application/json", forHTTPHeaderField: "Accept")
        request.setValue("WorkBuddy/\(Self.appVersion) WorkBuddy/\(Self.appVersion) CLI/2.161.0", forHTTPHeaderField: "User-Agent")
        request.setValue("WorkBuddy", forHTTPHeaderField: "X-Product")
        if !credential.uid.isEmpty { request.setValue(credential.uid, forHTTPHeaderField: "X-User-Id") }
        if !credential.domain.isEmpty { request.setValue(credential.domain, forHTTPHeaderField: "X-Domain") }
        if let enterpriseId = ProviderInstanceConfig.nonEmpty(credential.enterpriseId) {
            request.setValue(enterpriseId, forHTTPHeaderField: "X-Enterprise-Id")
        }
        request.setValue(deviceID, forHTTPHeaderField: "X-Device-Id")

        guard let (data, response) = try? await performRequest(request),
              let http = response as? HTTPURLResponse,
              (200..<300).contains(http.statusCode),
              let root = try? JSONDecoder().decode(JSONValue.self, from: data) else {
            return []
        }
        return Self.parsePromotions(from: root)
    }

    private func performRequest(_ request: URLRequest) async throws -> (Data, URLResponse) {
        do {
            return try await session.data(for: request)
        } catch {
            throw CodeBuddyAccountError.networkFailure(error.localizedDescription)
        }
    }

    // MARK: - Pure Static Parsers & Helpers

    static func dailyCheckInDateKey(for date: Date = Date()) -> String {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(identifier: "Asia/Shanghai") ?? .current
        let comps = calendar.dateComponents([.year, .month, .day], from: date)
        let y = comps.year ?? 1970
        let m = comps.month ?? 1
        let d = comps.day ?? 1
        return String(format: "%04d-%02d-%02d", y, m, d)
    }

    static func beijingSecondsSinceMidnight(for date: Date = Date()) -> Int {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(identifier: "Asia/Shanghai") ?? .current
        let comps = calendar.dateComponents([.hour, .minute, .second], from: date)
        return (comps.hour ?? 0) * 3600 + (comps.minute ?? 0) * 60 + (comps.second ?? 0)
    }

    /// Deterministic per-account, per-instance, per-day random trigger time in Beijing time within [09:00:00, 09:59:59].
    static func dailyCheckInScheduledSecondsInDay(
        instanceID: String,
        accountUID: String = "",
        dateKey: String
    ) -> Int {
        let seed = "codebuddy-daily-checkin:\(instanceID):\(accountUID):\(dateKey)"
        let digest = SHA256.hash(data: Data(seed.utf8))
        var value: UInt64 = 0
        for byte in digest.prefix(8) {
            value = (value << 8) | UInt64(byte)
        }
        let offsetSeconds = Int(value % 3600)
        return 9 * 3600 + offsetSeconds
    }

    static func dailyCheckInScheduledTimeLabel(
        instanceID: String,
        accountUID: String = "",
        now: Date = Date()
    ) -> String {
        let dateKey = dailyCheckInDateKey(for: now)
        let totalSeconds = dailyCheckInScheduledSecondsInDay(
            instanceID: instanceID,
            accountUID: accountUID,
            dateKey: dateKey
        )
        let hour = totalSeconds / 3600
        let minute = (totalSeconds % 3600) / 60
        return String(format: "%02d:%02d", hour, minute)
    }

    static func shouldAttemptAutoDailyCheckIn(
        state: CodeBuddyDailyCheckInState,
        instanceID: String = "",
        accountUID: String = "",
        now: Date = Date(),
        retryCooldownSeconds: TimeInterval = 1800
    ) -> Bool {
        guard state.autoCheckInEnabled, !state.authFailureBlocked else { return false }
        let todayKey = dailyCheckInDateKey(for: now)
        if state.lastCheckedInDateKey == todayKey {
            return false
        }
        let scheduledSeconds = dailyCheckInScheduledSecondsInDay(
            instanceID: instanceID,
            accountUID: accountUID,
            dateKey: todayKey
        )
        let currentSeconds = beijingSecondsSinceMidnight(for: now)
        guard currentSeconds >= scheduledSeconds else {
            return false
        }
        if state.lastAttemptDateKey == todayKey,
           let lastAttemptAt = state.lastAttemptAt,
           now.timeIntervalSince(lastAttemptAt) < retryCooldownSeconds {
            return false
        }
        return true
    }

    static func parseDailyCheckInResponse(
        from root: JSONValue,
        statusCode: Int
    ) throws -> CodeBuddyDailyCheckInResult.Status {
        guard root.objectValue != nil else {
            throw CodeBuddyAccountError.invalidResponse(
                L("Invalid daily check-in response (HTTP \(statusCode)).", "每日积分领取接口响应格式无效（HTTP \(statusCode)）。")
            )
        }

        let rawCodeValue = root["code"]
        let hasCodeField = rawCodeValue != nil && rawCodeValue != .null
        let code: Int?
        if let intCode = rawCodeValue?.intValue {
            code = intCode
        } else if let strCode = rawCodeValue?.stringValue?.trimmingCharacters(in: .whitespacesAndNewlines),
                  let parsedInt = Int(strCode) {
            code = parsedInt
        } else {
            code = nil
        }

        let rawErrorValue = root["error"]
        let hasExplicitError: Bool = {
            if root["success"]?.boolValue == false { return true }
            guard let errVal = rawErrorValue, errVal != .null else { return false }
            if case .bool(false) = errVal { return false }
            if let s = errVal.stringValue?.trimmingCharacters(in: .whitespacesAndNewlines), s.isEmpty {
                return false
            }
            return true
        }()

        let rawMsg = firstNonEmptyString(in: root, keys: ["msg", "message", "error"])
            ?? (rawErrorValue?.objectValue.flatMap { _ in
                firstNonEmptyString(in: rawErrorValue ?? .null, keys: ["message", "msg", "detail", "code"])
            })
            ?? (hasCodeField && code == nil ? rawCodeValue?.stringValue?.trimmingCharacters(in: .whitespacesAndNewlines) : nil)
            ?? ""
        let lowerMsg = rawMsg.lowercased()
        let data = envelopeData(from: root)

        let streakDays = data["streak_days"]?.intValue
            ?? data["streakDays"]?.intValue
            ?? data["continuous_days"]?.intValue
            ?? data["continuousDays"]?.intValue
            ?? data["checkInDays"]?.intValue

        let rewardCredits = data["credit"]?.doubleValue
            ?? data["credits"]?.doubleValue
            ?? data["reward_credit"]?.doubleValue
            ?? data["rewardCredit"]?.doubleValue
            ?? data["amount"]?.doubleValue

        let alreadyFlag = data["alreadyCheckedIn"]?.boolValue == true
            || data["already_checked_in"]?.boolValue == true
            || data["checkedIn"]?.boolValue == true
            || data["checked_in"]?.boolValue == true

        let msgIndicatesAlready = rawMsg.contains("已签到")
            || rawMsg.contains("已领取")
            || lowerMsg.contains("already checked")
            || lowerMsg.contains("already claimed")
            || lowerMsg.contains("checked in today")

        let isServerOrAuthFailure = statusCode >= 500 || statusCode == 401 || statusCode == 403
        if !isServerOrAuthFailure, (code == 10001 || msgIndicatesAlready) {
            return .alreadyCheckedIn(streakDays: streakDays)
        }

        if (200..<300).contains(statusCode), !hasExplicitError {
            if hasCodeField {
                if code == 0 {
                    if alreadyFlag && (rewardCredits == nil || rewardCredits == 0) {
                        return .alreadyCheckedIn(streakDays: streakDays)
                    }
                    return .claimed(credits: rewardCredits, streakDays: streakDays)
                }
            } else {
                let hasPositiveSuccessSignal = root["success"]?.boolValue == true
                    || root["data"]?.objectValue != nil
                    || root["Data"]?.objectValue != nil
                    || rewardCredits != nil
                    || streakDays != nil
                    || alreadyFlag
                if hasPositiveSuccessSignal {
                    if alreadyFlag && (rewardCredits == nil || rewardCredits == 0) {
                        return .alreadyCheckedIn(streakDays: streakDays)
                    }
                    return .claimed(credits: rewardCredits, streakDays: streakDays)
                }
            }
        }

        let detail = rawMsg.isEmpty ? "HTTP \(statusCode)" : rawMsg
        throw CodeBuddyAccountError.networkFailure(
            L("Daily check-in failed: \(detail)", "每日积分领取失败：\(detail)")
        )
    }

    static func formatDailyCheckInMessage(_ status: CodeBuddyDailyCheckInResult.Status) -> String {
        switch status {
        case let .claimed(credits, streakDays):
            var parts: [String] = []
            if let credits, credits > 0 {
                let formatted = credits.rounded() == credits
                    ? String(Int(credits))
                    : String(format: "%.1f", credits)
                parts.append(L("Claimed +\(formatted) credits today", "今日已领取 +\(formatted) 积分"))
            } else {
                parts.append(L("Claimed daily credits today", "今日积分已领取"))
            }
            if let streakDays, streakDays > 0 {
                parts.append(L("\(streakDays)-day streak", "连续 \(streakDays) 天"))
            }
            return parts.joined(separator: " · ")
        case let .alreadyCheckedIn(streakDays):
            if let streakDays, streakDays > 0 {
                return L("Already claimed today · \(streakDays)-day streak", "今日已领取 · 连续 \(streakDays) 天")
            }
            return L("Already claimed today", "今日已领取")
        }
    }

    static func isGlobalDomain(_ domain: String) -> Bool {
        let lower = domain.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        return lower == "workbuddy.ai" || lower.hasSuffix(".workbuddy.ai")
            || lower == "codebuddy.ai" || lower.hasSuffix(".codebuddy.ai")
    }

    static func billingBase(for domain: String) -> String {
        let lower = domain.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        if lower == "codebuddy.ai" || lower.hasSuffix(".codebuddy.ai") {
            return globalCodeBuddyBase
        }
        if isGlobalDomain(lower) {
            return globalWorkBuddyBase
        }
        return cnBillingBase
    }

    static func chatBase(for domain: String) -> String {
        if isGlobalDomain(domain) {
            return billingBase(for: domain)
        }
        return cnChatBase
    }

    private static func shouldRefreshToken(_ cred: CodeBuddyOAuthCredential, now: Date) -> Bool {
        guard cred.expiresAtMs > 0 else { return false }
        let expiryDate = Date(timeIntervalSince1970: TimeInterval(cred.expiresAtMs) / 1000.0)
        return expiryDate.timeIntervalSince(now) <= 300
    }

    private static func applyBillingHeaders(
        to request: inout URLRequest,
        credential: CodeBuddyOAuthCredential,
        deviceID: String
    ) {
        let origin = billingBase(for: credential.domain)
        request.setValue("Bearer \(credential.accessToken)", forHTTPHeaderField: "Authorization")
        request.setValue("application/json", forHTTPHeaderField: "Accept")
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.setValue("WorkBuddy/\(appVersion)", forHTTPHeaderField: "User-Agent")
        request.setValue("XMLHttpRequest", forHTTPHeaderField: "X-Requested-With")
        request.setValue("1", forHTTPHeaderField: "X-CodeBuddy-Request")
        request.setValue(origin, forHTTPHeaderField: "Origin")
        request.setValue("\(origin)/", forHTTPHeaderField: "Referer")
        request.setValue("WorkBuddy", forHTTPHeaderField: "X-Product")
        request.setValue(deviceID, forHTTPHeaderField: "X-Device-Id")
        if !credential.uid.isEmpty { request.setValue(credential.uid, forHTTPHeaderField: "X-User-Id") }
        if !credential.domain.isEmpty { request.setValue(credential.domain, forHTTPHeaderField: "X-Domain") }
        if let enterpriseId = ProviderInstanceConfig.nonEmpty(credential.enterpriseId) {
            request.setValue(enterpriseId, forHTTPHeaderField: "X-Enterprise-Id")
            request.setValue(enterpriseId, forHTTPHeaderField: "X-Tenant-Id")
        }
    }

    static func parseEnterpriseCredits(from root: JSONValue, now: Date = Date()) -> CodeBuddyCreditsSummary? {
        let data = envelopeData(from: root)
        let inner = data["Data"]?.objectValue != nil ? (data["Data"] ?? data) : data
        guard let limit = inner["limitNum"]?.doubleValue, limit.isFinite,
              let used = inner["credit"]?.doubleValue, used.isFinite else {
            return nil
        }
        let remain = max(0, limit - used)
        let refreshAt = inner["cycleResetTime"]?.stringValue.flatMap(parseUpstreamDate)
        let pkg = CodeBuddyCreditPackage(
            packageName: L("Enterprise Credits", "企业积分"),
            remain: remain,
            size: limit,
            isMonthly: true,
            refreshAt: refreshAt,
            expiresAt: nil
        )
        return CodeBuddyCreditsSummary(
            total: remain,
            expiringSoon: 0,
            packages: [pkg],
            fetchedAt: now,
            isEnterprise: true
        )
    }

    static func parsePersonalCredits(from root: JSONValue, now: Date = Date()) -> CodeBuddyCreditsSummary {
        let data = envelopeData(from: root)
        let accounts = data["Response"]?["Data"]?["Accounts"]?.arrayValue
            ?? data["Data"]?["Accounts"]?.arrayValue
            ?? data["Accounts"]?.arrayValue
            ?? []

        var total = 0.0
        var expiringSoon = 0.0
        var packages: [CodeBuddyCreditPackage] = []

        for item in accounts {
            let capacityType = item["CapacityType"]?.intValue ?? 0
            let isMonthly = capacityType == 4

            func precise(_ key: String) -> Double {
                if let str = item["\(key)Precise"]?.stringValue, let val = Double(str), val.isFinite {
                    return val
                }
                if let num = item["\(key)Precise"]?.doubleValue, num.isFinite {
                    return num
                }
                return item[key]?.doubleValue ?? 0
            }

            let size = precise("CycleCapacitySize") > 0 ? precise("CycleCapacitySize") : precise("CapacitySize")
            let hasCycle = item["CycleCapacityRemain"] != nil || item["CycleCapacityRemainPrecise"] != nil
            let remain = max(0, hasCycle ? precise("CycleCapacityRemain") : precise("CapacityRemain"))

            let cycleEnd = item["CycleEndTime"]?.stringValue.flatMap(parseUpstreamDate)
            let expiresAt = isMonthly ? nil : (item["ExpiredTime"]?.stringValue.flatMap(parseUpstreamDate) ?? cycleEnd)
            let refreshAt = isMonthly ? cycleEnd?.addingTimeInterval(1) : nil

            if !isMonthly {
                if remain <= 0 { continue }
                if let expiresAt, expiresAt <= now { continue }
            }

            total += remain
            if let expiresAt, expiresAt.timeIntervalSince(now) <= soonWindowSeconds {
                expiringSoon += remain
            }
            let pkgName = item["PackageName"]?.stringValue ?? L("Credit Package", "积分包")
            packages.append(CodeBuddyCreditPackage(
                packageName: pkgName,
                remain: remain,
                size: size,
                isMonthly: isMonthly,
                refreshAt: refreshAt,
                expiresAt: expiresAt
            ))
        }

        return CodeBuddyCreditsSummary(
            total: total,
            expiringSoon: expiringSoon,
            packages: packages,
            fetchedAt: now,
            isEnterprise: false
        )
    }

    static func parsePromotions(from root: JSONValue) -> [CodeBuddyModelPromotion] {
        let data = envelopeData(from: root)
        let promoEntries = (data["modelPromotions"]?.arrayValue ?? []) + (data["modelTiers"]?.arrayValue ?? [])
        var results: [CodeBuddyModelPromotion] = []

        for entry in promoEntries {
            if let enabled = entry["enabled"]?.boolValue, !enabled { continue }
            guard let rawIDs = entry["modelIds"]?.arrayValue else { continue }
            let modelIDs = Set(rawIDs.compactMap { $0.stringValue?.trimmingCharacters(in: .whitespacesAndNewlines) }.filter { !$0.isEmpty })
            guard !modelIDs.isEmpty else { continue }

            let badge = entry["badge"] ?? .null
            guard let labelZh = firstNonEmptyString(in: badge, keys: ["shortLabel", "label", "labelEn"]) else { continue }
            let labelEn = firstNonEmptyString(in: badge, keys: ["shortLabelEn", "labelEn", "label"]) ?? labelZh
            let id = entry["id"]?.stringValue ?? "\(labelZh)-\(modelIDs.sorted().joined(separator: ","))"
            let priority = entry["priority"]?.intValue ?? 0

            let schedule = entry["schedule"] ?? .null
            let timeZoneID = schedule["timezone"]?.stringValue ?? "Asia/Shanghai"
            let validFrom = schedule["validFrom"]?.stringValue.flatMap(parseUpstreamDate)
            let validUntil = schedule["validUntil"]?.stringValue.flatMap(parseUpstreamDate)
            let dailyWindows = parseDailyWindows(schedule["daily"] ?? .null)

            results.append(CodeBuddyModelPromotion(
                id: id,
                modelIDs: modelIDs,
                labelZh: labelZh,
                labelEn: labelEn,
                priority: priority,
                timeZoneID: timeZoneID,
                validFrom: validFrom,
                validUntil: validUntil,
                dailyWindows: dailyWindows
            ))
        }

        return results.sorted { $0.priority > $1.priority }
    }

    static func activePromotionLabel(
        for modelID: String,
        in promotions: [CodeBuddyModelPromotion],
        at now: Date = Date(),
        preferChinese: Bool = true
    ) -> String? {
        let lowerModelID = modelID.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard !lowerModelID.isEmpty else { return nil }

        let matching = promotions.filter { promo in
            guard promo.modelIDs.contains(where: { $0.lowercased() == lowerModelID }) else { return false }
            if let from = promo.validFrom, now < from { return false }
            if let until = promo.validUntil, now >= until { return false }
            if !promo.dailyWindows.isEmpty {
                return promo.dailyWindows.contains { isTimeInDailyWindow(now: now, timeZoneID: promo.timeZoneID, window: $0) }
            }
            return true
        }
        guard let best = matching.max(by: { $0.priority < $1.priority }) else { return nil }
        return preferChinese ? best.labelZh : best.labelEn
    }

    private static func isTimeInDailyWindow(now: Date, timeZoneID: String, window: CodeBuddyPromoDailyWindow) -> Bool {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(identifier: timeZoneID) ?? TimeZone(identifier: "Asia/Shanghai") ?? .current
        let comps = calendar.dateComponents([.hour, .minute], from: now)
        let currentMinutes = (comps.hour ?? 0) * 60 + (comps.minute ?? 0)
        if window.startMinutes <= window.endMinutes {
            return currentMinutes >= window.startMinutes && currentMinutes < window.endMinutes
        } else {
            return currentMinutes >= window.startMinutes || currentMinutes < window.endMinutes
        }
    }

    private static func parseDailyWindows(_ value: JSONValue) -> [CodeBuddyPromoDailyWindow] {
        guard value != .null else { return [] }
        if let arr = value.arrayValue {
            return arr.compactMap { parseSingleDailyWindow($0) }
        }
        return parseSingleDailyWindow(value).map { [$0] } ?? []
    }

    private static func parseSingleDailyWindow(_ value: JSONValue) -> CodeBuddyPromoDailyWindow? {
        guard value != .null else { return nil }
        let startStr = value["start"]?.stringValue ?? value["from"]?.stringValue
        let endStr = value["end"]?.stringValue ?? value["to"]?.stringValue
        guard let s = startStr.flatMap(parseClockMinutes),
              let e = endStr.flatMap(parseClockMinutes) else {
            return nil
        }
        return CodeBuddyPromoDailyWindow(startMinutes: s, endMinutes: e)
    }

    private static func parseClockMinutes(_ text: String) -> Int? {
        let parts = text.trimmingCharacters(in: .whitespacesAndNewlines).split(separator: ":")
        guard parts.count >= 2,
              let h = Int(parts[0]), (0...23).contains(h),
              let m = Int(parts[1]), (0...59).contains(m) else {
            return nil
        }
        return h * 60 + m
    }

    private static func parseUpstreamDate(_ raw: String) -> Date? {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }
        let iso = ISO8601DateFormatter()
        iso.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        if let d = iso.date(from: trimmed) { return d }
        iso.formatOptions = [.withInternetDateTime]
        if let d = iso.date(from: trimmed) { return d }

        let df = DateFormatter()
        df.locale = Locale(identifier: "en_US_POSIX")
        df.timeZone = TimeZone(identifier: "Asia/Shanghai")
        df.dateFormat = "yyyy-MM-dd HH:mm:ss"
        return df.date(from: trimmed)
    }

    private static func envelopeData(from root: JSONValue) -> JSONValue {
        if let data = root["data"], data != .null { return data }
        if let data = root["Data"], data != .null { return data }
        return root
    }

    private static func firstNonEmptyString(in obj: JSONValue, keys: [String]) -> String? {
        for key in keys {
            if let s = obj[key]?.stringValue?.trimmingCharacters(in: .whitespacesAndNewlines), !s.isEmpty {
                return s
            }
        }
        return nil
    }

    private struct JWTClaims {
        var sub: String?
        var nickname: String?
        var uin: String?
        var preferredUsername: String?
    }

    private static func decodeJWTClaims(_ token: String) -> JWTClaims {
        let parts = token.split(separator: ".")
        guard parts.count >= 2 else { return JWTClaims() }
        var base64 = String(parts[1])
            .replacingOccurrences(of: "-", with: "+")
            .replacingOccurrences(of: "_", with: "/")
        let rem = base64.count % 4
        if rem > 0 {
            base64 += String(repeating: "=", count: 4 - rem)
        }
        guard let data = Data(base64Encoded: base64),
              let json = try? JSONDecoder().decode(JSONValue.self, from: data) else {
            return JWTClaims()
        }
        return JWTClaims(
            sub: firstNonEmptyString(in: json, keys: ["sub", "Sub"]),
            nickname: firstNonEmptyString(in: json, keys: ["nickname", "NickName"]),
            uin: firstNonEmptyString(in: json, keys: ["uin", "Uin"]),
            preferredUsername: firstNonEmptyString(in: json, keys: ["preferred_username", "preferredUsername", "PreferredUsername"])
        )
    }
}
