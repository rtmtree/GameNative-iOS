import SwiftUI

/// `HomeLibraryScreen`: the tab content scrolling under the tab bar (or the
/// search bar), the Options panel on the left and the System menu on the
/// right; tapping a game replaces all of it with the game page.
struct LibraryScreen: View {
    let onSettings: () -> Void
    let onDownloads: () -> Void
    let onSignIn: () -> Void

    @State private var model = LibraryViewModel()
    @State private var session = SteamSession.shared
    @State private var prefs = Prefs.shared
    @State private var selected: LibraryItem?
    @State private var isSystemMenuOpen = false
    @State private var confirmSignOut = false

    @Environment(\.windowSize) private var window

    var body: some View {
        ZStack {
            Scheme.background.ignoresSafeArea()
            if let selected {
                AppScreen(game: selected.game, onBack: { self.selected = nil })
                    .transition(.opacity)
            } else {
                content
                VStack(spacing: 0) {
                    if model.isSearching {
                        LibrarySearchBar(query: $model.searchQuery, resultCount: model.items.count) {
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
                           onSignIn: onSignIn,
                           onSignOut: { confirmSignOut = true })
            }
            if confirmSignOut {
                MessageDialog(title: "steam_sign_out", message: String(localized: "steam_sign_out_confirm"),
                              confirm: "steam_sign_out", dismiss: "cancel", destructive: true,
                              onConfirm: {
                                  confirmSignOut = false
                                  session.signOut()
                              },
                              onDismiss: { confirmSignOut = false })
            }
        }
        .animation(.easeInOut(duration: 0.2), value: selected?.appID)
        .task {
            if prefs.libraryLayout == nil {
                prefs.libraryLayout = window.width > window.height ? .gridHero : .gridCapsule
            }
            await session.refreshLibrary()
        }
    }

    @ViewBuilder private var content: some View {
        let items = model.items
        // Steam is the only source here, so a signed-out All tab with nothing
        // in it is the Steam tab's case too.
        if !session.isLoggedIn && !session.isLoading
            && (model.currentTab == .steam || (model.currentTab == .all && session.games.isEmpty)) {
            LibrarySourceNotLoggedInSplash(message: "library_source_not_logged_in_steam",
                                           button: "steam_sign_in", action: onSignIn)
        } else if model.currentTab == .favorites && !session.isLoading && items.isEmpty {
            if prefs.favorites.isEmpty {
                LibraryFavoritesEmptyState(title: "favorites_empty_title", message: "favorites_empty_message",
                                           actionLabel: "favorites_empty_action") { model.currentTab = .all }
            } else {
                LibraryFavoritesEmptyState(title: "favorites_empty_filtered_title",
                                           message: "favorites_empty_filtered_message")
            }
        } else if prefs.libraryLayout == .carousel {
            LibraryCarouselPane(items: items, onNavigate: { selected = $0 })
        } else {
            LibraryListPane(items: items,
                            paneType: prefs.libraryLayout ?? .gridCapsule,
                            isLoading: session.isLoading,
                            onNavigate: { selected = $0 },
                            onRefresh: model.refresh)
                .overlay {
                    if items.isEmpty && !session.isLoading && session.isLoggedIn {
                        VStack(spacing: 12) {
                            Text(model.searchQuery.isEmpty ? "library_no_items" : "library_no_search_results")
                                .textStyle(.bodyLarge)
                                .foregroundStyle(Scheme.onSurfaceVariant)
                            if let error = session.libraryError {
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
}
