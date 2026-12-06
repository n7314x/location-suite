import Foundation
import Darwin

/// Resolve the advertised port of this device (or an explicitly configured
/// peer). DNS-SD resolution does not open a disposable TCP pairing socket.
enum RemotePairingPortResolver {
    static let fallback: UInt16 = 49152
    static let overrideKey = "LocationSuiteRemotePairingPort"
    private static let lock = NSLock()
    private static var verifiedPorts: [String: UInt16] = [:]
    private static var attemptedPorts: [String: UInt16] = [:]

    static func lastAttempt(for target: String) -> UInt16 {
        lock.lock()
        defer { lock.unlock() }
        return attemptedPorts[target] ?? verifiedPorts[target] ?? fallback
    }

    static func candidates(for target: String) -> [UInt16] {
        let override = (UserDefaults.standard.string(forKey: overrideKey) ?? "")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        if let port = UInt16(override), port > 0 {
            LogManager.shared.addInfoLog("RemotePairing manual port: \(port)")
            return [port]
        }
        let discovery = RemotePairingBonjourDiscovery(target: target)
        let discovered = discovery.resolve(timeout: 3)
        lock.lock()
        let cached = verifiedPorts[target]
        lock.unlock()
        var candidates: [UInt16] = []
        for port in [discovered, cached, fallback].compactMap({ $0 }) where !candidates.contains(port) {
            candidates.append(port)
        }
        let discoveredText = discovered.map(String.init) ?? "not found"
        let cachedText = cached.map(String.init) ?? "none"
        LogManager.shared.addInfoLog("RemotePairing discovery: Bonjour port \(discoveredText); verified cache \(cachedText); candidates \(candidates.map(String.init).joined(separator: ", ")).")
        return candidates
    }

    static func recordAttempt(target: String, port: UInt16) {
        lock.lock()
        attemptedPorts[target] = port
        lock.unlock()
        LogManager.shared.addInfoLog("Opening authenticated RemotePairing transport to \(target):\(port)")
    }

    static func recordSuccess(target: String, port: UInt16) {
        lock.lock()
        verifiedPorts[target] = port
        attemptedPorts[target] = port
        lock.unlock()
    }
}

private final class RemotePairingBonjourDiscovery: NSObject, NetServiceBrowserDelegate, NetServiceDelegate {
    private let browser = NetServiceBrowser()
    private var services: [NetService] = []
    private let acceptedHosts: Set<String>
    private var resolvedPort: UInt16?

    init(target: String) {
        if target == DeviceConnectionContext.defaultTargetIPAddress {
            var addresses: Set<String> = [target, "127.0.0.1", "::1"]
            var interfaces: UnsafeMutablePointer<ifaddrs>?
            if getifaddrs(&interfaces) == 0, let first = interfaces {
                defer { freeifaddrs(first) }
                var cursor: UnsafeMutablePointer<ifaddrs>? = first
                while let item = cursor {
                    if let address = item.pointee.ifa_addr,
                       let host = Self.numericHost(UnsafePointer(address)) {
                        addresses.insert(host)
                    }
                    cursor = item.pointee.ifa_next
                }
            }
            acceptedHosts = addresses
        } else {
            acceptedHosts = [target]
        }
        super.init()
        browser.delegate = self
        browser.includesPeerToPeer = true
    }

    private static func numericHost(_ address: UnsafePointer<sockaddr>) -> String? {
        guard [AF_INET, AF_INET6].contains(Int32(address.pointee.sa_family)) else { return nil }
        var host = [CChar](repeating: 0, count: Int(NI_MAXHOST))
        guard getnameinfo(address, socklen_t(address.pointee.sa_len), &host,
                          socklen_t(host.count), nil, 0, NI_NUMERICHOST) == 0 else { return nil }
        return String(cString: host).components(separatedBy: "%").first
    }

    func resolve(timeout: TimeInterval) -> UInt16? {
        browser.searchForServices(ofType: "_remotepairing._tcp.", inDomain: "local.")
        defer {
            browser.stop()
            services.forEach { $0.stop() }
        }
        let deadline = Date().addingTimeInterval(timeout)
        while resolvedPort == nil && Date() < deadline {
            RunLoop.current.run(until: min(deadline, Date().addingTimeInterval(0.05)))
        }
        return resolvedPort
    }

    func netServiceBrowser(_ browser: NetServiceBrowser, didFind service: NetService, moreComing: Bool) {
        services.append(service)
        service.delegate = self
        service.includesPeerToPeer = true
        service.resolve(withTimeout: 2)
    }

    func netServiceBrowser(_ browser: NetServiceBrowser, didNotSearch errorDict: [String: NSNumber]) {
        LogManager.shared.addWarningLog("RemotePairing Bonjour discovery failed; check Local Network permission.")
    }

    func netServiceDidResolveAddress(_ sender: NetService) {
        guard let port = UInt16(exactly: sender.port), port != 0 else { return }
        let matches = sender.addresses?.contains { address in
            guard address.count >= MemoryLayout<sockaddr>.size else { return false }
            return address.withUnsafeBytes { bytes in
                guard let base = bytes.baseAddress else { return false }
                let socket = base.assumingMemoryBound(to: sockaddr.self)
                guard Int(socket.pointee.sa_len) <= address.count else { return false }
                return Self.numericHost(socket).map { acceptedHosts.contains($0) } ?? false
            }
        } ?? false
        if matches { resolvedPort = port }
    }
}
