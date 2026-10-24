import Foundation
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

    var favorites: Set<Int> {
        didSet { defaults.set(Array(favorites), forKey: "favorites") }
    }

    /// appID → when it was last started, for "Recently Played" and the game
    /// page's Last Played card.
    var lastPlayed: [Int: Date] {
        didSet {
            let raw = Dictionary(uniqueKeysWithValues: lastPlayed.map { (String($0.key), $0.value) })
            defaults.set(raw, forKey: "last_played")
        }
    }

    private init() {
        libraryLayout = defaults.string(forKey: "library_layout").flatMap(PaneType.init(rawValue:))
        let filter = (defaults.stringArray(forKey: "library_filter") ?? []).compactMap(AppFilter.init(rawValue:))
        libraryFilter = filter.isEmpty && defaults.object(forKey: "library_filter") == nil ? [.game] : Set(filter)
        sortOption = defaults.string(forKey: "library_sort_key").flatMap(SortOption.init(rawValue:)) ?? .installedFirst
        currentTab = defaults.string(forKey: "library_tab").flatMap(LibraryTab.init(rawValue:)) ?? .all
        downloadOnWifiOnly = defaults.object(forKey: "download_on_wifi_only") as? Bool ?? true
        skippedLogin = defaults.bool(forKey: "skipped_login")
        favorites = Set((defaults.array(forKey: "favorites") as? [Int]) ?? [])
        let raw = defaults.dictionary(forKey: "last_played") as? [String: Date] ?? [:]
        lastPlayed = Dictionary(uniqueKeysWithValues: raw.compactMap { k, v in Int(k).map { ($0, v) } })
    }

    func toggleFavorite(_ appID: Int) {
        if favorites.contains(appID) { favorites.remove(appID) } else { favorites.insert(appID) }
    }
}
