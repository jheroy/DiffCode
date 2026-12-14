import Foundation
import CoreServices

/// Recursive FSEvents watcher for one repository.
///
/// FSEvents is kernel-coalesced, so an idle repo costs nothing. Events from inside `.git`
/// are filtered down to the few files that actually signal a state change (HEAD, index, refs),
/// which keeps git's own object churn from triggering refresh storms.
final class FileWatcher: @unchecked Sendable {
    enum EventKind: Sendable, Equatable {
        case created
        case changed
        case deleted
    }

    struct FileEvent: Sendable, Equatable {
        let path: String
        let kind: EventKind
    }

    /// Wraps an `FSEventStreamRef` for handoff onto the watcher's serial queue during teardown.
    private struct StreamBox: @unchecked Sendable {
        let ref: FSEventStreamRef
    }

    /// Owns the FSEvents callback state independently from `FileWatcher` so the stream can
    /// retain/release it safely without creating a retain cycle or risking a dangling pointer
    /// when `FileWatcher` deinitializes while callbacks are in flight on `queue`.
    private final class CallbackBox: @unchecked Sendable {
        let gitRootPrefixes: [String]
        let callback: @Sendable (_ paths: [String], _ gitStateChanged: Bool) -> Void
        let fileEventsCallback: (@Sendable (_ events: [FileEvent]) -> Void)?
        let shouldTrackFileEvent: (@Sendable (_ path: String) -> Bool)?
        let structureChangeCallback: (@Sendable () -> Void)?

        private let stopLock = NSLock()
        private var stopped = false

        init(
            gitRootPrefixes: [String],
            fileEventsCallback: (@Sendable (_ events: [FileEvent]) -> Void)?,
            shouldTrackFileEvent: (@Sendable (_ path: String) -> Bool)?,
            structureChangeCallback: (@Sendable () -> Void)?,
            callback: @escaping @Sendable (_ paths: [String], _ gitStateChanged: Bool) -> Void
        ) {
            self.gitRootPrefixes = gitRootPrefixes
            self.fileEventsCallback = fileEventsCallback
            self.shouldTrackFileEvent = shouldTrackFileEvent
            self.structureChangeCallback = structureChangeCallback
            self.callback = callback
        }

        var isStopped: Bool {
            stopLock.lock()
            defer { stopLock.unlock() }
            return stopped
        }

        func markStopped() {
            stopLock.lock()
            stopped = true
            stopLock.unlock()
        }

        func handle(_ paths: [String], flags: [FSEventStreamEventFlags]) {
            guard !isStopped else { return }
            var relevant: [String] = []
            var fileEvents: [FileEvent] = []
            var gitState = false
            var structureChanged = false
            let fm = FileManager.default
            let trackEvents = fileEventsCallback != nil
            for (index, path) in paths.enumerated() {
                if let inner = gitInnerPath(for: path) {
                    if inner.hasSuffix(".lock") { continue }
                    let name = (path as NSString).lastPathComponent
                    if ["HEAD", "index", "ORIG_HEAD", "MERGE_HEAD", "FETCH_HEAD", "packed-refs"].contains(name)
                        || inner.hasPrefix("refs/")
                        || inner == "refs" {
                        gitState = true
                    }
                    continue
                }
                if path.hasSuffix("/.git") { continue }
                relevant.append(path)

                let flag = index < flags.count ? flags[index] : 0
                if !structureChanged, FileWatcher.hasStructureChangeFlags(flag) {
                    structureChanged = true
                }

                if trackEvents, shouldTrackFileEvent?(path) ?? true {
                    let isDirFlag = (flag & FSEventStreamEventFlags(kFSEventStreamEventFlagItemIsDir)) != 0
                    var isDir: ObjCBool = false
                    if fm.fileExists(atPath: path, isDirectory: &isDir) {
                        if !isDir.boolValue {
                            let createdOrRenamed = (flag & FSEventStreamEventFlags(kFSEventStreamEventFlagItemCreated | kFSEventStreamEventFlagItemRenamed)) != 0
                            fileEvents.append(FileEvent(path: path, kind: createdOrRenamed ? .created : .changed))
                        }
                    } else if !isDirFlag {
                        fileEvents.append(FileEvent(path: path, kind: .deleted))
                    }
                }
            }
            guard !isStopped else { return }
            if !fileEvents.isEmpty {
                fileEventsCallback?(fileEvents)
            }
            if structureChanged {
                structureChangeCallback?()
            }
            if !relevant.isEmpty || gitState {
                callback(relevant, gitState)
            }
        }

        private func gitInnerPath(for path: String) -> Substring? {
            if let range = path.range(of: "/.git/") {
                return path[range.upperBound...]
            }
            for prefix in gitRootPrefixes {
                if path == prefix {
                    return prefix.hasSuffix("/refs") ? Substring("refs") : Substring("")
                }
                if path.hasPrefix(prefix + "/") {
                    let tail = path[path.index(path.startIndex, offsetBy: prefix.count + 1)...]
                    if prefix.hasSuffix("/refs") {
                        return Substring("refs/" + tail)
                    }
                    return tail
                }
            }
            return nil
        }
    }

    private let stateLock = NSLock()
    private var stream: FSEventStreamRef?
    private let callbackBox: CallbackBox
    private let queue = DispatchQueue(label: "dif.filewatcher", qos: .utility)
    private let watchRoots: [String]

    static func hasStructureChangeFlags(_ flag: FSEventStreamEventFlags) -> Bool {
        let mask = FSEventStreamEventFlags(
            kFSEventStreamEventFlagItemCreated
            | kFSEventStreamEventFlagItemRemoved
            | kFSEventStreamEventFlagItemRenamed
            | kFSEventStreamEventFlagMustScanSubDirs
            | kFSEventStreamEventFlagUserDropped
            | kFSEventStreamEventFlagKernelDropped
            | kFSEventStreamEventFlagRootChanged
        )
        return (flag & mask) != 0
    }

    init(
        root: URL,
        extraGitRoots: [URL] = [],
        shouldTrackFileEvent: (@Sendable (_ path: String) -> Bool)? = nil,
        onFileEvents: (@Sendable (_ events: [FileEvent]) -> Void)? = nil,
        onStructureChange: (@Sendable () -> Void)? = nil,
        callback: @escaping @Sendable (_ paths: [String], _ gitStateChanged: Bool) -> Void
    ) {
        let fm = FileManager.default
        let primary = root.standardizedFileURL
        let primaryPath = primary.path
        let primaryRealPath = primary.resolvingSymlinksInPath().path

        var roots: [String] = [primaryPath]
        var seenRoots: Set<String> = [primaryPath, primaryRealPath]
        var gitPrefixes: [String] = []
        var seenGitPrefixes: Set<String> = []

        for extra in extraGitRoots {
            let std = extra.standardizedFileURL
            let stdPath = std.path
            let realPath = std.resolvingSymlinksInPath().path
            var isDir: ObjCBool = false
            guard fm.fileExists(atPath: realPath, isDirectory: &isDir), isDir.boolValue else { continue }

            for candidate in [stdPath, realPath] where !candidate.isEmpty {
                let normalized = candidate.hasSuffix("/") ? String(candidate.dropLast()) : candidate
                if seenGitPrefixes.insert(normalized).inserted {
                    gitPrefixes.append(normalized)
                }
            }

            let coveredByPrimary = stdPath == primaryPath
                || stdPath.hasPrefix(primaryPath + "/")
                || realPath == primaryRealPath
                || realPath.hasPrefix(primaryRealPath + "/")
            if !coveredByPrimary, seenRoots.insert(realPath).inserted {
                seenRoots.insert(stdPath)
                roots.append(realPath)
            }
        }

        self.watchRoots = roots
        self.callbackBox = CallbackBox(
            gitRootPrefixes: gitPrefixes,
            fileEventsCallback: onFileEvents,
            shouldTrackFileEvent: shouldTrackFileEvent,
            structureChangeCallback: onStructureChange,
            callback: callback
        )
        start()
    }

    deinit { stop() }

    private func start() {
        var context = FSEventStreamContext(
            version: 0,
            info: Unmanaged.passUnretained(callbackBox).toOpaque(),
            retain: { info in
                guard let info else { return nil }
                _ = Unmanaged<CallbackBox>.fromOpaque(info).retain()
                return info
            },
            release: { info in
                guard let info else { return }
                Unmanaged<CallbackBox>.fromOpaque(info).release()
            },
            copyDescription: nil
        )
        let flags = UInt32(kFSEventStreamCreateFlagFileEvents | kFSEventStreamCreateFlagNoDefer | kFSEventStreamCreateFlagUseCFTypes)
        guard let stream = FSEventStreamCreate(kCFAllocatorDefault, { _, info, count, paths, eventFlags, _ in
            guard let info else { return }
            let box = Unmanaged<CallbackBox>.fromOpaque(info).takeUnretainedValue()
            guard !box.isStopped else { return }
            let list = unsafeBitCast(paths, to: NSArray.self) as? [String] ?? []
            let pathSlice = Array(list.prefix(count))
            let flagBuffer = UnsafeBufferPointer(start: eventFlags, count: pathSlice.count)
            box.handle(pathSlice, flags: Array(flagBuffer))
        }, &context, watchRoots as CFArray, FSEventStreamEventId(kFSEventStreamEventIdSinceNow), 0.25, flags) else { return }

        stateLock.lock()
        self.stream = stream
        stateLock.unlock()

        FSEventStreamSetDispatchQueue(stream, queue)
        FSEventStreamStart(stream)
    }

    func stop() {
        callbackBox.markStopped()
        stateLock.lock()
        let activeStream = stream
        stream = nil
        stateLock.unlock()

        guard let activeStream else { return }
        let boxed = StreamBox(ref: activeStream)
        // Tear down on the stream's own serial queue so stop/invalidate/release never races with
        // an in-flight callback and never blocks the caller (e.g. main thread during project switch).
        queue.async {
            FSEventStreamStop(boxed.ref)
            FSEventStreamInvalidate(boxed.ref)
            FSEventStreamRelease(boxed.ref)
        }
    }
}
