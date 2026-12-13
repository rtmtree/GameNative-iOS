import Foundation
import Observation

/// Steam in the store list: `SteamSession` holds the account and the library, this turns its
/// apps into library games and installs them with the Swift Steam downloader.
@Observable
@MainActor
final class SteamStore: GameStore {
    static let shared = SteamStore()

    let source = GameSource.steam
    private let session = SteamSession.shared

    var isLoggedIn: Bool { session.isLoggedIn || !session.games.isEmpty }
    var isLoading: Bool { session.isLoading }
    var libraryError: String? { session.libraryError }

    var games: [LibraryGame] {
        session.games.map(Self.libraryGame)
    }

    func refresh(force: Bool) async {
        await session.refreshLibrary(force: force)
    }

    func signOut() {
        session.signOut()
    }

    func installFolderName(for game: LibraryGame) -> String {
        LibraryFolders.sanitize(game.extra["installDir"] ?? game.name, fallback: "App \(game.gameId)")
    }

    func install(_ game: LibraryGame, into folder: URL,
                 progress: @escaping @MainActor (InstallProgress) -> Void) async throws -> InstallOutcome {
        guard let token = session.refreshToken, let steamID = session.steamID,
              let appID = UInt32(game.gameId) else {
            throw SteamCMClient.CMError.notConnected
        }
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let client = SteamCMClient()
        defer { client.disconnect() }
        try await SteamSession.logOn(client, steamID: steamID, token: token)
        let downloader = SteamDownloader(client: client)
        let launchOrder = try await downloader.download(appID: appID, into: folder,
                                                        thirtyTwoBitOnly: AppFlags.steam32BitOnly) { step in
            Task { @MainActor in
                progress(InstallProgress(stage: step.stage, bytesDone: step.bytesDone, bytesTotal: step.bytesTotal,
                                         bytesPerSecond: step.bytesPerSecond, secondsRemaining: step.secondsRemaining))
            }
        }
        return InstallOutcome(launchExecutables: launchOrder)
    }

    static func libraryGame(_ steam: SteamGame) -> LibraryGame {
        var game = LibraryGame(source: .steam, gameId: String(steam.appID), name: steam.name)
        game.type = steam.type
        game.capsuleURL = steam.capsuleURL
        game.headerURL = steam.headerURL
        game.heroURL = steam.heroURL
        game.iconURL = steam.iconURL
        game.logoURL = steam.logoURL
        game.installBytes = steam.installBytes
        game.developer = steam.details?.developer
        if let seconds = steam.details?.releaseDate, seconds > 0 {
            game.releaseDate = Date(timeIntervalSince1970: TimeInterval(seconds))
        }
        game.reviewPercentage = steam.details?.reviewPercentage
        if let installDir = steam.details?.installDir { game.extra["installDir"] = installDir }
        if steam.is64BitOnly || WindowsArch.isKnown64Bit(game.id) { game.extra["64bitOnly"] = "1" }
        return game
    }
}
