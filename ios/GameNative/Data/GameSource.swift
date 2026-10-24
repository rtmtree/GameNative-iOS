import Foundation
import SwiftUI

/// `GameSource`: where a game in the library comes from.
enum GameSource: String, Codable, CaseIterable {
    case steam, gog, epic, amazon, custom

    /// The prefix GameNative puts on a library app id (`STEAM_220`, `GOG_1207658924`).
    var prefix: String {
        switch self {
        case .steam: "STEAM"
        case .gog: "GOG"
        case .epic: "EPIC"
        case .amazon: "AMAZON"
        case .custom: "CUSTOM_GAME"
        }
    }

    var displayName: String {
        switch self {
        case .steam: "Steam"
        case .gog: "GOG"
        case .epic: "Epic"
        case .amazon: "Amazon"
        case .custom: String(localized: "tab_local")
        }
    }

    /// The folder under Documents each store installs into, as GameNative lays them out.
    var installRoot: String {
        switch self {
        case .steam: "steamapps/common"
        case .gog: "GOG/games/common"
        case .epic: "Epic/games"
        case .amazon: "Amazon/games"
        case .custom: "CustomGames"
        }
    }
}

/// One game in the library, from any store — GameNative's `LibraryItem` data plus what the
/// game page shows. Store-specific identifiers ride in `extra`.
struct LibraryGame: Codable, Equatable, Identifiable {
    let source: GameSource
    /// The store's own id: a Steam appid, a GOG product id, an Epic app name, an Amazon
    /// product id, or a custom game's folder name.
    let gameId: String
    var name: String
    var type: AppType = .game
    var capsuleURL: URL?
    var headerURL: URL?
    var heroURL: URL?
    var iconURL: URL?
    var logoURL: URL?
    var installBytes: Int64?
    var developer: String?
    var releaseDate: Date?
    var reviewPercentage: Int?
    var summary: String?
    var genres: [String] = []
    var screenshots: [URL] = []
    var extra: [String: String] = [:]

    /// `STEAM_220`, as GameNative keys favorites and installs.
    var id: String { "\(source.prefix)_\(gameId)" }

    /// A Steam app PICS has no name for shows as "App 503590"; those sort last.
    var isNamed: Bool { !(source == .steam && name == "App \(gameId)") }

    var steamAppID: Int? { source == .steam ? Int(gameId) : nil }
}

/// `LibraryItem`: what one card in the library draws.
struct LibraryItem: Identifiable, Equatable {
    var index: Int
    var game: LibraryGame
    var isInstalled: Bool
    var isFavorite: Bool

    var id: String { game.id }
    var name: String { game.name }
}

/// The source mark GameNative draws in a card's corner.
struct GameSourceIcon: View {
    let source: GameSource
    var size: CGFloat = 12

    var body: some View {
        Group {
            switch source {
            case .steam: SteamIcon(size: size)
            case .gog: asset("gogLogo")
            case .epic: asset("epicLogo")
            case .amazon: asset("amazonLogo")
            case .custom: Image(systemName: "folder.fill").font(.system(size: size * 0.9))
            }
        }
        .foregroundStyle(Scheme.onSurface)
        .opacity(0.7)
        .frame(width: 20, height: 20)
    }

    private func asset(_ name: String) -> some View {
        Image(name)
            .renderingMode(.template)
            .resizable()
            .aspectRatio(contentMode: .fit)
            .frame(width: size, height: size)
    }
}
