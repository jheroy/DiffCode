import AppKit
import ApplicationServices
import CoreGraphics
import Foundation
import IOKit
import IOKit.pwr_mgt
import Network
import UserNotifications

/// Reads system-wide keyboard, mouse, and trackpad idle time without requiring Accessibility or Input Monitoring TCC permissions.
struct MacSystemIdleTimeProvider: SystemIdleTimeProviding, Sendable {
    func systemIdleSeconds() -> TimeInterval? {
        if let anyInputEvent = CGEventType(rawValue: ~0 as UInt32) {
            let cgIdle = CGEventSource.secondsSinceLastEventType(.combinedSessionState, eventType: anyInputEvent)
            if cgIdle.isFinite, cgIdle >= 0 {
                return cgIdle
            }
        }
        return Self.ioKitHIDIdleSeconds()
    }

    private static func ioKitHIDIdleSeconds() -> TimeInterval? {
        var iterator: io_iterator_t = 0
        let status = IOServiceGetMatchingServices(kIOMainPortDefault, IOServiceMatching("IOHIDSystem"), &iterator)
        guard status == KERN_SUCCESS else { return nil }
        defer { IOObjectRelease(iterator) }

        let entry = IOIteratorNext(iterator)
        guard entry != 0 else { return nil }
        defer { IOObjectRelease(entry) }

        guard let prop = IORegistryEntryCreateCFProperty(
            entry,
            "HIDIdleTime" as CFString,
            kCFAllocatorDefault,
            0
        )?.takeRetainedValue() else {
            return nil
        }

        let nanoseconds: UInt64?
        if let num = prop as? NSNumber {
            nanoseconds = num.uint64Value
        } else if let data = prop as? Data, data.count >= MemoryLayout<UInt64>.size {
            nanoseconds = data.withUnsafeBytes { $0.loadUnaligned(as: UInt64.self) }
        } else {
            nanoseconds = nil
        }
        guard let ns = nanoseconds else { return nil }
        let seconds = Double(ns) / 1_000_000_000.0
        return (seconds.isFinite && seconds >= 0) ? seconds : nil
    }
}

/// Summary of an accessibility window hierarchy captured without stealing user focus.
struct AXWindowSnapshot: Codable, Equatable, Hashable, Sendable {
    var appName: String
    var processIdentifier: Int32
    var windowTitle: String?
    var focusedRole: String?
    var focusedTitle: String?
    var elementSummaries: [String]
    var capturedAt: Date

    init(
        appName: String,
        processIdentifier: Int32,
        windowTitle: String? = nil,
        focusedRole: String? = nil,
        focusedTitle: String? = nil,
        elementSummaries: [String] = [],
        capturedAt: Date = Date()
    ) {
        self.appName = appName
        self.processIdentifier = processIdentifier
        self.windowTitle = windowTitle
        self.focusedRole = focusedRole
        self.focusedTitle = focusedTitle
        self.elementSummaries = elementSummaries
        self.capturedAt = capturedAt
    }
}

/// macOS device capability helpers (screenshot, AX snapshot, guarded notifications, dock badge, keep-awake, TCC probes).
///
/// Direct-edition features are gated by `!AppEnvironment.isAppStore` and degrade to safe no-ops in App Store builds.
@MainActor
final class MacDeviceService {
    static let shared = MacDeviceService()

    enum NotificationUserInfoKey {
        static let threadID = "diffcode.threadID"
        static let showInForeground = "diffcode.showInForeground"
    }

    enum PendingNotificationTap: Equatable, Sendable {
        case app
        case thread(UUID)

        var threadID: UUID? {
            switch self {
            case .app: nil
            case .thread(let id): id
            }
        }

        init(threadID: UUID?) {
            if let threadID {
                self = .thread(threadID)
            } else {
                self = .app
            }
        }
    }

    /// One-shot transfer wrapper for legacy Objective-C `UNUserNotificationCenterDelegate` completion handlers
    /// that lack `@Sendable` annotations; the boxed closure is moved once to `@MainActor` and never shared concurrently.
    private final class SendableClosureBox<Value>: @unchecked Sendable {
        let value: Value
        init(_ value: Value) { self.value = value }
    }

    private final class UserNotificationDelegateProxy: NSObject, UNUserNotificationCenterDelegate, @unchecked Sendable {
        nonisolated func userNotificationCenter(
            _ center: UNUserNotificationCenter,
            willPresent notification: UNNotification,
            withCompletionHandler completionHandler: @escaping (UNNotificationPresentationOptions) -> Void
        ) {
            let userInfo = notification.request.content.userInfo
            let showInForeground = MacDeviceService.shouldShowInForeground(from: userInfo)
            guard showInForeground else {
                completionHandler([])
                return
            }
            let threadID = MacDeviceService.notificationThreadID(from: userInfo)
                ?? UUID(uuidString: notification.request.content.threadIdentifier)
            let box = SendableClosureBox(completionHandler)
            Task { @MainActor in
                let isViewing = MacDeviceService.shared.isActivelyViewingThread(threadID)
                let options = MacDeviceService.foregroundPresentationOptions(
                    showInForeground: showInForeground,
                    isViewingTargetThread: isViewing
                )
                box.value(options)
            }
        }

        nonisolated func userNotificationCenter(
            _ center: UNUserNotificationCenter,
            didReceive response: UNNotificationResponse,
            withCompletionHandler completionHandler: @escaping () -> Void
        ) {
            let actionIdentifier = response.actionIdentifier
            guard MacDeviceService.shouldActivateOnNotificationAction(actionIdentifier) else {
                completionHandler()
                return
            }
            let content = response.notification.request.content
            let threadID = MacDeviceService.notificationThreadID(from: content.userInfo)
                ?? UUID(uuidString: content.threadIdentifier)
            let box = SendableClosureBox(completionHandler)
            Task { @MainActor in
                MacDeviceService.shared.dispatchNotificationTap(threadID: threadID)
                box.value()
            }
        }
    }

    private var keepAwakeAssertions: [UUID: IOPMAssertionID] = [:]
    private let notificationDelegateProxy = UserNotificationDelegateProxy()
    private var notificationTapHandler: (@MainActor (UUID?) -> Void)?
    private var notificationViewingThreadCheck: (@MainActor (UUID) -> Bool)?
    private var pendingNotificationTap: PendingNotificationTap?
    private var knownNotificationThreadIDs: Set<UUID> = []
    private var hasQueriedHistoricalDeliveredNotifications = false
    private var pendingDeliveredCleanupThreadIDs: Set<UUID> = []
    private var deliveredCleanupTask: Task<Void, Never>?
    var deliveredIdentifierRemoverOverrideForTesting: (@MainActor ([String]) -> Void)?

    private init() {}

    // MARK: - Bundle & Test Guards

    /// Returns `true` only when running inside a real `.app` bundle outside `XCTest`,
    /// preventing `UNUserNotificationCenter.current()` `NSInternalInconsistencyException` crashes in CLI/test runners.
    static var canUseUserNotificationCenter: Bool {
        Bundle.main.bundleURL.pathExtension == "app"
            && Bundle.main.bundleIdentifier != nil
            && ProcessInfo.processInfo.environment["XCTestConfigurationFilePath"] == nil
    }

    // MARK: - Screenshot Capture

    /// Captures the main screen (or a specific `windowID`) to a 1024px-wide JPEG `ChatAttachment`.
    /// Gated by `!AppEnvironment.isAppStore`.
    func captureScreenshot(windowID: CGWindowID? = nil, quality: Int = 60, maxWidth: Int = 1024) async -> ChatAttachment? {
        guard !AppEnvironment.isAppStore else { return nil }

        let tempDir = AgentAttachmentImageStore.defaultStorageDirectory()
        try? FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)

        let id = UUID().uuidString
        let rawURL = tempDir.appendingPathComponent("raw-\(id).jpg")
        let resizedURL = tempDir.appendingPathComponent("capture-\(id).jpg")

        var captureArgs = ["-x", "-t", "jpg"]
        if let windowID {
            captureArgs.append(contentsOf: ["-l", String(windowID)])
        }
        captureArgs.append(rawURL.path)

        let captureStatus = await runSubprocess(executable: "/usr/sbin/screencapture", arguments: captureArgs)
        guard captureStatus == 0, FileManager.default.fileExists(atPath: rawURL.path) else {
            try? FileManager.default.removeItem(at: rawURL)
            return nil
        }

        let sipsArgs = [
            "--resampleWidth", String(maxWidth),
            "--setProperty", "formatOptions", String(quality),
            rawURL.path,
            "--out", resizedURL.path,
        ]
        let sipsStatus = await runSubprocess(executable: "/usr/bin/sips", arguments: sipsArgs)
        let resizedSucceeded = (sipsStatus == 0 && FileManager.default.fileExists(atPath: resizedURL.path))
        let finalURL: URL
        if resizedSucceeded {
            try? FileManager.default.removeItem(at: rawURL)
            finalURL = resizedURL
        } else {
            try? FileManager.default.removeItem(at: resizedURL)
            finalURL = rawURL
        }
        guard let attrs = try? FileManager.default.attributesOfItem(atPath: finalURL.path),
              let byteSize = (attrs[.size] as? NSNumber)?.intValue,
              byteSize > 0
        else {
            try? FileManager.default.removeItem(at: finalURL)
            return nil
        }

        return ChatAttachment(
            kind: .image,
            name: finalURL.lastPathComponent,
            path: finalURL.path,
            mimeType: "image/jpeg",
            byteSize: byteSize
        )
    }

    private final class SubprocessController: @unchecked Sendable {
        private let lock = NSLock()
        private var process: Process?
        private var continuation: CheckedContinuation<Int32, Never>?
        private var timeoutWorkItem: DispatchWorkItem?
        private var finished = false

        func attach(
            process: Process,
            continuation: CheckedContinuation<Int32, Never>,
            timeoutWorkItem: DispatchWorkItem
        ) {
            lock.lock()
            self.process = process
            self.continuation = continuation
            self.timeoutWorkItem = timeoutWorkItem
            lock.unlock()
        }

        func complete(status: Int32) {
            lock.lock()
            guard !finished else {
                lock.unlock()
                return
            }
            finished = true
            let cont = continuation
            let timer = timeoutWorkItem
            continuation = nil
            timeoutWorkItem = nil
            process = nil
            lock.unlock()

            timer?.cancel()
            cont?.resume(returning: status)
        }

        func cancelAndTerminate(status: Int32 = -1) {
            lock.lock()
            guard !finished else {
                lock.unlock()
                return
            }
            finished = true
            let proc = process
            let cont = continuation
            let timer = timeoutWorkItem
            process = nil
            continuation = nil
            timeoutWorkItem = nil
            lock.unlock()

            timer?.cancel()
            if let proc, proc.isRunning {
                let pid = proc.processIdentifier
                proc.terminate()
                if pid > 0 {
                    DispatchQueue.global(qos: .utility).asyncAfter(deadline: .now() + 0.3) {
                        if proc.isRunning {
                            kill(pid, SIGKILL)
                        }
                    }
                }
            }
            cont?.resume(returning: status)
        }
    }

    private func runSubprocess(
        executable: String,
        arguments: [String],
        timeoutSeconds: TimeInterval = 15
    ) async -> Int32 {
        let controller = SubprocessController()
        return await withTaskCancellationHandler {
            await withCheckedContinuation { continuation in
                if Task.isCancelled {
                    continuation.resume(returning: -1)
                    return
                }
                let process = Process()
                process.executableURL = URL(fileURLWithPath: executable)
                process.arguments = arguments
                process.standardInput = FileHandle.nullDevice
                process.standardOutput = FileHandle.nullDevice
                process.standardError = FileHandle.nullDevice

                let timeoutWorkItem = DispatchWorkItem {
                    controller.cancelAndTerminate(status: -1)
                }
                controller.attach(process: process, continuation: continuation, timeoutWorkItem: timeoutWorkItem)

                process.terminationHandler = { proc in
                    controller.complete(status: proc.terminationStatus)
                }

                do {
                    try process.run()
                    let clampedTimeout = max(0.5, timeoutSeconds)
                    DispatchQueue.global(qos: .userInitiated).asyncAfter(
                        deadline: .now() + clampedTimeout,
                        execute: timeoutWorkItem
                    )
                } catch {
                    controller.complete(status: -1)
                }
            }
        } onCancel: {
            controller.cancelAndTerminate(status: -1)
        }
    }

    // MARK: - Accessibility Snapshot (Focus-Preserving)

    /// Reads an Accessibility summary of the target PID (or frontmost app) off the main thread without stealing user focus.
    func captureAccessibilitySnapshot(
        pid targetPID: pid_t? = nil,
        maxElements: Int = 40,
        timeoutSeconds: TimeInterval = 1.0
    ) async -> AXWindowSnapshot? {
        guard !AppEnvironment.isAppStore, AXIsProcessTrusted() else { return nil }

        let app: NSRunningApplication?
        if let targetPID {
            app = NSRunningApplication(processIdentifier: targetPID)
        } else {
            app = NSWorkspace.shared.frontmostApplication
        }
        guard let runningApp = app else { return nil }
        let resolvedPID = runningApp.processIdentifier
        let resolvedAppName = runningApp.localizedName ?? "Unknown"
        let clampedLimit = max(1, maxElements)
        let clampedTimeout = max(0.1, timeoutSeconds)

        return await Task.detached(priority: .userInitiated) {
            Self.captureAccessibilitySnapshotDetached(
                pid: resolvedPID,
                appName: resolvedAppName,
                maxElements: clampedLimit,
                timeoutSeconds: clampedTimeout
            )
        }.value
    }

    private nonisolated static func captureAccessibilitySnapshotDetached(
        pid: pid_t,
        appName: String,
        maxElements: Int,
        timeoutSeconds: TimeInterval
    ) -> AXWindowSnapshot? {
        guard !Task.isCancelled else { return nil }
        let appElement = AXUIElementCreateApplication(pid)
        let perCallTimeout = Float(min(0.5, timeoutSeconds))
        AXUIElementSetMessagingTimeout(appElement, perCallTimeout)

        let deadline = Date().addingTimeInterval(timeoutSeconds)
        let focusedWindow = copyAXElement(appElement, attribute: kAXFocusedWindowAttribute as String)
        if let focusedWindow {
            AXUIElementSetMessagingTimeout(focusedWindow, perCallTimeout)
        }
        let windowTitle = focusedWindow.flatMap { copyAXString($0, attribute: kAXTitleAttribute as String) }

        let focusedUI = copyAXElement(appElement, attribute: kAXFocusedUIElementAttribute as String)
        if let focusedUI {
            AXUIElementSetMessagingTimeout(focusedUI, perCallTimeout)
        }
        let focusedRole = focusedUI.flatMap { copyAXString($0, attribute: kAXRoleAttribute as String) }
        let focusedTitle = focusedUI.flatMap {
            copyAXString($0, attribute: kAXTitleAttribute as String)
                ?? copyAXString($0, attribute: kAXDescriptionAttribute as String)
        }

        var summaries: [String] = []
        var visitedNodes = 0
        let maxVisitedNodes = max(maxElements * 8, 200)
        if let window = focusedWindow {
            collectAXSummaries(
                element: window,
                depth: 0,
                maxDepth: 4,
                limit: maxElements,
                maxVisitedNodes: maxVisitedNodes,
                deadline: deadline,
                visitedNodes: &visitedNodes,
                into: &summaries
            )
        }

        return AXWindowSnapshot(
            appName: appName,
            processIdentifier: pid,
            windowTitle: windowTitle,
            focusedRole: focusedRole,
            focusedTitle: focusedTitle,
            elementSummaries: summaries
        )
    }

    private nonisolated static func copyAXElement(_ element: AXUIElement, attribute: String) -> AXUIElement? {
        var value: CFTypeRef?
        let err = AXUIElementCopyAttributeValue(element, attribute as CFString, &value)
        guard err == .success, let value else { return nil }
        guard CFGetTypeID(value) == AXUIElementGetTypeID() else { return nil }
        return unsafeDowncast(value, to: AXUIElement.self)
    }

    private nonisolated static func copyAXString(_ element: AXUIElement, attribute: String) -> String? {
        var value: CFTypeRef?
        let err = AXUIElementCopyAttributeValue(element, attribute as CFString, &value)
        guard err == .success, let str = value as? String, !str.isEmpty else { return nil }
        return str
    }

    private nonisolated static func collectAXSummaries(
        element: AXUIElement,
        depth: Int,
        maxDepth: Int,
        limit: Int,
        maxVisitedNodes: Int,
        deadline: Date,
        visitedNodes: inout Int,
        into output: inout [String]
    ) {
        guard !Task.isCancelled,
              depth <= maxDepth,
              output.count < limit,
              visitedNodes < maxVisitedNodes,
              Date() < deadline
        else {
            return
        }
        visitedNodes += 1
        let role = copyAXString(element, attribute: kAXRoleAttribute as String) ?? "AXUnknown"
        let title = copyAXString(element, attribute: kAXTitleAttribute as String)
            ?? copyAXString(element, attribute: kAXValueAttribute as String)
        if let title, !title.isEmpty {
            let clipped = title.count > 80 ? String(title.prefix(80)) + "..." : title
            output.append("\(role): \(clipped)")
        }

        guard output.count < limit, visitedNodes < maxVisitedNodes, Date() < deadline else { return }

        var childrenRef: CFTypeRef?
        guard AXUIElementCopyAttributeValue(element, kAXChildrenAttribute as CFString, &childrenRef) == .success,
              let children = childrenRef as? [AXUIElement]
        else {
            return
        }
        for child in children {
            if Task.isCancelled || output.count >= limit || visitedNodes >= maxVisitedNodes || Date() >= deadline {
                break
            }
            collectAXSummaries(
                element: child,
                depth: depth + 1,
                maxDepth: maxDepth,
                limit: limit,
                maxVisitedNodes: maxVisitedNodes,
                deadline: deadline,
                visitedNodes: &visitedNodes,
                into: &output
            )
        }
    }

    // MARK: - System Input Idle Time

    /// Returns elapsed seconds since the last global keyboard, mouse, or trackpad event without requiring extra TCC grants.
    nonisolated static func currentSystemIdleSeconds() -> TimeInterval? {
        MacSystemIdleTimeProvider().systemIdleSeconds()
    }

    // MARK: - Guarded Notifications & Dock Badge

    /// Registers the `UNUserNotificationCenter` delegate early in app launch so foreground banners and notification taps work cleanly.
    /// Safe no-op outside `.app` bundles or inside `XCTest` (callbacks are still stored for unit testing).
    func installNotificationDelegate(
        isViewingThread: @escaping @MainActor (UUID) -> Bool,
        onTap: @escaping @MainActor (UUID?) -> Void
    ) {
        notificationViewingThreadCheck = isViewingThread
        notificationTapHandler = onTap
        if Self.canUseUserNotificationCenter {
            UNUserNotificationCenter.current().delegate = notificationDelegateProxy
        }
        if let pending = pendingNotificationTap {
            pendingNotificationTap = nil
            onTap(pending.threadID)
        }
    }

    /// Clears stored delegate callbacks and any pending tap state (used by tests to avoid cross-test singleton bleed).
    func resetNotificationDelegateForTesting() {
        notificationTapHandler = nil
        notificationViewingThreadCheck = nil
        pendingNotificationTap = nil
        knownNotificationThreadIDs.removeAll()
        hasQueriedHistoricalDeliveredNotifications = false
        pendingDeliveredCleanupThreadIDs.removeAll()
        deliveredCleanupTask?.cancel()
        deliveredCleanupTask = nil
        deliveredIdentifierRemoverOverrideForTesting = nil
    }

    nonisolated static func makeNotificationUserInfo(
        threadID: UUID?,
        showInForeground: Bool
    ) -> [AnyHashable: Any] {
        var userInfo: [AnyHashable: Any] = [:]
        if let threadID {
            userInfo[NotificationUserInfoKey.threadID] = threadID.uuidString
        }
        if showInForeground {
            userInfo[NotificationUserInfoKey.showInForeground] = true
        }
        return userInfo
    }

    nonisolated static func notificationThreadID(from userInfo: [AnyHashable: Any]) -> UUID? {
        guard let raw = userInfo[NotificationUserInfoKey.threadID] as? String else { return nil }
        return UUID(uuidString: raw)
    }

    nonisolated static func matchesNotificationThread(
        _ threadID: UUID,
        userInfo: [AnyHashable: Any],
        threadIdentifier: String
    ) -> Bool {
        if notificationThreadID(from: userInfo) == threadID {
            return true
        }
        return UUID(uuidString: threadIdentifier) == threadID
    }

    nonisolated static func shouldShowInForeground(from userInfo: [AnyHashable: Any]) -> Bool {
        guard let raw = userInfo[NotificationUserInfoKey.showInForeground] else { return false }
        if let flag = raw as? Bool { return flag }
        if let number = raw as? NSNumber { return number.boolValue }
        return false
    }

    nonisolated static func shouldActivateOnNotificationAction(_ actionIdentifier: String) -> Bool {
        actionIdentifier == UNNotificationDefaultActionIdentifier
    }

    nonisolated static func foregroundPresentationOptions(
        showInForeground: Bool,
        isViewingTargetThread: Bool
    ) -> UNNotificationPresentationOptions {
        guard showInForeground, !isViewingTargetThread else { return [] }
        return [.banner, .list, .sound]
    }

    func isActivelyViewingThread(_ threadID: UUID?) -> Bool {
        guard let threadID, let check = notificationViewingThreadCheck else { return false }
        return check(threadID)
    }

    func dispatchNotificationTap(threadID: UUID?) {
        if let handler = notificationTapHandler {
            handler(threadID)
        } else {
            pendingNotificationTap = PendingNotificationTap(threadID: threadID)
        }
    }

    /// Requests notification authorization safely (no-op outside `.app` bundles or inside `XCTest`).
    func requestNotificationAuthorization() async -> Bool {
        guard Self.canUseUserNotificationCenter else { return false }
        return await withCheckedContinuation { continuation in
            UNUserNotificationCenter.current().requestAuthorization(options: [.alert, .sound, .badge]) { granted, _ in
                continuation.resume(returning: granted)
            }
        }
    }

    private func notificationAuthorizationState() async -> MacTCCPermissionStatus.State {
        guard Self.canUseUserNotificationCenter else { return .unavailable }
        return await withCheckedContinuation { continuation in
            UNUserNotificationCenter.current().getNotificationSettings { settings in
                let mapped: MacTCCPermissionStatus.State
                switch settings.authorizationStatus {
                case .authorized, .provisional, .ephemeral:
                    mapped = .granted
                case .denied:
                    mapped = .denied
                case .notDetermined:
                    mapped = .notDetermined
                @unknown default:
                    mapped = .notDetermined
                }
                continuation.resume(returning: mapped)
            }
        }
    }

    /// Posts a local macOS notification safely (no-op outside `.app` bundles or inside `XCTest`).
    /// Automatically requests authorization once if permission is still `.notDetermined`.
    func postLocalNotification(
        title: String,
        body: String,
        identifier: String = UUID().uuidString,
        threadID: UUID? = nil,
        showInForeground: Bool = false
    ) async {
        guard Self.canUseUserNotificationCenter else { return }
        switch await notificationAuthorizationState() {
        case .granted:
            break
        case .notDetermined:
            guard await requestNotificationAuthorization() else { return }
        case .denied, .unavailable:
            return
        }
        let content = UNMutableNotificationContent()
        content.title = title
        content.body = body
        content.sound = .default
        if let threadID {
            content.threadIdentifier = threadID.uuidString
            knownNotificationThreadIDs.insert(threadID)
        }
        let userInfo = Self.makeNotificationUserInfo(threadID: threadID, showInForeground: showInForeground)
        if !userInfo.isEmpty {
            content.userInfo = userInfo
        }
        let request = UNNotificationRequest(identifier: identifier, content: content, trigger: nil)
        try? await UNUserNotificationCenter.current().add(request)
    }

    /// Removes specific delivered notifications by identifier without querying Notification Center first.
    func removeDeliveredNotifications(withIdentifiers identifiers: [String]) {
        guard !identifiers.isEmpty else { return }
        if let override = deliveredIdentifierRemoverOverrideForTesting {
            override(identifiers)
        }
        guard Self.canUseUserNotificationCenter else { return }
        UNUserNotificationCenter.current().removeDeliveredNotifications(withIdentifiers: identifiers)
    }

    /// Clears delivered notifications belonging to `threadID` from Notification Center (coalesced across rapid main-actor calls).
    func removeDeliveredNotifications(forThreadID threadID: UUID, forceQuery: Bool = false) {
        removeDeliveredNotifications(forThreadIDs: [threadID], forceQuery: forceQuery)
    }

    struct DeliveredNotificationDescriptor: Equatable, Sendable {
        let identifier: String
        let threadID: UUID?
    }

    nonisolated static func notificationThreadID(from content: UNNotificationContent) -> UUID? {
        notificationThreadID(from: content.userInfo) ?? UUID(uuidString: content.threadIdentifier)
    }

    nonisolated static func partitionDeliveredNotifications(
        _ descriptors: [DeliveredNotificationDescriptor],
        removing targetIDs: Set<UUID>
    ) -> (matchingIdentifiers: [String], remainingThreadIDs: Set<UUID>) {
        var matchingIdentifiers: [String] = []
        var remainingThreadIDs: Set<UUID> = []
        for descriptor in descriptors {
            if let id = descriptor.threadID {
                if targetIDs.contains(id) {
                    matchingIdentifiers.append(descriptor.identifier)
                } else {
                    remainingThreadIDs.insert(id)
                }
            }
        }
        return (matchingIdentifiers, remainingThreadIDs)
    }

    /// Clears delivered notifications belonging to any thread in `threadIDs` in a single coalesced Notification Center query.
    func removeDeliveredNotifications(forThreadIDs threadIDs: Set<UUID>, forceQuery: Bool = false) {
        guard !threadIDs.isEmpty, Self.canUseUserNotificationCenter else { return }
        if !forceQuery,
           hasQueriedHistoricalDeliveredNotifications,
           threadIDs.isDisjoint(with: knownNotificationThreadIDs) {
            return
        }
        pendingDeliveredCleanupThreadIDs.formUnion(threadIDs)
        guard deliveredCleanupTask == nil else { return }
        deliveredCleanupTask = Task { @MainActor [weak self] in
            // Coalesce burst calls emitted within the same UI navigation turn into a single `deliveredNotifications()` XPC query.
            await Task.yield()
            guard let self, !Task.isCancelled else { return }
            let targetIDs = self.pendingDeliveredCleanupThreadIDs
            self.pendingDeliveredCleanupThreadIDs.removeAll()
            self.deliveredCleanupTask = nil
            guard !targetIDs.isEmpty else { return }
            // Subtract BEFORE awaiting `deliveredNotifications()` so any concurrent `postLocalNotification`
            // fired during the XPC suspension retains its newly inserted threadID in `knownNotificationThreadIDs`.
            self.hasQueriedHistoricalDeliveredNotifications = true
            self.knownNotificationThreadIDs.subtract(targetIDs)
            let notifications = await UNUserNotificationCenter.current().deliveredNotifications()
            let descriptors = notifications.map { notification in
                DeliveredNotificationDescriptor(
                    identifier: notification.request.identifier,
                    threadID: Self.notificationThreadID(from: notification.request.content)
                )
            }
            let partitioned = Self.partitionDeliveredNotifications(descriptors, removing: targetIDs)
            if !partitioned.remainingThreadIDs.isEmpty {
                self.knownNotificationThreadIDs.formUnion(partitioned.remainingThreadIDs)
            }
            if !partitioned.matchingIdentifiers.isEmpty {
                UNUserNotificationCenter.current().removeDeliveredNotifications(
                    withIdentifiers: partitioned.matchingIdentifiers
                )
            }
        }
    }

    /// Updates the Dock tile badge label safely on `@MainActor`.
    func setDockBadge(_ label: String?) {
        guard ProcessInfo.processInfo.environment["XCTestConfigurationFilePath"] == nil else { return }
        NSApplication.shared.dockTile.badgeLabel = label
    }

    // MARK: - Keep Awake (IOPMAssertion)

    /// Prevents idle system sleep during an active agent run. Returns a token to pass to `endKeepAwake(token:)`.
    @discardableResult
    func beginKeepAwake(reason: String = "DiffCode agent run") -> UUID? {
        guard !AppEnvironment.isAppStore else { return nil }
        var assertionID: IOPMAssertionID = 0
        let status = IOPMAssertionCreateWithName(
            kIOPMAssertionTypePreventUserIdleSystemSleep as CFString,
            IOPMAssertionLevel(kIOPMAssertionLevelOn),
            reason as CFString,
            &assertionID
        )
        guard status == kIOReturnSuccess else { return nil }
        let token = UUID()
        keepAwakeAssertions[token] = assertionID
        return token
    }

    /// Releases a previously acquired keep-awake assertion.
    func endKeepAwake(token: UUID?) {
        guard let token, let assertionID = keepAwakeAssertions.removeValue(forKey: token) else { return }
        IOPMAssertionRelease(assertionID)
    }

    /// Releases all active keep-awake assertions.
    func endAllKeepAwake() {
        for assertionID in keepAwakeAssertions.values {
            IOPMAssertionRelease(assertionID)
        }
        keepAwakeAssertions.removeAll()
    }

    // MARK: - TCC Permission Probes & System Settings Deep Links

    /// Safely probes macOS TCC & notification permission states (never crashes under `XCTest` or CLI).
    func probeTCCPermissions() async -> MacTCCPermissionStatus {
        let screenState: MacTCCPermissionStatus.State
        let axState: MacTCCPermissionStatus.State
        let localNetworkState: MacTCCPermissionStatus.State

        if AppEnvironment.isAppStore {
            screenState = .unavailable
            axState = .unavailable
            localNetworkState = .unavailable
        } else {
            screenState = CGPreflightScreenCaptureAccess() ? .granted : .notDetermined
            axState = AXIsProcessTrusted() ? .granted : .notDetermined
            localNetworkState = await probeLocalNetworkAccess()
        }

        let notificationState = await notificationAuthorizationState()

        return MacTCCPermissionStatus(
            screenRecording: screenState,
            accessibility: axState,
            notifications: notificationState,
            localNetwork: localNetworkState
        )
    }

    /// Probes macOS Sequoia+ Local Network authorization using a bounded `NWBrowser` Bonjour check.
    /// Safely returns `.notDetermined` under `XCTest` or outside an `.app` bundle.
    func probeLocalNetworkAccess() async -> MacTCCPermissionStatus.State {
        guard !AppEnvironment.isAppStore else { return .unavailable }
        guard Self.canUseUserNotificationCenter else { return .notDetermined }
        return await withCheckedContinuation { continuation in
            final class ResumeBox: @unchecked Sendable {
                private let lock = NSLock()
                private var resumed = false
                func claim() -> Bool {
                    lock.lock()
                    defer { lock.unlock() }
                    guard !resumed else { return false }
                    resumed = true
                    return true
                }
            }
            let box = ResumeBox()
            let browser = NWBrowser(for: .bonjour(type: "_t3connect._tcp", domain: "local."), using: NWParameters())
            browser.stateUpdateHandler = { state in
                switch state {
                case .ready:
                    if box.claim() {
                        browser.cancel()
                        continuation.resume(returning: .granted)
                    }
                case .waiting(let error), .failed(let error):
                    let desc = "\(error)"
                    let isDenied = desc.contains("-65570")
                        || desc.localizedCaseInsensitiveContains("PolicyDenied")
                        || desc.localizedCaseInsensitiveContains("EPERM")
                    if isDenied, box.claim() {
                        browser.cancel()
                        continuation.resume(returning: .denied)
                    } else if case .failed = state, box.claim() {
                        browser.cancel()
                        continuation.resume(returning: .notDetermined)
                    }
                default:
                    break
                }
            }
            browser.start(queue: DispatchQueue.global(qos: .userInitiated))
            DispatchQueue.global(qos: .userInitiated).asyncAfter(deadline: .now() + 1.0) {
                if box.claim() {
                    browser.cancel()
                    continuation.resume(returning: .notDetermined)
                }
            }
        }
    }

    /// Triggers native macOS permission prompts when undecided, then opens System Settings if still needed.
    func requestAccessAndOpenSettingsIfNeeded(for pane: PrivacyPane) async -> MacTCCPermissionStatus {
        guard !AppEnvironment.isAppStore else { return await probeTCCPermissions() }
        switch pane {
        case .screenRecording:
            if !CGPreflightScreenCaptureAccess() {
                _ = CGRequestScreenCaptureAccess()
            }
            openSystemSettings(for: .screenRecording)
        case .accessibility:
            if !AXIsProcessTrusted() {
                let options = ["AXTrustedCheckOptionPrompt": kCFBooleanTrue as Any] as CFDictionary
                _ = AXIsProcessTrustedWithOptions(options)
            }
            openSystemSettings(for: .accessibility)
        case .notifications:
            let granted = await requestNotificationAuthorization()
            if !granted {
                openSystemSettings(for: .notifications)
            }
        case .localNetwork:
            let state = await probeLocalNetworkAccess()
            if state != .granted {
                openSystemSettings(for: .localNetwork)
            }
        }
        return await probeTCCPermissions()
    }

    enum PrivacyPane: String, CaseIterable, Sendable {
        case screenRecording = "x-apple.systempreferences:com.apple.preference.security?Privacy_ScreenCapture"
        case accessibility = "x-apple.systempreferences:com.apple.preference.security?Privacy_Accessibility"
        case notifications = "x-apple.systempreferences:com.apple.Notifications-Settings.extension"
        case localNetwork = "x-apple.systempreferences:com.apple.preference.security?Privacy_LocalNetwork"
    }

    /// Opens the corresponding macOS System Settings privacy pane.
    @discardableResult
    func openSystemSettings(for pane: PrivacyPane) -> Bool {
        guard let url = URL(string: pane.rawValue) else { return false }
        return NSWorkspace.shared.open(url)
    }
}
