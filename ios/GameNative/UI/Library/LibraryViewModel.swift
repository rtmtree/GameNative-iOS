import Foundation
import Observation

/// `LibraryViewModel`: the filtered, sorted list a tab shows, and the counts
/// on the tab bar.
@Observable
final class LibraryViewModel {
    var isSearching = false
    var searchQuery = ""
    var isOptionsPanelOpen = false

    private let session = SteamSession.shared
    private let downloads = DownloadManager.shared
    private let prefs = Prefs.shared

    var currentTab: LibraryTab {
        get { prefs.currentTab }
        set { prefs.currentTab = newValue }
    }

    let tabs = LibraryTab.allCases

    var items: [LibraryItem] { items(for: currentTab, searching: true) }

    func count(_ tab: LibraryTab) -> Int { items(for: tab, searching: false).count }

    func onPreviousTab() {
        guard let index = tabs.firstIndex(of: currentTab) else { return }
        currentTab = tabs[(index - 1 + tabs.count) % tabs.count]
    }

    func onNextTab() {
        guard let index = tabs.firstIndex(of: currentTab) else { return }
        currentTab = tabs[(index + 1) % tabs.count]
    }

    func onFilterChanged(_ filter: AppFilter) {
        if prefs.libraryFilter.contains(filter) {
            prefs.libraryFilter.remove(filter)
        } else {
            prefs.libraryFilter.insert(filter)
        }
    }

    func refresh() async {
        await session.refreshLibrary(force: true)
    }

    private func items(for tab: LibraryTab, searching: Bool) -> [LibraryItem] {
        let filters = prefs.libraryFilter
        let types = Set(AppFilter.types.filter(filters.contains).map(\.type))
        let favorites = prefs.favorites
        let query = searching ? searchQuery.trimmingCharacters(in: .whitespacesAndNewlines) : ""

        var games = session.games.filter { game in
            if tab == .favorites, !favorites.contains(game.appID) { return false }
            if !types.isEmpty, !types.contains(game.type) { return false }
            if filters.contains(.installed), !downloads.isInstalled(game.appID) { return false }
            if !query.isEmpty, !game.name.localizedCaseInsensitiveContains(query) { return false }
            return true
        }
        games.sort(by: comparator())
        return games.enumerated().map { index, game in
            LibraryItem(index: index, game: game,
                        isInstalled: downloads.isInstalled(game.appID),
                        isFavorite: favorites.contains(game.appID))
        }
    }

    private func comparator() -> (SteamGame, SteamGame) -> Bool {
        let byName: (SteamGame, SteamGame) -> Bool = {
            if $0.isNamed != $1.isNamed { return $0.isNamed }
            return $0.name.localizedCaseInsensitiveCompare($1.name) == .orderedAscending
        }
        switch prefs.sortOption {
        case .installedFirst:
            return { [downloads] a, b in
                let ai = downloads.isInstalled(a.appID), bi = downloads.isInstalled(b.appID)
                return ai != bi ? ai : byName(a, b)
            }
        case .nameAsc:
            return byName
        case .nameDesc:
            return { byName($1, $0) }
        case .recentlyPlayed:
            return { [prefs] a, b in
                let ad = prefs.lastPlayed[a.appID] ?? .distantPast
                let bd = prefs.lastPlayed[b.appID] ?? .distantPast
                return ad != bd ? ad > bd : byName(a, b)
            }
        case .sizeSmallest:
            return { ($0.installBytes ?? .max, $0.name) < ($1.installBytes ?? .max, $1.name) }
        case .sizeLargest:
            return { ($0.installBytes ?? 0, $1.name) > ($1.installBytes ?? 0, $0.name) }
        }
    }
}

private extension AppFilter {
    var type: AppType {
        switch self {
        case .application: .application
        case .tool: .tool
        case .demo: .demo
        default: .game
        }
    }
}
