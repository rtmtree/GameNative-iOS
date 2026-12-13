import Foundation

/// A game's container, laid out as GameNative's on Android: `<root>/.wine/drive_c` is the
/// game's C:\ for everything that is not the game itself -- the profile under `users/xuser`,
/// `ProgramData`, and Steam's `userdata` -- so GameNative's cloud-save paths (`PathType`) and
/// Goldberg-style achievement files mean the same folders here as there.
///
/// The engine writes into this tree itself when `HG32_DRIVE_C` names `driveC`
/// (hangover-RTM gamenative32.md §2.1). The game's own folder stays where the store installed
/// it and is the guest's `C:\game`.
///
/// Containers live in Application Support, not Documents: the Files app shows Documents, and
/// a container holds the game's ownership ticket.
nonisolated struct GameContainer {
    /// The Windows user, as Android GameNative's ImageFs.USER.
    static let user = "xuser"

    /// GameNative's library id: `STEAM_220`, `GOG_1207658924`, `CUSTOM_GAME_3`, ...
    let id: String
    let root: URL

    init(id: String) {
        self.id = id
        let support = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
        root = support.appendingPathComponent("containers", isDirectory: true)
            .appendingPathComponent(Self.folderName(id), isDirectory: true)
    }

    var wine: URL { root.appendingPathComponent(".wine", isDirectory: true) }
    var driveC: URL { wine.appendingPathComponent("drive_c", isDirectory: true) }
    var profile: URL { driveC.appendingPathComponent("users/\(Self.user)", isDirectory: true) }
    var documents: URL { profile.appendingPathComponent("Documents", isDirectory: true) }
    /// The engine's in-process Wine server prefix (its registry and shared mappings): beside
    /// drive_c, as a Wine prefix keeps its own files, so nothing that syncs drive_c sees it.
    var serverPrefix: URL { wine.appendingPathComponent("hgserver", isDirectory: true) }
    /// Valve's ownership ticket for an app, outside drive_c and outside the game.
    func ticket(appID: UInt32) -> URL {
        root.appendingPathComponent("steam/ownership-\(appID).ticket")
    }
    /// `C:\Program Files (x86)\Steam\userdata\<account>\<app>`: ISteamRemoteStorage's
    /// `remote/`, and the achievement and stat files (`achievements.json`, `stats/`).
    func steamUserData(accountID: UInt32, appID: UInt32) -> URL {
        driveC.appendingPathComponent("Program Files (x86)/Steam/userdata/\(accountID)/\(appID)", isDirectory: true)
    }

    func prepare() throws {
        let fm = FileManager.default
        for dir in [documents, serverPrefix, root.appendingPathComponent("steam", isDirectory: true)] {
            try fm.createDirectory(at: dir, withIntermediateDirectories: true)
        }
    }

    /// The folder a GameNative cloud-save root (`PathType`) names, as `PathType.toAbsPath`
    /// resolves it in an Android container; nil for a root this layout has no folder for.
    func folder(forCloudRoot root: String, gameFolder: URL, accountID: UInt32, appID: UInt32) -> URL? {
        switch root.trimmingCharacters(in: CharacterSet(charactersIn: "%")) {
        case "GameInstall": return gameFolder
        case "SteamUserData": return steamUserData(accountID: accountID, appID: appID).appendingPathComponent("remote", isDirectory: true)
        case "WinMyDocuments": return profile.appendingPathComponent("Documents", isDirectory: true)
        case "WinAppDataLocal": return profile.appendingPathComponent("AppData/Local", isDirectory: true)
        case "WinAppDataLocalLow": return profile.appendingPathComponent("AppData/LocalLow", isDirectory: true)
        case "WinAppDataRoaming": return profile.appendingPathComponent("AppData/Roaming", isDirectory: true)
        case "WinSavedGames": return profile.appendingPathComponent("Saved Games", isDirectory: true)
        case "WinProgramData": return driveC.appendingPathComponent("ProgramData", isDirectory: true)
        case "Root": return profile
        default: return nil
        }
    }

    /// A container folder name: the id, with anything a path cannot hold replaced.
    private static func folderName(_ id: String) -> String {
        let bad = CharacterSet(charactersIn: "/\\:*?\"<>|").union(.controlCharacters)
        let cleaned = String(id.unicodeScalars.map { bad.contains($0) ? "_" : Character($0) })
        return cleaned.isEmpty ? "game" : cleaned
    }
}
