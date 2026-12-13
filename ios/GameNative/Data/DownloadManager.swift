import Foundation
import Observation

/// `DownloadItemStatus`.
enum DownloadStatus: String, Codable {
    case downloading, paused, resumable, completed, cancelled, failed
}

/// `DownloadItemState`: one row of the Downloads screen.
struct DownloadItem: Identifiable, Equatable {
    let id: String
    let source: GameSource
    var name: String
    var status: DownloadStatus
    var progress: InstallProgress?
    var message: String?
    var startedAt = Date()

    var canPause: Bool { status == .downloading }
    var canResume: Bool { status == .paused || status == .resumable || status == .failed }
    var canCancel: Bool { status == .downloading || status == .paused || status == .resumable || status == .failed }
    var isFinished: Bool { status == .completed || status == .cancelled }
}

/// A finished install, remembered across launches.
struct InstallRecord: Codable, Equatable {
    let id: String
    let source: GameSource
    var folderName: String
    var launchExecutables: [String]
    var sizeBytes: Int64
    var installedAt: Date
    var metadata: [String: String] = [:]
}

/// Runs installs for every store and remembers what is installed where. Each store lays out
/// its own folder under Documents (`steamapps/common`, `GOG/games/common`, `Epic/games`,
/// `Amazon/games`) as GameNative does on Android, so installs are visible in Files.
///
/// Pausing keeps what has arrived: every engine skips the files already complete, so resuming
/// is running the install again.
@Observable
final class DownloadManager {
    static let shared = DownloadManager()

    private(set) var items: [String: DownloadItem] = [:]
    private(set) var installs: [String: InstallRecord] = [:]
    /// Folders of installs that stopped partway, so a pause survives a relaunch.
    private var partialFolders: [String: String] = [:]

    private var tasks: [String: Task<Void, Never>] = [:]
    private var pausing: Set<String> = []

    private init() {
        installs = Self.load([String: InstallRecord].self, from: "installs_v2.json") ?? [:]
        partialFolders = Self.load([String: String].self, from: "partial_downloads_v2.json") ?? [:]
        migrateFirstBuild()
        for (id, _) in partialFolders where installs[id] == nil {
            let source = GameSource.allCases.first { id.hasPrefix($0.prefix + "_") } ?? .steam
            items[id] = DownloadItem(id: id, source: source, name: Stores.game(id)?.name ?? id, status: .resumable)
        }
        pruneMissingInstalls()
    }

    // MARK: - Queries

    func isInstalled(_ id: String) -> Bool {
        installs[id] != nil || id.hasPrefix(GameSource.custom.prefix + "_")
    }

    func folder(for game: LibraryGame) -> URL {
        if game.source == .custom { return Stores.custom.folder(for: game) }
        let name = installs[game.id]?.folderName ?? partialFolders[game.id]
            ?? Stores.store(game.source).installFolderName(for: game)
        return LibraryFolders.root(game.source).appendingPathComponent(name, isDirectory: true)
    }

    func installedFolder(for game: LibraryGame) -> URL? {
        isInstalled(game.id) ? folder(for: game) : nil
    }

    func item(_ id: String) -> DownloadItem? { items[id] }

    var orderedItems: [DownloadItem] {
        items.values.sorted { $0.startedAt > $1.startedAt }
    }

    func installedGame(_ game: LibraryGame) -> InstalledGame? {
        guard isInstalled(game.id) else { return nil }
        let folder = folder(for: game)
        let executables = installs[game.id]?.launchExecutables ?? CustomGamesStore.executables(in: folder)
        return InstalledGame(id: game.id, source: game.source, name: game.name, folder: folder,
                             launchExecutables: executables, metadata: game.extra.merging(installs[game.id]?.metadata ?? [:]) { $1 },
                             steamID: SteamSession.shared.steamID, accountName: SteamSession.shared.account?.accountName)
    }

    // MARK: - Actions

    func download(_ game: LibraryGame) {
        guard tasks[game.id] == nil, !isInstalled(game.id) else { return }
        let store = Stores.store(game.source)
        guard store.isLoggedIn else { return }

        let id = game.id
        let folderName = partialFolders[id] ?? store.installFolderName(for: game)
        partialFolders[id] = folderName
        savePartials()

        var item = items[id] ?? DownloadItem(id: id, source: game.source, name: game.name, status: .downloading)
        item.status = .downloading
        item.message = nil
        item.progress = InstallProgress(stage: String(localized: "download_connecting"))
        items[id] = item

        let destination = LibraryFolders.root(game.source).appendingPathComponent(folderName, isDirectory: true)
        var speed = DownloadSpeedometer()
        tasks[id] = Task { [weak self] in
            do {
                let outcome = try await store.install(game, into: destination) { progress in
                    var progress = progress
                    if progress.bytesTotal > 0, progress.bytesPerSecond == nil {
                        speed.record(progress.bytesDone)
                        progress.bytesPerSecond = speed.bytesPerSecond
                        progress.secondsRemaining = speed.secondsRemaining(toGo: progress.bytesTotal - progress.bytesDone)
                    }
                    self?.items[id]?.progress = progress
                }
                await self?.finish(game: game, folderName: folderName, outcome: outcome, destination: destination)
            } catch {
                self?.stopped(id: id, error: error)
            }
        }
    }

    func pause(_ id: String) {
        pausing.insert(id)
        tasks[id]?.cancel()
    }

    func resume(_ id: String) {
        guard let game = Stores.game(id) else { return }
        download(game)
    }

    /// Stops an install and deletes what it fetched.
    func cancel(_ id: String) {
        pausing.remove(id)
        if let task = tasks[id] {
            task.cancel()
        } else {
            deletePartial(id)
            items[id]?.status = .cancelled
            items[id]?.progress = nil
        }
    }

    func pauseAll() { items.values.filter(\.canPause).forEach { pause($0.id) } }
    func resumeAll() { items.values.filter(\.canResume).forEach { resume($0.id) } }
    func cancelAll() { items.values.filter(\.canCancel).forEach { cancel($0.id) } }

    func clearFinished() {
        items = items.filter { !$0.value.isFinished }
    }

    func uninstall(_ game: LibraryGame) {
        if game.source == .custom {
            Stores.custom.delete(game)
            return
        }
        try? FileManager.default.removeItem(at: folder(for: game))
        installs[game.id] = nil
        items[game.id] = nil
        saveInstalls()
    }

    /// Fetches what changed since the install, as GameNative's Verify Files / Update do: every
    /// engine re-checks each file against the store's current manifest and fetches the rest.
    func verify(_ game: LibraryGame) {
        guard let record = installs[game.id], tasks[game.id] == nil else { return }
        partialFolders[game.id] = record.folderName
        installs[game.id] = nil
        saveInstalls()
        download(game)
    }

    // MARK: - Completion

    private func finish(game: LibraryGame, folderName: String, outcome: InstallOutcome, destination: URL) async {
        let id = game.id
        tasks[id] = nil
        // 32-bit games only: what landed is read again, for the stores that cannot say before the
        // download (and a Steam game whose programs could not be read before it). A 64-bit game
        // is removed, not installed.
        if AppFlags.steam32BitOnly {
            let verdict = WindowsArch.verdict(folder: destination, launch: outcome.launchExecutables,
                                              others: CustomGamesStore.executables(in: destination))
            if case .only64Bit(let program) = verdict {
                WindowsArch.markKnown64Bit(id)
                try? FileManager.default.removeItem(at: destination)
                partialFolders[id] = nil
                savePartials()
                items[id]?.status = .failed
                items[id]?.message = WindowsArch.refusal(program)
                items[id]?.progress = nil
                return
            }
        }
        let size = await Task.detached { Self.folderSize(destination) }.value
        installs[id] = InstallRecord(id: id, source: game.source, folderName: folderName,
                                     launchExecutables: outcome.launchExecutables, sizeBytes: size,
                                     installedAt: Date(), metadata: outcome.metadata)
        partialFolders[id] = nil
        saveInstalls()
        savePartials()
        items[id]?.status = .completed
        items[id]?.progress = InstallProgress(stage: String(localized: "download_complete"), bytesDone: size, bytesTotal: size)
    }

    private func stopped(id: String, error: Error) {
        tasks[id] = nil
        let cancelled = error is CancellationError || (error as? URLError)?.code == .cancelled
        if cancelled, pausing.remove(id) != nil {
            items[id]?.status = .paused
        } else if cancelled {
            deletePartial(id)
            items[id]?.status = .cancelled
            items[id]?.progress = nil
        } else {
            // A game refused as 64-bit leaves nothing behind, and the library stops offering it.
            if case .only64Bit = error as? SteamDownloader.DownloadError {
                WindowsArch.markKnown64Bit(id)
                deletePartial(id)
            }
            items[id]?.status = .failed
            items[id]?.message = error.localizedDescription
        }
    }

    private func deletePartial(_ id: String) {
        if let name = partialFolders[id] {
            let source = GameSource.allCases.first { id.hasPrefix($0.prefix + "_") } ?? .steam
            try? FileManager.default.removeItem(at: LibraryFolders.root(source).appendingPathComponent(name))
        }
        partialFolders[id] = nil
        savePartials()
    }

    /// An install whose folder was deleted from Files is not installed.
    private func pruneMissingInstalls() {
        let missing = installs.values.filter {
            !FileManager.default.fileExists(atPath: LibraryFolders.root($0.source).appendingPathComponent($0.folderName).path)
        }
        guard !missing.isEmpty else { return }
        missing.forEach { installs[$0.id] = nil }
        saveInstalls()
    }

    /// The first build stored Steam installs keyed by appid.
    private func migrateFirstBuild() {
        struct OldRecord: Codable {
            let appID: Int
            var folderName: String
            var launchExecutables: [String]
            var sizeBytes: Int64
            var installedAt: Date
        }
        guard installs.isEmpty, let old = Self.load([Int: OldRecord].self, from: "installs.json") else { return }
        for record in old.values {
            installs["STEAM_\(record.appID)"] = InstallRecord(id: "STEAM_\(record.appID)", source: .steam,
                                                              folderName: record.folderName,
                                                              launchExecutables: record.launchExecutables,
                                                              sizeBytes: record.sizeBytes, installedAt: record.installedAt)
        }
        saveInstalls()
    }

    // MARK: - Helpers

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
        let values = try? URL(fileURLWithPath: NSHomeDirectory())
            .resourceValues(forKeys: [.volumeAvailableCapacityForImportantUsageKey])
        return values?.volumeAvailableCapacityForImportantUsage
    }

    private func saveInstalls() { Self.save(installs, to: "installs_v2.json") }
    private func savePartials() { Self.save(partialFolders, to: "partial_downloads_v2.json") }

    private static func storeURL(_ name: String) -> URL? {
        try? FileManager.default.url(for: .applicationSupportDirectory, in: .userDomainMask, appropriateFor: nil, create: true)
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
