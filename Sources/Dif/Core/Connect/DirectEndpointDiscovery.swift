import Darwin
import Foundation

// MARK: - Shared Connect Concurrency & Subprocess Primitives

/// One-shot thread-safe claim guard preventing double continuation resumes.
final class ConnectResumeBox: @unchecked Sendable {
    private let lock = NSLock()
    private var resumed = false

    func claim() -> Bool {
        lock.lock()
        defer { lock.unlock() }
        if resumed { return false }
        resumed = true
        return true
    }
}

/// Zero-polling cancellation waiter that suspends until the enclosing `Task` is cancelled.
final class ConnectCancellationWaiter: @unchecked Sendable {
    private let lock = NSLock()
    private var cancelled = false
    private var continuation: CheckedContinuation<Void, Never>?

    func install(_ cont: CheckedContinuation<Void, Never>) {
        lock.lock()
        if cancelled {
            lock.unlock()
            cont.resume()
            return
        }
        continuation = cont
        lock.unlock()
    }

    func cancel() {
        lock.lock()
        cancelled = true
        let cont = continuation
        continuation = nil
        lock.unlock()
        cont?.resume()
    }
}

/// Deadlock-free subprocess execution that drains stdout & stderr concurrently,
/// feeds optional stdin asynchronously, and supports timeout + Task cancellation.
enum ConnectSubprocessRunner {
    struct Result: Sendable {
        var exitCode: Int32
        var stdout: Data
        var stderr: Data
        var timedOut: Bool
    }

    private final class MutableDataBox: @unchecked Sendable {
        var data = Data()
    }

    private final class ProcessHandleBox: @unchecked Sendable {
        private let lock = NSLock()
        private var process: Process?
        private var shouldTerminate = false
        private var didTimeOut = false

        var timedOut: Bool {
            lock.lock()
            defer { lock.unlock() }
            return didTimeOut
        }

        var cancelled: Bool {
            lock.lock()
            defer { lock.unlock() }
            return shouldTerminate && !didTimeOut
        }

        func attach(_ proc: Process) {
            lock.lock()
            process = proc
            let killNow = shouldTerminate
            lock.unlock()
            if killNow {
                Self.terminateGracefully(proc)
            }
        }

        func cancel(timedOut: Bool = false) {
            lock.lock()
            shouldTerminate = true
            if timedOut { didTimeOut = true }
            let proc = process
            lock.unlock()
            if let proc {
                Self.terminateGracefully(proc)
            }
        }

        private static func terminateGracefully(_ proc: Process) {
            guard proc.isRunning else { return }
            let pid = proc.processIdentifier
            proc.terminate()
            DispatchQueue.global(qos: .utility).asyncAfter(deadline: .now() + 0.5) {
                if proc.isRunning, pid > 0 {
                    kill(pid, SIGKILL)
                }
            }
        }
    }

    static func run(
        executable: String,
        arguments: [String],
        cwd: URL? = nil,
        environment: [String: String]? = nil,
        stdinData: Data? = nil,
        timeoutSeconds: TimeInterval? = nil,
        maxOutputBytes: Int = 16 * 1024 * 1024
    ) async throws -> Result {
        let handleBox = ProcessHandleBox()
        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                DispatchQueue.global(qos: .userInitiated).async {
                    let process = Process()
                    process.executableURL = URL(fileURLWithPath: executable)
                    process.arguments = arguments
                    if let cwd {
                        process.currentDirectoryURL = cwd
                    }
                    if let environment {
                        process.environment = AppEnvironment.childEnvironment.merging(environment) { _, extra in extra }
                    } else {
                        process.environment = AppEnvironment.childEnvironment
                    }

                    let outPipe = Pipe()
                    let errPipe = Pipe()
                    process.standardOutput = outPipe
                    process.standardError = errPipe

                    let inPipe: Pipe?
                    if stdinData != nil {
                        let pipe = Pipe()
                        process.standardInput = pipe
                        inPipe = pipe
                    } else {
                        process.standardInput = FileHandle.nullDevice
                        inPipe = nil
                    }

                    do {
                        try process.run()
                    } catch {
                        continuation.resume(throwing: error)
                        return
                    }
                    handleBox.attach(process)

                    var timeoutItem: DispatchWorkItem?
                    if let timeoutSeconds, timeoutSeconds > 0 {
                        let item = DispatchWorkItem {
                            handleBox.cancel(timedOut: true)
                        }
                        timeoutItem = item
                        DispatchQueue.global(qos: .utility).asyncAfter(deadline: .now() + timeoutSeconds, execute: item)
                    }

                    let outBox = MutableDataBox()
                    let errBox = MutableDataBox()
                    let ioGroup = DispatchGroup()

                    // Feed stdin on its own thread so large inputs cannot deadlock against stdout/stderr pipes.
                    if let inPipe, let stdinData {
                        ioGroup.enter()
                        DispatchQueue.global(qos: .utility).async {
                            let writeHandle = inPipe.fileHandleForWriting
                            var offset = 0
                            let chunkSize = 16 * 1024
                            while offset < stdinData.count {
                                let end = min(stdinData.count, offset + chunkSize)
                                do {
                                    try writeHandle.write(contentsOf: stdinData[offset..<end])
                                } catch {
                                    break
                                }
                                offset = end
                            }
                            try? writeHandle.close()
                            ioGroup.leave()
                        }
                    }

                    // Drain stderr concurrently so a verbose process never stalls on the 64KB pipe buffer.
                    ioGroup.enter()
                    DispatchQueue.global(qos: .utility).async {
                        errBox.data = Self.drainBounded(errPipe.fileHandleForReading, maxBytes: min(maxOutputBytes, 4 * 1024 * 1024))
                        ioGroup.leave()
                    }

                    // Drain stdout on current worker thread.
                    outBox.data = Self.drainBounded(outPipe.fileHandleForReading, maxBytes: maxOutputBytes)

                    ioGroup.wait()
                    process.waitUntilExit()
                    timeoutItem?.cancel()

                    if handleBox.cancelled {
                        continuation.resume(throwing: CancellationError())
                        return
                    }
                    continuation.resume(returning: Result(
                        exitCode: process.terminationStatus,
                        stdout: outBox.data,
                        stderr: errBox.data,
                        timedOut: handleBox.timedOut
                    ))
                }
            }
        } onCancel: {
            handleBox.cancel(timedOut: false)
        }
    }

    private static func drainBounded(_ handle: FileHandle, maxBytes: Int) -> Data {
        var collected = Data()
        while true {
            let chunk: Data
            do {
                guard let next = try handle.read(upToCount: 32 * 1024), !next.isEmpty else {
                    break
                }
                chunk = next
            } catch {
                break
            }
            if collected.count < maxBytes {
                let remaining = maxBytes - collected.count
                if chunk.count <= remaining {
                    collected.append(chunk)
                } else {
                    collected.append(chunk.prefix(remaining))
                }
            }
            // Keep draining until EOF even after reaching maxBytes so the child process never blocks on write.
        }
        try? handle.close()
        return collected
    }
}

/// UTF-8 safe prefix helper that never splits multi-byte Unicode scalars.
enum ConnectUTF8Safety {
    static func prefix(_ text: String, maxBytes: Int) -> (text: String, truncated: Bool) {
        guard maxBytes > 0 else { return ("", !text.isEmpty) }
        let utf8Count = text.utf8.count
        guard utf8Count > maxBytes else { return (text, false) }
        var bytes = 0
        var endIndex = text.unicodeScalars.startIndex
        for scalar in text.unicodeScalars {
            let scalarBytes = scalar.utf8.count
            if bytes + scalarBytes > maxBytes { break }
            bytes += scalarBytes
            endIndex = text.unicodeScalars.index(after: endIndex)
        }
        return (String(text.unicodeScalars[..<endIndex]), true)
    }

    /// Trims any incomplete trailing UTF-8 sequence from raw bytes read up to a fixed byte budget.
    static func decodePrefixSafely(_ data: Data) -> String {
        guard !data.isEmpty else { return "" }
        let bytes = [UInt8](data)
        let trimCount = incompleteTrailingUTF8Length(in: bytes)
        let validEnd = bytes.count - trimCount
        guard validEnd > 0 else { return "" }
        return String(decoding: bytes[0..<validEnd], as: UTF8.self)
    }

    static func incompleteTrailingUTF8Length(in bytes: [UInt8]) -> Int {
        guard !bytes.isEmpty else { return 0 }
        let checkLimit = min(bytes.count, 3)
        for offset in 1...checkLimit {
            let byte = bytes[bytes.count - offset]
            if byte < 0x80 {
                return 0
            }
            if byte >= 0xC2 {
                let expectedLength: Int
                if byte < 0xE0 {
                    expectedLength = 2
                } else if byte < 0xF0 {
                    expectedLength = 3
                } else if byte < 0xF5 {
                    expectedLength = 4
                } else {
                    return 0
                }
                return offset < expectedLength ? offset : 0
            }
        }
        return 0
    }
}

// MARK: - DirectEndpointDiscovery

enum DirectEndpointDiscovery {
    struct TailscaleInfo: Equatable, Sendable {
        var ips: [String]
        var magicDNSName: String?
    }

    /// Discovers local non-virtual private IPv4 LAN endpoints + optional Tailscale IP/MagicDNS endpoints.
    static func discoverEndpoints(
        environmentID: String,
        port: UInt16,
        includeTailscale: Bool = true
    ) async -> [ConnectEndpointInfo] {
        var results: [ConnectEndpointInfo] = []
        var seenHostPorts = Set<String>()

        for (ifName, ipv4) in localPrivateIPv4Addresses() {
            let kind = isCarrierGradeNAT(ipv4) ? "tailscale" : "lan"
            let label = kind == "tailscale" ? "Tailscale (\(ipv4))" : "LAN (\(ifName): \(ipv4))"
            if let endpoint = makeEndpoint(
                environmentID: environmentID,
                label: label,
                kind: kind,
                host: ipv4,
                port: port
            ), seenHostPorts.insert("\(ipv4):\(port)").inserted {
                results.append(endpoint)
            }
        }

        if includeTailscale, !AppEnvironment.isAppStore, let ts = await queryTailscaleStatus() {
            for ip in ts.ips where isValidIPv4(ip) {
                if let endpoint = makeEndpoint(
                    environmentID: environmentID,
                    label: "Tailscale (\(ip))",
                    kind: "tailscale",
                    host: ip,
                    port: port
                ), seenHostPorts.insert("\(ip):\(port)").inserted {
                    results.append(endpoint)
                }
            }
            if let dns = ts.magicDNSName, !dns.isEmpty {
                if let endpoint = makeEndpoint(
                    environmentID: environmentID,
                    label: "Tailscale MagicDNS (\(dns))",
                    kind: "tailscale",
                    host: dns,
                    port: port
                ), seenHostPorts.insert("\(dns):\(port)").inserted {
                    results.append(endpoint)
                }
            }
        }

        return results
    }

    /// Enumerates active non-virtual network interfaces with private/CGNAT IPv4 addresses via `getifaddrs`.
    static func localPrivateIPv4Addresses() -> [(interface: String, address: String)] {
        var ifaddrPtr: UnsafeMutablePointer<ifaddrs>?
        guard getifaddrs(&ifaddrPtr) == 0, let firstAddr = ifaddrPtr else {
            return []
        }
        defer { freeifaddrs(ifaddrPtr) }

        var found: [(interface: String, address: String)] = []
        var cursor: UnsafeMutablePointer<ifaddrs>? = firstAddr
        while let ptr = cursor {
            defer { cursor = ptr.pointee.ifa_next }
            let flags = Int32(ptr.pointee.ifa_flags)
            guard (flags & IFF_UP) != 0,
                  (flags & IFF_LOOPBACK) == 0,
                  let addr = ptr.pointee.ifa_addr,
                  addr.pointee.sa_family == UInt8(AF_INET) else {
                continue
            }

            let name = String(cString: ptr.pointee.ifa_name)
            guard !isVirtualInterfaceName(name) else {
                continue
            }

            var sin = sockaddr_in()
            memcpy(&sin, addr, MemoryLayout<sockaddr_in>.size)
            var buffer = [CChar](repeating: 0, count: Int(INET_ADDRSTRLEN))
            var inAddr = sin.sin_addr
            guard inet_ntop(AF_INET, &inAddr, &buffer, socklen_t(INET_ADDRSTRLEN)) != nil else {
                continue
            }
            let ipString = String(cString: buffer)
            guard isPrivateOrTailnetIPv4(ipString) else {
                continue
            }
            found.append((name, ipString))
        }
        return sortLocalPrivateIPv4Addresses(found)
    }

    /// Sorts private/CGNAT `(interface, address)` pairs so physical LAN NICs (`en0`, `en1`, `en*`)
    /// precede secondary interfaces and Tailscale/CGNAT (`100.64/10`) addresses.
    static func sortLocalPrivateIPv4Addresses(
        _ entries: [(interface: String, address: String)]
    ) -> [(interface: String, address: String)] {
        entries.sorted { lhs, rhs in
            interfacePriority(interface: lhs.interface, address: lhs.address)
                < interfacePriority(interface: rhs.interface, address: rhs.address)
        }
    }

    private static func interfacePriority(
        interface: String,
        address: String
    ) -> (Int, Int, Int, String, String) {
        let lower = interface.lowercased()
        let isCGNAT = isCarrierGradeNAT(address)
        let tier: Int
        let subTier: Int
        if isCGNAT || lower.hasPrefix("tailscale") {
            tier = 5
            subTier = 0
        } else if lower == "en0" {
            tier = 0
            subTier = 0
        } else if lower == "en1" {
            tier = 1
            subTier = 1
        } else if lower.hasPrefix("en"), let index = Int(lower.dropFirst(2)) {
            tier = 2
            subTier = index
        } else if lower.hasPrefix("bridge") || lower.hasPrefix("utun") {
            tier = 4
            subTier = 0
        } else {
            tier = 3
            subTier = 0
        }

        let subnetRank: Int
        if let octets = parseIPv4Octets(address) {
            if octets[0] == 192 && octets[1] == 168 {
                subnetRank = 0
            } else if octets[0] == 10 {
                subnetRank = 1
            } else if octets[0] == 172 && (16...31).contains(octets[1]) {
                subnetRank = 2
            } else {
                subnetRank = 3
            }
        } else {
            subnetRank = 4
        }

        return (tier, subTier, subnetRank, lower, address)
    }

    /// Filters container, VM, tunnel, and Apple peer-to-peer virtual interfaces.
    static func isVirtualInterfaceName(_ name: String) -> Bool {
        let lower = name.lowercased()
        let prefixes = [
            "lo", "docker", "br-", "veth", "virbr", "vmnet", "vboxnet",
            "podman", "cni", "flannel", "cali", "lxcbr", "lxdbr",
            "awdl", "llw", "anpi", "gif", "stf",
        ]
        if prefixes.contains(where: { lower.hasPrefix($0) }) {
            return true
        }
        if lower.hasPrefix("bridge"), let num = Int(lower.dropFirst("bridge".count)), num >= 100 {
            return true
        }
        return false
    }

    static func isValidIPv4(_ address: String) -> Bool {
        parseIPv4Octets(address) != nil
    }

    /// True for RFC 1918 private IPv4 (`10/8`, `172.16/12`, `192.168/16`) and RFC 6598 CGNAT (`100.64/10`), excluding link-local (`169.254/16`).
    static func isPrivateOrTailnetIPv4(_ address: String) -> Bool {
        guard let octets = parseIPv4Octets(address) else { return false }
        if octets[0] == 127 { return false }
        if octets[0] == 169 && octets[1] == 254 { return false }
        if octets[0] == 10 { return true }
        if octets[0] == 172 && (16...31).contains(octets[1]) { return true }
        if octets[0] == 192 && octets[1] == 168 { return true }
        return isCarrierGradeNAT(address)
    }

    static func isCarrierGradeNAT(_ address: String) -> Bool {
        guard let octets = parseIPv4Octets(address) else { return false }
        return octets[0] == 100 && (64...127).contains(octets[1])
    }

    private static func parseIPv4Octets(_ address: String) -> [UInt8]? {
        let parts = address.split(separator: ".", omittingEmptySubsequences: false)
        guard parts.count == 4 else { return nil }
        var octets: [UInt8] = []
        octets.reserveCapacity(4)
        for part in parts {
            guard let byte = UInt8(part) else { return nil }
            octets.append(byte)
        }
        return octets
    }

    static func parseTailscaleStatusJSON(_ data: Data) -> TailscaleInfo? {
        guard let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let selfNode = json["Self"] as? [String: Any] else {
            return nil
        }
        let ips = (selfNode["TailscaleIPs"] as? [String]) ?? []
        let rawDNS = (selfNode["DNSName"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines)
        let magicDNS = rawDNS?.hasSuffix(".") == true ? String(rawDNS!.dropLast()) : rawDNS
        return TailscaleInfo(ips: ips, magicDNSName: magicDNS?.isEmpty == true ? nil : magicDNS)
    }

    private actor TailscaleStatusCache {
        static let shared = TailscaleStatusCache()
        private static let positiveTTL: TimeInterval = 45.0
        private static let negativeTTL: TimeInterval = 20.0
        private static let subprocessTimeoutSeconds: TimeInterval = 2.0

        private var hasEntry = false
        private var cachedInfo: TailscaleInfo?
        private var fetchedAt: Date?
        private var inFlightTask: Task<TailscaleInfo?, Never>?

        func get(forceRefresh: Bool, maxWaitSeconds: TimeInterval?) async -> TailscaleInfo? {
            let now = Date()
            if !forceRefresh, hasEntry, let fetchedAt {
                let ttl = cachedInfo == nil ? Self.negativeTTL : Self.positiveTTL
                if now.timeIntervalSince(fetchedAt) >= ttl {
                    startRefreshIfNeeded()
                }
                return cachedInfo
            }

            let task = startRefreshIfNeeded()
            guard let maxWaitSeconds else {
                return await task.value
            }
            if maxWaitSeconds <= 0 {
                return hasEntry ? cachedInfo : nil
            }

            let timeoutNs = UInt64(max(1, maxWaitSeconds * 1_000_000_000))
            return await withTaskGroup(of: TailscaleInfo?.self) { group in
                group.addTask {
                    await task.value
                }
                group.addTask {
                    try? await Task.sleep(nanoseconds: timeoutNs)
                    return nil
                }
                let first = await group.next() ?? nil
                group.cancelAll()
                return first
            }
        }

        func warmIfNeeded() {
            let now = Date()
            if hasEntry, let fetchedAt {
                let ttl = cachedInfo == nil ? Self.negativeTTL : Self.positiveTTL
                guard now.timeIntervalSince(fetchedAt) >= ttl else { return }
            }
            startRefreshIfNeeded()
        }

        @discardableResult
        private func startRefreshIfNeeded() -> Task<TailscaleInfo?, Never> {
            if let inFlightTask {
                return inFlightTask
            }
            let task = Task<TailscaleInfo?, Never> { [weak self] in
                let probed = await DirectEndpointDiscovery.probeTailscaleStatusUncached(
                    timeoutSeconds: Self.subprocessTimeoutSeconds
                )
                await self?.finishRefresh(with: probed)
                return probed
            }
            inFlightTask = task
            return task
        }

        private func finishRefresh(with info: TailscaleInfo?) {
            hasEntry = true
            cachedInfo = info
            fetchedAt = Date()
            inFlightTask = nil
        }
    }

    static func warmTailscaleStatusCache() {
        guard !AppEnvironment.isAppStore else { return }
        Task(priority: .utility) {
            await TailscaleStatusCache.shared.warmIfNeeded()
        }
    }

    static func queryTailscaleStatus(
        forceRefresh: Bool = false,
        maxWaitSeconds: TimeInterval? = 0.35
    ) async -> TailscaleInfo? {
        guard !AppEnvironment.isAppStore else { return nil }
        return await TailscaleStatusCache.shared.get(
            forceRefresh: forceRefresh,
            maxWaitSeconds: maxWaitSeconds
        )
    }

    private static func probeTailscaleStatusUncached(timeoutSeconds: TimeInterval) async -> TailscaleInfo? {
        guard !AppEnvironment.isAppStore else { return nil }
        guard let executable = resolveTailscaleExecutable() else { return nil }
        guard let result = try? await ConnectSubprocessRunner.run(
            executable: executable,
            arguments: ["status", "--json"],
            timeoutSeconds: timeoutSeconds,
            maxOutputBytes: 4 * 1024 * 1024
        ), !result.timedOut, result.exitCode == 0 else {
            return nil
        }
        return parseTailscaleStatusJSON(result.stdout)
    }

    private static func resolveTailscaleExecutable() -> String? {
        let candidates = [
            "/opt/homebrew/bin/tailscale",
            "/usr/local/bin/tailscale",
            "/Applications/Tailscale.app/Contents/MacOS/Tailscale",
        ]
        for path in candidates where FileManager.default.isExecutableFile(atPath: path) {
            return path
        }
        if let pathEnv = ProcessInfo.processInfo.environment["PATH"] {
            for dir in pathEnv.split(separator: ":") {
                let candidate = URL(fileURLWithPath: String(dir)).appendingPathComponent("tailscale").path
                if FileManager.default.isExecutableFile(atPath: candidate) {
                    return candidate
                }
            }
        }
        return nil
    }

    private static func makeEndpoint(
        environmentID: String,
        label: String,
        kind: String,
        host: String,
        port: UInt16
    ) -> ConnectEndpointInfo? {
        guard let baseURL = URL(string: "http://\(host):\(port)"),
              let wsURL = URL(string: "ws://\(host):\(port)/ws") else {
            return nil
        }
        return ConnectEndpointInfo(
            environmentID: environmentID,
            label: label,
            kind: kind,
            baseURL: baseURL,
            wsURL: wsURL,
            isReachable: true
        )
    }
}
