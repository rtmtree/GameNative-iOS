import Foundation
import SwiftUI

/// One app the Steam account owns, as the library caches it.
struct SteamGame: Codable, Equatable, Identifiable {
    let appID: Int
    var name: String
    var details: SteamCMClient.AppDetails?
    /// What Steam says this app installs to, summed over the depots a download
    /// would fetch.
    var installBytes: Int64?
    /// The catalogue says the Windows build is 64-bit only.
    var is64BitOnly: Bool = false

    var id: Int { appID }

    var type: AppType {
        switch details?.type {
        case "application": .application
        case "tool": .tool
        case "demo": .demo
        default: .game
        }
    }

    /// An app PICS has no name for shows as "App 503590" — usually a tool, a
    /// server or a delisted title. Sorted last rather than hidden.
    var isNamed: Bool { name != "App \(appID)" }

    // MARK: Art — the same URLs GameNative's SteamApp builds.

    private var storeAssets: String { "https://shared.steamstatic.com/store_item_assets/steam/apps/\(appID)/" }

    var capsuleURL: URL? {
        if let path = details?.capsulePath { return URL(string: storeAssets + path) }
        return URL(string: "https://cdn.cloudflare.steamstatic.com/steam/apps/\(appID)/library_600x900.jpg")
    }

    var headerURL: URL? {
        if let path = details?.headerPath {
            return URL(string: "https://cdn.akamai.steamstatic.com/steam/apps/\(appID)/\(path)")
        }
        return URL(string: storeAssets + "header.jpg")
    }

    var heroURL: URL? {
        if let path = details?.heroPath { return URL(string: storeAssets + path) }
        return URL(string: "https://cdn.cloudflare.steamstatic.com/steam/apps/\(appID)/library_hero.jpg")
    }

    var logoURL: URL? {
        details?.logoPath.flatMap { URL(string: storeAssets + $0) }
    }

    var iconURL: URL? {
        details?.clientIcon.flatMap {
            URL(string: "https://steamcdn-a.akamaihd.net/steamcommunity/public/images/apps/\(appID)/\($0).ico")
        }
    }
}

enum AppType: String, Codable, CaseIterable {
    case game, application, tool, demo
}

/// `PaneType`, without `UNDECIDED`: the first launch picks by orientation.
enum PaneType: String, CaseIterable, Codable {
    case list, gridHero, gridCapsule, carousel
}

/// `LibraryTab`, without Recommended (GameNative's own recommendation service), and with
/// GameNative32's Compatibility: the published list of how games run on its engine.
enum LibraryTab: String, CaseIterable, Codable {
    case all, favorites, steam, gog, epic, amazon, local, compatibility

    var label: LocalizedStringKey {
        switch self {
        case .all: "tab_all"
        case .favorites: "tab_favorites"
        case .steam: "tab_steam"
        case .gog: "tab_gog"
        case .epic: "tab_epic"
        case .amazon: "tab_amazon"
        case .local: "tab_local"
        case .compatibility: "tab_compatibility"
        }
    }

    /// Tabs that draw an icon instead of a label.
    var icon: String? {
        self == .favorites ? "star.fill" : nil
    }

    /// The one store a tab shows, or nil for All and Favorites.
    var source: GameSource? {
        switch self {
        case .steam: .steam
        case .gog: .gog
        case .epic: .epic
        case .amazon: .amazon
        case .local: .custom
        default: nil
        }
    }
}

/// `AppFilter`, the entries the Options panel offers for a Steam library.
enum AppFilter: String, CaseIterable, Codable {
    case installed, game, application, tool, demo

    var label: LocalizedStringKey {
        switch self {
        case .installed: "app_filter_installed"
        case .game: "app_filter_game"
        case .application: "app_filter_application"
        case .tool: "app_filter_tool"
        case .demo: "app_filter_demo"
        }
    }

    var icon: String {
        switch self {
        case .installed: "iphone.and.arrow.forward"
        case .game: "gamecontroller.fill"
        case .application: "desktopcomputer"
        case .tool: "wrench.fill"
        case .demo: "timer"
        }
    }

    static let types: [AppFilter] = [.game, .application, .tool, .demo]
    static let statuses: [AppFilter] = [.installed]
}

/// `SortOption`, the orderings that need nothing but the library itself.
enum SortOption: String, CaseIterable, Codable {
    case installedFirst, nameAsc, nameDesc, recentlyPlayed, sizeSmallest, sizeLargest

    var label: LocalizedStringKey {
        switch self {
        case .installedFirst: "sort_installed_first"
        case .nameAsc: "sort_name_asc"
        case .nameDesc: "sort_name_desc"
        case .recentlyPlayed: "sort_recently_played"
        case .sizeSmallest: "sort_size_smallest"
        case .sizeLargest: "sort_size_largest"
        }
    }

    var icon: String {
        switch self {
        case .installedFirst: "arrow.down.circle"
        case .nameAsc: "textformat.abc"
        case .nameDesc: "textformat.abc"
        case .recentlyPlayed: "clock.arrow.circlepath"
        case .sizeSmallest: "arrow.down.right.and.arrow.up.left"
        case .sizeLargest: "arrow.up.left.and.arrow.down.right"
        }
    }
}
