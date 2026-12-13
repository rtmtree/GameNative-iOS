import Foundation
import Observation

/// The Local tab: GameNative's `CustomGameScanner`. Every folder under
/// `Documents/CustomGames` is a game — put there from the Files app, or imported with Add Game.
/// A folder keeps its id in a `.gamenative` file; `coverv`/`coverh`/`cover` images in it are its
/// art, as on Android.
@Observable
@MainActor
final class CustomGamesStore: GameStore {
    static let shared = CustomGamesStore()

    let source = GameSource.custom
    private(set) var games: [LibraryGame] = []
    let isLoading = false
    let libraryError: String? = nil

    /// Always "signed in": there is nothing to sign in to.
    var isLoggedIn: Bool { true }

    static var root: URL { LibraryFolders.root(.custom) }

    private init() {
        try? FileManager.default.createDirectory(at: Self.root, withIntermediateDirectories: true)
        scan()
    }

    func refresh(force: Bool) async {
        scan()
    }

    func signOut() {}

    func scan() {
        let fm = FileManager.default
        let folders = (try? fm.contentsOfDirectory(at: Self.root, includingPropertiesForKeys: [.isDirectoryKey],
                                                   options: [.skipsHiddenFiles])) ?? []
        var used = Set<Int>()
        games = folders.filter { (try? $0.resourceValues(forKeys: [.isDirectoryKey]).isDirectory) == true }
            .sorted { $0.lastPathComponent.localizedCaseInsensitiveCompare($1.lastPathComponent) == .orderedAscending }
            .map { folder in
                let id = Self.gameID(for: folder, avoiding: used)
                used.insert(id)
                var game = LibraryGame(source: .custom, gameId: String(id), name: folder.lastPathComponent)
                game.capsuleURL = Self.cover(in: folder, names: ["coverv", "cover"])
                    ?? Self.cover(in: folder, names: ["steamgriddb_grid_capsule"])
                game.headerURL = Self.cover(in: folder, names: ["coverh", "cover"])
                    ?? Self.cover(in: folder, names: ["steamgriddb_grid_hero"])
                game.heroURL = Self.cover(in: folder, names: ["steamgriddb_hero", "coverh", "cover"])
                game.logoURL = Self.cover(in: folder, names: ["steamgriddb_logo"])
                game.extra["folder"] = folder.lastPathComponent
                return game
            }
    }

    /// Custom games are already on the device; there is nothing to download.
    func install(_ game: LibraryGame, into folder: URL,
                 progress: @escaping @MainActor (InstallProgress) -> Void) async throws -> InstallOutcome {
        InstallOutcome(launchExecutables: Self.executables(in: folder))
    }

    func installFolderName(for game: LibraryGame) -> String {
        game.extra["folder"] ?? game.name
    }

    func folder(for game: LibraryGame) -> URL {
        Self.root.appendingPathComponent(installFolderName(for: game), isDirectory: true)
    }

    /// Add Game: copies a picked folder in, as GameNative's "modern" import does. A build that
    /// runs 32-bit games only refuses a folder whose programs are all 64-bit.
    func importFolder(_ url: URL) throws {
        let access = url.startAccessingSecurityScopedResource()
        defer { if access { url.stopAccessingSecurityScopedResource() } }
        if AppFlags.steam32BitOnly,
           case .only64Bit(let program) = WindowsArch.verdict(folder: url, launch: [], others: Self.executables(in: url)) {
            throw ImportError.only64Bit(program)
        }
        var destination = Self.root.appendingPathComponent(url.lastPathComponent, isDirectory: true)
        var suffix = 2
        while FileManager.default.fileExists(atPath: destination.path) {
            destination = Self.root.appendingPathComponent("\(url.lastPathComponent) \(suffix)", isDirectory: true)
            suffix += 1
        }
        try FileManager.default.copyItem(at: url, to: destination)
        scan()
    }

    enum ImportError: LocalizedError {
        case only64Bit(String)
        var errorDescription: String? {
            switch self {
            case .only64Bit(let program):
                "\(program) is a 64-bit program. This app runs 32-bit Windows games only, so the folder was not added."
            }
        }
    }

    func delete(_ game: LibraryGame) {
        try? FileManager.default.removeItem(at: folder(for: game))
        scan()
    }

    // MARK: - Folder rules

    /// `getOrGenerateGameId`: the id in `.gamenative`, or a new one written there.
    private static func gameID(for folder: URL, avoiding used: Set<Int>) -> Int {
        let file = folder.appendingPathComponent(".gamenative")
        var metadata = (try? JSONSerialization.jsonObject(with: Data(contentsOf: file))) as? [String: Any] ?? [:]
        if let id = (metadata["appId"] as? NSNumber)?.intValue, id > 0, !used.contains(id) { return id }
        var id = Int.random(in: 1_000_000...Int(Int32.max))
        while used.contains(id) { id = Int.random(in: 1_000_000...Int(Int32.max)) }
        metadata["appId"] = id
        if let data = try? JSONSerialization.data(withJSONObject: metadata) { try? data.write(to: file) }
        return id
    }

    /// `findCoverByBaseNames`: top level only, png before jpg before webp.
    private static func cover(in folder: URL, names: [String]) -> URL? {
        let files = (try? FileManager.default.contentsOfDirectory(atPath: folder.path)) ?? []
        let extensions = ["png", "jpg", "jpeg", "webp"]
        for base in names {
            let match = files.filter { name in extensions.contains { name.caseInsensitiveCompare("\(base).\($0)") == .orderedSame } }
                .min { a, b in
                    (extensions.firstIndex(of: (a as NSString).pathExtension.lowercased()) ?? 9)
                        < (extensions.firstIndex(of: (b as NSString).pathExtension.lowercased()) ?? 9)
                }
            if let match { return folder.appendingPathComponent(match) }
        }
        return nil
    }

    /// `findAllValidExeFiles`: `.exe`s in the folder and one level down, uninstallers excluded.
    static func executables(in folder: URL) -> [String] {
        let fm = FileManager.default
        func exes(_ dir: URL, prefix: String) -> [String] {
            ((try? fm.contentsOfDirectory(atPath: dir.path)) ?? []).filter {
                $0.lowercased().hasSuffix(".exe") && !$0.lowercased().hasPrefix("unins")
            }.map { prefix + $0 }
        }
        var found = exes(folder, prefix: "")
        for child in (try? fm.contentsOfDirectory(atPath: folder.path)) ?? [] {
            var isDirectory: ObjCBool = false
            if fm.fileExists(atPath: folder.appendingPathComponent(child).path, isDirectory: &isDirectory), isDirectory.boolValue {
                found += exes(folder.appendingPathComponent(child), prefix: child + "/")
            }
        }
        return Array(NSOrderedSet(array: found)) as? [String] ?? found
    }
}
