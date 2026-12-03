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
