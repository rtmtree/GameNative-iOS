import Foundation
import SwiftUI
import Observation

/// `PrefManager`: the library's remembered choices.
@Observable
final class Prefs {
    static let shared = Prefs()

    private let defaults = UserDefaults.standard

    /// Nil until the first launch picks one from the orientation, as
    /// GameNative's `UNDECIDED` does.
    var libraryLayout: PaneType? {
        didSet { defaults.set(libraryLayout?.rawValue, forKey: "library_layout") }
    }

    var libraryFilter: Set<AppFilter> {
        didSet { defaults.set(libraryFilter.map(\.rawValue), forKey: "library_filter") }
    }

    var sortOption: SortOption {
        didSet { defaults.set(sortOption.rawValue, forKey: "library_sort_key") }
    }

    var currentTab: LibraryTab {
        didSet { defaults.set(currentTab.rawValue, forKey: "library_tab") }
    }

    var downloadOnWifiOnly: Bool {
        didSet { defaults.set(downloadOnWifiOnly, forKey: "download_on_wifi_only") }
    }

    /// Set by "Skip login" on the sign-in screen.
    var skippedLogin: Bool {
        didSet { defaults.set(skippedLogin, forKey: "skipped_login") }
    }

    /// Library ids (`STEAM_220`), as GameNative's `FavoritesManager` keeps them.
    var favorites: Set<String> {
        didSet { defaults.set(Array(favorites), forKey: "favorites_v2") }
    }

    /// appID → when it was last started, for "Recently Played" and the game
    /// page's Last Played card.
    var lastPlayed: [String: Date] {
        didSet { defaults.set(lastPlayed, forKey: "last_played_v2") }
    }

    /// Which store tabs show, as GameNative's Interface settings choose them.
    var hiddenTabs: Set<LibraryTab> {
        didSet { defaults.set(hiddenTabs.map(\.rawValue), forKey: "hidden_tabs") }
    }

    /// `PrefManager.downloadSpeed`: the engines' in-flight request ceiling.
    var downloadSpeed: DownloadSpeed {
        didSet {
            defaults.set(downloadSpeed.rawValue, forKey: "download_speed")
            NativeDownload.defaultWorkers = downloadSpeed.workers
        }
    }

    /// "Show controller hints" and "Swap face buttons".
    var showGamepadHints: Bool {
        didSet { defaults.set(showGamepadHints, forKey: "show_gamepad_hints") }
    }

    var swapFaceButtons: Bool {
        didSet { defaults.set(swapFaceButtons, forKey: "swap_face_buttons") }
    }

    /// Optional key for fetching custom-game art from SteamGridDB.
    var steamGridDBKey: String {
        didSet { defaults.set(steamGridDBKey, forKey: "steamgriddb_key") }
    }

    private init() {
        libraryLayout = defaults.string(forKey: "library_layout").flatMap(PaneType.init(rawValue:))
        let filter = (defaults.stringArray(forKey: "library_filter") ?? []).compactMap(AppFilter.init(rawValue:))
        libraryFilter = filter.isEmpty && defaults.object(forKey: "library_filter") == nil ? [.game] : Set(filter)
        sortOption = defaults.string(forKey: "library_sort_key").flatMap(SortOption.init(rawValue:)) ?? .installedFirst
        currentTab = defaults.string(forKey: "library_tab").flatMap(LibraryTab.init(rawValue:)) ?? .all
        downloadOnWifiOnly = defaults.object(forKey: "download_on_wifi_only") as? Bool ?? true
        skippedLogin = defaults.bool(forKey: "skipped_login")
        var favorites = Set(defaults.stringArray(forKey: "favorites_v2") ?? [])
        // The first build kept Steam appids as numbers.
        for id in defaults.array(forKey: "favorites") as? [Int] ?? [] { favorites.insert("STEAM_\(id)") }
        self.favorites = favorites
        lastPlayed = defaults.dictionary(forKey: "last_played_v2") as? [String: Date] ?? [:]
        hiddenTabs = Set((defaults.stringArray(forKey: "hidden_tabs") ?? []).compactMap(LibraryTab.init(rawValue:)))
        steamGridDBKey = defaults.string(forKey: "steamgriddb_key") ?? ""
        showGamepadHints = defaults.object(forKey: "show_gamepad_hints") as? Bool ?? true
        swapFaceButtons = defaults.bool(forKey: "swap_face_buttons")
        downloadSpeed = DownloadSpeed(rawValue: defaults.integer(forKey: "download_speed")) ?? .fast
        NativeDownload.defaultWorkers = downloadSpeed.workers
    }

    /// "Clear Preferences": everything here back to its default.
    func reset() {
        if let domain = Bundle.main.bundleIdentifier { defaults.removePersistentDomain(forName: domain) }
    }

    func toggleFavorite(_ id: String) {
        if favorites.contains(id) { favorites.remove(id) } else { favorites.insert(id) }
    }
}

/// `DownloadSpeedConfig` tiers: the request window each allows (`maxNetworkWindow`).
enum DownloadSpeed: Int, CaseIterable {
    case slow = 8, medium = 16, fast = 24, blazing = 32

    var workers: UInt32 {
        switch self {
        case .slow: 6
        case .medium: 16
        case .fast: 32
        case .blazing: 128
        }
    }

    var label: LocalizedStringKey {
        switch self {
        case .slow: "settings_download_slow"
        case .medium: "settings_download_medium"
        case .fast: "settings_download_fast"
        case .blazing: "settings_download_blazing"
        }
    }
}
