import SwiftUI
import UniformTypeIdentifiers

/// `HomeLibraryScreen`: the tab content scrolling under the tab bar (or the search bar), the
/// Options panel on the left and the System menu on the right; tapping a game replaces all of
/// it with the game page.
struct LibraryScreen: View {
    let onSettings: () -> Void
    let onDownloads: () -> Void
    let onSteamSignIn: () -> Void

    @State private var model = LibraryViewModel()
    @State private var prefs = Prefs.shared
    @State private var selected: LibraryGame?
    @State private var isSystemMenuOpen = false
    @State private var confirmSignOut: GameSource?
    @State private var importingFolder = false
    /// The card a controller has focused (`gridFocusTargetListIndex`), and how many columns the
    /// grid is showing so up and down move a row.
    @State private var focusedID: String?
    @State private var columns = 1
    @State private var importError: String?
    /// The Compatibility tab's status filter.
    @State private var compatFilter: CompatibilityList.Status?

    @Environment(\.windowSize) private var window

    var body: some View {
        ZStack {
            Scheme.background.ignoresSafeArea()
            if let selected {
                AppScreen(game: selected, onBack: { self.selected = nil })
                    .transition(.opacity)
            } else {
                content
                VStack(spacing: 0) {
                    if model.isSearching {
                        LibrarySearchBar(query: $model.searchQuery, resultCount: searchResultCount) {
                            model.isSearching = false
                            model.searchQuery = ""
                        }
                        .transition(.move(edge: .top).combined(with: .opacity))
                    } else {
                        LibraryTabBar(currentTab: model.currentTab,
                                      tabs: model.tabs,
                                      counts: Dictionary(uniqueKeysWithValues: model.tabs.map { ($0, model.count($0)) }),
                                      onTabSelected: { model.currentTab = $0 },
                                      onOptionsClick: { model.isOptionsPanelOpen = true },
                                      onSearchClick: { model.isSearching = true },
                                      onAddGameClick: { importingFolder = true },
                                      onMenuClick: { isSystemMenuOpen = true })
                    }
                    Spacer()
                }
                .animation(.mediumBouncy, value: model.isSearching)

                LibraryOptionsPanel(isOpen: model.isOptionsPanelOpen,
                                    onDismiss: { model.isOptionsPanelOpen = false },
                                    onFilterChanged: model.onFilterChanged)
                SystemMenu(isOpen: isSystemMenuOpen,
                           onDismiss: { isSystemMenuOpen = false },
                           onSettings: onSettings,
                           onDownloads: onDownloads,
                           onSteamSignIn: onSteamSignIn,
                           onSignOut: { confirmSignOut = $0 })
            }
            if let source = confirmSignOut {
                MessageDialog(title: source == .steam ? "steam_sign_out" : "store_sign_out_title \(source.displayName)",
                              message: String(localized: "steam_sign_out_confirm"),
                              confirm: "sign_out", dismiss: "cancel", destructive: true,
                              onConfirm: {
                                  confirmSignOut = nil
                                  Stores.store(source).signOut()
                              },
                              onDismiss: { confirmSignOut = nil })
            }
            if let importError {
                MessageDialog(title: "add_custom_game_dialog_title", message: importError, confirm: "ok",
                              onConfirm: { self.importError = nil }, onDismiss: { self.importError = nil })
            }
        }
        .overlay(alignment: .bottom) {
            if selected == nil && !model.isOptionsPanelOpen && !isSystemMenuOpen {
                GamepadActionBar(actions: model.isSearching
                    ? [.init(button: .a, label: "action_select"), .init(button: .b, label: "back")]
                    : [.init(button: .a, label: "action_select"), .init(button: .select, label: "options"),
                       .init(button: .start, label: "action_system"), .init(button: .b, label: "menu"),
                       .init(button: .y, label: "search"),
                       .init(button: .x, label: focusedID.map { prefs.favorites.contains($0) } == true
                             ? "option_remove_from_favorites" : "option_add_to_favorites")])
            }
        }
        .onControllerButton(handle)
        .onChange(of: model.currentTab) { _, _ in focusedID = nil }
        .animation(.easeInOut(duration: 0.2), value: selected?.id)
        .fileImporter(isPresented: $importingFolder, allowedContentTypes: [.folder]) { result in
            switch result {
            case .success(let url):
                do {
                    try Stores.custom.importFolder(url)
                    model.currentTab = .local
                } catch {
                    importError = error.localizedDescription
                }
            case .failure(let error):
                importError = error.localizedDescription
            }
        }
        .task {
            if prefs.libraryLayout == nil {
                prefs.libraryLayout = window.width > window.height ? .gridHero : .gridCapsule
            }
            await Stores.refreshAll()
        }
    }

    /// What the search bar counts: games, or on the Compatibility tab the list's rows.
    private var searchResultCount: Int {
        guard model.currentTab == .compatibility else { return model.items.count }
        return CompatibilityList.filter(CompatibilityStore.shared.entries, status: compatFilter,
                                        query: model.searchQuery).count
    }

    @ViewBuilder private var content: some View {
        let items = model.items
        let tab = model.currentTab
        if tab == .compatibility {
            CompatibilityPane(query: model.searchQuery,
                              filter: $compatFilter,
                              matches: CompatibilityMatch.index(CompatibilityStore.shared.entries),
                              onNavigate: { selected = $0 })
        } else if let source = tab.source, source != .custom, !Stores.store(source).isLoggedIn {
            LibrarySourceNotLoggedInSplash(message: Self.notLoggedInMessage(source), button: Self.signInLabel(source)) {
                if source == .steam { onSteamSignIn() } else { StoreSignIn.shared.present(source) }
            }
        } else if tab == .all && Stores.all.allSatisfy({ !$0.isLoggedIn || $0.games.isEmpty }) && !Stores.isLoading
                    && Stores.custom.games.isEmpty && !SteamSession.shared.isLoggedIn {
            LibrarySourceNotLoggedInSplash(message: "library_source_not_logged_in_steam", button: "steam_sign_in",
                                           action: onSteamSignIn)
        } else if tab == .local && items.isEmpty && model.searchQuery.isEmpty {
            LibrarySourceNotLoggedInSplash(message: "library_source_no_custom_games", button: "add_custom_game_dialog_title") {
                importingFolder = true
            }
        } else if tab == .favorites && !Stores.isLoading && items.isEmpty {
            if prefs.favorites.isEmpty {
                LibraryFavoritesEmptyState(title: "favorites_empty_title", message: "favorites_empty_message",
                                           actionLabel: "favorites_empty_action") { model.currentTab = .all }
            } else {
                LibraryFavoritesEmptyState(title: "favorites_empty_filtered_title",
                                           message: "favorites_empty_filtered_message")
            }
        } else if prefs.libraryLayout == .carousel {
            LibraryCarouselPane(items: items, centered: $focusedID, onNavigate: { selected = $0.game })
        } else {
            LibraryListPane(items: items,
                            paneType: prefs.libraryLayout ?? .gridCapsule,
                            isLoading: Stores.isLoading,
                            focusedID: focusedID,
                            onColumns: { columns = $0 },
                            onNavigate: { selected = $0.game },
                            onRefresh: model.refresh)
                .overlay {
                    if items.isEmpty && !Stores.isLoading {
                        VStack(spacing: 12) {
                            Text(model.searchQuery.isEmpty ? "library_no_items" : "library_no_search_results")
                                .textStyle(.bodyLarge)
                                .foregroundStyle(Scheme.onSurfaceVariant)
                            if let error = tab.source.flatMap({ Stores.store($0).libraryError }) {
                                Text(error)
                                    .textStyle(.bodySmall)
                                    .foregroundStyle(Scheme.onSurfaceVariant.opacity(0.7))
                                    .multilineTextAlignment(.center)
                            }
                        }
                        .padding(32)
                    }
                }
        }
    }

    /// The library's controller handling (`LibraryScreenContent.onPreviewKeyEvent`): bumpers
    /// change tab, Y searches, X favorites, Menu opens System, View opens Options, B backs out of
    /// whatever is open or opens System, A opens the focused game.
    private func handle(_ button: ControllerButton) {
        guard selected == nil else { return }
        if isSystemMenuOpen {
            if button == .b || button == .start { isSystemMenuOpen = false }
            return
        }
        if model.isOptionsPanelOpen {
            if button == .b || button == .select { model.isOptionsPanelOpen = false }
            return
        }
        let items = model.items
        switch button {
        case .lb: model.onPreviousTab()
        case .rb: model.onNextTab()
        case .y: model.isSearching.toggle()
        case .start: isSystemMenuOpen = true
        case .select: model.isOptionsPanelOpen = true
        case .b:
            if model.isSearching {
                model.isSearching = false
                model.searchQuery = ""
            } else {
                isSystemMenuOpen = true
            }
        case .x:
            if let focusedID { prefs.toggleFavorite(focusedID) }
        case .a:
            if let focused = items.first(where: { $0.id == focusedID }) { selected = focused.game }
        case .up, .down, .left, .right:
            guard !items.isEmpty else { return }
            let carousel = prefs.libraryLayout == .carousel
            let step: Int = switch button {
            case .left: -1
            case .right: 1
            case .up: carousel ? 0 : -max(columns, 1)
            default: carousel ? 0 : max(columns, 1)
            }
            let current = items.firstIndex { $0.id == focusedID }
            let next = current.map { min(max($0 + step, 0), items.count - 1) } ?? 0
            withAnimation(.easeOut(duration: 0.15)) { focusedID = items[next].id }
        }
    }

    static func notLoggedInMessage(_ source: GameSource) -> LocalizedStringKey {
        switch source {
        case .gog: "library_source_not_logged_in_gog"
        case .epic: "library_source_not_logged_in_epic"
        case .amazon: "library_source_not_logged_in_amazon"
        default: "library_source_not_logged_in_steam"
        }
    }

    static func signInLabel(_ source: GameSource) -> LocalizedStringKey {
        switch source {
        case .gog: "gog_settings_login_title"
        case .epic: "epic_settings_login_title"
        case .amazon: "amazon_settings_login_title"
        default: "steam_sign_in"
        }
    }
}
