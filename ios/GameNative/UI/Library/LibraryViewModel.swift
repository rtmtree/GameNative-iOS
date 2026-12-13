import Foundation
import Observation

/// `LibraryViewModel`: the filtered, sorted list a tab shows, and the counts on the tab bar.
@Observable
final class LibraryViewModel {
    var isSearching = false
    var searchQuery = ""
    var isOptionsPanelOpen = false

    private let downloads = DownloadManager.shared
    private let prefs = Prefs.shared

    var currentTab: LibraryTab {
        get { tabs.contains(prefs.currentTab) ? prefs.currentTab : .all }
        set { prefs.currentTab = newValue }
    }

    /// `visibleLibraryTabs`: every tab the Interface settings have not hidden.
    var tabs: [LibraryTab] {
        LibraryTab.allCases.filter { $0 == .all || (!prefs.hiddenTabs.contains($0) && !AppFlags.isHidden($0)) }
    }

    var items: [LibraryItem] { items(for: currentTab, searching: true) }

    func count(_ tab: LibraryTab) -> Int {
        tab == .compatibility ? CompatibilityStore.shared.entries.count : items(for: tab, searching: false).count
    }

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
        if currentTab == .compatibility {
            await CompatibilityStore.shared.load(force: true)
        } else if let source = currentTab.source {
            await Stores.store(source).refresh(force: true)
        } else {
            await Stores.refreshAll(force: true)
        }
    }

    private func items(for tab: LibraryTab, searching: Bool) -> [LibraryItem] {
        // The Compatibility tab lists the published list, not games (CompatibilityPane).
        guard tab != .compatibility else { return [] }
        let filters = prefs.libraryFilter
        let types = Set(AppFilter.types.filter(filters.contains).map(\.type))
        let favorites = prefs.favorites
        let query = searching ? searchQuery.trimmingCharacters(in: .whitespacesAndNewlines) : ""
        let hiddenSources = Set(prefs.hiddenTabs.compactMap(\.source))

        let pool: [LibraryGame]
        if let source = tab.source {
            pool = Stores.store(source).games
        } else {
            pool = Stores.all.filter { !hiddenSources.contains($0.source) && !AppFlags.isHidden($0.source) }.flatMap(\.games)
        }
        var games = pool.filter { game in
            if !AppFlags.lists(game) { return false }
            if tab == .favorites, !favorites.contains(game.id) { return false }
            // App types are a Steam notion; other stores only list games.
            if !types.isEmpty, game.source == .steam, !types.contains(game.type) { return false }
            if filters.contains(.installed), !downloads.isInstalled(game.id) { return false }
            if !query.isEmpty, !game.name.localizedCaseInsensitiveContains(query) { return false }
            return true
        }
        games.sort(by: comparator())
        return games.enumerated().map { index, game in
            LibraryItem(index: index, game: game, isInstalled: downloads.isInstalled(game.id),
                        isFavorite: favorites.contains(game.id))
        }
    }

    private func comparator() -> (LibraryGame, LibraryGame) -> Bool {
        let byName: (LibraryGame, LibraryGame) -> Bool = {
            if $0.isNamed != $1.isNamed { return $0.isNamed }
            return $0.name.localizedCaseInsensitiveCompare($1.name) == .orderedAscending
        }
        switch prefs.sortOption {
        case .installedFirst:
            return { [downloads] a, b in
                let ai = downloads.isInstalled(a.id), bi = downloads.isInstalled(b.id)
                return ai != bi ? ai : byName(a, b)
            }
        case .nameAsc:
            return byName
        case .nameDesc:
            return { byName($1, $0) }
        case .recentlyPlayed:
            return { [prefs] a, b in
                let ad = prefs.lastPlayed[a.id] ?? .distantPast
                let bd = prefs.lastPlayed[b.id] ?? .distantPast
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
