import Foundation
import XCTest
@testable import DifKit

private final class CodeBuddyStubURLProtocol: URLProtocol, @unchecked Sendable {
    nonisolated(unsafe) static var handler: (@Sendable (URLRequest) throws -> (HTTPURLResponse, Data))?

    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

    override func startLoading() {
        guard let handler = Self.handler else {
            client?.urlProtocol(self, didFailWithError: URLError(.badURL))
            return
        }
        do {
            let (resp, data) = try handler(request)
            client?.urlProtocol(self, didReceive: resp, cacheStoragePolicy: .notAllowed)
            client?.urlProtocol(self, didLoad: data)
            client?.urlProtocolDidFinishLoading(self)
        } catch {
            client?.urlProtocol(self, didFailWithError: error)
        }
    }

    override func stopLoading() {}
}

final class CodeBuddyDailyCheckInAndQuestionCardTests: XCTestCase {
    override func tearDown() {
        CodeBuddyStubURLProtocol.handler = nil
        super.tearDown()
    }

    private func decodeJSON(_ text: String) throws -> JSONValue {
        try JSONDecoder().decode(JSONValue.self, from: Data(text.utf8))
    }

    private func makeStubSession() -> URLSession {
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [CodeBuddyStubURLProtocol.self]
        return URLSession(configuration: config)
    }

    private func makeCredential(uid: String = "u-1") -> CodeBuddyOAuthCredential {
        CodeBuddyOAuthCredential(
            accessToken: "tok-old",
            refreshToken: "ref-1",
            expiresAtMs: Int64((Date().timeIntervalSince1970 + 3600) * 1000),
            refreshExpiresAtMs: nil,
            domain: "codebuddy.cn",
            uid: uid,
            nickname: "Tester",
            uin: nil,
            enterpriseId: nil,
            updatedAt: Date()
        )
    }

    func testParseDailyCheckInEdgeCases() throws {
        let claimedJSON = try decodeJSON(#"{"code":0,"msg":"OK","data":{"credit":100,"streak_days":3}}"#)
        let claimed = try CodeBuddyAccountService.parseDailyCheckInResponse(from: claimedJSON, statusCode: 200)
        XCTAssertEqual(claimed, .claimed(credits: 100, streakDays: 3))

        let alreadyByCodeJSON = try decodeJSON(#"{"code":10001,"msg":"今天已签到，请明天再来","data":{"streak_days":3}}"#)
        let alreadyByCode = try CodeBuddyAccountService.parseDailyCheckInResponse(from: alreadyByCodeJSON, statusCode: 200)
        XCTAssertEqual(alreadyByCode, .alreadyCheckedIn(streakDays: 3))

        // HTTP 500 with code 10001 must NOT be treated as alreadyCheckedIn
        XCTAssertThrowsError(try CodeBuddyAccountService.parseDailyCheckInResponse(from: alreadyByCodeJSON, statusCode: 500))

        // Non-object JSON (null / array / bool) must fail
        XCTAssertThrowsError(try CodeBuddyAccountService.parseDailyCheckInResponse(from: try decodeJSON("null"), statusCode: 200))
        XCTAssertThrowsError(try CodeBuddyAccountService.parseDailyCheckInResponse(from: try decodeJSON("[]"), statusCode: 200))
        XCTAssertThrowsError(try CodeBuddyAccountService.parseDailyCheckInResponse(from: try decodeJSON("true"), statusCode: 200))

        // Explicit error, object error, non-integer code, or empty object must fail
        XCTAssertThrowsError(try CodeBuddyAccountService.parseDailyCheckInResponse(from: try decodeJSON(#"{"success":false,"msg":"failed"}"#), statusCode: 200))
        XCTAssertThrowsError(try CodeBuddyAccountService.parseDailyCheckInResponse(from: try decodeJSON(#"{"error":"bad_request"}"#), statusCode: 200))
        XCTAssertThrowsError(try CodeBuddyAccountService.parseDailyCheckInResponse(from: try decodeJSON(#"{"error":{"message":"denied"}}"#), statusCode: 200))
        XCTAssertThrowsError(try CodeBuddyAccountService.parseDailyCheckInResponse(from: try decodeJSON(#"{"code":"ERR_LIMIT","msg":"rate limited"}"#), statusCode: 200))
        XCTAssertThrowsError(try CodeBuddyAccountService.parseDailyCheckInResponse(from: try decodeJSON(#"{}"#), statusCode: 200))
    }

    func testShouldAttemptAutoDailyCheckInAcrossDayBoundaryCooldownAndAuthBlock() {
        let now = Date(timeIntervalSince1970: 1_770_000_000)
        let todayKey = CodeBuddyAccountService.dailyCheckInDateKey(for: now)

        var state = CodeBuddyDailyCheckInState(autoCheckInEnabled: false)
        XCTAssertFalse(CodeBuddyAccountService.shouldAttemptAutoDailyCheckIn(state: state, now: now))

        state.autoCheckInEnabled = true
        XCTAssertTrue(CodeBuddyAccountService.shouldAttemptAutoDailyCheckIn(state: state, now: now))

        state.authFailureBlocked = true
        XCTAssertFalse(CodeBuddyAccountService.shouldAttemptAutoDailyCheckIn(state: state, now: now))
        state.authFailureBlocked = false

        state.lastAttemptDateKey = todayKey
        state.lastAttemptAt = now.addingTimeInterval(-600)
        XCTAssertFalse(CodeBuddyAccountService.shouldAttemptAutoDailyCheckIn(state: state, now: now))

        state.lastAttemptAt = now.addingTimeInterval(-1900)
        XCTAssertTrue(CodeBuddyAccountService.shouldAttemptAutoDailyCheckIn(state: state, now: now))

        state.lastCheckedInDateKey = todayKey
        XCTAssertFalse(CodeBuddyAccountService.shouldAttemptAutoDailyCheckIn(state: state, now: now))

        let tomorrow = now.addingTimeInterval(24 * 3600)
        XCTAssertTrue(CodeBuddyAccountService.shouldAttemptAutoDailyCheckIn(state: state, now: tomorrow))
    }

    func testNetworkErrorDoesNotClearAuthFailureBlocked() async throws {
        let tmpURL = FileManager.default.temporaryDirectory.appendingPathComponent("cb-authblock-\(UUID().uuidString).json")
        defer { try? FileManager.default.removeItem(at: tmpURL) }

        let lock = NSLock()
        nonisolated(unsafe) var phase = 1
        CodeBuddyStubURLProtocol.handler = { req in
            let currentPhase = lock.withLock { phase }
            if currentPhase == 1 {
                let resp = HTTPURLResponse(url: req.url!, statusCode: 401, httpVersion: nil, headerFields: nil)!
                return (resp, Data("Unauthorized".utf8))
            }
            throw URLError(.notConnectedToInternet)
        }

        let service = CodeBuddyAccountService(storeURL: tmpURL, session: makeStubSession())
        try await service.saveCredential(makeCredential(), for: "cb-auth")
        _ = try await service.setAutoDailyCheckInEnabled(true, for: "cb-auth")

        // Phase 1: 401 + refresh 401 -> authFailureBlocked becomes true
        do {
            _ = try await service.performDailyCheckIn(for: "cb-auth")
            XCTFail("Expected tokenExpired")
        } catch {}
        let blockedState = await service.dailyCheckInState(for: "cb-auth")
        XCTAssertTrue(blockedState.authFailureBlocked)

        // Phase 2: manual retry while offline -> authFailureBlocked must stay true
        lock.withLock { phase = 2 }
        do {
            _ = try await service.performDailyCheckIn(for: "cb-auth")
            XCTFail("Expected networkFailure")
        } catch {}
        let stillBlockedState = await service.dailyCheckInState(for: "cb-auth")
        XCTAssertTrue(stillBlockedState.authFailureBlocked)
    }

    func testConcurrentCheckInDeduplicationAndTogglePreservation() async throws {
        let tmpURL = FileManager.default.temporaryDirectory.appendingPathComponent("cb-dedup-\(UUID().uuidString).json")
        defer { try? FileManager.default.removeItem(at: tmpURL) }

        let lock = NSLock()
        nonisolated(unsafe) var requestCount = 0
        CodeBuddyStubURLProtocol.handler = { req in
            lock.withLock { requestCount += 1 }
            Thread.sleep(forTimeInterval: 0.15)
            let resp = HTTPURLResponse(url: req.url!, statusCode: 200, httpVersion: nil, headerFields: nil)!
            return (resp, Data(#"{"code":0,"msg":"OK","data":{"credit":100,"streak_days":2}}"#.utf8))
        }

        let service = CodeBuddyAccountService(storeURL: tmpURL, session: makeStubSession())
        try await service.saveCredential(makeCredential(), for: "cb-1")
        _ = try await service.setAutoDailyCheckInEnabled(true, for: "cb-1")

        async let r1 = service.performDailyCheckIn(for: "cb-1")
        async let r2 = service.performDailyCheckIn(for: "cb-1")
        try await Task.sleep(for: .milliseconds(30))
        _ = try await service.setAutoDailyCheckInEnabled(false, for: "cb-1")

        let (res1, res2) = try await (r1, r2)
        XCTAssertEqual(res1.status, .claimed(credits: 100, streakDays: 2))
        XCTAssertEqual(res2.status, .claimed(credits: 100, streakDays: 2))
        XCTAssertEqual(lock.withLock { requestCount }, 1)

        let finalState = await service.dailyCheckInState(for: "cb-1")
        XCTAssertFalse(finalState.autoCheckInEnabled)
        XCTAssertTrue(finalState.lastSucceeded)
    }

    func testSignOutDuringInFlightCheckInDoesNotResurrectAccount() async throws {
        let tmpURL = FileManager.default.temporaryDirectory.appendingPathComponent("cb-signout-\(UUID().uuidString).json")
        defer { try? FileManager.default.removeItem(at: tmpURL) }

        CodeBuddyStubURLProtocol.handler = { req in
            Thread.sleep(forTimeInterval: 0.15)
            let resp = HTTPURLResponse(url: req.url!, statusCode: 200, httpVersion: nil, headerFields: nil)!
            return (resp, Data(#"{"code":0,"msg":"OK","data":{"credit":100}}"#.utf8))
        }

        let service = CodeBuddyAccountService(storeURL: tmpURL, session: makeStubSession())
        try await service.saveCredential(makeCredential(), for: "cb-2")

        let task = Task { try await service.performDailyCheckIn(for: "cb-2") }
        try await Task.sleep(for: .milliseconds(30))
        try await service.removeCredential(for: "cb-2")

        do {
            _ = try await task.value
            XCTFail("Expected failure after sign-out")
        } catch {}
        let credAfter = await service.credential(for: "cb-2")
        XCTAssertNil(credAfter)
    }

    func testNonJSON401TriggersRefreshRetry() async throws {
        let tmpURL = FileManager.default.temporaryDirectory.appendingPathComponent("cb-401-\(UUID().uuidString).json")
        defer { try? FileManager.default.removeItem(at: tmpURL) }

        let lock = NSLock()
        nonisolated(unsafe) var checkInHits = 0
        nonisolated(unsafe) var refreshHits = 0
        CodeBuddyStubURLProtocol.handler = { req in
            let path = req.url?.path ?? ""
            if path.contains("/auth/token/refresh") {
                lock.withLock { refreshHits += 1 }
                let resp = HTTPURLResponse(url: req.url!, statusCode: 200, httpVersion: nil, headerFields: nil)!
                return (resp, Data(#"{"code":0,"data":{"accessToken":"tok-new","refreshToken":"ref-2","expiresIn":7200}}"#.utf8))
            }
            let hit = lock.withLock {
                checkInHits += 1
                return checkInHits
            }
            if hit == 1 {
                let resp = HTTPURLResponse(url: req.url!, statusCode: 401, httpVersion: nil, headerFields: nil)!
                return (resp, Data("<html>Unauthorized</html>".utf8))
            }
            let resp = HTTPURLResponse(url: req.url!, statusCode: 200, httpVersion: nil, headerFields: nil)!
            return (resp, Data(#"{"code":0,"data":{"credit":100,"streak_days":5}}"#.utf8))
        }

        let service = CodeBuddyAccountService(storeURL: tmpURL, session: makeStubSession())
        try await service.saveCredential(makeCredential(), for: "cb-3")
        let result = try await service.performDailyCheckIn(for: "cb-3")
        XCTAssertEqual(result.status, .claimed(credits: 100, streakDays: 5))
        XCTAssertEqual(lock.withLock { refreshHits }, 1)
        XCTAssertEqual(lock.withLock { checkInHits }, 2)
        let savedCred = await service.credential(for: "cb-3")
        XCTAssertEqual(savedCred?.accessToken, "tok-new")
    }

    @MainActor
    func testResolvedQuestionCardCompanionDedupeSecretAndSymbolRegistration() {
        let q1 = UserInputQuestion(
            id: "q1",
            header: "主题模式",
            question: "希望采用哪种视觉风格？",
            isSecret: false,
            options: [UserInputQuestion.Option(id: "opt_glass", label: "毛玻璃", description: nil)],
            allowCustomAnswer: true,
            companionOtherFieldID: "q1_other"
        )
        let q1Companion = UserInputQuestion(id: "q1_other", header: "Other", question: "其他说明", isSecret: false, options: [])
        let qCompanionOnly = UserInputQuestion(
            id: "q_only",
            header: "备注",
            question: "补充备注",
            isSecret: false,
            options: [],
            allowCustomAnswer: true,
            companionOtherFieldID: "q_only_other"
        )
        let qSecret = UserInputQuestion(
            id: "q2",
            header: "API Token",
            question: "请输入密钥",
            isSecret: true,
            options: [],
            allowCustomAnswer: true,
            companionOtherFieldID: "q2_other"
        )
        let resolution = RuntimeRequestResolution(
            decision: .submitAnswers,
            answers: [
                "q1": ["opt_glass", "   ", "自定义补充"],
                "q1_other": ["自定义补充", "补充二"],
                "q_only_other": ["仅伴随字段填写"],
                "q2_other": ["secret-in-companion"],
                "blank_only": ["   ", "\n"],
            ],
            resolvedAt: Date(timeIntervalSince1970: 1_770_000_000)
        )

        let rows = AlmaWebTimelineHTMLBuilder.resolvedRuntimeRequestAnswerRows(
            questions: [q1, q1Companion, qCompanionOnly, qSecret],
            resolution: resolution
        )
        XCTAssertEqual(rows.count, 3)
        XCTAssertEqual(rows[0].label, "主题模式")
        XCTAssertEqual(rows[0].answerText, "毛玻璃, 自定义补充, 补充二")
        XCTAssertEqual(rows[1].label, "备注")
        XCTAssertEqual(rows[1].answerText, "仅伴随字段填写")
        XCTAssertEqual(rows[2].label, "API Token")
        XCTAssertEqual(rows[2].answerText, "••••••")

        let symbolCSS = AlmaWebAssetSchemeHandler.symbolMaskStylesheetCSS()
        let store = AlmaTimelineRowStateStore()
        let samples: [(RuntimeRequestDecision, [UserInputQuestion], String?)] = [
            (.submitAnswers, [q1], nil),
            (.allowOnce, [], "Sources/Dif/App.swift"),
            (.denyOnce, [], "rm -rf /tmp/x"),
            (.cancel, [q1], nil),
        ]
        for (idx, sample) in samples.enumerated() {
            let html = AlmaWebTimelineHTMLBuilder.renderRuntimeRequestHTML(
                turnID: UUID(),
                requestID: "req-sym-\(idx)",
                title: "Request \(idx)",
                detail: sample.2,
                questions: sample.1,
                resolution: RuntimeRequestResolution(decision: sample.0, answers: sample.0 == .submitAnswers ? ["q1": ["opt_glass"]] : [:], resolvedAt: Date()),
                repoRootPath: nil,
                rowStateStore: store
            )
            // Verify every .sf-i-... class emitted in the card exists in the registered symbol CSS
            let pattern = #"sf-i-[a-z0-9_-]+"#
            let regex = try! NSRegularExpression(pattern: pattern)
            let matches = regex.matches(in: html, range: NSRange(html.startIndex..., in: html))
            XCTAssertFalse(matches.isEmpty)
            for m in matches {
                let cls = String(html[Range(m.range, in: html)!])
                XCTAssertTrue(symbolCSS.contains(".\(cls)"), "Missing symbol CSS for .\(cls)")
            }
        }
    }

    @MainActor
    func testTextModeActivityClusterRendersExpandableQuestionCard() {
        let q1 = UserInputQuestion(
            id: "q1",
            header: "风格",
            question: "选择风格",
            isSecret: false,
            options: [UserInputQuestion.Option(id: "classic", label: "经典", description: nil)]
        )
        let resolution = RuntimeRequestResolution(
            decision: .submitAnswers,
            answers: ["q1": ["classic"]],
            resolvedAt: Date()
        )
        let turnID = UUID()
        let row = AlmaWebTimelineRow(
            rowKey: "cluster-1",
            turnID: turnID,
            scrollUUID: nil,
            topSpacing: 0,
            contentSignature: 1,
            kind: .block(
                turnID: turnID,
                block: .activityCluster(
                    id: "cluster-1",
                    steps: [
                        .permissionDecision(
                            itemID: UUID(),
                            requestID: "req-text-1",
                            title: "The agent has 1 question.",
                            detail: nil,
                            questions: [q1],
                            resolution: resolution
                        ),
                    ],
                    activeThinkingIDs: [],
                    isTrailingLive: false,
                    hasFormalReplyAfter: true
                ),
                isTurnActive: false,
                thinkingDurationSeconds: nil,
                subagentActivities: [:],
                isHighlighted: false
            )
        )
        let store = AlmaTimelineRowStateStore()
        let html = AlmaWebTimelineHTMLBuilder.renderRowHTML(
            row,
            repoRootPath: nil,
            toolDisclosureMode: .expanded,
            displayStyle: .text,
            contentWidth: 680,
            mermaidTextStyle: MermaidTextStyle(),
            rowStateStore: store,
            expandedChangedFilesAll: false
        )
        XCTAssertTrue(html.contains("data-tl-action=\"toggle-runtime-request\""))
        XCTAssertTrue(html.contains("tl-req-card resolved expandable"))
        XCTAssertTrue(html.contains("经典"))
    }
}
