import Foundation
import Observation

/// `DownloadItemStatus`.
enum DownloadStatus: String, Codable {
    case downloading, paused, resumable, completed, cancelled, failed
}

/// `DownloadItemState`: one row of the Downloads screen.
struct DownloadItem: Identifiable, Equatable {
    let appID: Int
    var name: String
    var status: DownloadStatus
    var progress: SteamDownloader.Progress?
    var message: String?
    var startedAt = Date()

    var id: Int { appID }
    var canPause: Bool { status == .downloading }
    var canResume: Bool { status == .paused || status == .resumable || status == .failed }
    var canCancel: Bool { status == .downloading || status == .paused || status == .resumable || status == .failed }
    var isFinished: Bool { status == .completed || status == .cancelled }
}

/// A finished install, remembered across launches.
struct InstallRecord: Codable, Equatable {
    let appID: Int
    var folderName: String
    var launchExecutables: [String]
    var sizeBytes: Int64
    var installedAt: Date
}

/// Downloads Steam games into `Documents/steamapps/common/<installdir>`, the
/// same layout Steam uses on a PC, so the folder is recognisable in Files.
///
/// Pausing keeps what has arrived: every finished file is at its final name
/// and the downloader skips it, so resuming is running the download again.
@Observable
final class DownloadManager {
    static let shared = DownloadManager()

    private(set) var items: [Int: DownloadItem] = [:]
    private(set) var installs: [Int: InstallRecord] = [:]
    /// Folders of downloads that stopped partway, so a pause survives a
    /// relaunch.
    private var partialFolders: [Int: String] = [:]

    private var tasks: [Int: Task<Void, Never>] = [:]
    private var pausing: Set<Int> = []

    private init() {
        installs = Self.load([Int: InstallRecord].self, from: "installs.json") ?? [:]
        partialFolders = Self.load([Int: String].self, from: "partial_downloads.json") ?? [:]
        for (appID, _) in partialFolders where installs[appID] == nil {
            let name = SteamSession.shared.game(appID)?.name ?? "App \(appID)"
            items[appID] = DownloadItem(appID: appID, name: name, status: .resumable)
        }
        pruneMissingInstalls()
    }

    // MARK: - Queries

    static var commonFolder: URL {
        FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("steamapps/common", isDirectory: true)
    }

    func isInstalled(_ appID: Int) -> Bool { installs[appID] != nil }

    func folder(for appID: Int) -> URL? {
        installs[appID].map { Self.commonFolder.appendingPathComponent($0.folderName, isDirectory: true) }
    }

    func item(_ appID: Int) -> DownloadItem? { items[appID] }

    var orderedItems: [DownloadItem] {
        items.values.sorted { $0.startedAt > $1.startedAt }
    }

    func installedGame(_ appID: Int) -> InstalledGame? {
        guard let record = installs[appID], let folder = folder(for: appID) else { return nil }
        let session = SteamSession.shared
        return InstalledGame(appID: appID,
                             name: session.game(appID)?.name ?? folder.lastPathComponent,
                             folder: folder,
                             launchExecutables: record.launchExecutables,
                             steamID: session.steamID,
                             accountName: session.account?.accountName)
    }

    // MARK: - Actions

    func download(_ game: SteamGame) {
        guard tasks[game.appID] == nil, !isInstalled(game.appID) else { return }
        let session = SteamSession.shared
        guard let token = session.refreshToken, let steamID = session.steamID else { return }

        let appID = game.appID
        let folderName = partialFolders[appID] ?? Self.folderName(for: game)
        partialFolders[appID] = folderName
        savePartials()

        var item = items[appID] ?? DownloadItem(appID: appID, name: game.name, status: .downloading)
        item.status = .downloading
        item.message = nil
        item.progress = SteamDownloader.Progress(stage: String(localized: "download_connecting"))
        items[appID] = item

        let destination = Self.commonFolder.appendingPathComponent(folderName, isDirectory: true)
        tasks[appID] = Task { [weak self] in
            do {
                try FileManager.default.createDirectory(at: destination, withIntermediateDirectories: true)
                let client = SteamCMClient()
                defer { client.disconnect() }
                try await SteamSession.logOn(client, steamID: steamID, token: token)
                let downloader = SteamDownloader(client: client)
                let launchOrder = try await downloader.download(appID: UInt32(appID), into: destination) { progress in
                    Task { @MainActor in self?.items[appID]?.progress = progress }
                }
                self?.finish(appID: appID, folderName: folderName, launchOrder: launchOrder, destination: destination)
            } catch {
                self?.stopped(appID: appID, destination: destination, error: error)
            }
        }
    }

    func pause(_ appID: Int) {
        pausing.insert(appID)
        tasks[appID]?.cancel()
    }

    func resume(_ appID: Int) {
        guard let game = SteamSession.shared.game(appID) else { return }
        download(game)
    }

    /// Stops a download and deletes what it fetched.
    func cancel(_ appID: Int) {
        pausing.remove(appID)
        if let task = tasks[appID] {
            task.cancel()
        } else {
            deletePartial(appID)
            items[appID]?.status = .cancelled
            items[appID]?.progress = nil
        }
    }

    func pauseAll() { items.values.filter(\.canPause).forEach { pause($0.appID) } }
    func resumeAll() { items.values.filter(\.canResume).forEach { resume($0.appID) } }
    func cancelAll() { items.values.filter(\.canCancel).forEach { cancel($0.appID) } }

    func clearFinished() {
        items = items.filter { !$0.value.isFinished }
    }

    func uninstall(_ appID: Int) {
        if let folder = folder(for: appID) { try? FileManager.default.removeItem(at: folder) }
        installs[appID] = nil
        items[appID] = nil
        saveInstalls()
    }

    // MARK: - Completion

    private func finish(appID: Int, folderName: String, launchOrder: [String], destination: URL) {
        tasks[appID] = nil
        let size = Self.folderSize(destination)
        installs[appID] = InstallRecord(appID: appID, folderName: folderName, launchExecutables: launchOrder,
                                        sizeBytes: size, installedAt: Date())
        partialFolders[appID] = nil
        saveInstalls()
        savePartials()
        items[appID]?.status = .completed
        items[appID]?.progress = SteamDownloader.Progress(stage: String(localized: "download_complete"),
                                                         bytesDone: size, bytesTotal: size)
    }

    private func stopped(appID: Int, destination: URL, error: Error) {
        tasks[appID] = nil
        let cancelled = error is CancellationError || (error as? URLError)?.code == .cancelled
        if cancelled, pausing.remove(appID) != nil {
            items[appID]?.status = .paused
        } else if cancelled {
            deletePartial(appID)
            items[appID]?.status = .cancelled
            items[appID]?.progress = nil
        } else {
            SteamLog.log("download of \(appID) failed: \(error.localizedDescription)")
            items[appID]?.status = .failed
            items[appID]?.message = error.localizedDescription
        }
    }

    private func deletePartial(_ appID: Int) {
        if let name = partialFolders[appID] {
            try? FileManager.default.removeItem(at: Self.commonFolder.appendingPathComponent(name))
        }
        partialFolders[appID] = nil
        savePartials()
    }

    /// An install whose folder was deleted from Files is not installed.
    private func pruneMissingInstalls() {
        let missing = installs.keys.filter { appID in
            guard let folder = folder(for: appID) else { return true }
            return !FileManager.default.fileExists(atPath: folder.path)
        }
        guard !missing.isEmpty else { return }
        missing.forEach { installs[$0] = nil }
        saveInstalls()
    }

    // MARK: - Helpers

    private static func folderName(for game: SteamGame) -> String {
        let base = game.details?.installDir ?? game.name
        let cleaned = base.components(separatedBy: CharacterSet(charactersIn: "/\\:?%*|\"<>"))
            .joined(separator: " ")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        return cleaned.isEmpty ? "App \(game.appID)" : cleaned
    }

    nonisolated static func folderSize(_ url: URL) -> Int64 {
        guard let walker = FileManager.default.enumerator(at: url, includingPropertiesForKeys: [.totalFileAllocatedSizeKey]) else { return 0 }
        var total: Int64 = 0
        for case let file as URL in walker {
            total += Int64((try? file.resourceValues(forKeys: [.totalFileAllocatedSizeKey]).totalFileAllocatedSize) ?? 0)
        }
        return total
    }

    /// Free space on the device, as the Storage section shows it.
    static var availableBytes: Int64? {
        let home = URL(fileURLWithPath: NSHomeDirectory())
        let values = try? home.resourceValues(forKeys: [.volumeAvailableCapacityForImportantUsageKey])
        return values?.volumeAvailableCapacityForImportantUsage
    }

    private func saveInstalls() { Self.save(installs, to: "installs.json") }
    private func savePartials() { Self.save(partialFolders, to: "partial_downloads.json") }

    private static func storeURL(_ name: String) -> URL? {
        try? FileManager.default.url(for: .applicationSupportDirectory, in: .userDomainMask,
                                     appropriateFor: nil, create: true)
            .appendingPathComponent(name)
    }

    private static func save<T: Encodable>(_ value: T, to name: String) {
        guard let url = storeURL(name), let data = try? JSONEncoder().encode(value) else { return }
        try? data.write(to: url, options: .atomic)
    }

    private static func load<T: Decodable>(_ type: T.Type, from name: String) -> T? {
        guard let url = storeURL(name), let data = try? Data(contentsOf: url) else { return nil }
        return try? JSONDecoder().decode(type, from: data)
    }
}
