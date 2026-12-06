//
//  JITEnableContext.swift
//  TLocation
//
//  Created by Stephen on 2026/3/30.
//

import Foundation
import idevice
import Darwin

final class JITEnableContext {
    static let shared = JITEnableContext()

    private struct TunnelHandles {
        var adapter: OpaquePointer?
        var handshake: OpaquePointer?

        mutating func free() {
            if let handshake {
                rsd_handshake_free(handshake)
                self.handshake = nil
            }
            if let adapter {
                adapter_free(adapter)
                self.adapter = nil
            }
        }
    }

    private var adapter: OpaquePointer?
    private var handshake: OpaquePointer?

    // All borrowers and replacements of the opaque handles share this lock.
    // A replacement must never free handles while an FFI client is using them.
    static let transportLock = NSRecursiveLock()

    private init() {
        // The FFI logger is initialised with both sinks disabled.
        //
        // This used to write `idevice_log.txt` into Documents at Debug level,
        // which — with `UIFileSharingEnabled` set — left a permanent, plain-text
        // record of every device interaction sitting in the Files app, readable
        // by anyone holding the phone and captured by every backup. For an app
        // whose users are deliberately hiding where they are, that is the single
        // worst place to keep a log.
        //
        // Nothing is lost by silencing it: every error the app shows in an alert
        // or records through `LogManager` is read from the `IdeviceFfiError`
        // struct the FFI call returns (see `IdeviceBridge.detail`), never from
        // this logger. The two are entirely independent paths.
        //
        // The call is kept rather than dropped so the library's global logger is
        // still initialised exactly once, and a valid non-NULL path is still
        // passed — `idevice.h` documents only "pass a valid file path string",
        // so NULL is not a contract this code should test. The path points at a
        // Caches subdirectory that is never created, so even a build of the
        // library that ignored `Disabled` and opened the file could not put
        // anything in Documents.
        let unusedLogURL = FileManager.default
            .urls(for: .cachesDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("idevice-ffi-logging-disabled.log")

        var path = Array(unusedLogURL.path.utf8CString)
        path.withUnsafeMutableBufferPointer { buffer in
            _ = idevice_init_logger(Disabled, Disabled, buffer.baseAddress)
        }
    }

    deinit {
        if let handshake {
            rsd_handshake_free(handshake)
        }
        if let adapter {
            adapter_free(adapter)
        }
    }

    private func makeError(_ message: String, code: Int = -1) -> NSError {
        NSError(
            domain: "TLocation",
            code: code,
            userInfo: [NSLocalizedDescriptionKey: message]
        )
    }

    private func nsString(from cString: UnsafePointer<CChar>?, fallback: String) -> String {
        guard let cString, let string = String(validatingUTF8: cString) else {
            return fallback
        }
        return string
    }

    private func error(from ffiError: UnsafeMutablePointer<IdeviceFfiError>?, fallback: String) -> NSError {
        guard let ffiError else {
            return makeError(fallback)
        }
        let message = nsString(from: ffiError.pointee.message, fallback: fallback)
        let error = NSError(
            domain: "TLocation",
            code: Int(ffiError.pointee.code),
            userInfo: [
                NSLocalizedDescriptionKey: message,
                "IdeviceFFISubcode": Int(ffiError.pointee.sub_code),
            ]
        )
        idevice_error_free(ffiError)
        return error
    }

    private func getPairingFile() throws -> OpaquePointer {
        let pairingFileURL = PairingFileStore.prepareURL()

        guard FileManager.default.fileExists(atPath: pairingFileURL.path) else {
            throw makeError("Pairing file not found!", code: -17)
        }

        var pairingFile: OpaquePointer?
        let ffiError = pairingFileURL.path.withCString { path in
            rp_pairing_file_read(path, &pairingFile)
        }

        if let ffiError {
            throw error(from: ffiError, fallback: "Failed to read pairing file!")
        }

        guard let pairingFile else {
            throw makeError("Failed to read pairing file!", code: -17)
        }

        return pairingFile
    }

    private func createTunnel(hostname: String, deviceIP: String, port: UInt16) throws -> TunnelHandles {
        let pairingFile = try getPairingFile()
        defer { rp_pairing_file_free(pairingFile) }

        var addr = sockaddr_in()
        addr.sin_family = sa_family_t(AF_INET)
        addr.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        addr.sin_port = port.bigEndian

        let parseResult = deviceIP.withCString { inet_pton(AF_INET, $0, &addr.sin_addr) }
        guard parseResult == 1 else {
            throw makeError("Failed to parse target IP address.", code: -18)
        }

        var tunnel = TunnelHandles()
        let ffiError = hostname.withCString { hostname in
            withUnsafePointer(to: &addr) { pointer in
                pointer.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                    tunnel_create_rppairing(
                        $0,
                        socklen_t(MemoryLayout<sockaddr_in>.stride),
                        hostname,
                        pairingFile,
                        nil,
                        nil,
                        &tunnel.adapter,
                        &tunnel.handshake
                    )
                }
            }
        }

        if let ffiError {
            tunnel.free()
            throw error(from: ffiError, fallback: "Failed to create tunnel")
        }

        guard tunnel.adapter != nil, tunnel.handshake != nil else {
            var incompleteTunnel = tunnel
            incompleteTunnel.free()
            throw makeError("Tunnel was created without valid handles")
        }

        return tunnel
    }

    private func invalidateLocked() {
        if let handshake { rsd_handshake_free(handshake) }
        if let adapter { adapter_free(adapter) }
        handshake = nil
        adapter = nil
    }

    func invalidateTunnel() {
        Self.transportLock.lock()
        defer { Self.transportLock.unlock() }
        invalidateLocked()
    }

    func startTunnel(target suppliedTarget: String? = nil, candidatePorts suppliedPorts: [UInt16]? = nil) throws {
        Self.transportLock.lock()
        defer { Self.transportLock.unlock() }
        guard !LocalPairingActivity.isActive else {
            throw makeError("On-device pairing is in progress.", code: -20)
        }
        guard !LocationSimulationSession.isOpen else {
            throw makeError("A location simulation already owns the developer connection.")
        }
        invalidateLocked()
        let target = suppliedTarget ?? DeviceConnectionContext.targetIPAddress
        let ports = suppliedPorts ?? RemotePairingPortResolver.candidates(for: target)
        var lastError: NSError?
        for port in ports {
            RemotePairingPortResolver.recordAttempt(target: target, port: port)
            do {
                let tunnel = try createTunnel(hostname: "TLocation", deviceIP: target, port: port)
                adapter = tunnel.adapter
                handshake = tunnel.handshake
                RemotePairingPortResolver.recordSuccess(target: target, port: port)
                return
            } catch {
                let failure = error as NSError
                lastError = failure
                LogManager.shared.addWarningLog("RemotePairing at \(target):\(port) failed: \(BootstrapDiagnosticPrivacy.sanitize(failure.localizedDescription))")
                let ffi = LocationBootstrapFFIError(code: Int32(clamping: failure.code),
                    subcode: Int32(clamping: failure.userInfo["IdeviceFFISubcode"] as? Int ?? 0),
                    message: failure.localizedDescription)
                let category = ColdBootstrapErrorClassifier.classify(stage: .remotePairing, statusCode: ffi.code, ffi: ffi).category
                guard [.connectionReset, .connectionRefused, .remotePairingFailed, .timeout].contains(category) else { throw failure }
            }
        }
        throw lastError ?? makeError("No RemotePairing endpoint could be reached")
    }

    func ensureTunnel() throws {
        Self.transportLock.lock()
        defer { Self.transportLock.unlock() }
        if adapter == nil || handshake == nil { try startTunnel() }
    }

    /// Only explicit connection operations may create a tunnel. Observers and
    /// DDI checks borrow an established one, and invalidate it on socket loss.
    func withConnectedTunnel<T>(_ body: (OpaquePointer, OpaquePointer) throws -> T) throws -> T {
        Self.transportLock.lock()
        defer { Self.transportLock.unlock() }
        guard !LocationSimulationSession.isOpen, let adapter, let handshake else {
            throw makeError("RemotePairing is not connected", code: -19)
        }
        do {
            return try body(adapter, handshake)
        } catch {
            let failure = error as NSError
            let ffi = LocationBootstrapFFIError(code: Int32(clamping: failure.code),
                subcode: Int32(clamping: failure.userInfo["IdeviceFFISubcode"] as? Int ?? 0),
                message: failure.localizedDescription)
            if [32, 54, 60, 61, 65].contains(ColdBootstrapErrorClassifier.errno(from: ffi) ?? 0) {
                invalidateLocked()
                TunnelManager.shared.markDisconnected()
            }
            throw failure
        }
    }
}
