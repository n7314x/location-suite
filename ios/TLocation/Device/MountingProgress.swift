import Foundation

final class MountingProgress: ObservableObject {
    static let shared = MountingProgress()

    @Published private(set) var mountProgress: Double = 0.0
    @Published private(set) var mountingThread: Thread?
    @Published private(set) var coolisMounted: Bool = false

    private init() {}

    func progressCallback(progress: size_t, total: size_t, context: UnsafeMutableRawPointer?) {
        guard total > 0 else { return }
        let percentage = Double(progress) / Double(total) * 100.0
        DispatchQueue.main.async { self.mountProgress = percentage }
    }

    /// Called after successful RemotePairing or after the cache finishes
    /// downloading. Never create a new tunnel from a DDI query or retry.
    func pubMount() {
        guard Thread.isMainThread else {
            DispatchQueue.main.async { self.pubMount() }
            return
        }
        guard TunnelManager.shared.isConnected,
              !LocationSimulationSession.isOpen,
              !LocationSimulationSession.isMaintained,
              mountingThread == nil,
              !LocalPairingActivity.isActive,
              !DeveloperDiskImageService.shared.isTransferInProgress else { return }

        let thread = Thread { [weak self] in
            guard let self else { return }
            let outcome: Result<Bool, NSError>
            JITEnableContext.transportLock.lock()
            do {
                let context = JITEnableContext.shared
                if try context.getMountedDeviceCount() > 0 {
                    outcome = .success(true)
                } else if !DeveloperDiskImageService.filesAreReady {
                    outcome = .success(false)
                } else {
                    LogManager.shared.addInfoLog("DDI installation started")
                    let directory = DeveloperDiskImageService.directoryURL
                    if DeveloperDiskImageService.usesCryptexDDI {
                        try context.installCryptexDDI(from: directory.path)
                    } else {
                        try context.mountPersonalDDI(
                            withImagePath: directory.appendingPathComponent("Image.dmg").path,
                            trustcachePath: directory.appendingPathComponent("Image.dmg.trustcache").path,
                            manifestPath: directory.appendingPathComponent("BuildManifest.plist").path
                        )
                    }
                    guard try context.getMountedDeviceCount() > 0 else {
                        throw NSError(domain: "TLocation", code: -1, userInfo: [
                            NSLocalizedDescriptionKey: "DDI installation finished but the device did not report a mounted image."
                        ])
                    }
                    outcome = .success(true)
                }
            } catch {
                outcome = .failure(error as NSError)
            }
            JITEnableContext.transportLock.unlock()
            DispatchQueue.main.async {
                self.mountingThread = nil
                switch outcome {
                case .success(let mounted):
                    self.coolisMounted = mounted
                    // The cache may have finished downloading while the
                    // initial check was running.
                    if !mounted && DeveloperDiskImageService.filesAreReady {
                        self.pubMount()
                    }
                case .failure(let error):
                    self.coolisMounted = false
                    LogManager.shared.addErrorLog("DDI readiness failed: \(BootstrapDiagnosticPrivacy.sanitize(error.localizedDescription))")
                    // Socket failures are connection failures, not evidence of a
                    // corrupt image. Rebuild RemotePairing before another attempt.
                    let ffi = LocationBootstrapFFIError(code: Int32(clamping: error.code),
                        subcode: Int32(clamping: error.userInfo["IdeviceFFISubcode"] as? Int ?? 0),
                        message: error.localizedDescription)
                    if [32, 54, 60, 61, 65].contains(ColdBootstrapErrorClassifier.errno(from: ffi) ?? 0)
                        || error.code == -19 || !TunnelManager.shared.isConnected {
                        markTunnelDisconnected()
                        showAlert(title: "Developer connection lost", message: "Reconnect LocalDevVPN and retry the device connection. \(error.localizedDescription)", showOk: true, showTryAgain: true) { retry in
                            if retry { startTunnelAfterPendingLocationCommands() }
                        }
                    } else {
                        showAlert(title: String(localized: "DDI Mount Failed"), message: error.localizedDescription, showOk: true, showTryAgain: true) { retry in
                            if retry { self.pubMount() }
                        }
                    }
                }
            }
        }
        mountProgress = 0
        thread.name = "mounting"
        thread.qualityOfService = .utility
        mountingThread = thread
        thread.start()
    }
}
