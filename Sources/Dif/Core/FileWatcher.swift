import Foundation
import CoreServices

/// Recursive FSEvents watcher for one repository.
///
/// FSEvents is kernel-coalesced, so an idle repo costs nothing. Events from inside `.git`
/// are filtered down to the few files that actually signal a state change (HEAD, index, refs),
/// which keeps git's own object churn from triggering refresh storms.
final class FileWatcher {
    enum EventKind: Sendable, Equatable {
        case created
        case changed
        case deleted
    }

    struct FileEvent: Sendable, Equatable {
        let path: String
        let kind: EventKind
    }

    private var stream: FSEventStreamRef?
    /// Called on the watcher's own queue, never the main thread.
    private let callback: @Sendable (_ paths: [String], _ gitStateChanged: Bool) -> Void
    private let fileEventsCallback: (@Sendable (_ events: [FileEvent]) -> Void)?
    private let queue = DispatchQueue(label: "dif.filewatcher", qos: .utility)
    private let watchRoots: [String]
    private let gitRootPrefixes: [String]

    init(
        root: URL,
        extraGitRoots: [URL] = [],
        onFileEvents: (@Sendable (_ events: [FileEvent]) -> Void)? = nil,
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
        self.gitRootPrefixes = gitPrefixes
        self.fileEventsCallback = onFileEvents
        self.callback = callback
        start()
    }

    deinit { stop() }

    private func start() {
        var context = FSEventStreamContext(version: 0, info: Unmanaged.passUnretained(self).toOpaque(),
                                           retain: nil, release: nil, copyDescription: nil)
        let flags = UInt32(kFSEventStreamCreateFlagFileEvents | kFSEventStreamCreateFlagNoDefer | kFSEventStreamCreateFlagUseCFTypes)
        guard let stream = FSEventStreamCreate(kCFAllocatorDefault, { _, info, count, paths, eventFlags, _ in
            guard let info else { return }
            let watcher = Unmanaged<FileWatcher>.fromOpaque(info).takeUnretainedValue()
            let list = unsafeBitCast(paths, to: NSArray.self) as? [String] ?? []
            let pathSlice = Array(list.prefix(count))
            let flagBuffer = UnsafeBufferPointer(start: eventFlags, count: pathSlice.count)
            watcher.handle(pathSlice, flags: Array(flagBuffer))
        }, &context, watchRoots as CFArray, FSEventStreamEventId(kFSEventStreamEventIdSinceNow), 0.25, flags) else { return }
        self.stream = stream
        FSEventStreamSetDispatchQueue(stream, queue)
        FSEventStreamStart(stream)
    }

    func stop() {
        guard let stream else { return }
        FSEventStreamStop(stream)
        FSEventStreamInvalidate(stream)
        FSEventStreamRelease(stream)
        self.stream = nil
    }

    private func handle(_ paths: [String], flags: [FSEventStreamEventFlags]) {
        var relevant: [String] = []
        var fileEvents: [FileEvent] = []
        var gitState = false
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

            if trackEvents {
                let flag = index < flags.count ? flags[index] : 0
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
        if !fileEvents.isEmpty {
            fileEventsCallback?(fileEvents)
        }
        if !relevant.isEmpty || gitState { callback(relevant, gitState) }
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
