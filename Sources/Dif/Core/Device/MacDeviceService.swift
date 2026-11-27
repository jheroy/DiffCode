import AppKit
import ApplicationServices
import Foundation
import IOKit.pwr_mgt
import UserNotifications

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

    private var keepAwakeAssertions: [UUID: IOPMAssertionID] = [:]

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

        let tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("DiffCodeScreenshots", isDirectory: true)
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
        try? FileManager.default.removeItem(at: rawURL)

        let finalURL = (sipsStatus == 0 && FileManager.default.fileExists(atPath: resizedURL.path)) ? resizedURL : rawURL
        guard let attrs = try? FileManager.default.attributesOfItem(atPath: finalURL.path),
              let byteSize = (attrs[.size] as? NSNumber)?.intValue,
              byteSize > 0
        else {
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

    private func runSubprocess(executable: String, arguments: [String]) async -> Int32 {
        await withCheckedContinuation { continuation in
            DispatchQueue.global(qos: .userInitiated).async {
                let process = Process()
                process.executableURL = URL(fileURLWithPath: executable)
                process.arguments = arguments
                process.standardOutput = FileHandle.nullDevice
                process.standardError = FileHandle.nullDevice
                do {
                    try process.run()
                    process.waitUntilExit()
                    continuation.resume(returning: process.terminationStatus)
                } catch {
                    continuation.resume(returning: -1)
                }
            }
        }
    }

    // MARK: - Accessibility Snapshot (Focus-Preserving)

    /// Reads an Accessibility summary of the target PID (or frontmost app) without stealing user focus.
    func captureAccessibilitySnapshot(pid targetPID: pid_t? = nil, maxElements: Int = 40) -> AXWindowSnapshot? {
        guard !AppEnvironment.isAppStore, AXIsProcessTrusted() else { return nil }

        let app: NSRunningApplication?
        if let targetPID {
            app = NSRunningApplication(processIdentifier: targetPID)
        } else {
            app = NSWorkspace.shared.frontmostApplication
        }
        guard let runningApp = app else { return nil }

        let appElement = AXUIElementCreateApplication(runningApp.processIdentifier)
        let focusedWindow = copyAXElement(appElement, attribute: kAXFocusedWindowAttribute as String)
        let windowTitle = focusedWindow.flatMap { copyAXString($0, attribute: kAXTitleAttribute as String) }

        let focusedUI = copyAXElement(appElement, attribute: kAXFocusedUIElementAttribute as String)
        let focusedRole = focusedUI.flatMap { copyAXString($0, attribute: kAXRoleAttribute as String) }
        let focusedTitle = focusedUI.flatMap {
            copyAXString($0, attribute: kAXTitleAttribute as String)
                ?? copyAXString($0, attribute: kAXDescriptionAttribute as String)
        }

        var summaries: [String] = []
        if let window = focusedWindow {
            collectAXSummaries(element: window, depth: 0, maxDepth: 4, limit: maxElements, into: &summaries)
        }

        return AXWindowSnapshot(
            appName: runningApp.localizedName ?? "Unknown",
            processIdentifier: runningApp.processIdentifier,
            windowTitle: windowTitle,
            focusedRole: focusedRole,
            focusedTitle: focusedTitle,
            elementSummaries: summaries
        )
    }

    private func copyAXElement(_ element: AXUIElement, attribute: String) -> AXUIElement? {
        var value: CFTypeRef?
        let err = AXUIElementCopyAttributeValue(element, attribute as CFString, &value)
        guard err == .success, let value else { return nil }
        guard CFGetTypeID(value) == AXUIElementGetTypeID() else { return nil }
        return unsafeDowncast(value, to: AXUIElement.self)
    }

    private func copyAXString(_ element: AXUIElement, attribute: String) -> String? {
        var value: CFTypeRef?
        let err = AXUIElementCopyAttributeValue(element, attribute as CFString, &value)
        guard err == .success, let str = value as? String, !str.isEmpty else { return nil }
        return str
    }

    private func collectAXSummaries(
        element: AXUIElement,
        depth: Int,
        maxDepth: Int,
        limit: Int,
        into output: inout [String]
    ) {
        guard depth <= maxDepth, output.count < limit else { return }
        let role = copyAXString(element, attribute: kAXRoleAttribute as String) ?? "AXUnknown"
        let title = copyAXString(element, attribute: kAXTitleAttribute as String)
            ?? copyAXString(element, attribute: kAXValueAttribute as String)
        if let title, !title.isEmpty {
            let clipped = title.count > 80 ? String(title.prefix(80)) + "..." : title
            output.append("\(role): \(clipped)")
        }

        var childrenRef: CFTypeRef?
        guard AXUIElementCopyAttributeValue(element, kAXChildrenAttribute as CFString, &childrenRef) == .success,
              let children = childrenRef as? [AXUIElement]
        else {
            return
        }
        for child in children {
            if output.count >= limit { break }
            collectAXSummaries(element: child, depth: depth + 1, maxDepth: maxDepth, limit: limit, into: &output)
        }
    }

    // MARK: - Guarded Notifications & Dock Badge

    /// Requests notification authorization safely (no-op outside `.app` bundles or inside `XCTest`).
    func requestNotificationAuthorization() async -> Bool {
        guard Self.canUseUserNotificationCenter else { return false }
        return await withCheckedContinuation { continuation in
            UNUserNotificationCenter.current().requestAuthorization(options: [.alert, .sound, .badge]) { granted, _ in
                continuation.resume(returning: granted)
            }
        }
    }

    /// Posts a local macOS notification safely (no-op outside `.app` bundles or inside `XCTest`).
    func postLocalNotification(title: String, body: String, identifier: String = UUID().uuidString) async {
        guard Self.canUseUserNotificationCenter else { return }
        let content = UNMutableNotificationContent()
        content.title = title
        content.body = body
        content.sound = .default
        let request = UNNotificationRequest(identifier: identifier, content: content, trigger: nil)
        try? await UNUserNotificationCenter.current().add(request)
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
            localNetworkState = .notDetermined
        }

        let notificationState: MacTCCPermissionStatus.State
        if Self.canUseUserNotificationCenter {
            notificationState = await withCheckedContinuation { continuation in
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
        } else {
            notificationState = .unavailable
        }

        return MacTCCPermissionStatus(
            screenRecording: screenState,
            accessibility: axState,
            notifications: notificationState,
            localNetwork: localNetworkState
        )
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
