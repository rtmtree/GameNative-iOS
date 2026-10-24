import Foundation

/// An installed game, as the Play button hands it on.
struct InstalledGame {
    /// GameNative's library id: `STEAM_220`, `GOG_1207658924`, `EPIC_<appName>`, …
    let id: String
    let source: GameSource
    let name: String
    /// The game's folder: `steamapps/common/<dir>`, `GOG/games/common/<dir>`, `Epic/games/<dir>`,
    /// `Amazon/games/<dir>` or `CustomGames/<dir>` under Documents.
    let folder: URL
    /// What the store says to start, relative to `folder`, best first. Empty when it says
    /// nothing.
    let launchExecutables: [String]
    /// Store-specific facts: an Epic namespace and catalog item, a GOG build id, …
    let metadata: [String: String]
    let steamID: UInt64?
    let accountName: String?
}

/// Starts an installed game.
///
/// This app is the library: it signs in to the stores, lists what the account owns, downloads
/// it and keeps it up to date. Running a game is not part of it. A build that can run games
/// registers a launcher here at startup; without one, Play explains that this build cannot
/// start games.
protocol GameLauncher: AnyObject {
    func launch(_ game: InstalledGame) async throws
}

enum GameLaunch {
    static var launcher: GameLauncher?
}

enum GameLaunchError: LocalizedError {
    case unavailable

    var errorDescription: String? {
        switch self {
        case .unavailable:
            return String(localized: "launch_unavailable")
        }
    }
}
