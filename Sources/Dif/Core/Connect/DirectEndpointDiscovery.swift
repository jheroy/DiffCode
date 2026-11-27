import Darwin
import Foundation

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
        return found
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

    static func queryTailscaleStatus() async -> TailscaleInfo? {
        guard !AppEnvironment.isAppStore else { return nil }
        guard let executable = resolveTailscaleExecutable() else { return nil }
        return await withCheckedContinuation { continuation in
            let process = Process()
            process.executableURL = URL(fileURLWithPath: executable)
            process.arguments = ["status", "--json"]
            process.environment = AppEnvironment.childEnvironment
            let stdout = Pipe()
            process.standardOutput = stdout
            process.standardError = FileHandle.nullDevice
            process.terminationHandler = { proc in
                if proc.terminationStatus == 0 {
                    let data = stdout.fileHandleForReading.readDataToEndOfFile()
                    continuation.resume(returning: parseTailscaleStatusJSON(data))
                } else {
                    continuation.resume(returning: nil)
                }
            }
            do {
                try process.run()
            } catch {
                continuation.resume(returning: nil)
            }
        }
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
