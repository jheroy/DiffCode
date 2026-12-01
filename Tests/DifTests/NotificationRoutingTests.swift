import Foundation
import XCTest
@testable import DifKit

final class NotificationRoutingTests: XCTestCase {
    func testNotificationRoutingConfigDefaultsAndClamping() throws {
        let defaults = NotificationRoutingConfig()
        XCTAssertFalse(defaults.routeBySystemIdle)
        XCTAssertEqual(defaults.idleThresholdSeconds, 60)

        let low = NotificationRoutingConfig(routeBySystemIdle: true, idleThresholdSeconds: 1)
        XCTAssertEqual(low.idleThresholdSeconds, NotificationRoutingConfig.minimumIdleThresholdSeconds)

        let high = NotificationRoutingConfig(routeBySystemIdle: true, idleThresholdSeconds: 999_999)
        XCTAssertEqual(high.idleThresholdSeconds, NotificationRoutingConfig.maximumIdleThresholdSeconds)

        let nan = NotificationRoutingConfig(routeBySystemIdle: true, idleThresholdSeconds: .nan)
        XCTAssertEqual(nan.idleThresholdSeconds, NotificationRoutingConfig.defaultIdleThresholdSeconds)

        // Backward-compatible decoding when fields are omitted
        let emptyJSON = Data("{}".utf8)
        let decodedEmpty = try JSONDecoder().decode(NotificationRoutingConfig.self, from: emptyJSON)
        XCTAssertFalse(decodedEmpty.routeBySystemIdle)
        XCTAssertEqual(decodedEmpty.idleThresholdSeconds, 60)
    }

    func testNotificationRoutingEvaluatorDecisionMatrix() {
        let disabled = NotificationRoutingConfig(routeBySystemIdle: false, idleThresholdSeconds: 60)
        XCTAssertEqual(
            NotificationRoutingEvaluator.evaluate(config: disabled, idleSeconds: 2, hasActiveMobileChannel: true),
            NotificationRoutingDecision(deliverDesktop: true, deliverMobile: true, resolvedIdleSeconds: 2)
        )
        XCTAssertEqual(
            NotificationRoutingEvaluator.evaluate(config: disabled, idleSeconds: 120, hasActiveMobileChannel: true),
            NotificationRoutingDecision(deliverDesktop: true, deliverMobile: true, resolvedIdleSeconds: 120)
        )

        let enabled = NotificationRoutingConfig(routeBySystemIdle: true, idleThresholdSeconds: 60)
        // Active input (< 60s): desktop only, suppress mobile push
        XCTAssertEqual(
            NotificationRoutingEvaluator.evaluate(config: enabled, idleSeconds: 0, hasActiveMobileChannel: true),
            NotificationRoutingDecision(deliverDesktop: true, deliverMobile: false, resolvedIdleSeconds: 0)
        )
        XCTAssertEqual(
            NotificationRoutingEvaluator.evaluate(config: enabled, idleSeconds: 59.9, hasActiveMobileChannel: true),
            NotificationRoutingDecision(deliverDesktop: true, deliverMobile: false, resolvedIdleSeconds: 59.9)
        )

        // Idle >= 60s with mobile channel configured: switch to mobile push, skip desktop
        XCTAssertEqual(
            NotificationRoutingEvaluator.evaluate(config: enabled, idleSeconds: 60, hasActiveMobileChannel: true),
            NotificationRoutingDecision(deliverDesktop: false, deliverMobile: true, resolvedIdleSeconds: 60)
        )
        XCTAssertEqual(
            NotificationRoutingEvaluator.evaluate(config: enabled, idleSeconds: 180, hasActiveMobileChannel: true),
            NotificationRoutingDecision(deliverDesktop: false, deliverMobile: true, resolvedIdleSeconds: 180)
        )

        // Idle >= 60s without any active mobile channel: keep desktop fallback so alerts are not lost
        XCTAssertEqual(
            NotificationRoutingEvaluator.evaluate(config: enabled, idleSeconds: 180, hasActiveMobileChannel: false),
            NotificationRoutingDecision(deliverDesktop: true, deliverMobile: false, resolvedIdleSeconds: 180)
        )

        // Unavailable / invalid idle readings fall back to preserving both paths
        XCTAssertEqual(
            NotificationRoutingEvaluator.evaluate(config: enabled, idleSeconds: nil, hasActiveMobileChannel: true),
            NotificationRoutingDecision(deliverDesktop: true, deliverMobile: true, resolvedIdleSeconds: nil)
        )
        XCTAssertEqual(
            NotificationRoutingEvaluator.evaluate(config: enabled, idleSeconds: -5, hasActiveMobileChannel: true),
            NotificationRoutingDecision(deliverDesktop: true, deliverMobile: true, resolvedIdleSeconds: nil)
        )
    }

    func testHasActiveMobileChannelDetection() {
        let barkDisabled = DirectNotifyConfig(
            channel: .bark,
            isEnabled: false,
            endpointURL: "https://api.day.app",
            topicOrKey: "dev-key"
        )
        let barkNoURL = DirectNotifyConfig(
            channel: .bark,
            isEnabled: true,
            endpointURL: "   "
        )
        let pushover = DirectNotifyConfig(
            channel: .pushover,
            isEnabled: true,
            endpointURL: "",
            authToken: "app-token",
            topicOrKey: "user-key",
            notifyOnCompletion: false,
            notifyOnFailure: true,
            notifyOnApproval: true
        )

        XCTAssertFalse(NotificationRoutingEvaluator.hasActiveMobileChannel(
            directNotifyConfigs: [barkDisabled, barkNoURL],
            relayConfig: RelayConfiguration(),
            eventKind: .completed
        ))

        XCTAssertFalse(NotificationRoutingEvaluator.hasActiveMobileChannel(
            directNotifyConfigs: [pushover],
            relayConfig: RelayConfiguration(),
            eventKind: .completed
        ))
        XCTAssertTrue(NotificationRoutingEvaluator.hasActiveMobileChannel(
            directNotifyConfigs: [pushover],
            relayConfig: RelayConfiguration(),
            eventKind: .failed
        ))

        let activeRelay = RelayConfiguration(
            isEnabled: true,
            relayURL: "https://relay.example.com",
            environmentCredential: "cred-token",
            publishAgentActivity: true
        )
        XCTAssertTrue(NotificationRoutingEvaluator.hasActiveMobileChannel(
            directNotifyConfigs: [],
            relayConfig: activeRelay,
            eventKind: .completed
        ))
    }

    func testMacSystemIdleTimeProviderReturnsValidNonNegativeSeconds() {
        let provider = MacSystemIdleTimeProvider()
        let idle = provider.systemIdleSeconds()
        XCTAssertNotNil(idle)
        if let idle {
            XCTAssertTrue(idle.isFinite)
            XCTAssertGreaterThanOrEqual(idle, 0)
        }
    }

    func testSettingsNotificationRoutingPersistenceRoundTrip() {
        let suiteName = "NotificationRoutingTests.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suiteName)!
        defer { defaults.removePersistentDomain(forName: suiteName) }

        let initial = Settings(defaults: defaults)
        XCTAssertFalse(initial.notifyRouteBySystemIdle)
        XCTAssertEqual(initial.notifyIdleThresholdSeconds, 60)

        initial.notificationRoutingConfig = NotificationRoutingConfig(
            routeBySystemIdle: true,
            idleThresholdSeconds: 120
        )
        initial.save()

        let reloaded = Settings(defaults: defaults)
        XCTAssertTrue(reloaded.notifyRouteBySystemIdle)
        XCTAssertEqual(reloaded.notifyIdleThresholdSeconds, 120)
        XCTAssertEqual(
            reloaded.notificationRoutingConfig,
            NotificationRoutingConfig(routeBySystemIdle: true, idleThresholdSeconds: 120)
        )
    }

    @MainActor
    func testAppStoreIdleRoutingDispatchesDesktopWhenActiveAndMobileWhenIdle() async throws {
        let store = AppStore.shared
        let savedRouting = store.settings.notificationRoutingConfig
        let savedDirectConfigs = store.settings.directNotifyConfigs
        let savedRelay = store.settings.relayConfiguration
        defer {
            store.settings.notificationRoutingConfig = savedRouting
            store.settings.directNotifyConfigs = savedDirectConfigs
            store.settings.relayConfiguration = savedRelay
        }

        let sessionCfg = URLSessionConfiguration.ephemeral
        sessionCfg.protocolClasses = [RoutingMockURLProtocol.self]
        RoutingMockURLProtocol.reset()
        let session = URLSession(configuration: sessionCfg)

        let auth = ConnectAuthService(environmentID: "env-routing-test", persistToDisk: false)
        let relayService = CloudRelayAndNotifyService(
            authService: auth,
            relayConfig: RelayConfiguration(
                isEnabled: true,
                relayURL: "https://relay.example.test",
                environmentCredential: "cred-1",
                publishAgentActivity: true
            ),
            urlSession: session,
            activityStateURL: nil
        )
        let barkConfig = DirectNotifyConfig(
            channel: .bark,
            isEnabled: true,
            endpointURL: "https://bark.example.test",
            topicOrKey: "device-key"
        )
        await relayService.updateDirectNotifyConfigs([barkConfig])

        store.settings.directNotifyConfigs = [barkConfig]
        store.settings.relayConfiguration = RelayConfiguration(
            isEnabled: true,
            relayURL: "https://relay.example.test",
            environmentCredential: "cred-1",
            publishAgentActivity: true
        )
        store.settings.notificationRoutingConfig = NotificationRoutingConfig(
            routeBySystemIdle: true,
            idleThresholdSeconds: 60
        )

        let idleProvider = StubSystemIdleProvider(idleSeconds: 12)
        let coordinator = AgentServicesCoordinator(
            settings: store.settings,
            relayService: relayService,
            systemIdleTimeProvider: idleProvider
        )
        let desktopRecorder = DesktopNotificationRecorder()
        coordinator.localNotificationSender = { title, body, identifier in
            await desktopRecorder.record(title: title, body: body, identifier: identifier)
        }

        let threadID = UUID()
        let activeTurnID = UUID()
        let activeTurn = AgentTurnRecord(
            id: activeTurnID,
            userMessage: "Run check",
            assistantMarkdown: "Checks passed",
            status: .completed
        )

        // 1. Active user (< 60s): desktop notification fires, mobile push & completion Relay alert are suppressed.
        store.handleTurnFinishedBanner(
            threadID: threadID,
            turn: activeTurn,
            coordinator: coordinator,
            isAppActiveOverride: false
        )
        await store.handleDirectNotifyHook(
            DirectNotifyPayload(
                threadID: threadID,
                threadTitle: "Thread A",
                turnID: activeTurnID,
                kind: .completed,
                message: "Checks passed"
            ),
            coordinator: coordinator
        )
        try await Task.sleep(nanoseconds: 100_000_000)

        let desktopCountWhileActive = await desktopRecorder.count()
        XCTAssertEqual(desktopCountWhileActive, 1)
        XCTAssertFalse(
            RoutingMockURLProtocol.recordedPaths().contains { $0.hasSuffix("/push") },
            "Bark push must be suppressed while user is active"
        )

        // 2. Idle user (>= 60s): desktop notification skipped, mobile push fires.
        idleProvider.setIdleSeconds(75)
        let idleTurnID = UUID()
        let idleTurn = AgentTurnRecord(
            id: idleTurnID,
            userMessage: "Run build",
            assistantMarkdown: "Build succeeded",
            status: .completed
        )
        store.handleTurnFinishedBanner(
            threadID: threadID,
            turn: idleTurn,
            coordinator: coordinator,
            isAppActiveOverride: false
        )
        await store.handleDirectNotifyHook(
            DirectNotifyPayload(
                threadID: threadID,
                threadTitle: "Thread A",
                turnID: idleTurnID,
                kind: .completed,
                message: "Build succeeded"
            ),
            coordinator: coordinator
        )
        try await Task.sleep(nanoseconds: 100_000_000)

        let desktopCountAfterIdle = await desktopRecorder.count()
        XCTAssertEqual(desktopCountAfterIdle, 1, "Desktop notification should be skipped once idle >= threshold")
        XCTAssertTrue(
            RoutingMockURLProtocol.recordedPaths().contains { $0.hasSuffix("/push") },
            "Bark push must fire once system idle >= threshold"
        )
    }
}

private final class StubSystemIdleProvider: SystemIdleTimeProviding, @unchecked Sendable {
    private let lock = NSLock()
    private var value: TimeInterval?

    init(idleSeconds: TimeInterval?) {
        self.value = idleSeconds
    }

    func setIdleSeconds(_ idleSeconds: TimeInterval?) {
        lock.withLock { value = idleSeconds }
    }

    func systemIdleSeconds() -> TimeInterval? {
        lock.withLock { value }
    }
}

private actor DesktopNotificationRecorder {
    private var entries: [(title: String, body: String, identifier: String)] = []

    func record(title: String, body: String, identifier: String) {
        entries.append((title, body, identifier))
    }

    func count() -> Int {
        entries.count
    }
}

private final class RoutingMockURLProtocol: URLProtocol, @unchecked Sendable {
    private static let lock = NSLock()
    private nonisolated(unsafe) static var paths: [String] = []

    static func reset() {
        lock.withLock { paths.removeAll() }
    }

    static func recordedPaths() -> [String] {
        lock.withLock { paths }
    }

    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

    override func startLoading() {
        if let path = request.url?.path {
            Self.lock.withLock { Self.paths.append(path) }
        }
        let response = HTTPURLResponse(
            url: request.url ?? URL(string: "https://example.test")!,
            statusCode: 200,
            httpVersion: "HTTP/1.1",
            headerFields: nil
        )!
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: Data("{\"ok\":true}".utf8))
        client?.urlProtocolDidFinishLoading(self)
    }

    override func stopLoading() {}
}
