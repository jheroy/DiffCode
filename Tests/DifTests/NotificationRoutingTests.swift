import AppKit
import Foundation
import UserNotifications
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
        coordinator.localNotificationSender = { payload in
            await desktopRecorder.record(payload)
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
        let firstPayload = await desktopRecorder.all().first
        XCTAssertEqual(firstPayload?.threadID, threadID)
        XCTAssertEqual(firstPayload?.showInForeground, true)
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

    @MainActor
    func testFailedTurnBypassesIdleRoutingAndKeepsRealErrorDetail() async throws {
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

        let auth = ConnectAuthService(environmentID: "env-failure-push", persistToDisk: false)
        let relayConfig = RelayConfiguration(
            isEnabled: true,
            relayURL: "https://relay.example.test",
            environmentCredential: "cred-1",
            publishAgentActivity: true
        )
        let relayService = CloudRelayAndNotifyService(
            authService: auth,
            relayConfig: relayConfig,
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
        store.settings.relayConfiguration = relayConfig
        // Active user (idle far below the 60s threshold): completion would stay desktop-only.
        store.settings.notificationRoutingConfig = NotificationRoutingConfig(
            routeBySystemIdle: true,
            idleThresholdSeconds: 60
        )

        let coordinator = AgentServicesCoordinator(
            settings: store.settings,
            relayService: relayService,
            systemIdleTimeProvider: StubSystemIdleProvider(idleSeconds: 5)
        )
        let desktopRecorder = DesktopNotificationRecorder()
        coordinator.localNotificationSender = { payload in
            await desktopRecorder.record(payload)
        }

        let threadID = UUID()
        let turnID = UUID()
        let failureMessage = "Free usage limit reached. Connect a provider or subscribe to OpenCode Go to keep going, or switch models."
        store.handleTurnFinishedBanner(
            threadID: threadID,
            turn: AgentTurnRecord(
                id: turnID,
                userMessage: "Compare desktop agent control",
                assistantMarkdown: "",
                status: .failed(failureMessage)
            ),
            coordinator: coordinator,
            isAppActiveOverride: false
        )
        await store.handleDirectNotifyHook(
            DirectNotifyPayload(
                threadID: threadID,
                threadTitle: "Agent Control",
                turnID: turnID,
                kind: .failed,
                message: failureMessage
            ),
            coordinator: coordinator
        )

        try await waitUntil {
            RoutingMockURLProtocol.recordedPaths().filter { $0.hasSuffix("/push") }.count == 1
                && RoutingMockURLProtocol.recordedPaths().contains { $0.hasSuffix("/agent-activity") }
        }
        try await waitUntil { await desktopRecorder.count() == 1 }

        XCTAssertTrue(
            RoutingMockURLProtocol.recordedPaths().contains { $0.hasSuffix("/push") },
            "A failed turn must still push to the phone while the user is active at the Mac"
        )
        let desktopCount = await desktopRecorder.count()
        XCTAssertEqual(desktopCount, 1, "Desktop banner must keep firing for failures")

        let activityRequests = RoutingMockURLProtocol.recordedRequests().filter {
            $0.path.hasSuffix("/agent-activity")
        }
        let failedActivity = try XCTUnwrap(activityRequests.last)
        XCTAssertEqual(failedActivity.body?["state"]?["phase"]?.stringValue, "failed")
        XCTAssertEqual(
            failedActivity.body?["state"]?["detail"]?.stringValue,
            failureMessage,
            "Relay activity must carry the real failure reason instead of a generic placeholder"
        )
    }

    func testLocalNotificationUserInfoAndForegroundPresentationPolicy() {
        let threadID = UUID()
        let userInfo = MacDeviceService.makeNotificationUserInfo(threadID: threadID, showInForeground: true)
        XCTAssertEqual(MacDeviceService.notificationThreadID(from: userInfo), threadID)
        XCTAssertTrue(MacDeviceService.shouldShowInForeground(from: userInfo))
        XCTAssertTrue(
            MacDeviceService.matchesNotificationThread(threadID, userInfo: userInfo, threadIdentifier: "")
        )
        XCTAssertTrue(
            MacDeviceService.matchesNotificationThread(threadID, userInfo: [:], threadIdentifier: threadID.uuidString)
        )
        XCTAssertTrue(
            MacDeviceService.matchesNotificationThread(
                threadID,
                userInfo: [:],
                threadIdentifier: threadID.uuidString.lowercased()
            )
        )
        XCTAssertFalse(
            MacDeviceService.matchesNotificationThread(threadID, userInfo: [:], threadIdentifier: UUID().uuidString)
        )

        // XPC-deserialized NSNumber bridging compatibility
        let bridgedTrue: [AnyHashable: Any] = [
            MacDeviceService.NotificationUserInfoKey.showInForeground: NSNumber(value: true)
        ]
        let bridgedFalse: [AnyHashable: Any] = [
            MacDeviceService.NotificationUserInfoKey.showInForeground: NSNumber(value: false)
        ]
        XCTAssertTrue(MacDeviceService.shouldShowInForeground(from: bridgedTrue))
        XCTAssertFalse(MacDeviceService.shouldShowInForeground(from: bridgedFalse))

        let emptyUserInfo = MacDeviceService.makeNotificationUserInfo(threadID: nil, showInForeground: false)
        XCTAssertNil(MacDeviceService.notificationThreadID(from: emptyUserInfo))
        XCTAssertFalse(MacDeviceService.shouldShowInForeground(from: emptyUserInfo))

        XCTAssertTrue(MacDeviceService.shouldActivateOnNotificationAction(UNNotificationDefaultActionIdentifier))
        XCTAssertFalse(MacDeviceService.shouldActivateOnNotificationAction(UNNotificationDismissActionIdentifier))

        XCTAssertEqual(
            MacDeviceService.foregroundPresentationOptions(showInForeground: true, isViewingTargetThread: false),
            [.banner, .list, .sound]
        )
        XCTAssertEqual(
            MacDeviceService.foregroundPresentationOptions(showInForeground: true, isViewingTargetThread: true),
            []
        )
        XCTAssertEqual(
            MacDeviceService.foregroundPresentationOptions(showInForeground: false, isViewingTargetThread: false),
            []
        )

        let threadB = UUID()
        let partitioned = MacDeviceService.partitionDeliveredNotifications(
            [
                .init(identifier: "turn-a", threadID: threadID),
                .init(identifier: "req-a", threadID: threadID),
                .init(identifier: "turn-b", threadID: threadB),
                .init(identifier: "misc", threadID: nil),
            ],
            removing: [threadID]
        )
        XCTAssertEqual(partitioned.matchingIdentifiers, ["turn-a", "req-a"])
        XCTAssertEqual(partitioned.remainingThreadIDs, [threadB])
    }

    @MainActor
    func testForegroundBannerSuppressesOnlyWhenActivelyViewingTargetThread() async throws {
        let store = AppStore.shared
        let savedRouting = store.settings.notificationRoutingConfig
        let savedLayout = store.settings.agentLayoutMode
        let savedPaneVisible = store.agentPaneVisible
        let savedThreads = store.agentWorkspace.threads
        let savedSelected = store.agentWorkspace.selectedThreadID
        let savedDraftID = store.agentWorkspace.activeDraftID
        let savedClosed = store.agentWorkspace.hasClosedActiveSession
        let savedWindow = store.window
        let savedPopup = store.popup
        defer {
            store.settings.notificationRoutingConfig = savedRouting
            store.settings.agentLayoutMode = savedLayout
            store.agentPaneVisible = savedPaneVisible
            store.agentWorkspace.threads = savedThreads
            store.agentWorkspace.selectedThreadID = savedSelected
            store.agentWorkspace.activeDraftID = savedDraftID
            store.agentWorkspace.hasClosedActiveSession = savedClosed
            store.window = savedWindow
            store.popup = savedPopup
        }

        store.settings.notificationRoutingConfig = NotificationRoutingConfig(routeBySystemIdle: false)
        store.settings.agentLayoutMode = .rightPane
        store.window = nil
        store.popup = nil

        let threadA = AgentThreadRecord(id: UUID(), title: "Thread A")
        let threadB = AgentThreadRecord(id: UUID(), title: "Thread B")
        store.agentWorkspace.threads = [threadA, threadB]
        store.agentWorkspace.selectedThreadID = threadA.id
        store.agentWorkspace.activeDraftID = nil
        store.agentWorkspace.hasClosedActiveSession = false
        store.agentPaneVisible = true

        // Without an explicit test override and with no window, production path must never suppress notifications.
        XCTAssertFalse(store.isActivelyViewingAgentThread(threadA.id))

        // With an off-screen / non-visible NSWindow attached, it must not be treated as actively viewing.
        let hiddenWindow = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 400, height: 300),
            styleMask: [.titled, .miniaturizable],
            backing: .buffered,
            defer: true
        )
        store.window = hiddenWindow
        XCTAssertFalse(store.isActivelyViewingAgentThread(threadA.id, isAppActiveOverride: true))
        store.window = nil

        // Detached window layout without an active visible detached window must not suppress.
        store.settings.agentLayoutMode = .detachedWindow
        XCTAssertFalse(store.isActivelyViewingAgentThread(threadA.id, isAppActiveOverride: true))
        store.settings.agentLayoutMode = .rightPane

        let coordinator = AgentServicesCoordinator(settings: store.settings)
        let recorder = DesktopNotificationRecorder()
        coordinator.localNotificationSender = { payload in
            await recorder.record(payload)
        }

        // Viewing Thread A in foreground -> Thread A completion & approval requests are suppressed.
        store.handleTurnFinishedBanner(
            threadID: threadA.id,
            turn: AgentTurnRecord(userMessage: "A", assistantMarkdown: "Done A", status: .completed),
            coordinator: coordinator,
            isAppActiveOverride: true,
            windowVisibleOverride: true
        )
        store.handleRuntimeRequestBanner(
            threadID: threadA.id,
            turnID: UUID(),
            requestID: "req-suppressed",
            title: "Run git status",
            hasQuestions: false,
            coordinator: coordinator,
            isAppActiveOverride: true,
            windowVisibleOverride: true
        )
        // Viewing Thread A in foreground -> Thread B completion & approval still fire with threadID & foreground banner.
        store.handleTurnFinishedBanner(
            threadID: threadB.id,
            turn: AgentTurnRecord(userMessage: "B", assistantMarkdown: "Done B", status: .completed),
            coordinator: coordinator,
            isAppActiveOverride: true,
            windowVisibleOverride: true
        )
        store.handleRuntimeRequestBanner(
            threadID: threadB.id,
            turnID: UUID(),
            requestID: "req-b",
            title: "Approve command",
            hasQuestions: false,
            coordinator: coordinator,
            isAppActiveOverride: true,
            windowVisibleOverride: true
        )
        try await waitUntil { await recorder.count() == 2 }

        let entriesAfterViewingA = await recorder.all()
        XCTAssertEqual(entriesAfterViewingA.count, 2)
        XCTAssertEqual(entriesAfterViewingA.map(\.threadID), [threadB.id, threadB.id])
        XCTAssertEqual(entriesAfterViewingA.map(\.showInForeground), [true, true])

        // Closing the Agent pane while staying in DiffCode foreground -> Thread A failure now fires.
        store.agentPaneVisible = false
        store.handleTurnFinishedBanner(
            threadID: threadA.id,
            turn: AgentTurnRecord(userMessage: "A2", assistantMarkdown: "", status: .failed("Build error")),
            coordinator: coordinator,
            isAppActiveOverride: true,
            windowVisibleOverride: true
        )
        try await waitUntil { await recorder.count() == 3 }

        let entriesAfterHidingPane = await recorder.all()
        XCTAssertEqual(entriesAfterHidingPane.count, 3)
        XCTAssertEqual(entriesAfterHidingPane.last?.threadID, threadA.id)
        XCTAssertEqual(entriesAfterHidingPane.last?.showInForeground, true)

        // When a popup covers the integrated Agent pane, it must not be treated as actively viewing.
        store.agentPaneVisible = true
        store.popup = .settings
        XCTAssertFalse(
            store.isActivelyViewingAgentThread(
                threadA.id,
                isAppActiveOverride: true,
                windowVisibleOverride: true
            )
        )
    }

    @MainActor
    func testNotificationTapQueuesBeforeDelegateInstallAndFocusesTargetThread() {
        let store = AppStore.shared
        let savedLayout = store.settings.agentLayoutMode
        let savedPaneVisible = store.agentPaneVisible
        let savedThreads = store.agentWorkspace.threads
        let savedSelected = store.agentWorkspace.selectedThreadID
        let savedDraftID = store.agentWorkspace.activeDraftID
        let savedClosed = store.agentWorkspace.hasClosedActiveSession
        defer {
            MacDeviceService.shared.resetNotificationDelegateForTesting()
            store.settings.agentLayoutMode = savedLayout
            store.agentPaneVisible = savedPaneVisible
            store.agentWorkspace.threads = savedThreads
            store.agentWorkspace.selectedThreadID = savedSelected
            store.agentWorkspace.activeDraftID = savedDraftID
            store.agentWorkspace.hasClosedActiveSession = savedClosed
        }

        MacDeviceService.shared.resetNotificationDelegateForTesting()

        let coordinator = AgentServicesCoordinator(settings: store.settings)
        coordinator.hasCompletedBootstrap = true

        let threadA = AgentThreadRecord(id: UUID(), title: "Thread A")
        let threadB = AgentThreadRecord(id: UUID(), title: "Thread B")
        store.settings.agentLayoutMode = .rightPane
        store.agentWorkspace.threads = [threadA, threadB]
        store.agentWorkspace.selectedThreadID = threadA.id
        store.agentPaneVisible = false

        // Dispatch tap BEFORE installing delegate: must queue rather than drop.
        MacDeviceService.shared.dispatchNotificationTap(threadID: threadB.id)
        XCTAssertEqual(store.agentWorkspace.selectedThreadID, threadA.id)
        XCTAssertFalse(store.agentPaneVisible)

        var tappedIDs: [UUID?] = []
        MacDeviceService.shared.installNotificationDelegate(
            isViewingThread: { threadID in store.isActivelyViewingAgentThread(threadID) },
            onTap: { threadID in
                tappedIDs.append(threadID)
                if let threadID {
                    store.openAgentThreadFromNotification(threadID, coordinator: coordinator)
                }
            }
        )

        XCTAssertEqual(tappedIDs, [threadB.id])
        XCTAssertEqual(store.agentWorkspace.selectedThreadID, threadB.id)
        XCTAssertTrue(store.agentPaneVisible)
    }

    @MainActor
    func testNotificationTapSideChatOrphanAndColdStartDeferredJump() async throws {
        let store = AppStore.shared
        let savedLayout = store.settings.agentLayoutMode
        let savedPaneVisible = store.agentPaneVisible
        let savedThreads = store.agentWorkspace.threads
        let savedSelected = store.agentWorkspace.selectedThreadID
        let savedSideChat = store.agentWorkspace.activeSideChatThreadID
        let savedMinimizedOrb = store.agentWorkspace.isSideChatMinimizedToOrb
        let savedDraftID = store.agentWorkspace.activeDraftID
        let savedClosed = store.agentWorkspace.hasClosedActiveSession
        defer {
            store.settings.agentLayoutMode = savedLayout
            store.agentPaneVisible = savedPaneVisible
            store.agentWorkspace.threads = savedThreads
            store.agentWorkspace.selectedThreadID = savedSelected
            store.agentWorkspace.activeSideChatThreadID = savedSideChat
            store.agentWorkspace.isSideChatMinimizedToOrb = savedMinimizedOrb
            store.agentWorkspace.activeDraftID = savedDraftID
            store.agentWorkspace.hasClosedActiveSession = savedClosed
        }

        let coordinator = AgentServicesCoordinator(settings: store.settings)
        coordinator.hasCompletedBootstrap = true

        let parentThread = AgentThreadRecord(id: UUID(), title: "Parent")
        let sideChatThread = AgentThreadRecord(
            id: UUID(),
            title: "Side Chat",
            origin: .sideChat,
            parentThreadID: parentThread.id
        )
        let orphanSideChat = AgentThreadRecord(
            id: UUID(),
            title: "Orphan Side Chat",
            origin: .sideChat,
            parentThreadID: UUID()
        )
        let otherThread = AgentThreadRecord(id: UUID(), title: "Other")
        store.settings.agentLayoutMode = .rightPane
        store.agentWorkspace.threads = [parentThread, sideChatThread, orphanSideChat, otherThread]
        store.agentWorkspace.selectedThreadID = otherThread.id
        store.agentWorkspace.activeSideChatThreadID = nil
        store.agentWorkspace.isSideChatMinimizedToOrb = true
        store.agentPaneVisible = false

        // Tapping a side-chat notification selects its parent thread, opens the side-chat drawer, and expands it from orb.
        store.openAgentThreadFromNotification(sideChatThread.id, coordinator: coordinator)
        XCTAssertEqual(store.agentWorkspace.selectedThreadID, parentThread.id)
        XCTAssertEqual(store.agentWorkspace.activeSideChatThreadID, sideChatThread.id)
        XCTAssertFalse(store.agentWorkspace.isSideChatMinimizedToOrb)
        XCTAssertTrue(store.agentPaneVisible)
        XCTAssertTrue(
            store.isActivelyViewingAgentThread(
                sideChatThread.id,
                isAppActiveOverride: true,
                windowVisibleOverride: true
            )
        )

        // Side chat minimized to orb or hidden behind an active draft must NOT be treated as actively viewing.
        store.agentWorkspace.isSideChatMinimizedToOrb = true
        XCTAssertFalse(
            store.isActivelyViewingAgentThread(
                sideChatThread.id,
                isAppActiveOverride: true,
                windowVisibleOverride: true
            )
        )
        store.agentWorkspace.isSideChatMinimizedToOrb = false
        store.agentWorkspace.activeDraftID = UUID()
        store.agentWorkspace.selectedThreadID = nil
        XCTAssertFalse(
            store.isActivelyViewingAgentThread(
                sideChatThread.id,
                isAppActiveOverride: true,
                windowVisibleOverride: true
            )
        )
        store.agentWorkspace.activeDraftID = nil

        // Orphan side-chat (deleted parent) checks storage asynchronously and degrades gracefully to direct selection.
        store.openAgentThreadFromNotification(orphanSideChat.id, coordinator: coordinator)
        try await waitUntil { await MainActor.run { store.agentWorkspace.selectedThreadID == orphanSideChat.id } }
        XCTAssertEqual(store.agentWorkspace.selectedThreadID, orphanSideChat.id)

        // Cold-start deferred jump queues pendingNotificationThreadID even if thread is already in memory,
        // and replays cleanly when bootstrap completes.
        coordinator.hasCompletedBootstrap = false
        coordinator.pendingNotificationThreadID = nil
        store.agentWorkspace.selectedThreadID = parentThread.id
        store.agentPaneVisible = false
        store.openAgentThreadFromNotification(otherThread.id, coordinator: coordinator)
        XCTAssertEqual(coordinator.pendingNotificationThreadID, otherThread.id)
        XCTAssertEqual(store.agentWorkspace.selectedThreadID, parentThread.id)

        store.completeBootstrapPendingNotificationJumpIfNeeded(coordinator: coordinator)
        XCTAssertTrue(coordinator.hasCompletedBootstrap)
        XCTAssertNil(coordinator.pendingNotificationThreadID)
        XCTAssertEqual(store.agentWorkspace.selectedThreadID, otherThread.id)
        XCTAssertTrue(store.agentPaneVisible)

        // Resolving a runtime request removes its delivered notification by exact identifier.
        defer { MacDeviceService.shared.resetNotificationDelegateForTesting() }
        var removedIDs: [[String]] = []
        MacDeviceService.shared.deliveredIdentifierRemoverOverrideForTesting = { ids in
            removedIDs.append(ids)
        }
        store.applyOrchestrationEvent(
            .runtimeRequestResolved(
                threadID: otherThread.id,
                requestID: "approval-99",
                resolution: RuntimeRequestResolution(decision: .allowOnce)
            ),
            coordinator: coordinator
        )
        XCTAssertEqual(removedIDs, [["req-approval-99"]])
    }

    @MainActor
    func testNotificationTapCrossProjectInReplaceViewerPreservesAgentPaneAndDefersCodeFileSync() async throws {
        let store = AppStore.shared
        let savedProjects = store.projects
        let savedSelectedProjectID = store.selectedProjectID
        let savedLayout = store.settings.agentLayoutMode
        let savedPaneVisible = store.agentPaneVisible
        let savedThreads = store.agentWorkspace.threads
        let savedSelectedThreadID = store.agentWorkspace.selectedThreadID
        let savedDraftID = store.agentWorkspace.activeDraftID
        let savedClosed = store.agentWorkspace.hasClosedActiveSession
        let savedWorktreeStates = store.worktreeStates

        let tempRoot = FileManager.default.temporaryDirectory
            .appendingPathComponent("NotifyReplaceViewer-\(UUID().uuidString)", isDirectory: true)
        let repoA = tempRoot.appendingPathComponent("RepoA", isDirectory: true)
        let repoB = tempRoot.appendingPathComponent("RepoB", isDirectory: true)
        try FileManager.default.createDirectory(at: repoA, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: repoB, withIntermediateDirectories: true)

        func runGit(_ args: [String], in dir: URL) throws {
            let p = Process()
            p.executableURL = URL(fileURLWithPath: "/usr/bin/git")
            p.arguments = args
            p.currentDirectoryURL = dir
            p.standardOutput = Pipe()
            p.standardError = Pipe()
            try p.run()
            p.waitUntilExit()
            XCTAssertEqual(p.terminationStatus, 0, "git \(args.joined(separator: " ")) failed")
        }

        try runGit(["init", "-q"], in: repoA)
        try runGit(["config", "user.email", "test@example.com"], in: repoA)
        try runGit(["config", "user.name", "Tester"], in: repoA)
        let fileA = repoA.appendingPathComponent("Sources/FileA.swift")
        try FileManager.default.createDirectory(at: fileA.deletingLastPathComponent(), withIntermediateDirectories: true)
        try "let a = 1\n".write(to: fileA, atomically: true, encoding: .utf8)
        try runGit(["add", "."], in: repoA)
        try runGit(["commit", "-q", "-m", "init"], in: repoA)
        try "let a = 2\n".write(to: fileA, atomically: true, encoding: .utf8)

        try runGit(["init", "-q"], in: repoB)
        try runGit(["config", "user.email", "test@example.com"], in: repoB)
        try runGit(["config", "user.name", "Tester"], in: repoB)
        let fileB = repoB.appendingPathComponent("Sources/FileB.swift")
        try FileManager.default.createDirectory(at: fileB.deletingLastPathComponent(), withIntermediateDirectories: true)
        try "let b = 1\n".write(to: fileB, atomically: true, encoding: .utf8)
        try runGit(["add", "."], in: repoB)
        try runGit(["commit", "-q", "-m", "init"], in: repoB)

        defer {
            MacDeviceService.shared.resetNotificationDelegateForTesting()
            store.projects = savedProjects
            store.suppressAgentSwitchReconcile = true
            store.selectedProjectID = savedSelectedProjectID
            store.suppressAgentSwitchReconcile = false
            store.worktreeStates = savedWorktreeStates
            store.settings.agentLayoutMode = savedLayout
            store.agentWorkspace.layoutMode = savedLayout
            store.agentPaneVisible = savedPaneVisible
            store.settings.agentPaneVisible = savedPaneVisible
            store.agentWorkspace.threads = savedThreads
            store.agentWorkspace.selectedThreadID = savedSelectedThreadID
            store.agentWorkspace.activeDraftID = savedDraftID
            store.agentWorkspace.hasClosedActiveSession = savedClosed
            try? FileManager.default.removeItem(at: tempRoot)
        }

        MacDeviceService.shared.resetNotificationDelegateForTesting()
        let coordinator = AgentServicesCoordinator(settings: store.settings)
        coordinator.hasCompletedBootstrap = true

        store.settings.agentLayoutMode = .replaceViewer
        store.agentWorkspace.layoutMode = .replaceViewer
        store.agentPaneVisible = false
        store.settings.agentPaneVisible = false

        let projectA = Project(url: repoA)
        let projectB = Project(url: repoB)
        projectA.refresh()
        projectB.refresh()
        for _ in 0..<40 {
            if projectA.hasLoaded && projectB.hasLoaded { break }
            try await Task.sleep(for: .milliseconds(25))
        }
        store.projects = [projectA, projectB]

        // Project B previously had a plain code file open.
        store.select(projectB)
        projectB.tab = .files
        projectB.browsedPath = "Sources/FileB.swift"
        projectB.treeSelectedID = TreeRow.fileID("Sources/FileB.swift")
        store.syncViewer()
        XCTAssertEqual(store.viewer.request?.path, "Sources/FileB.swift")

        // User is currently viewing a diff in Project A with the Agent pane hidden.
        store.select(projectA)
        projectA.tab = .changes
        let changeID = ChangeRow.fileID("Sources/FileA.swift")
        projectA.selectedChangeID = changeID
        projectA.selectedChangeIDs = [changeID]
        store.changeSelectionChanged(projectA)
        if store.agentPaneVisible {
            store.showViewerFromReplaceAgentIfNeeded()
        }
        XCTAssertEqual(store.selectedProjectID, projectA.id)
        XCTAssertEqual(store.viewer.request?.path, "Sources/FileA.swift")
        XCTAssertFalse(store.agentPaneVisible)

        let threadB = AgentThreadRecord(
            id: UUID(),
            title: "Completed Thread B",
            origin: .chat,
            projectID: projectB.id,
            repoRootPath: projectB.url.path,
            worktreePath: projectB.url.path,
            hasUnread: true,
            isRunning: false,
            latestTurnStatus: .completed,
            isBodyHydrated: true
        )
        store.agentWorkspace.threads = [threadB]

        MacDeviceService.shared.installNotificationDelegate(
            isViewingThread: { _ in false },
            onTap: { threadID in
                if let threadID {
                    store.openAgentThreadFromNotification(threadID, coordinator: coordinator)
                }
            }
        )
        MacDeviceService.shared.dispatchNotificationTap(threadID: threadB.id)
        try await Task.sleep(for: .milliseconds(100))

        XCTAssertEqual(store.selectedProjectID, projectB.id)
        XCTAssertEqual(store.agentWorkspace.selectedThreadID, threadB.id)
        XCTAssertTrue(store.agentPaneVisible)
        XCTAssertNotEqual(store.viewer.request?.path, "Sources/FileB.swift")

        // Ensure concurrent bootstrap reload does not hide the Agent pane or drop the selected thread.
        await store.reloadAgentBootstrapState(coordinator: coordinator)
        XCTAssertTrue(store.agentPaneVisible)
        XCTAssertEqual(store.agentWorkspace.selectedThreadID, threadB.id)

        // Exiting the Agent pane lazily syncs Project B's deferred viewer state.
        store.toggleAgentPane()
        XCTAssertFalse(store.agentPaneVisible)
        XCTAssertEqual(store.viewer.request?.path, "Sources/FileB.swift")
    }

    func testRelayEnvironmentIDUsesAuthIdentityAndPublishPreference() async throws {
        let cfg = URLSessionConfiguration.ephemeral
        cfg.protocolClasses = [RoutingMockURLProtocol.self]
        RoutingMockURLProtocol.reset()
        let session = URLSession(configuration: cfg)

        let auth = ConnectAuthService(environmentID: "env-auth-canonical", persistToDisk: false)
        let boundConfig = RelayConfiguration(
            isEnabled: true,
            relayURL: "https://relay.example.test",
            relayIssuer: "https://relay.example.test",
            publishOnly: true,
            useCloudflared: false,
            environmentID: "env-linked-credential",
            environmentCredential: "cred-secret",
            publishAgentActivity: true,
            liveActivitiesEnabled: true
        )
        let relay = CloudRelayAndNotifyService(
            authService: auth,
            relayConfig: boundConfig,
            environmentCredential: "cred-secret",
            urlSession: session,
            activityStateURL: nil,
            heartbeatIntervalSeconds: 60
        )
        defer { Task { await relay.shutdownActivityTasks() } }

        // Preserve non-empty bound relayConfig.environmentID across init/update so Relay credentials stay valid.
        let initialConfig = await relay.currentRelayConfiguration()
        XCTAssertEqual(initialConfig.environmentID, "env-linked-credential")

        var updatedDraft = initialConfig
        updatedDraft.environmentID = "env-explicit-override"
        await relay.updateRelayConfiguration(updatedDraft)
        let syncedConfig = await relay.currentRelayConfiguration()
        XCTAssertEqual(syncedConfig.environmentID, "env-explicit-override")

        let threadID = UUID()
        let threadIDLower = threadID.uuidString.lowercased()
        try await relay.publishAgentActivity(
            threadID: threadID,
            projectTitle: "Proj",
            threadTitle: "Thread 1",
            phase: .running,
            headline: "Running turn"
        )
        let req1 = try XCTUnwrap(RoutingMockURLProtocol.recordedRequests().last)
        XCTAssertEqual(req1.path, "/v1/environments/env-explicit-override/threads/\(threadIDLower)/agent-activity")
        XCTAssertEqual(req1.body?["state"]?["environmentId"]?.stringValue, "env-explicit-override")
        XCTAssertEqual(req1.body?["state"]?["deepLink"]?.stringValue, "/threads/env-explicit-override/\(threadIDLower)")

        // Empty/nil environmentID falls back to authService.environmentID, and unlink clears it.
        _ = await relay.unlinkCloudRelay()
        XCTAssertNil(await relay.currentRelayConfiguration().environmentID)
        let applyResult = await relay.applyMobileRelayConfig(
            relayUrl: "https://relay.example.test",
            relayIssuer: "https://relay.example.test",
            cloudUserId: "user-1",
            environmentCredential: "cred-fresh",
            cloudMintPublicKey: "pk-1",
            endpointRuntime: nil
        )
        XCTAssertEqual(applyResult["ok"]?.boolValue, true)
        XCTAssertEqual(await relay.currentRelayConfiguration().environmentID, "env-auth-canonical")

        // Disabling Live Activities preference must NOT block activity/notification publishing; only `publishAgentActivity` gates it.
        let prefResult = await relay.updateLiveActivityPreference(enabled: false)
        XCTAssertEqual(prefResult["ok"]?.boolValue, true)
        try await relay.publishAgentActivity(
            threadID: threadID,
            projectTitle: "Proj",
            threadTitle: "Thread 1",
            phase: .completed,
            headline: "Turn completed"
        )
        XCTAssertEqual(RoutingMockURLProtocol.recordedRequests().count, 2)
        XCTAssertEqual(RoutingMockURLProtocol.recordedRequests().last?.path, "/v1/environments/env-auth-canonical/threads/\(threadIDLower)/agent-activity")
        XCTAssertEqual(RoutingMockURLProtocol.recordedRequests().last?.body?["state"]?["phase"]?.stringValue, "completed")

        try await relay.clearAgentActivity(threadID: threadID, force: true)
        XCTAssertEqual(RoutingMockURLProtocol.recordedRequests().count, 3)
        XCTAssertEqual(
            RoutingMockURLProtocol.recordedRequests().last?.path,
            "/v1/environments/env-auth-canonical/threads/\(threadIDLower)/agent-activity"
        )
        XCTAssertEqual(RoutingMockURLProtocol.recordedRequests().last?.body?["state"], .null)

        _ = await relay.updateCloudPreferences(publishAgentActivity: false, holdWebhooksWhileOffline: nil)
        do {
            try await relay.publishAgentActivity(
                threadID: threadID,
                projectTitle: "Proj",
                threadTitle: "Thread 1",
                phase: .running,
                headline: "Should fail"
            )
            XCTFail("Expected CloudRelayError.relayNotConfigured when publishAgentActivity is false")
        } catch let error as CloudRelayError {
            XCTAssertEqual(error, .relayNotConfigured)
        }
        await relay.scheduleAgentActivity(
            threadID: threadID,
            projectTitle: "Proj",
            threadTitle: "Thread 1",
            phase: .running,
            headline: "Blocked",
            debounceSeconds: 0
        )
        try await Task.sleep(nanoseconds: 60_000_000)
        XCTAssertEqual(RoutingMockURLProtocol.recordedRequests().count, 3)
    }

    @MainActor
    func testDirectNotifyFiltersSubagentAndEmptySideChat() async throws {
        let tempRoot = FileManager.default.temporaryDirectory
            .appendingPathComponent("dif-notify-filter-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: tempRoot) }

        let store = ThreadStore(directoryURL: tempRoot.appendingPathComponent("threads", isDirectory: true))
        let checkpoints = CheckpointService(storageRootURL: tempRoot.appendingPathComponent("checkpoints", isDirectory: true))
        let driver = NotifyFilterStubDriver()
        let recordedHooks = DirectNotifyRecorder()
        let engine = OrchestrationEngine(
            threadStore: store,
            checkpointService: checkpoints,
            driverLookup: { kind in kind == driver.kind ? driver : nil },
            directNotifyHook: { payload in
                await recordedHooks.record(payload)
            }
        )

        let parentID = UUID()
        let subagentThread = AgentThreadRecord(
            id: UUID(),
            title: "Child Subagent",
            origin: .subagent,
            modelSelection: ModelSelection(provider: .codex),
            parentThreadID: parentID
        )
        let emptySideChatThread = AgentThreadRecord(
            id: UUID(),
            title: "Empty Side Chat",
            origin: .sideChat,
            modelSelection: ModelSelection(provider: .codex),
            parentThreadID: parentID
        )
        let chatThread = AgentThreadRecord(
            id: UUID(),
            title: "Main Chat",
            origin: .chat,
            modelSelection: ModelSelection(provider: .codex)
        )
        try await store.save(subagentThread)
        try await store.save(emptySideChatThread)
        try await store.save(chatThread)

        _ = try await engine.execute(.dispatchMessage(
            threadID: subagentThread.id,
            text: "Subagent work",
            attachments: [],
            mode: .startImmediately
        ))
        _ = try await engine.execute(.dispatchMessage(
            threadID: chatThread.id,
            text: "Main work",
            attachments: [],
            mode: .startImmediately
        ))
        try await waitUntil {
            await recordedHooks.count() >= 1
        }
        try await Task.sleep(nanoseconds: 80_000_000)
        let hookThreadIDs = await recordedHooks.threadIDs()
        XCTAssertEqual(hookThreadIDs, [chatThread.id])

        // Also verify AppStore.handleDirectNotifyHook suppresses `.subagent` and empty `.sideChat`.
        let appStore = AppStore.shared
        let savedRouting = appStore.settings.notificationRoutingConfig
        let savedDirectConfigs = appStore.settings.directNotifyConfigs
        let savedRelay = appStore.settings.relayConfiguration
        defer {
            appStore.settings.notificationRoutingConfig = savedRouting
            appStore.settings.directNotifyConfigs = savedDirectConfigs
            appStore.settings.relayConfiguration = savedRelay
        }

        let sessionCfg = URLSessionConfiguration.ephemeral
        sessionCfg.protocolClasses = [RoutingMockURLProtocol.self]
        RoutingMockURLProtocol.reset()
        let session = URLSession(configuration: sessionCfg)
        let auth = ConnectAuthService(environmentID: "env-hook-filter", persistToDisk: false)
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
        appStore.settings.directNotifyConfigs = [barkConfig]
        appStore.settings.relayConfiguration = RelayConfiguration(
            isEnabled: true,
            relayURL: "https://relay.example.test",
            environmentCredential: "cred-1",
            publishAgentActivity: true
        )
        appStore.settings.notificationRoutingConfig = NotificationRoutingConfig(routeBySystemIdle: false)

        let coordinator = AgentServicesCoordinator(
            settings: appStore.settings,
            relayService: relayService,
            systemIdleTimeProvider: StubSystemIdleProvider(idleSeconds: 120)
        )
        let emptySideChatSeed = AgentThreadRecord(
            id: UUID(),
            title: "Fresh Empty Side Chat",
            origin: .sideChat,
            modelSelection: ModelSelection(provider: .codex),
            parentThreadID: parentID
        )
        try await coordinator.orchestration.execute(.createThread(
            id: subagentThread.id,
            title: "Subagent",
            origin: .subagent,
            projectID: nil,
            repoRootPath: nil,
            worktreePath: nil,
            modelSelection: ModelSelection(provider: .codex),
            runtimeMode: .approvalRequired,
            interactionMode: .default
        ))
        try await coordinator.orchestration.execute(.createThread(
            id: emptySideChatSeed.id,
            title: "Empty Side Chat",
            origin: .sideChat,
            projectID: nil,
            repoRootPath: nil,
            worktreePath: nil,
            modelSelection: ModelSelection(provider: .codex),
            runtimeMode: .approvalRequired,
            interactionMode: .default
        ))
        try await coordinator.orchestration.execute(.createThread(
            id: chatThread.id,
            title: "Main Chat",
            origin: .chat,
            projectID: nil,
            repoRootPath: nil,
            worktreePath: nil,
            modelSelection: ModelSelection(provider: .codex),
            runtimeMode: .approvalRequired,
            interactionMode: .default
        ))

        await appStore.handleDirectNotifyHook(
            DirectNotifyPayload(threadID: subagentThread.id, threadTitle: "Subagent", turnID: UUID(), kind: .failed, message: "err"),
            coordinator: coordinator
        )
        await appStore.handleDirectNotifyHook(
            DirectNotifyPayload(threadID: emptySideChatSeed.id, threadTitle: "Empty Side Chat", turnID: UUID(), kind: .failed, message: "err"),
            coordinator: coordinator
        )
        try await Task.sleep(nanoseconds: 60_000_000)
        XCTAssertTrue(RoutingMockURLProtocol.recordedRequests().isEmpty)

        await appStore.handleDirectNotifyHook(
            DirectNotifyPayload(threadID: chatThread.id, threadTitle: "Main Chat", turnID: UUID(), kind: .failed, message: "err"),
            coordinator: coordinator
        )
        try await waitUntil {
            RoutingMockURLProtocol.recordedRequests().count >= 2
        }
        XCTAssertTrue(RoutingMockURLProtocol.recordedPaths().contains { $0.hasSuffix("/push") })
        XCTAssertTrue(RoutingMockURLProtocol.recordedPaths().contains { $0.hasSuffix("/agent-activity") })
    }

    func testThreadIndexEntrySummaryFieldsAndBackwardCompatibility() async throws {
        let tempRoot = FileManager.default.temporaryDirectory
            .appendingPathComponent("dif-index-summary-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: tempRoot) }

        let dir = tempRoot.appendingPathComponent("threads", isDirectory: true)
        let store = ThreadStore(directoryURL: dir)

        let start = Date(timeIntervalSince1970: 1_700_000_000)
        let finish = Date(timeIntervalSince1970: 1_700_000_020)
        let reqTime = Date(timeIntervalSince1970: 1_700_000_010)
        let longMarkdown = String(repeating: "x", count: 650)
        let turnID = UUID()
        let pendingItem = AgentTurnItem(
            id: UUID(),
            createdAt: reqTime,
            kind: .runtimeRequest(
                requestID: "req-approve-1",
                title: "Run command?",
                detail: "ls -la",
                questions: [],
                resolution: nil
            )
        )
        let turn = AgentTurnRecord(
            id: turnID,
            clientMessageID: "client-msg-42",
            userMessage: "Check repo",
            items: [pendingItem],
            assistantMarkdown: longMarkdown,
            status: .waitingApproval,
            startedAt: start,
            finishedAt: finish
        )
        let activeThread = AgentThreadRecord(
            id: UUID(),
            title: "Indexed Summary",
            origin: .chat,
            providerSessionID: "prov-sess-99",
            turns: [turn],
            isArchived: false,
            isRunning: true,
            latestTurnStatus: .waitingApproval
        )
        let archivedThread = AgentThreadRecord(
            id: UUID(),
            title: "Archived Thread",
            origin: .chat,
            isArchived: true
        )
        try await store.save(activeThread)
        try await store.save(archivedThread)

        let coldStore = ThreadStore(directoryURL: dir)
        let activeEntries = await coldStore.listIndexEntries(includeArchived: false)
        let decodeCount = await coldStore.fullRecordDecodeCount
        XCTAssertEqual(decodeCount, 0)
        XCTAssertEqual(activeEntries.map(\.id), [activeThread.id])

        let entry = try XCTUnwrap(activeEntries.first)
        XCTAssertEqual(entry.latestTurnID, turnID)
        XCTAssertEqual(entry.latestTurnStartedAt, start)
        XCTAssertEqual(entry.latestTurnFinishedAt, finish)
        XCTAssertEqual(entry.latestMessageRole, "assistant")
        XCTAssertEqual(entry.latestMessagePreview?.count, 500)
        XCTAssertEqual(entry.latestMessagePreview, String(repeating: "x", count: 500))
        XCTAssertEqual(entry.latestClientMessageID, "client-msg-42")
        XCTAssertEqual(entry.pendingRequestID, "req-approve-1")
        XCTAssertEqual(entry.pendingRequestKind, "command")
        XCTAssertEqual(entry.pendingRequestCreatedAt, reqTime)
        XCTAssertEqual(entry.totalVisibleItemCount, 2)
        XCTAssertEqual(entry.providerThreadID, "prov-sess-99")

        var modified = entry
        XCTAssertFalse(entry.differsInSummary(from: modified))
        modified.latestMessagePreview = "changed"
        XCTAssertTrue(entry.differsInSummary(from: modified))

        // Verify OrchestrationEngine.listIndexEntries(includeArchived:)
        let engine = OrchestrationEngine(threadStore: coldStore)
        let engineEntries = await engine.listIndexEntries(includeArchived: true)
        XCTAssertEqual(Set(engineEntries.map(\.id)), Set([activeThread.id, archivedThread.id]))

        // Verify backward compatibility when legacy v2 index.json omits the 11 new optional fields.
        let legacyJSON = """
        {
          "version": 2,
          "entries": [
            {
              "schemaVersion": 2,
              "id": "\(activeThread.id.uuidString)",
              "title": "Legacy Entry",
              "origin": "chat",
              "isPinned": false,
              "isArchived": false,
              "hasUnread": false,
              "isRunning": false,
              "turnCount": 1,
              "createdAt": "2025-01-01T00:00:00Z",
              "updatedAt": "2025-01-01T00:01:00Z"
            }
          ]
        }
        """
        let legacyDir = tempRoot.appendingPathComponent("legacy-threads", isDirectory: true)
        try FileManager.default.createDirectory(at: legacyDir, withIntermediateDirectories: true)
        try Data(legacyJSON.utf8).write(to: legacyDir.appendingPathComponent("index.json"), options: .atomic)

        let legacyStore = ThreadStore(directoryURL: legacyDir)
        let legacyEntries = await legacyStore.listIndexEntries(includeArchived: false)
        XCTAssertEqual(legacyEntries.count, 1)
        let decodedLegacy = try XCTUnwrap(legacyEntries.first)
        XCTAssertEqual(decodedLegacy.id, activeThread.id)
        XCTAssertNil(decodedLegacy.latestTurnID)
        XCTAssertNil(decodedLegacy.latestMessagePreview)
        XCTAssertNil(decodedLegacy.pendingRequestID)
        XCTAssertNil(decodedLegacy.providerThreadID)
    }

    func testAutoReviewDeferralPolicyAndMarkdownSummary() {
        let chatEnabled = AgentThreadRecord(
            title: "Feature A",
            origin: .chat,
            modelSelection: ModelSelection(provider: .codex),
            autoReviewOnFinish: true
        )
        let chatDisabled = AgentThreadRecord(
            title: "Feature B",
            origin: .chat,
            modelSelection: ModelSelection(provider: .codex),
            autoReviewOnFinish: false
        )
        let reviewThread = AgentThreadRecord(
            title: "Review",
            origin: .review,
            modelSelection: ModelSelection(provider: .codex),
            autoReviewOnFinish: true
        )
        let subagentThread = AgentThreadRecord(
            title: "Subagent",
            origin: .subagent,
            modelSelection: ModelSelection(provider: .codex),
            autoReviewOnFinish: true
        )
        let childThread = AgentThreadRecord(
            title: "Child",
            origin: .chat,
            modelSelection: ModelSelection(provider: .codex),
            autoReviewOnFinish: true,
            spawnedByThreadID: UUID()
        )

        XCTAssertTrue(AutoReviewTriggerPolicy.shouldDeferCompletionNotification(for: chatEnabled, isAppStore: false))
        XCTAssertFalse(AutoReviewTriggerPolicy.shouldDeferCompletionNotification(for: chatEnabled, isAppStore: true))
        XCTAssertFalse(AutoReviewTriggerPolicy.shouldDeferCompletionNotification(for: chatDisabled, isAppStore: false))
        XCTAssertFalse(AutoReviewTriggerPolicy.shouldDeferCompletionNotification(for: reviewThread, isAppStore: false))
        XCTAssertFalse(AutoReviewTriggerPolicy.shouldDeferCompletionNotification(for: subagentThread, isAppStore: false))
        XCTAssertFalse(AutoReviewTriggerPolicy.shouldDeferCompletionNotification(for: childThread, isAppStore: false))
        XCTAssertFalse(AutoReviewTriggerPolicy.shouldDeferCompletionNotification(for: nil, isAppStore: false))

        let markdown = """
        # Code Review Report

        ```swift
        let ignoredFence = true
        ```

        ~~~bash
        echo "also ignored"
        ~~~

        - All critical issues fixed and re-verified.
        """
        let summary = AutoReviewTriggerPolicy.summarizeReviewMarkdownForNotification(markdown, maxLength: 80)
        XCTAssertTrue(summary.contains("Code Review Report"))
        XCTAssertTrue(summary.contains("All critical issues fixed"))
        XCTAssertFalse(summary.contains("#"))
        XCTAssertFalse(summary.contains("```"))
        XCTAssertFalse(summary.contains("ignoredFence"))
        XCTAssertFalse(summary.contains("also ignored"))

        var archivedEnabled = chatEnabled
        archivedEnabled.isArchived = true
        var settledEnabled = chatEnabled
        settledEnabled.settledOverride = .settled
        XCTAssertFalse(AutoReviewTriggerPolicy.shouldDeferCompletionNotification(for: archivedEnabled, isAppStore: false))
        XCTAssertFalse(AutoReviewTriggerPolicy.shouldDeferCompletionNotification(for: settledEnabled, isAppStore: false))
    }

    @MainActor
    func testAutoReviewDefersCompletionPushUntilEntireReviewWorkflowFinishes() async throws {
        let store = AppStore.shared
        let savedRouting = store.settings.notificationRoutingConfig
        let savedDirectConfigs = store.settings.directNotifyConfigs
        let savedRelay = store.settings.relayConfiguration
        let savedThreads = store.agentWorkspace.threads
        defer {
            store.settings.notificationRoutingConfig = savedRouting
            store.settings.directNotifyConfigs = savedDirectConfigs
            store.settings.relayConfiguration = savedRelay
            store.agentWorkspace.threads = savedThreads
            RoutingMockURLProtocol.reset()
        }

        let sessionCfg = URLSessionConfiguration.ephemeral
        sessionCfg.protocolClasses = [RoutingMockURLProtocol.self]
        RoutingMockURLProtocol.reset()
        let session = URLSession(configuration: sessionCfg)

        let auth = ConnectAuthService(environmentID: "env-auto-review-defer", persistToDisk: false)
        let relayConfig = RelayConfiguration(
            isEnabled: true,
            relayURL: "https://relay.example.test",
            environmentCredential: "cred-1",
            publishAgentActivity: true
        )
        let relayService = CloudRelayAndNotifyService(
            authService: auth,
            relayConfig: relayConfig,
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
        store.settings.relayConfiguration = relayConfig
        store.settings.notificationRoutingConfig = NotificationRoutingConfig(routeBySystemIdle: false)

        let coordinator = AgentServicesCoordinator(
            settings: store.settings,
            relayService: relayService,
            systemIdleTimeProvider: StubSystemIdleProvider(idleSeconds: 120)
        )
        let desktopRecorder = DesktopNotificationRecorder()
        coordinator.localNotificationSender = { payload in
            await desktopRecorder.record(payload)
        }

        let sourceThreadID = UUID()
        let reviewThreadID = UUID()
        let sourceTurn1 = AgentTurnRecord(
            id: UUID(),
            userMessage: "Implement feature",
            assistantMarkdown: "Implemented feature changes.",
            status: .completed
        )
        let sourceThread = AgentThreadRecord(
            id: sourceThreadID,
            title: "Build Feature",
            origin: .chat,
            modelSelection: ModelSelection(provider: .codex),
            autoReviewOnFinish: true,
            turns: [sourceTurn1]
        )
        store.agentWorkspace.threads = [sourceThread]

        // 1. Source turn finishes -> must hold both desktop banner and mobile push.
        store.handleTurnFinishedBanner(
            threadID: sourceThreadID,
            turn: sourceTurn1,
            coordinator: coordinator,
            isAppActiveOverride: false
        )
        await store.handleDirectNotifyHook(
            DirectNotifyPayload(
                threadID: sourceThreadID,
                threadTitle: sourceThread.title,
                turnID: sourceTurn1.id,
                kind: .completed,
                message: sourceTurn1.assistantMarkdown
            ),
            coordinator: coordinator
        )
        try await Task.sleep(nanoseconds: 80_000_000)

        let desktopBeforeReview = await desktopRecorder.count()
        XCTAssertEqual(desktopBeforeReview, 0, "Desktop completion banner must wait for auto review")
        XCTAssertFalse(
            RoutingMockURLProtocol.recordedPaths().contains { $0.hasSuffix("/push") },
            "Mobile completion push must wait for auto review"
        )

        // 2. Auto review starts and dispatches a fix turn back to source session -> still no push.
        let taskToken: UInt64 = 77
        store.attachDeferredCompletionToAutoReview(
            threadID: sourceThreadID,
            turnID: sourceTurn1.id,
            taskToken: taskToken,
            reviewThreadID: reviewThreadID,
            fallbackTurn: sourceTurn1,
            fallbackThread: sourceThread,
            coordinator: coordinator
        )
        let fixTurn2 = AgentTurnRecord(
            id: UUID(),
            userMessage: "\(AutoReviewTriggerPolicy.reviewSenderBanner)\nFix edge case",
            assistantMarkdown: "Fixed edge case.",
            status: .completed
        )
        store.handleTurnFinishedBanner(
            threadID: sourceThreadID,
            turn: fixTurn2,
            coordinator: coordinator,
            isAppActiveOverride: false
        )
        await store.handleDirectNotifyHook(
            DirectNotifyPayload(
                threadID: sourceThreadID,
                threadTitle: sourceThread.title,
                turnID: fixTurn2.id,
                kind: .completed,
                message: fixTurn2.assistantMarkdown
            ),
            coordinator: coordinator
        )
        try await Task.sleep(nanoseconds: 80_000_000)

        let desktopDuringReview = await desktopRecorder.count()
        XCTAssertEqual(desktopDuringReview, 0, "Fix turns during auto review must not send premature completion banner")
        XCTAssertFalse(
            RoutingMockURLProtocol.recordedPaths().contains { $0.hasSuffix("/push") },
            "Fix turns during auto review must not send premature mobile push"
        )

        // 3. Entire review workflow finishes -> exactly one desktop + one mobile push is dispatched.
        await store.finishDeferredAutoReviewCompletion(
            threadID: sourceThreadID,
            taskToken: taskToken,
            outcome: .completed(reviewMarkdown: "# Review Passed\nNo remaining issues.", reviewThreadID: reviewThreadID),
            coordinator: coordinator
        )
        try await waitUntil {
            await desktopRecorder.count() == 1
                && RoutingMockURLProtocol.recordedPaths().filter { $0.hasSuffix("/push") }.count == 1
        }

        let finalDesktop = await desktopRecorder.all()
        XCTAssertEqual(finalDesktop.count, 1)
        XCTAssertEqual(finalDesktop.first?.threadID, sourceThreadID)
        XCTAssertTrue(finalDesktop.first?.body.contains("Review Passed") == true)
        XCTAssertEqual(RoutingMockURLProtocol.recordedPaths().filter { $0.hasSuffix("/push") }.count, 1)
    }

    @MainActor
    func testAutoReviewSkippedAndSupersededOrderings() async throws {
        let store = AppStore.shared
        let savedRouting = store.settings.notificationRoutingConfig
        let savedDirectConfigs = store.settings.directNotifyConfigs
        let savedRelay = store.settings.relayConfiguration
        let savedThreads = store.agentWorkspace.threads
        defer {
            store.settings.notificationRoutingConfig = savedRouting
            store.settings.directNotifyConfigs = savedDirectConfigs
            store.settings.relayConfiguration = savedRelay
            store.agentWorkspace.threads = savedThreads
            RoutingMockURLProtocol.reset()
        }

        let sessionCfg = URLSessionConfiguration.ephemeral
        sessionCfg.protocolClasses = [RoutingMockURLProtocol.self]
        RoutingMockURLProtocol.reset()
        let session = URLSession(configuration: sessionCfg)

        let auth = ConnectAuthService(environmentID: "env-auto-review-skip", persistToDisk: false)
        let relayConfig = RelayConfiguration(
            isEnabled: true,
            relayURL: "https://relay.example.test",
            environmentCredential: "cred-1",
            publishAgentActivity: true
        )
        let relayService = CloudRelayAndNotifyService(
            authService: auth,
            relayConfig: relayConfig,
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
        store.settings.relayConfiguration = relayConfig
        store.settings.notificationRoutingConfig = NotificationRoutingConfig(routeBySystemIdle: false)

        let coordinator = AgentServicesCoordinator(
            settings: store.settings,
            relayService: relayService,
            systemIdleTimeProvider: StubSystemIdleProvider(idleSeconds: 120)
        )
        let desktopRecorder = DesktopNotificationRecorder()
        coordinator.localNotificationSender = { payload in
            await desktopRecorder.record(payload)
        }

        let threadID = UUID()
        let turn1 = AgentTurnRecord(id: UUID(), userMessage: "Explain API", assistantMarkdown: "Here is the answer.", status: .completed)
        let turn2 = AgentTurnRecord(id: UUID(), userMessage: "Another question", assistantMarkdown: "Second answer.", status: .completed)
        let turn3 = AgentTurnRecord(id: UUID(), userMessage: "Queued step 1", assistantMarkdown: "Step 1 done.", status: .completed)
        let thread = AgentThreadRecord(
            id: threadID,
            title: "Q&A Session",
            origin: .chat,
            modelSelection: ModelSelection(provider: .codex),
            autoReviewOnFinish: true,
            turns: [turn1, turn2, turn3]
        )
        store.agentWorkspace.threads = [thread]

        // Order A: DirectNotifyHook arrives first, then desktop banner, then auto-review skips -> both fire once.
        await store.handleDirectNotifyHook(
            DirectNotifyPayload(threadID: threadID, threadTitle: thread.title, turnID: turn1.id, kind: .completed, message: turn1.assistantMarkdown),
            coordinator: coordinator
        )
        store.handleTurnFinishedBanner(threadID: threadID, turn: turn1, coordinator: coordinator, isAppActiveOverride: false)
        store.resolveAutoReviewEvaluationSkipped(threadID: threadID, turnID: turn1.id, coordinator: coordinator)
        try await waitUntil {
            await desktopRecorder.count() == 1
                && RoutingMockURLProtocol.recordedPaths().filter { $0.hasSuffix("/push") }.count == 1
        }

        // Order B: Desktop banner arrives, auto-review skips before DirectNotifyHook arrives -> late hook still fires once.
        store.handleTurnFinishedBanner(threadID: threadID, turn: turn2, coordinator: coordinator, isAppActiveOverride: false)
        store.resolveAutoReviewEvaluationSkipped(threadID: threadID, turnID: turn2.id, coordinator: coordinator)
        await store.handleDirectNotifyHook(
            DirectNotifyPayload(threadID: threadID, threadTitle: thread.title, turnID: turn2.id, kind: .completed, message: turn2.assistantMarkdown),
            coordinator: coordinator
        )
        try await waitUntil {
            await desktopRecorder.count() == 2
                && RoutingMockURLProtocol.recordedPaths().filter { $0.hasSuffix("/push") }.count == 2
        }

        // Order C: Turn is superseded by next turn / queued follow-up -> late hook does NOT emit stale push.
        store.handleTurnFinishedBanner(threadID: threadID, turn: turn3, coordinator: coordinator, isAppActiveOverride: false)
        store.resolveAutoReviewEvaluationSuperseded(threadID: threadID, turnID: turn3.id, coordinator: coordinator)
        await store.handleDirectNotifyHook(
            DirectNotifyPayload(threadID: threadID, threadTitle: thread.title, turnID: turn3.id, kind: .completed, message: turn3.assistantMarkdown),
            coordinator: coordinator
        )
        try await Task.sleep(nanoseconds: 60_000_000)
        let desktopAfterSuperseded = await desktopRecorder.count()
        XCTAssertEqual(desktopAfterSuperseded, 2)
        XCTAssertEqual(RoutingMockURLProtocol.recordedPaths().filter { $0.hasSuffix("/push") }.count, 2)
    }

    @MainActor
    func testAutoReviewFailureNoChangesCancellationAndSourceFailureSemantics() async throws {
        let store = AppStore.shared
        let savedRouting = store.settings.notificationRoutingConfig
        let savedDirectConfigs = store.settings.directNotifyConfigs
        let savedRelay = store.settings.relayConfiguration
        let savedThreads = store.agentWorkspace.threads
        defer {
            store.settings.notificationRoutingConfig = savedRouting
            store.settings.directNotifyConfigs = savedDirectConfigs
            store.settings.relayConfiguration = savedRelay
            store.agentWorkspace.threads = savedThreads
            RoutingMockURLProtocol.reset()
        }

        let sessionCfg = URLSessionConfiguration.ephemeral
        sessionCfg.protocolClasses = [RoutingMockURLProtocol.self]
        RoutingMockURLProtocol.reset()
        let session = URLSession(configuration: sessionCfg)

        let auth = ConnectAuthService(environmentID: "env-auto-review-edge", persistToDisk: false)
        let relayConfig = RelayConfiguration(
            isEnabled: true,
            relayURL: "https://relay.example.test",
            environmentCredential: "cred-1",
            publishAgentActivity: true
        )
        let relayService = CloudRelayAndNotifyService(
            authService: auth,
            relayConfig: relayConfig,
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
        store.settings.relayConfiguration = relayConfig
        // Active user at Mac: normal completions stay desktop-only, failures still push to mobile.
        store.settings.notificationRoutingConfig = NotificationRoutingConfig(
            routeBySystemIdle: true,
            idleThresholdSeconds: 60
        )

        let idleProvider = StubSystemIdleProvider(idleSeconds: 5)
        let coordinator = AgentServicesCoordinator(
            settings: store.settings,
            relayService: relayService,
            systemIdleTimeProvider: idleProvider
        )
        let desktopRecorder = DesktopNotificationRecorder()
        coordinator.localNotificationSender = { payload in
            await desktopRecorder.record(payload)
        }

        let threadID = UUID()
        let thread = AgentThreadRecord(
            id: threadID,
            title: "Edge Cases",
            origin: .chat,
            modelSelection: ModelSelection(provider: .codex),
            autoReviewOnFinish: true
        )
        store.agentWorkspace.threads = [thread]

        // 1. Source turn failure must never be deferred even with autoReviewOnFinish enabled.
        let failedTurn = AgentTurnRecord(id: UUID(), userMessage: "Run", assistantMarkdown: "", status: .failed("Quota exhausted"))
        store.handleTurnFinishedBanner(threadID: threadID, turn: failedTurn, coordinator: coordinator, isAppActiveOverride: false)
        await store.handleDirectNotifyHook(
            DirectNotifyPayload(threadID: threadID, threadTitle: thread.title, turnID: failedTurn.id, kind: .failed, message: "Quota exhausted"),
            coordinator: coordinator
        )
        try await waitUntil {
            await desktopRecorder.count() == 1
                && RoutingMockURLProtocol.recordedPaths().filter { $0.hasSuffix("/push") }.count == 1
        }

        // 2. Cancelled auto review clears deferred push without sending a completion notification.
        let cancelledTurn = AgentTurnRecord(id: UUID(), userMessage: "Edit 2", assistantMarkdown: "Done 2", status: .completed)
        store.handleTurnFinishedBanner(threadID: threadID, turn: cancelledTurn, coordinator: coordinator, isAppActiveOverride: false)
        store.attachDeferredCompletionToAutoReview(
            threadID: threadID,
            turnID: cancelledTurn.id,
            taskToken: 101,
            fallbackTurn: cancelledTurn,
            fallbackThread: thread,
            coordinator: coordinator
        )
        store.cancelDeferredAutoReviewCompletion(threadID: threadID, taskToken: 101, coordinator: coordinator)
        try await Task.sleep(nanoseconds: 60_000_000)
        let desktopAfterCancel = await desktopRecorder.count()
        XCTAssertEqual(desktopAfterCancel, 1)
        XCTAssertEqual(RoutingMockURLProtocol.recordedPaths().filter { $0.hasSuffix("/push") }.count, 1)

        // 3. Failed auto review delivers failure notification to both desktop and mobile.
        let reviewFailTurn = AgentTurnRecord(id: UUID(), userMessage: "Edit 3", assistantMarkdown: "Done 3", status: .completed)
        store.handleTurnFinishedBanner(threadID: threadID, turn: reviewFailTurn, coordinator: coordinator, isAppActiveOverride: false)
        store.attachDeferredCompletionToAutoReview(
            threadID: threadID,
            turnID: reviewFailTurn.id,
            taskToken: 102,
            fallbackTurn: reviewFailTurn,
            fallbackThread: thread,
            coordinator: coordinator
        )
        await store.finishDeferredAutoReviewCompletion(
            threadID: threadID,
            taskToken: 102,
            outcome: .failed(message: "Reviewer model timeout", reviewThreadID: nil),
            coordinator: coordinator
        )
        try await waitUntil {
            await desktopRecorder.count() == 2
                && RoutingMockURLProtocol.recordedPaths().filter { $0.hasSuffix("/push") }.count == 2
        }

        // 4. Auto review finding noChangesToReview releases the normal source completion push (routing by current idle).
        idleProvider.setIdleSeconds(120)
        let noChangesTurn = AgentTurnRecord(id: UUID(), userMessage: "Edit 4", assistantMarkdown: "Already committed", status: .completed)
        store.handleTurnFinishedBanner(threadID: threadID, turn: noChangesTurn, coordinator: coordinator, isAppActiveOverride: false)
        store.attachDeferredCompletionToAutoReview(
            threadID: threadID,
            turnID: noChangesTurn.id,
            taskToken: 103,
            fallbackTurn: noChangesTurn,
            fallbackThread: thread,
            coordinator: coordinator
        )
        await store.finishDeferredAutoReviewCompletion(
            threadID: threadID,
            taskToken: 103,
            outcome: .noChangesToReview,
            coordinator: coordinator
        )
        try await waitUntil {
            RoutingMockURLProtocol.recordedPaths().filter { $0.hasSuffix("/push") }.count == 3
        }
        let desktopAfterNoChanges = await desktopRecorder.count()
        XCTAssertEqual(desktopAfterNoChanges, 2, "While idle >= 60s, noChangesToReview completion routes to mobile only")
    }

    @MainActor
    func testAutoReviewReviewFixesCoverage() async throws {
        let store = AppStore.shared
        let savedRouting = store.settings.notificationRoutingConfig
        let savedDirectConfigs = store.settings.directNotifyConfigs
        let savedRelay = store.settings.relayConfiguration
        let savedThreads = store.agentWorkspace.threads
        let savedAIState = store.agentWorkspace.changedFilesAIStateByThreadID
        defer {
            store.settings.notificationRoutingConfig = savedRouting
            store.settings.directNotifyConfigs = savedDirectConfigs
            store.settings.relayConfiguration = savedRelay
            store.agentWorkspace.threads = savedThreads
            store.agentWorkspace.changedFilesAIStateByThreadID = savedAIState
        }

        let sessionCfg = URLSessionConfiguration.ephemeral
        sessionCfg.protocolClasses = [RoutingMockURLProtocol.self]
        RoutingMockURLProtocol.reset()
        let session = URLSession(configuration: sessionCfg)

        let auth = ConnectAuthService(environmentID: "env-review-fixes", persistToDisk: false)
        let relayConfig = RelayConfiguration(
            isEnabled: true,
            relayURL: "https://relay.example.test",
            environmentCredential: "cred-1",
            publishAgentActivity: true
        )
        let relayService = CloudRelayAndNotifyService(
            authService: auth,
            relayConfig: relayConfig,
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
        store.settings.relayConfiguration = relayConfig
        store.settings.notificationRoutingConfig = NotificationRoutingConfig(routeBySystemIdle: false)

        let coordinator = AgentServicesCoordinator(
            settings: store.settings,
            relayService: relayService,
            systemIdleTimeProvider: StubSystemIdleProvider(idleSeconds: 120)
        )
        let desktopRecorder = DesktopNotificationRecorder()
        coordinator.localNotificationSender = { payload in
            await desktopRecorder.record(payload)
        }

        // 1. Replacing an active auto-review task:
        //    - manual replacement clears old deferred so future turns are never stuck
        //    - auto replacement rebinds token so new token settles cleanly
        let threadID = UUID()
        let turn1 = AgentTurnRecord(id: UUID(), userMessage: "Edit", assistantMarkdown: "Done 1", status: .completed)
        let thread = AgentThreadRecord(
            id: threadID,
            title: "Replace Test",
            origin: .chat,
            modelSelection: ModelSelection(provider: .codex),
            autoReviewOnFinish: true,
            turns: [turn1]
        )
        store.agentWorkspace.threads = [thread]

        store.attachDeferredCompletionToAutoReview(
            threadID: threadID,
            turnID: turn1.id,
            taskToken: 1,
            reviewThreadID: UUID(),
            fallbackTurn: turn1,
            fallbackThread: thread,
            coordinator: coordinator
        )
        // Auto-triggered replacement rebinds token 1 -> 2.
        store.reconcileDeferredAutoReviewOnReviewTaskReplaced(
            threadID: threadID,
            newTaskToken: 2,
            isAutoTriggered: true,
            coordinator: coordinator
        )
        if case .reviewRunning(let reboundToken, let reboundReviewID) = coordinator.deferredAutoReviewNotificationsByThreadID[threadID]?.phase {
            XCTAssertEqual(reboundToken, 2)
            XCTAssertNil(reboundReviewID)
        } else {
            XCTFail("Expected deferred auto-review phase to remain reviewRunning with rebound token 2")
        }
        // Manual replacement clears deferred completely so subsequent turns do not get swallowed.
        store.reconcileDeferredAutoReviewOnReviewTaskReplaced(
            threadID: threadID,
            newTaskToken: 3,
            isAutoTriggered: false,
            coordinator: coordinator
        )
        XCTAssertNil(coordinator.deferredAutoReviewNotificationsByThreadID[threadID])

        // 2. Manual review fix turn does NOT create a fake auto-review deferral.
        let manualThreadID = UUID()
        let manualFixTurn = AgentTurnRecord(
            id: UUID(),
            userMessage: "\(AutoReviewTriggerPolicy.reviewSenderBanner)\nFix bug",
            assistantMarkdown: "Fixed",
            status: .completed
        )
        let manualThread = AgentThreadRecord(
            id: manualThreadID,
            title: "Manual Review Thread",
            origin: .chat,
            modelSelection: ModelSelection(provider: .codex),
            autoReviewOnFinish: false,
            turns: [manualFixTurn]
        )
        store.agentWorkspace.threads = [thread, manualThread]
        store.agentWorkspace.updateChangedFilesAIState(for: manualThreadID) { state in
            state.review = .running(startedAt: Date())
        }
        store.handleTurnFinishedBanner(threadID: manualThreadID, turn: manualFixTurn, coordinator: coordinator, isAppActiveOverride: false)
        await store.handleDirectNotifyHook(
            DirectNotifyPayload(threadID: manualThreadID, threadTitle: manualThread.title, turnID: manualFixTurn.id, kind: .completed, message: "Fixed"),
            coordinator: coordinator
        )
        XCTAssertNil(coordinator.deferredAutoReviewNotificationsByThreadID[manualThreadID])
        XCTAssertEqual(coordinator.autoReviewNotificationOutcomeByTurnID[manualFixTurn.id], .handledByAutoReview)

        // 3. Archived / settled / deleted thread does not emit ghost push on review finish.
        var archivedThread = thread
        archivedThread.isArchived = true
        store.agentWorkspace.threads = [archivedThread]
        store.attachDeferredCompletionToAutoReview(
            threadID: threadID,
            turnID: UUID(),
            taskToken: 10,
            fallbackTurn: turn1,
            fallbackThread: archivedThread,
            coordinator: coordinator
        )
        await store.finishDeferredAutoReviewCompletion(
            threadID: threadID,
            taskToken: 10,
            outcome: .completed(reviewMarkdown: "# Done", reviewThreadID: nil),
            coordinator: coordinator
        )
        try await Task.sleep(nanoseconds: 60_000_000)
        let desktopAfterArchived = await desktopRecorder.count()
        XCTAssertEqual(desktopAfterArchived, 0)
        XCTAssertTrue(RoutingMockURLProtocol.recordedPaths().filter { $0.hasSuffix("/push") }.isEmpty)

        // 4. Guest-shared turn never synthesizes a host-facing deferred completion push;
        //    and heartbeat HEARTBEAT_OK stays silent on both desktop and mobile even on noChangesToReview.
        let guestTurn = AgentTurnRecord(
            id: UUID(),
            userMessage: "Guest edit",
            assistantMarkdown: "Guest done",
            status: .completed,
            guestSenderName: "Guest"
        )
        store.agentWorkspace.threads = [thread]
        store.attachDeferredCompletionToAutoReview(
            threadID: threadID,
            turnID: guestTurn.id,
            taskToken: 11,
            fallbackTurn: guestTurn,
            fallbackThread: thread,
            coordinator: coordinator
        )
        XCTAssertNil(coordinator.deferredAutoReviewNotificationsByThreadID[threadID])

        let hbTask = ScheduledTaskRecord(
            name: "Heartbeat",
            kind: .interval,
            intervalSeconds: 300,
            prompt: "ping",
            isHeartbeat: true
        )
        _ = await SchedulerService.shared.upsert(hbTask)
        let hbThreadID = UUID()
        let hbTurn = AgentTurnRecord(id: UUID(), userMessage: "ping", assistantMarkdown: "HEARTBEAT_OK", status: .completed)
        let hbThread = AgentThreadRecord(
            id: hbThreadID,
            title: "Heartbeat Thread",
            origin: .chat,
            modelSelection: ModelSelection(provider: .codex),
            autoReviewOnFinish: true,
            turns: [hbTurn],
            scheduledTaskID: hbTask.id
        )
        store.agentWorkspace.threads = [hbThread]
        store.attachDeferredCompletionToAutoReview(
            threadID: hbThreadID,
            turnID: hbTurn.id,
            taskToken: 12,
            fallbackTurn: hbTurn,
            fallbackThread: hbThread,
            coordinator: coordinator
        )
        await store.finishDeferredAutoReviewCompletion(
            threadID: hbThreadID,
            taskToken: 12,
            outcome: .noChangesToReview,
            coordinator: coordinator
        )
        _ = await SchedulerService.shared.delete(id: hbTask.id)
        try await Task.sleep(nanoseconds: 60_000_000)
        let desktopAfterHeartbeat = await desktopRecorder.count()
        XCTAssertEqual(desktopAfterHeartbeat, 0)
        XCTAssertTrue(RoutingMockURLProtocol.recordedPaths().filter { $0.hasSuffix("/push") }.isEmpty)

        // 5. FIFO cache eviction keeps recent entries instead of clearing all.
        let firstID = UUID()
        store.recordAutoReviewNotificationOutcome(.skipped, forTurnID: firstID, coordinator: coordinator)
        var recentID = firstID
        for _ in 0..<520 {
            recentID = UUID()
            store.recordAutoReviewNotificationOutcome(.handledByAutoReview, forTurnID: recentID, coordinator: coordinator)
        }
        XCTAssertNil(coordinator.autoReviewNotificationOutcomeByTurnID[firstID])
        XCTAssertEqual(coordinator.autoReviewNotificationOutcomeByTurnID[recentID], .handledByAutoReview)
        XCTAssertLessThanOrEqual(coordinator.autoReviewNotificationOutcomeByTurnID.count, 512)

        // 6. Placeholder "Turn completed" from early DirectNotifyHook does not leak into sourcePreview.
        let emptyTurn = AgentTurnRecord(id: UUID(), userMessage: "Silent", assistantMarkdown: "", status: .completed)
        let emptyThread = AgentThreadRecord(
            id: UUID(),
            title: "Empty Preview",
            origin: .chat,
            modelSelection: ModelSelection(provider: .codex),
            autoReviewOnFinish: true,
            turns: [emptyTurn]
        )
        store.agentWorkspace.threads = [emptyThread]
        await store.handleDirectNotifyHook(
            DirectNotifyPayload(threadID: emptyThread.id, threadTitle: emptyThread.title, turnID: emptyTurn.id, kind: .completed, message: "Turn completed"),
            coordinator: coordinator
        )
        XCTAssertEqual(coordinator.deferredAutoReviewNotificationsByThreadID[emptyThread.id]?.sourcePreview, "")
    }

    @MainActor
    func testGuestMessageApprovalFollowsNormalIdleRoutingAndMobilePush() async throws {
        let store = AppStore.shared
        let savedRouting = store.settings.notificationRoutingConfig
        let savedDirectConfigs = store.settings.directNotifyConfigs
        let savedRelay = store.settings.relayConfiguration
        let savedThreads = store.agentWorkspace.threads
        defer {
            store.settings.notificationRoutingConfig = savedRouting
            store.settings.directNotifyConfigs = savedDirectConfigs
            store.settings.relayConfiguration = savedRelay
            store.agentWorkspace.threads = savedThreads
            RoutingMockURLProtocol.reset()
        }

        let sessionCfg = URLSessionConfiguration.ephemeral
        sessionCfg.protocolClasses = [RoutingMockURLProtocol.self]
        RoutingMockURLProtocol.reset()
        let session = URLSession(configuration: sessionCfg)

        let auth = ConnectAuthService(environmentID: "env-share-routing-test", persistToDisk: false)
        let relayConfig = RelayConfiguration(
            isEnabled: true,
            relayURL: "https://relay.example.test",
            environmentCredential: "cred-share-1",
            publishAgentActivity: true
        )
        let relayService = CloudRelayAndNotifyService(
            authService: auth,
            relayConfig: relayConfig,
            urlSession: session,
            activityStateURL: nil
        )
        let barkConfig = DirectNotifyConfig(
            channel: .bark,
            isEnabled: true,
            endpointURL: "https://bark.example.test",
            topicOrKey: "device-key",
            notifyOnCompletion: false,
            notifyOnFailure: false,
            notifyOnApproval: true
        )
        await relayService.updateDirectNotifyConfigs([barkConfig])

        store.settings.directNotifyConfigs = [barkConfig]
        store.settings.relayConfiguration = relayConfig
        store.settings.notificationRoutingConfig = NotificationRoutingConfig(
            routeBySystemIdle: true,
            idleThresholdSeconds: 60
        )

        let idleProvider = StubSystemIdleProvider(idleSeconds: 10)
        let coordinator = AgentServicesCoordinator(
            settings: store.settings,
            relayService: relayService,
            systemIdleTimeProvider: idleProvider
        )
        let desktopRecorder = DesktopNotificationRecorder()
        coordinator.localNotificationSender = { payload in
            await desktopRecorder.record(payload)
        }

        let threadID = UUID()
        let thread = AgentThreadRecord(
            id: threadID,
            title: "Shared Thread",
            repoRootPath: "/tmp/repo",
            modelSelection: ModelSelection(provider: .codex, modelID: "gpt-5.4")
        )
        store.agentWorkspace.threads = [thread]

        // 1. Active user (< 60s idle): desktop notification fires; mobile push & Relay are suppressed.
        let activeMsg = SessionShareGuestMessage(
            id: UUID(),
            shareID: "share-1",
            threadID: threadID,
            visitorID: "v-1",
            guestName: "Alice",
            text: "Please delete build artifacts",
            attachments: [],
            createdAt: Date(),
            status: .pendingApproval,
            riskVerdict: SessionShareRiskVerdict(
                isRisky: true,
                reason: "Requests deleting files",
                category: "file_modify",
                isFallbackError: false
            ),
            dispatchedTurnID: nil,
            autoApproved: false
        )
        await store.handleGuestMessageApprovalNotification(
            threadID: threadID,
            message: activeMsg,
            threadTitle: thread.title,
            coordinator: coordinator,
            isAppActiveOverride: false
        )

        let desktopAfterActive = await desktopRecorder.all()
        XCTAssertEqual(desktopAfterActive.count, 1)
        XCTAssertEqual(desktopAfterActive.first?.identifier, "share-approval-\(activeMsg.id.uuidString)")
        XCTAssertTrue(RoutingMockURLProtocol.recordedPaths().isEmpty)

        // 2. Idle user (>= 60s idle) with active mobile channels: desktop skipped; Relay + Bark push sent.
        idleProvider.setIdleSeconds(120)
        let idleMsg = SessionShareGuestMessage(
            id: UUID(),
            shareID: "share-1",
            threadID: threadID,
            visitorID: "v-2",
            guestName: "Bob",
            text: "Run deployment script",
            attachments: [],
            createdAt: Date(),
            status: .pendingApproval,
            riskVerdict: SessionShareRiskVerdict(
                isRisky: true,
                reason: "Requests command execution",
                category: "command_exec",
                isFallbackError: false
            ),
            dispatchedTurnID: nil,
            autoApproved: false
        )
        await store.handleGuestMessageApprovalNotification(
            threadID: threadID,
            message: idleMsg,
            threadTitle: thread.title,
            coordinator: coordinator,
            isAppActiveOverride: false
        )

        try await waitUntil {
            let paths = RoutingMockURLProtocol.recordedPaths()
            return paths.contains(where: { $0.hasSuffix("/push") })
                && paths.contains(where: { $0.hasSuffix("/agent-activity") })
        }

        let desktopAfterIdle = await desktopRecorder.all()
        XCTAssertEqual(desktopAfterIdle.count, 1)
        let recorded = RoutingMockURLProtocol.recordedRequests()
        XCTAssertTrue(recorded.contains(where: { $0.path.hasSuffix("/push") }))
        let activityReq = recorded.first(where: { $0.path.hasSuffix("/agent-activity") })
        XCTAssertEqual(
            activityReq?.body?.objectValue?["state"]?.objectValue?["phase"]?.stringValue,
            RelayAwarenessPhase.waitingForApproval.rawValue
        )

        // 3. Idle user without any active mobile channel: falls back to desktop notification.
        RoutingMockURLProtocol.reset()
        store.settings.directNotifyConfigs = []
        store.settings.relayConfiguration = RelayConfiguration()
        let fallbackMsg = SessionShareGuestMessage(
            id: UUID(),
            shareID: "share-1",
            threadID: threadID,
            visitorID: "v-3",
            guestName: "Carol",
            text: "Modify config",
            attachments: [],
            createdAt: Date(),
            status: .pendingApproval,
            riskVerdict: nil,
            dispatchedTurnID: nil,
            autoApproved: false
        )
        await store.handleGuestMessageApprovalNotification(
            threadID: threadID,
            message: fallbackMsg,
            threadTitle: thread.title,
            coordinator: coordinator,
            isAppActiveOverride: false
        )

        let desktopAfterFallback = await desktopRecorder.all()
        XCTAssertEqual(desktopAfterFallback.count, 2)
        XCTAssertEqual(desktopAfterFallback.last?.identifier, "share-approval-\(fallbackMsg.id.uuidString)")
        XCTAssertTrue(RoutingMockURLProtocol.recordedPaths().isEmpty)

        // 4. Idle routing disabled: active user still receives both desktop and mobile push.
        RoutingMockURLProtocol.reset()
        idleProvider.setIdleSeconds(5)
        store.settings.directNotifyConfigs = [barkConfig]
        store.settings.relayConfiguration = relayConfig
        store.settings.notificationRoutingConfig = NotificationRoutingConfig(
            routeBySystemIdle: false,
            idleThresholdSeconds: 60
        )
        let bothMsg = SessionShareGuestMessage(
            id: UUID(),
            shareID: "share-1",
            threadID: threadID,
            visitorID: "v-4",
            guestName: "Dave",
            text: "Update schema",
            attachments: [],
            createdAt: Date(),
            status: .pendingApproval,
            riskVerdict: nil,
            dispatchedTurnID: nil,
            autoApproved: false
        )
        await store.handleGuestMessageApprovalNotification(
            threadID: threadID,
            message: bothMsg,
            threadTitle: thread.title,
            coordinator: coordinator,
            isAppActiveOverride: false
        )

        try await waitUntil {
            let paths = RoutingMockURLProtocol.recordedPaths()
            return paths.contains(where: { $0.hasSuffix("/push") })
                && paths.contains(where: { $0.hasSuffix("/agent-activity") })
        }
        let desktopAfterBoth = await desktopRecorder.all()
        XCTAssertEqual(desktopAfterBoth.count, 3)
        XCTAssertEqual(desktopAfterBoth.last?.identifier, "share-approval-\(bothMsg.id.uuidString)")
        let pathsAfterBoth = RoutingMockURLProtocol.recordedPaths()
        XCTAssertTrue(pathsAfterBoth.contains(where: { $0.hasSuffix("/push") }))
        XCTAssertTrue(pathsAfterBoth.contains(where: { $0.hasSuffix("/agent-activity") }))
    }

    @MainActor
    func testGuestMessageApprovalSuppressesDesktopWhenActivelyViewingThread() async {
        let store = AppStore.shared
        let savedRouting = store.settings.notificationRoutingConfig
        let savedDirectConfigs = store.settings.directNotifyConfigs
        let savedRelay = store.settings.relayConfiguration
        let savedThreads = store.agentWorkspace.threads
        let savedSelected = store.agentWorkspace.selectedThreadID
        let savedPaneVisible = store.agentPaneVisible
        defer {
            store.settings.notificationRoutingConfig = savedRouting
            store.settings.directNotifyConfigs = savedDirectConfigs
            store.settings.relayConfiguration = savedRelay
            store.agentWorkspace.threads = savedThreads
            store.agentWorkspace.selectedThreadID = savedSelected
            store.agentPaneVisible = savedPaneVisible
        }

        store.settings.directNotifyConfigs = []
        store.settings.relayConfiguration = RelayConfiguration()
        store.settings.notificationRoutingConfig = NotificationRoutingConfig(
            routeBySystemIdle: true,
            idleThresholdSeconds: 60
        )

        let threadID = UUID()
        let thread = AgentThreadRecord(id: threadID, title: "Active Viewing Thread")
        store.agentWorkspace.threads = [thread]
        store.agentWorkspace.selectedThreadID = threadID
        store.agentPaneVisible = true

        let coordinator = AgentServicesCoordinator(
            settings: store.settings,
            systemIdleTimeProvider: StubSystemIdleProvider(idleSeconds: 5)
        )
        let desktopRecorder = DesktopNotificationRecorder()
        coordinator.localNotificationSender = { payload in
            await desktopRecorder.record(payload)
        }

        let msg = SessionShareGuestMessage(
            id: UUID(),
            shareID: "share-view",
            threadID: threadID,
            visitorID: "v-1",
            guestName: "Alice",
            text: "Run lint",
            attachments: [],
            createdAt: Date(),
            status: .pendingApproval,
            riskVerdict: nil,
            dispatchedTurnID: nil,
            autoApproved: false
        )
        await store.handleGuestMessageApprovalNotification(
            threadID: threadID,
            message: msg,
            threadTitle: thread.title,
            coordinator: coordinator,
            isAppActiveOverride: true,
            windowVisibleOverride: true
        )

        let delivered = await desktopRecorder.all()
        XCTAssertTrue(delivered.isEmpty)
    }

    @MainActor
    func testGuestMessageApprovalStaleGuardSkipsDesktopAndMobilePush() async {
        let store = AppStore.shared
        let savedRouting = store.settings.notificationRoutingConfig
        let savedDirectConfigs = store.settings.directNotifyConfigs
        let savedRelay = store.settings.relayConfiguration
        let savedThreads = store.agentWorkspace.threads
        defer {
            store.settings.notificationRoutingConfig = savedRouting
            store.settings.directNotifyConfigs = savedDirectConfigs
            store.settings.relayConfiguration = savedRelay
            store.agentWorkspace.threads = savedThreads
            RoutingMockURLProtocol.reset()
        }

        let sessionCfg = URLSessionConfiguration.ephemeral
        sessionCfg.protocolClasses = [RoutingMockURLProtocol.self]
        RoutingMockURLProtocol.reset()
        let session = URLSession(configuration: sessionCfg)

        let auth = ConnectAuthService(environmentID: "env-stale-guard", persistToDisk: false)
        let relayConfig = RelayConfiguration(
            isEnabled: true,
            relayURL: "https://relay.example.test",
            environmentCredential: "cred-stale",
            publishAgentActivity: true
        )
        let relayService = CloudRelayAndNotifyService(
            authService: auth,
            relayConfig: relayConfig,
            urlSession: session,
            activityStateURL: nil
        )
        let barkConfig = DirectNotifyConfig(
            channel: .bark,
            isEnabled: true,
            endpointURL: "https://bark.example.test",
            topicOrKey: "device-key",
            notifyOnApproval: true
        )
        await relayService.updateDirectNotifyConfigs([barkConfig])

        store.settings.directNotifyConfigs = [barkConfig]
        store.settings.relayConfiguration = relayConfig
        store.settings.notificationRoutingConfig = NotificationRoutingConfig(
            routeBySystemIdle: false,
            idleThresholdSeconds: 60
        )

        let coordinator = AgentServicesCoordinator(
            settings: store.settings,
            relayService: relayService,
            systemIdleTimeProvider: StubSystemIdleProvider(idleSeconds: 120)
        )
        let desktopRecorder = DesktopNotificationRecorder()
        coordinator.localNotificationSender = { payload in
            await desktopRecorder.record(payload)
        }

        let threadID = UUID()
        let msg = SessionShareGuestMessage(
            id: UUID(),
            shareID: "share-stale",
            threadID: threadID,
            visitorID: "v-stale",
            guestName: "Eve",
            text: "Already dismissed",
            attachments: [],
            createdAt: Date(),
            status: .pendingApproval,
            riskVerdict: nil,
            dispatchedTurnID: nil,
            autoApproved: false
        )
        await store.handleGuestMessageApprovalNotification(
            threadID: threadID,
            message: msg,
            threadTitle: "Stale Thread",
            coordinator: coordinator,
            isAppActiveOverride: false,
            shouldStillNotify: { false }
        )

        let delivered = await desktopRecorder.all()
        XCTAssertTrue(delivered.isEmpty)
        XCTAssertTrue(RoutingMockURLProtocol.recordedPaths().isEmpty)
        XCTAssertFalse(coordinator.guestApprovalRelayThreadIDs.contains(threadID))
    }

    @MainActor
    func testGuestApprovalSnapshotRemovesBatchDeliveredNotifications() {
        let store = AppStore.shared
        let savedPending = store.agentWorkspace.pendingGuestMessagesByThreadID
        let savedShares = store.agentWorkspace.sessionSharesByThreadID
        let savedAlert = store.agentWorkspace.activeGuestRiskAlert
        let savedRemover = MacDeviceService.shared.deliveredIdentifierRemoverOverrideForTesting
        defer {
            store.agentWorkspace.pendingGuestMessagesByThreadID = savedPending
            store.agentWorkspace.sessionSharesByThreadID = savedShares
            store.agentWorkspace.activeGuestRiskAlert = savedAlert
            MacDeviceService.shared.deliveredIdentifierRemoverOverrideForTesting = savedRemover
        }

        let threadID = UUID()
        let msg1 = SessionShareGuestMessage(
            id: UUID(),
            shareID: "s-batch",
            threadID: threadID,
            visitorID: "v1",
            guestName: "Alice",
            text: "Option A",
            attachments: [],
            createdAt: Date(),
            status: .pendingApproval,
            riskVerdict: nil,
            dispatchedTurnID: nil,
            autoApproved: false
        )
        let msg2 = SessionShareGuestMessage(
            id: UUID(),
            shareID: "s-batch",
            threadID: threadID,
            visitorID: "v2",
            guestName: "Bob",
            text: "Option B",
            attachments: [],
            createdAt: Date(),
            status: .pendingApproval,
            riskVerdict: nil,
            dispatchedTurnID: nil,
            autoApproved: false
        )

        store.agentWorkspace.pendingGuestMessagesByThreadID = [threadID: [msg1, msg2]]
        store.agentWorkspace.activeGuestRiskAlert = GuestRiskAlertInfo(
            threadID: threadID,
            threadTitle: "Batch Thread",
            message: msg1
        )

        var removedIDs: [String] = []
        MacDeviceService.shared.deliveredIdentifierRemoverOverrideForTesting = { ids in
            removedIDs.append(contentsOf: ids)
        }

        let coordinator = AgentServicesCoordinator(settings: store.settings)
        let emptySnapshot = SessionShareWorkspaceSnapshot(
            sharesByThreadID: [:],
            pendingMessagesByThreadID: [:],
            allMessagesByThreadID: [:]
        )
        store.applySessionShareWorkspaceSnapshot(emptySnapshot, coordinator: coordinator)

        XCTAssertNil(store.agentWorkspace.activeGuestRiskAlert)
        XCTAssertEqual(
            Set(removedIDs),
            Set(["share-approval-\(msg1.id.uuidString)", "share-approval-\(msg2.id.uuidString)"])
        )
    }

    @MainActor
    func testGuestApprovalRelayReconcilePreservesRunningAndQuestionAndClearsIdle() async throws {
        let store = AppStore.shared
        let savedRelay = store.settings.relayConfiguration
        let savedThreads = store.agentWorkspace.threads
        let savedPending = store.agentWorkspace.pendingGuestMessagesByThreadID
        defer {
            store.settings.relayConfiguration = savedRelay
            store.agentWorkspace.threads = savedThreads
            store.agentWorkspace.pendingGuestMessagesByThreadID = savedPending
            RoutingMockURLProtocol.reset()
        }

        let sessionCfg = URLSessionConfiguration.ephemeral
        sessionCfg.protocolClasses = [RoutingMockURLProtocol.self]
        RoutingMockURLProtocol.reset()
        let session = URLSession(configuration: sessionCfg)

        let auth = ConnectAuthService(environmentID: "env-reconcile", persistToDisk: false)
        let relayConfig = RelayConfiguration(
            isEnabled: true,
            relayURL: "https://relay.example.test",
            environmentCredential: "cred-reconcile",
            publishAgentActivity: true
        )
        let relayService = CloudRelayAndNotifyService(
            authService: auth,
            relayConfig: relayConfig,
            urlSession: session,
            activityStateURL: nil
        )
        store.settings.relayConfiguration = relayConfig
        let coordinator = AgentServicesCoordinator(settings: store.settings, relayService: relayService)

        // 1. Thread that never published a guest approval Relay activity -> no-op.
        let untouchedID = UUID()
        store.agentWorkspace.threads = [AgentThreadRecord(id: untouchedID, title: "Untouched")]
        await store.reconcileGuestApprovalRelayActivityIfNeeded(
            threadID: untouchedID,
            coordinator: coordinator,
            debounceSeconds: 0
        )
        XCTAssertTrue(RoutingMockURLProtocol.recordedRequests().isEmpty)

        // 2. Running thread -> restores .running instead of sending DELETE.
        let runningID = UUID()
        let runningThread = AgentThreadRecord(
            id: runningID,
            title: "Running Thread",
            turns: [AgentTurnRecord(userMessage: "Run", status: .running)],
            isRunning: true
        )
        store.agentWorkspace.threads = [runningThread]
        coordinator.guestApprovalRelayThreadIDs.insert(runningID)
        await store.reconcileGuestApprovalRelayActivityIfNeeded(
            threadID: runningID,
            coordinator: coordinator,
            debounceSeconds: 0
        )
        try await waitUntil {
            RoutingMockURLProtocol.recordedRequests().contains(where: { $0.path.hasSuffix("/agent-activity") })
        }
        let runningReq = RoutingMockURLProtocol.recordedRequests().last(where: { $0.path.hasSuffix("/agent-activity") })
        XCTAssertEqual(runningReq?.method, "POST")
        XCTAssertEqual(runningReq?.body?.objectValue?["state"]?.objectValue?["phase"]?.stringValue, RelayAwarenessPhase.running.rawValue)

        // 3. Thread with unresolved runtime question -> restores .waitingForInput instead of sending DELETE.
        RoutingMockURLProtocol.reset()
        let questionID = UUID()
        let qItem = AgentTurnItem(
            kind: .runtimeRequest(
                requestID: "q-1",
                title: "Need Choice",
                detail: nil,
                questions: [UserInputQuestion(id: "q1", question: "Pick one", options: [])],
                resolution: nil
            )
        )
        let questionThread = AgentThreadRecord(
            id: questionID,
            title: "Question Thread",
            turns: [AgentTurnRecord(userMessage: "Ask", items: [qItem], status: .waitingApproval)],
            isRunning: true
        )
        store.agentWorkspace.threads = [questionThread]
        coordinator.guestApprovalRelayThreadIDs.insert(questionID)
        await store.reconcileGuestApprovalRelayActivityIfNeeded(
            threadID: questionID,
            coordinator: coordinator,
            debounceSeconds: 0
        )
        try await waitUntil {
            RoutingMockURLProtocol.recordedRequests().contains(where: { $0.path.hasSuffix("/agent-activity") })
        }
        let questionReq = RoutingMockURLProtocol.recordedRequests().last(where: { $0.path.hasSuffix("/agent-activity") })
        XCTAssertEqual(questionReq?.method, "POST")
        XCTAssertEqual(questionReq?.body?.objectValue?["state"]?.objectValue?["phase"]?.stringValue, RelayAwarenessPhase.waitingForInput.rawValue)

        // 4. Idle thread that previously published guest approval Relay activity -> sends DELETE clear.
        RoutingMockURLProtocol.reset()
        let idleID = UUID()
        let idleThread = AgentThreadRecord(id: idleID, title: "Idle Thread", isRunning: false)
        store.agentWorkspace.threads = [idleThread]
        await relayService.scheduleAgentActivity(
            threadID: idleID,
            projectTitle: "Proj",
            threadTitle: idleThread.title,
            phase: .waitingForApproval,
            headline: "Guest approval needed"
        )
        try await waitUntil {
            RoutingMockURLProtocol.recordedRequests().contains(where: { $0.method == "POST" && $0.path.hasSuffix("/agent-activity") })
        }
        RoutingMockURLProtocol.reset()
        coordinator.guestApprovalRelayThreadIDs.insert(idleID)
        await store.reconcileGuestApprovalRelayActivityIfNeeded(
            threadID: idleID,
            coordinator: coordinator,
            debounceSeconds: 0
        )
        try await waitUntil {
            RoutingMockURLProtocol.recordedRequests().contains(where: {
                $0.method == "POST"
                    && $0.path.hasSuffix("/agent-activity")
                    && $0.body?.objectValue?["state"] == .null
            })
        }
        XCTAssertTrue(RoutingMockURLProtocol.recordedRequests().contains(where: {
            $0.method == "POST"
                && $0.path.hasSuffix("/agent-activity")
                && $0.body?.objectValue?["state"] == .null
        }))
    }

    private func waitUntil(
        timeoutNanoseconds: UInt64 = 2_000_000_000,
        condition: @escaping @Sendable () async -> Bool
    ) async throws {
        let deadline = DispatchTime.now().uptimeNanoseconds + timeoutNanoseconds
        while DispatchTime.now().uptimeNanoseconds < deadline {
            if await condition() { return }
            try await Task.sleep(nanoseconds: 10_000_000)
        }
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
    private var entries: [LocalNotificationPayload] = []

    func record(_ payload: LocalNotificationPayload) {
        entries.append(payload)
    }

    func count() -> Int {
        entries.count
    }

    func all() -> [LocalNotificationPayload] {
        entries
    }
}

private actor DirectNotifyRecorder {
    private var payloads: [DirectNotifyPayload] = []

    func record(_ payload: DirectNotifyPayload) {
        payloads.append(payload)
    }

    func count() -> Int {
        payloads.count
    }

    func threadIDs() -> [UUID] {
        payloads.map(\.threadID)
    }
}

private final class NotifyFilterStubSession: T3ProviderSession, @unchecked Sendable {
    let sessionID = "stub-session"
    let provider: T3ProviderKind = .codex

    func sendPrompt(
        _ prompt: String,
        attachments: [ChatAttachment],
        interactionMode: InteractionMode,
        runtimeMode: RuntimeMode,
        modelSelection: ModelSelection?,
        onDelta: @escaping @Sendable (ProviderStreamDelta) -> Void
    ) async throws {
        onDelta(.messageDelta("done"))
        onDelta(.turnCompleted(stopReason: nil))
    }

    func steer(_ prompt: String) async throws {}
    func steer(_ prompt: String, attachments: [ChatAttachment]) async throws {}
    func interrupt() async throws {}
    func respondToPermission(requestID: String, decision: RuntimeRequestDecision) async throws {}
    func respondToUserInput(requestID: String, answers: [String: [String]]) async throws {}
    func updateModelSelection(_ selection: ModelSelection) async throws {}
    func close() async {}
    var isAlive: Bool { true }
}

private final class NotifyFilterStubDriver: T3ProviderDriver, @unchecked Sendable {
    let kind: T3ProviderKind = .codex
    let transportKind: ProviderTransportKind = .jsonRpcStdio

    func probeHealth(config: ProviderInstanceConfig) async -> ProviderHealthStatus {
        ProviderHealthStatus(provider: .codex, isInstalled: true, transportKind: .jsonRpcStdio, detail: "stub")
    }

    func listModels(config: ProviderInstanceConfig, cwd: URL?) async throws -> [ProviderModelDescriptor] {
        []
    }

    func startSession(
        config: ProviderInstanceConfig,
        cwd: URL,
        resumeSessionID: String?,
        runtimeMode: RuntimeMode,
        modelSelection: ModelSelection?
    ) async throws -> any T3ProviderSession {
        NotifyFilterStubSession()
    }
}

private final class RoutingMockURLProtocol: URLProtocol, @unchecked Sendable {
    struct RecordedRequest: Sendable {
        let method: String
        let path: String
        let body: JSONValue?
    }

    private static let lock = NSLock()
    private nonisolated(unsafe) static var requests: [RecordedRequest] = []

    static func reset() {
        lock.withLock { requests.removeAll() }
    }

    static func recordedPaths() -> [String] {
        lock.withLock { requests.map(\.path) }
    }

    static func recordedRequests() -> [RecordedRequest] {
        lock.withLock { requests }
    }

    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

    override func startLoading() {
        var bodyData = request.httpBody
        if bodyData == nil, let stream = request.httpBodyStream {
            stream.open()
            var data = Data()
            var buffer = [UInt8](repeating: 0, count: 4096)
            while stream.hasBytesAvailable {
                let read = stream.read(&buffer, maxLength: buffer.count)
                if read > 0 { data.append(buffer, count: read) } else { break }
            }
            stream.close()
            bodyData = data
        }
        let decodedBody = bodyData.flatMap { try? JSONDecoder().decode(JSONValue.self, from: $0) }
        if let path = request.url?.path {
            let method = request.httpMethod ?? "GET"
            Self.lock.withLock {
                Self.requests.append(RecordedRequest(method: method, path: path, body: decodedBody))
            }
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
