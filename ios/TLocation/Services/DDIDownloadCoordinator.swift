import Combine
import Foundation
import Network

/// The LocalDevVPN tunnel is not a connection to the internet. Keep downloads
/// independent of pairing, and resume automatically after connectivity returns.
final class DDIDownloadCoordinator: ObservableObject {
    static let shared = DDIDownloadCoordinator()

    @Published private(set) var status = "Checking developer image cache…"
    private let monitor = NWPathMonitor()
    private let queue = DispatchQueue(label: "locationsuite.ddi-network")
    private var started = false
    private var running = false
    private var internetPathAvailable = false
    private var lastAttempt: Date = .distantPast
    private var retryBudget = 1

    private init() {}

    func start() {
        guard Thread.isMainThread else {
            DispatchQueue.main.async { self.start() }
            return
        }
        if !started {
            started = true
            monitor.pathUpdateHandler = { [weak self] path in
                let available = path.status == .satisfied &&
                    (path.usesInterfaceType(.wifi) || path.usesInterfaceType(.cellular) || path.usesInterfaceType(.wiredEthernet))
                DispatchQueue.main.async {
                    guard let self else { return }
                    let restored = available && !self.internetPathAvailable
                    self.internetPathAvailable = available
                    self.request(force: restored)
                }
            }
            monitor.start(queue: queue)
        }
        request()
    }

    func request(force: Bool = false) {
        guard Thread.isMainThread else {
            DispatchQueue.main.async { self.request(force: force) }
            return
        }
        if force { retryBudget = 1 }
        if DeveloperDiskImageService.filesAreReady {
            status = "Developer image files ready"
            return
        }
        guard !running else { return }
        guard internetPathAvailable else {
            status = "Waiting for an internet connection to download the DDI"
            return
        }
        guard force || Date().timeIntervalSince(lastAttempt) > 10 else { return }
        running = true
        lastAttempt = Date()
        status = "Downloading developer image…"
        Task {
            do {
                try await DeveloperDiskImageService.shared.downloadMissingFiles()
                DispatchQueue.main.async {
                    self.running = false
                    self.status = "Developer image files ready"
                    MountingProgress.shared.pubMount()
                }
            } catch {
                DispatchQueue.main.async {
                    self.running = false
                    let urlError = error as? URLError
                    if [.notConnectedToInternet, .networkConnectionLost, .timedOut, .cannotFindHost, .cannotConnectToHost].contains(urlError?.code ?? .unknown) {
                        self.status = "Waiting for internet; download will retry automatically"
                        if self.internetPathAvailable, self.retryBudget > 0 {
                            self.retryBudget -= 1
                            DispatchQueue.main.asyncAfter(deadline: .now() + 12) { self.request() }
                        }
                    } else {
                        self.status = "DDI download paused: \(error.localizedDescription)"
                    }
                    LogManager.shared.addWarningLog("DDI download deferred: \(error.localizedDescription)")
                }
            }
        }
    }
}
