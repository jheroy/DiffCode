import AppKit
import Darwin
import DifKit
import Foundation
import IOKit

/// Direct edition trackpad haptic performer backed by `MultitouchSupport.framework` (`MTActuator*`).
/// Provides distinct weak / medium / strong tactile intensity levels and falls back to AppKit when unavailable.
@MainActor
final class DirectHapticsActuator: TimelineHapticPerforming {
    private struct ActuatorAPI: @unchecked Sendable {
        typealias CreateFromDeviceIDFn = @convention(c) (UInt64) -> UnsafeMutableRawPointer?
        typealias OpenFn = @convention(c) (AnyObject) -> Int32
        typealias CloseFn = @convention(c) (AnyObject) -> Int32
        typealias ActuateFn = @convention(c) (AnyObject, Int32, UInt32, Float, Float) -> Int32

        let libraryHandle: UnsafeMutableRawPointer
        let createFromDeviceID: CreateFromDeviceIDFn
        let open: OpenFn
        let close: CloseFn
        let actuate: ActuateFn

        static func load() -> ActuatorAPI? {
            let path = "/System/Library/PrivateFrameworks/MultitouchSupport.framework/MultitouchSupport"
            guard let handle = dlopen(path, RTLD_NOW) else {
                return nil
            }
            guard
                let createSym = dlsym(handle, "MTActuatorCreateFromDeviceID"),
                let openSym = dlsym(handle, "MTActuatorOpen"),
                let closeSym = dlsym(handle, "MTActuatorClose"),
                let actuateSym = dlsym(handle, "MTActuatorActuate")
            else {
                dlclose(handle)
                return nil
            }
            return ActuatorAPI(
                libraryHandle: handle,
                createFromDeviceID: unsafeBitCast(createSym, to: CreateFromDeviceIDFn.self),
                open: unsafeBitCast(openSym, to: OpenFn.self),
                close: unsafeBitCast(closeSym, to: CloseFn.self),
                actuate: unsafeBitCast(actuateSym, to: ActuateFn.self)
            )
        }
    }

    // Holds non-isolated cleanup state so `deinit` can close actuators and unload under StrictConcurrency.
    private final class Session: @unchecked Sendable {
        let api: ActuatorAPI?
        var actuators: [AnyObject] = []

        init(api: ActuatorAPI?) {
            self.api = api
        }

        deinit {
            guard let api else { return }
            for actuator in actuators {
                _ = api.close(actuator)
            }
            actuators.removeAll()
            dlclose(api.libraryHandle)
        }
    }

    private let session: Session
    private let refreshCooldown: TimeInterval
    private var lastRefreshAt: TimeInterval = -.infinity

    init(refreshCooldown: TimeInterval = 1.5) {
        self.refreshCooldown = refreshCooldown
        self.session = Session(api: ActuatorAPI.load())
        refreshActuators()
    }

    var openActuatorCount: Int {
        session.actuators.count
    }

    func performHaptic(_ level: TimelineHapticLevel) {
        _ = performHapticWithStatus(level)
    }

    @discardableResult
    func performHapticWithStatus(_ level: TimelineHapticLevel) -> Bool {
        if level == .softAlignment {
            NSHapticFeedbackManager.defaultPerformer.perform(.alignment, performanceTime: .now)
            return true
        }

        guard let actuationID = Self.actuationID(for: level) else {
            return false
        }

        if let api = session.api {
            if session.actuators.isEmpty {
                _ = refreshActuatorsIfCooldownElapsed()
            }

            if !session.actuators.isEmpty {
                let (anySucceeded, anyFailed) = actuateAll(using: api, actuationID: actuationID)
                if anySucceeded {
                    if anyFailed {
                        _ = refreshActuatorsIfCooldownElapsed()
                    }
                    return true
                }
                if refreshActuatorsIfCooldownElapsed(), !session.actuators.isEmpty {
                    let (retrySucceeded, _) = actuateAll(using: api, actuationID: actuationID)
                    if retrySucceeded {
                        return true
                    }
                }
            }
        }

        NSHapticFeedbackManager.defaultPerformer.perform(
            Self.fallbackFeedbackPattern(for: level),
            performanceTime: .now
        )
        return false
    }

    private func actuateAll(using api: ActuatorAPI, actuationID: Int32) -> (anySucceeded: Bool, anyFailed: Bool) {
        var anySucceeded = false
        var anyFailed = false
        for actuator in session.actuators {
            if api.actuate(actuator, actuationID, 0, 0.0, 0.0) == 0 {
                anySucceeded = true
            } else {
                anyFailed = true
            }
        }
        return (anySucceeded, anyFailed)
    }

    @discardableResult
    private func refreshActuatorsIfCooldownElapsed() -> Bool {
        let now = ProcessInfo.processInfo.systemUptime
        guard now - lastRefreshAt >= refreshCooldown else {
            return false
        }
        refreshActuators()
        return true
    }

    private func refreshActuators() {
        lastRefreshAt = ProcessInfo.processInfo.systemUptime
        guard let api = session.api else { return }

        for actuator in session.actuators {
            _ = api.close(actuator)
        }
        session.actuators.removeAll()

        guard let matching = IOServiceMatching("AppleMultitouchDevice") else { return }
        var iterator: io_iterator_t = 0
        guard IOServiceGetMatchingServices(kIOMainPortDefault, matching, &iterator) == KERN_SUCCESS,
              iterator != 0
        else {
            return
        }
        defer { IOObjectRelease(iterator) }

        while case let service = IOIteratorNext(iterator), service != 0 {
            defer { IOObjectRelease(service) }

            if let supportProp = IORegistryEntryCreateCFProperty(
                service,
                "ActuationSupported" as CFString,
                kCFAllocatorDefault,
                0
            )?.takeRetainedValue() as? NSNumber, !supportProp.boolValue {
                continue
            }

            guard let rawID = IORegistryEntryCreateCFProperty(
                service,
                "Multitouch ID" as CFString,
                kCFAllocatorDefault,
                0
            )?.takeRetainedValue() as? NSNumber else {
                continue
            }

            let deviceID = rawID.uint64Value
            guard let rawActuator = api.createFromDeviceID(deviceID) else {
                continue
            }
            let actuator: AnyObject = Unmanaged<AnyObject>.fromOpaque(rawActuator).takeRetainedValue()
            guard api.open(actuator) == 0 else {
                continue
            }
            session.actuators.append(actuator)
        }
    }

    private static func actuationID(for level: TimelineHapticLevel) -> Int32? {
        switch level {
        case .weak:
            return 3
        case .medium:
            return 4
        case .strong:
            return 6
        case .softAlignment:
            return nil
        }
    }

    private static func fallbackFeedbackPattern(for level: TimelineHapticLevel) -> NSHapticFeedbackManager.FeedbackPattern {
        switch level {
        case .weak, .softAlignment:
            return .alignment
        case .medium:
            return .levelChange
        case .strong:
            return .generic
        }
    }
}
