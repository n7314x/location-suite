//
//  DeveloperDiskImageService.swift
//  TLocation
//

import Foundation

final class DeveloperDiskImageService {
    static let shared = DeveloperDiskImageService()

    static var usesCryptexDDI: Bool {
        let version = ProcessInfo.processInfo.operatingSystemVersion
        return version.majorVersion > 26 || (version.majorVersion == 26 && version.minorVersion >= 4)
    }

    // Keep the two incompatible image formats in separate cache directories so
    // an iOS upgrade can never reuse the legacy DMG or its manifest.
    static var directoryURL: URL {
        URL.documentsDirectory.appendingPathComponent(usesCryptexDDI ? "DDI_Cryptex" : "DDI", isDirectory: true)
    }

    static var filesAreReady: Bool {
        downloadItems.allSatisfy { item in
            let url = URL.documentsDirectory.appendingPathComponent(item.relativePath)
            let size = (try? FileManager.default.attributesOfItem(atPath: url.path)[.size]) as? NSNumber
            return (size?.int64Value ?? 0) > 0
        }
    }

    private let fileManager: FileManager
    private let session: URLSession
    private let transferLock = NSLock()
    private var transferInProgress = false

    var isTransferInProgress: Bool {
        transferLock.lock()
        defer { transferLock.unlock() }
        return transferInProgress
    }

    private func beginTransfer() throws {
        transferLock.lock()
        defer { transferLock.unlock() }
        guard !transferInProgress else { throw DDIDownloadError.busy }
        transferInProgress = true
    }

    private func finishTransfer() {
        transferLock.lock()
        transferInProgress = false
        transferLock.unlock()
    }

    init(fileManager: FileManager = .default, session: URLSession = .shared) {
        self.fileManager = fileManager
        self.session = session
    }

    func downloadMissingFiles() async throws {
        try beginTransfer()
        defer { finishTransfer() }
        for item in Self.downloadItems {
            let destinationURL = URL.documentsDirectory.appendingPathComponent(item.relativePath)
            let size = (try? fileManager.attributesOfItem(atPath: destinationURL.path)[.size]) as? NSNumber
            guard (size?.int64Value ?? 0) == 0 else { continue }
            try await downloadFile(from: item.urlString, to: destinationURL)
        }
    }

    func downloadFile(from urlString: String, to destinationURL: URL) async throws {
        let fileName = destinationURL.lastPathComponent

        guard let url = URL(string: urlString),
              url.scheme?.lowercased() == "https" else {
            LogManager.shared.addErrorLog("DDI download of \(fileName) rejected an unusable URL: \(urlString)")
            throw DDIDownloadError.invalidURL(urlString)
        }

        LogManager.shared.addInfoLog("DDI download started: \(fileName) from \(urlString)")

        let (temporaryURL, response) = try await session.download(from: url)
        guard let httpResponse = response as? HTTPURLResponse else {
            LogManager.shared.addErrorLog("DDI download of \(fileName) got a non-HTTP response")
            throw DDIDownloadError.invalidResponse
        }
        guard (200..<300).contains(httpResponse.statusCode) else {
            LogManager.shared.addErrorLog("DDI download of \(fileName) got HTTP \(httpResponse.statusCode)")
            throw DDIDownloadError.badStatus(httpResponse.statusCode)
        }

        try fileManager.createDirectory(
            at: destinationURL.deletingLastPathComponent(),
            withIntermediateDirectories: true
        )

        let bytes = (try fileManager.attributesOfItem(atPath: temporaryURL.path)[.size] as? NSNumber)?.int64Value ?? 0
        guard bytes > 0 else { throw DDIDownloadError.invalidResponse }
        if fileManager.fileExists(atPath: destinationURL.path) {
            _ = try fileManager.replaceItemAt(destinationURL, withItemAt: temporaryURL)
        } else {
            try fileManager.moveItem(at: temporaryURL, to: destinationURL)
        }

        let attributes = try? fileManager.attributesOfItem(atPath: destinationURL.path)
        let size = (attributes?[.size] as? Int).map(String.init) ?? "unknown"
        LogManager.shared.addInfoLog("DDI download finished: \(fileName) (\(size) bytes)")
    }

    func redownload(progressHandler: ((Double, String) -> Void)? = nil) async throws {
        try beginTransfer()
        defer { finishTransfer() }
        let items = Self.downloadItems
        let staging = Self.directoryURL.deletingLastPathComponent().appendingPathComponent("DDI-download-" + UUID().uuidString, isDirectory: true)
        defer { try? fileManager.removeItem(at: staging) }
        try fileManager.createDirectory(at: staging, withIntermediateDirectories: true)
        // Keep the existing cache intact if the network fails halfway through.
        for (index, item) in items.enumerated() {
            progressHandler?(Double(index) / Double(items.count), "Downloading \(item.name)…")
            let destination = staging.appendingPathComponent(URL(fileURLWithPath: item.relativePath).lastPathComponent)
            try await downloadFile(from: item.urlString, to: destination)
        }
        if fileManager.fileExists(atPath: Self.directoryURL.path) {
            _ = try fileManager.replaceItemAt(Self.directoryURL, withItemAt: staging)
        } else {
            try fileManager.moveItem(at: staging, to: Self.directoryURL)
        }

        LogManager.shared.addInfoLog("DDI redownload complete")
        progressHandler?(1.0, String(localized: "DDI download complete."))
    }

    private static var downloadItems: [DDIDownloadItem] {
        let folder = usesCryptexDDI ? "DDI_Cryptex" : "DDI"
        let remoteFolder = usesCryptexDDI ? "Xcode_iOS_DDI_Cryptex" : "Xcode_iOS_DDI_Personalized"
        let base = "https://github.com/doronz88/DeveloperDiskImage/raw/refs/heads/main/PersonalizedImages/\(remoteFolder)"
        var files = ["BuildManifest.plist", "Image.dmg", "Image.dmg.trustcache"]
        if usesCryptexDDI { files += ["Image.dmg.cryptex_info", "Image.dmg.root_hash"] }
        return files.map { file in
            DDIDownloadItem(name: file, relativePath: "\(folder)/\(file)", urlString: "\(base)/\(file)")
        }
    }
}

private struct DDIDownloadItem {
    let name: String
    let relativePath: String
    let urlString: String
}

enum DDIDownloadError: LocalizedError {
    case busy
    case invalidURL(String)
    case invalidResponse
    case badStatus(Int)

    var errorDescription: String? {
        switch self {
        case .busy:
            return "Another DDI download is already in progress."
        case .invalidURL(let string):
            return String(localized: "Invalid download URL: \(string)")
        case .invalidResponse:
            return String(localized: "The DDI server returned an invalid response.")
        case .badStatus(let statusCode):
            return String(localized: "The DDI server returned HTTP \(statusCode).")
        }
    }
}

func redownloadDDI(progressHandler: ((Double, String) -> Void)? = nil) async throws {
    try await DeveloperDiskImageService.shared.redownload(progressHandler: progressHandler)
}
