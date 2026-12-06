import Combine
import Darwin
import Foundation
import UIKit
import UserNotifications
import idevice

/// Prevent setup/refresh connections from racing the incoming iOS 27 pairing.
enum LocalPairingActivity {
    private static let lock = NSLock()
    private static var active = false

    static var isActive: Bool {
        lock.lock()
        defer { lock.unlock() }
        return active
    }

    static func set(_ value: Bool) {
        lock.lock()
        active = value
        lock.unlock()
    }
}

private final class LocalPairingAttempt: @unchecked Sendable {
    let id = UUID()
    private let lock = NSLock()
    private var cancelled = false
    private var listener: Int32 = -1
    private var peer: Int32 = -1

    var isCancelled: Bool {
        lock.lock()
        defer { lock.unlock() }
        return cancelled
    }

    func register(_ fd: Int32, asPeer: Bool) -> Bool {
        lock.lock()
        defer { lock.unlock() }
        guard !cancelled else { return false }
        if asPeer { peer = fd } else { listener = fd }
        return true
    }

    func close(_ fd: Int32, asPeer: Bool) {
        lock.lock()
        if asPeer { peer = -1 } else { listener = -1 }
        Darwin.close(fd)
        lock.unlock()
    }

    func cancel() {
        lock.lock()
        cancelled = true
        // The worker owns the descriptors. Shutdown interrupts blocking work
        // without closing a descriptor that could be reused by another socket.
        if listener >= 0 { Darwin.shutdown(listener, SHUT_RDWR) }
        if peer >= 0 { Darwin.shutdown(peer, SHUT_RDWR) }
        lock.unlock()
    }
}

enum LocalDevicePairingPhase: Equatable {
    case idle
    case preparing
    case waiting
    case pin(String)
    case success
    case failure(String)

    var running: Bool {
        switch self {
        case .preparing, .waiting, .pin: return true
        default: return false
        }
    }
}

/// iOS 27 initiates authentication from Developer Mode settings toward an
/// advertised pairable host. This works even before remotepairingd starts its
/// ordinary RPPairing listener. The local-only host requires the iOS PIN and
/// does not accept a pairing from a different device on the LAN.
/// FFI protocol and Bonjour TXT format follow the StikDebug/idevice API.
final class LocalDevicePairingService: NSObject, ObservableObject, NetServiceDelegate {
    static let shared = LocalDevicePairingService()
    @Published private(set) var phase: LocalDevicePairingPhase = .idle
    @Published private(set) var hostname = "LocationSuite"
    private var attempt: LocalPairingAttempt?
    private var advertisement: NetService?
    private var backgroundTask: UIBackgroundTaskIdentifier = .invalid
    private static let notificationID = "locationsuite.pairing.pin"

    private override init() { super.init() }

    @MainActor
    func start() {
        guard attempt == nil, !LocationSimulationSession.isOpen, !LocationSimulationSession.isMaintained else {
            phase = .failure("Disconnect the current simulation session before pairing.")
            return
        }
        let operation = LocalPairingAttempt()
        let host = "LocationSuite-" + String(operation.id.uuidString.prefix(6))
        attempt = operation
        hostname = host
        phase = .preparing
        LocalPairingActivity.set(true)
        markTunnelDisconnected()

        UNUserNotificationCenter.current().requestAuthorization(options: [.alert, .sound]) { _, _ in }
        backgroundTask = UIApplication.shared.beginBackgroundTask(withName: "Local developer pairing") { [weak self] in
            DispatchQueue.main.async {
                self?.cancel(message: "iOS paused pairing in the background. Return to Location Suite and try again.")
            }
        }
        DispatchQueue.global(qos: .userInitiated).async {
            // Existing setup may still be unwinding; never advertise until it
            // has released the old JIT transport.
            JITEnableContext.shared.invalidateTunnel()
            let result = Self.perform(operation: operation, hostname: host) { port, serviceID, txt in
                DispatchQueue.main.sync {
                    guard self.attempt === operation, !operation.isCancelled else { return false }
                    self.advertise(port: port, serviceID: serviceID, txt: txt)
                    return true
                }
            }
            DispatchQueue.main.async {
                self.complete(operation, result: result)
            }
        }
    }

    @MainActor
    func cancel(message: String? = nil) {
        guard let operation = attempt else { return }
        operation.cancel()
        phase = message.map(LocalDevicePairingPhase.failure) ?? .idle
        // Keep the activity gate closed until the worker has exited. A late
        // callback or file must never replace the current pairing.
        stopAdvertising()
        endBackgroundTask()
    }

    @MainActor
    private func advertise(port: UInt16, serviceID: String, txt: [String: Data]) {
        let service = NetService(domain: "", type: "_remotepairing-pairable-host._tcp.", name: serviceID, port: Int32(port))
        service.delegate = self
        service.setTXTRecord(NetService.data(fromTXTRecord: txt))
        advertisement = service
        service.publish()
    }

    func netServiceDidPublish(_ sender: NetService) {
        DispatchQueue.main.async {
            guard self.advertisement === sender, self.attempt?.isCancelled == false, self.phase == .preparing else { return }
            self.phase = .waiting
        }
    }

    func netService(_ sender: NetService, didNotPublish errorDict: [String: NSNumber]) {
        DispatchQueue.main.async {
            guard self.advertisement === sender else { return }
            self.cancel(message: "Could not advertise the pairing host. Enable Local Network access and connect to Wi-Fi, then try again.")
        }
    }

    @MainActor
    fileprivate func presentPIN(_ pin: String, operation: LocalPairingAttempt) {
        guard attempt === operation, !operation.isCancelled, phase.running else { return }
        phase = .pin(pin)
        let content = UNMutableNotificationContent()
        content.title = "Location Suite pairing code"
        content.body = "Enter \(pin) in Developer Mode settings."
        content.sound = .default
        UNUserNotificationCenter.current().add(UNNotificationRequest(identifier: Self.notificationID, content: content, trigger: nil))
    }

    @MainActor
    private func complete(_ operation: LocalPairingAttempt, result: Result<URL, LocalPairingError>) {
        // A successful worker result is a temp file, never the installed record.
        defer {
            if case .success(let url) = result { try? FileManager.default.removeItem(at: url.deletingLastPathComponent()) }
        }
        guard attempt === operation else { return }
        attempt = nil
        stopAdvertising()
        endBackgroundTask()
        LocalPairingActivity.set(false)
        UNUserNotificationCenter.current().removePendingNotificationRequests(withIdentifiers: [Self.notificationID])
        UNUserNotificationCenter.current().removeDeliveredNotifications(withIdentifiers: [Self.notificationID])
        guard !operation.isCancelled else {
            if phase.running { phase = .failure("Pairing timed out. Try again and enter the displayed PIN.") }
            return
        }

        switch result {
        case .success(let url):
            do {
                try PairingFileStore.replace(with: url)
                phase = .success
                LogManager.shared.addInfoLog("Fresh on-device RemotePairing record saved")
                markTunnelDisconnected()
                startTunnelAfterPendingLocationCommands(showErrorUI: false)
            } catch {
                phase = .failure(error.localizedDescription)
            }
        case .failure(let error):
            phase = .failure(error.localizedDescription)
        }
    }

    @MainActor
    private func stopAdvertising() {
        advertisement?.stop()
        advertisement = nil
    }

    @MainActor
    private func endBackgroundTask() {
        guard backgroundTask != .invalid else { return }
        UIApplication.shared.endBackgroundTask(backgroundTask)
        backgroundTask = .invalid
    }

    private static func perform(
        operation: LocalPairingAttempt,
        hostname: String,
        ready: (UInt16, String, [String: Data]) -> Bool
    ) -> Result<URL, LocalPairingError> {
        var host: OpaquePointer?
        var serviceID: UnsafeMutablePointer<CChar>?
        var txt: UnsafeMutablePointer<UInt8>?
        var txtLength: UInt = 0
        var alternateIRK = [UInt8](repeating: 0, count: 16)
        let prepareError = alternateIRK.withUnsafeMutableBufferPointer { buffer in
            hostname.withCString { name in
                "Mac17,7".withCString { model in
                    pairable_host_prepare(name, model, false, &host, &serviceID, &txt, &txtLength, buffer.baseAddress)
                }
            }
        }
        defer {
            if let host { pairable_host_free(host) }
            if let serviceID { idevice_string_free(serviceID) }
            if let txt { idevice_data_free(txt, txtLength) }
        }
        if let prepareError { return .failure(consume(prepareError, fallback: "Could not prepare the pairing host.")) }
        guard let host, let serviceID, let txt, txtLength > 0,
              let dictionary = try? PropertyListSerialization.propertyList(from: Data(bytes: txt, count: Int(txtLength)), format: nil) as? [String: Any] else {
            return .failure(.message("Pairing host returned invalid Bonjour information."))
        }
        let records = dictionary.reduce(into: [String: Data]()) { result, entry in
            if let value = entry.value as? Data { result[entry.key] = value }
            else if let value = entry.value as? String { result[entry.key] = Data(value.utf8) }
            else if let value = entry.value as? NSNumber { result[entry.key] = Data(value.stringValue.utf8) }
        }

        let listener = Darwin.socket(AF_INET, SOCK_STREAM, 0)
        guard listener >= 0 else { return .failure(.message("Could not create a local pairing listener.")) }
        guard operation.register(listener, asPeer: false) else { Darwin.close(listener); return .failure(.message("Pairing cancelled.")) }
        defer { operation.close(listener, asPeer: false) }
        var address = sockaddr_in()
        address.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        address.sin_family = sa_family_t(AF_INET)
        address.sin_addr = in_addr(s_addr: INADDR_ANY)
        let bound = withUnsafePointer(to: &address) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { Darwin.bind(listener, $0, socklen_t(MemoryLayout<sockaddr_in>.size)) }
        }
        guard bound == 0, Darwin.listen(listener, 1) == 0 else {
            return .failure(.message("Could not bind the pairing listener."))
        }
        var length = socklen_t(MemoryLayout<sockaddr_in>.size)
        let named = withUnsafeMutablePointer(to: &address) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { Darwin.getsockname(listener, $0, &length) }
        }
        guard named == 0, address.sin_port != 0,
              ready(UInt16(bigEndian: address.sin_port), String(cString: serviceID), records) else {
            return .failure(.message("Could not advertise the pairing host."))
        }

        // Limit the advertising window and only accept this phone's own source
        // address. A different LAN peer must not consume the pairing attempt.
        let deadline = Date().addingTimeInterval(120)
        var connection: Int32 = -1
        while !operation.isCancelled, Date() < deadline {
            var descriptor = pollfd(fd: listener, events: Int16(POLLIN), revents: 0)
            if Darwin.poll(&descriptor, 1, 250) <= 0 { continue }
            guard !operation.isCancelled, descriptor.revents & Int16(POLLIN) != 0 else { break }
            let candidate = Darwin.accept(listener, nil, nil)
            guard candidate >= 0 else { break }
            if isLocalPeer(candidate) {
                connection = candidate
                break
            }
            Darwin.close(candidate)
        }
        guard connection >= 0 else { return .failure(.message("No local pairing request arrived. Open Developer Mode and select the advertised LocationSuite host.")) }
        guard operation.register(connection, asPeer: true) else { Darwin.close(connection); return .failure(.message("Pairing cancelled.")) }
        defer { operation.close(connection, asPeer: true) }
        // Bound the handshake as well, including a user who never enters the PIN.
        let timeout = DispatchWorkItem { operation.cancel() }
        DispatchQueue.global(qos: .utility).asyncAfter(deadline: .now() + 120, execute: timeout)
        defer { timeout.cancel() }
        var peer: UnsafeMutablePointer<RpPairingPeerDeviceC>?
        var record: OpaquePointer?
        let context = Unmanaged.passUnretained(operation).toOpaque()
        let error = pairable_host_accept_fd(host, connection, localPairingPINCallback, context, &peer, &record)
        defer {
            if let peer { rppairing_peer_device_free(peer) }
            if let record { rp_pairing_file_free(record) }
        }
        if let error { return .failure(consume(error, fallback: "iOS did not complete pairing.")) }
        guard let record, !operation.isCancelled else { return .failure(.message("Pairing did not produce a valid record.")) }

        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        do { try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700]) }
        catch { return .failure(.message("Could not create private pairing storage.")) }
        let file = directory.appendingPathComponent(PairingFileStore.fileName)
        if let error = file.path.withCString({ rp_pairing_file_write(record, $0) }) {
            try? FileManager.default.removeItem(at: directory)
            return .failure(consume(error, fallback: "Could not save the new pairing record."))
        }
        try? FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: file.path)
        return .success(file)
    }

    private static func isLocalPeer(_ fd: Int32) -> Bool {
        var peer = sockaddr_in()
        var local = sockaddr_in()
        var peerLength = socklen_t(MemoryLayout<sockaddr_in>.size)
        var localLength = peerLength
        let peerResult = withUnsafeMutablePointer(to: &peer) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { Darwin.getpeername(fd, $0, &peerLength) }
        }
        let localResult = withUnsafeMutablePointer(to: &local) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { Darwin.getsockname(fd, $0, &localLength) }
        }
        return peerResult == 0 && localResult == 0 &&
            peer.sin_family == sa_family_t(AF_INET) && local.sin_family == sa_family_t(AF_INET) &&
            peer.sin_addr.s_addr == local.sin_addr.s_addr
    }

    private static func consume(_ error: UnsafeMutablePointer<IdeviceFfiError>, fallback: String) -> LocalPairingError {
        defer { idevice_error_free(error) }
        let message = error.pointee.message.flatMap { String(validatingUTF8: $0) } ?? fallback
        return .message(BootstrapDiagnosticPrivacy.sanitize(message))
    }
}

private enum LocalPairingError: LocalizedError {
    case message(String)
    var errorDescription: String? {
        switch self { case .message(let value): return value }
    }
}

private let localPairingPINCallback: PairableHostPinCb = { pin, context in
    guard let pin, let context else { return }
    let operation = Unmanaged<LocalPairingAttempt>.fromOpaque(context).takeUnretainedValue()
    let code = String(cString: pin)
    DispatchQueue.main.async {
        LocalDevicePairingService.shared.presentPIN(code, operation: operation)
    }
}
