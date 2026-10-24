import Foundation

/// An installed Steam game, as the Play button hands it on.
struct InstalledGame {
    let appID: Int
    let name: String
    /// The game's folder, laid out as Steam lays it out under
    /// `steamapps/common`.
    let folder: URL
    /// What Steam's appinfo says to start, in its own order, with paths
    /// relative to `folder`. Empty when appinfo names nothing.
    let launchExecutables: [String]
    let steamID: UInt64?
    let accountName: String?
}

/// Starts an installed game.
///
/// This app is the library: it signs in to Steam, lists what the account owns,
/// downloads it and keeps it up to date. Running a game is not part of it.
/// A build that can run games registers a launcher here at startup; without
/// one, Play explains that this build cannot start games.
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
