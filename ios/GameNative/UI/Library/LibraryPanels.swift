import SwiftUI

/// `LibraryOptionsPanel`: sort, app type, app status and layout, sliding in
/// from the left.
struct LibraryOptionsPanel: View {
    let isOpen: Bool
    let onDismiss: () -> Void
    let onFilterChanged: (AppFilter) -> Void

    @State private var prefs = Prefs.shared
    @Environment(\.windowSize) private var window

    var body: some View {
        SidePanel(isOpen: isOpen, edge: .leading, width: adaptivePanelWidth(300, in: window), onDismiss: onDismiss) {
            VStack(spacing: 0) {
                HStack {
                    Text("options_panel_title")
                        .textStyle(.titleLarge, weight: .semibold)
                        .foregroundStyle(Scheme.onSurface)
                    Spacer()
                    Button(action: onDismiss) {
                        Image(systemName: "xmark")
                            .font(.system(size: 17, weight: .medium))
                            .foregroundStyle(Scheme.onSurfaceVariant)
                            .frame(width: 40, height: 40)
                    }
                    .accessibilityLabel(Text("options_panel_close"))
                }
                .padding(.leading, 20)
                .padding(.trailing, 8)
                .padding(.top, 16)
                .padding(.bottom, 8)
                PanelDivider().padding(.horizontal, 16)

                ScrollView {
                    VStack(alignment: .leading, spacing: 0) {
                        OptionSectionHeader(text: "options_sort_by")
                        VStack(spacing: 2) {
                            ForEach(SortOption.allCases, id: \.self) { option in
                                OptionRadioItem(text: option.label, selected: prefs.sortOption == option,
                                                icon: option.icon) { prefs.sortOption = option }
                            }
                        }
                        .padding(.horizontal, 8)

                        Spacer().frame(height: 20)
                        OptionSectionHeader(text: "library_app_type")
                        VStack(spacing: 2) {
                            ForEach(AppFilter.types, id: \.self) { filter in
                                OptionListItem(text: filter.label, selected: prefs.libraryFilter.contains(filter),
                                               icon: filter.icon) { onFilterChanged(filter) }
                            }
                            if AppFlags.steam32BitOnly {
                                // Always on: this build runs 32-bit games only.
                                OptionListItem(text: "app_filter_32bit_only", selected: true, icon: "cpu",
                                               locked: true) {}
                            }
                        }
                        .padding(.horizontal, 8)

                        Spacer().frame(height: 20)
                        OptionSectionHeader(text: "library_app_status")
                        VStack(spacing: 2) {
                            ForEach(AppFilter.statuses, id: \.self) { filter in
                                OptionListItem(text: filter.label, selected: prefs.libraryFilter.contains(filter),
                                               icon: filter.icon) { onFilterChanged(filter) }
                            }
                        }
                        .padding(.horizontal, 8)

                        Spacer().frame(height: 20)
                        OptionSectionHeader(text: "library_layout_title")
                        VStack(spacing: 2) {
                            layoutItem("library_layout_list", .list, icon: "list.bullet")
                            layoutItem("library_layout_capsule", .gridCapsule, icon: "rectangle.portrait.on.rectangle.portrait")
                            layoutItem("library_layout_hero", .gridHero, icon: "photo")
                            layoutItem("library_layout_carousel", .carousel, icon: "rectangle.stack")
                        }
                        .padding(.horizontal, 8)
                        Spacer().frame(height: 24)
                    }
                    .padding(.vertical, 12)
                }
            }
        }
    }

    private func layoutItem(_ text: LocalizedStringKey, _ pane: PaneType, icon: String) -> some View {
        OptionRadioItem(text: text, selected: prefs.libraryLayout == pane, icon: icon) {
            prefs.libraryLayout = pane
        }
    }
}

/// `SystemMenu`: the profile card, then Settings, Downloads & Storage, Help,
/// and the Steam account actions, sliding in from the right.
struct SystemMenu: View {
    let isOpen: Bool
    let onDismiss: () -> Void
    let onSettings: () -> Void
    let onDownloads: () -> Void
    let onSteamSignIn: () -> Void
    let onSignOut: (GameSource) -> Void

    @State private var session = SteamSession.shared
    @State private var gog = GOGStore.shared
    @State private var epic = EpicStore.shared
    @State private var amazon = AmazonStore.shared
    @Environment(\.windowSize) private var window
    @Environment(\.openURL) private var openURL

    var body: some View {
        SidePanel(isOpen: isOpen, edge: .trailing, width: adaptivePanelWidth(380, in: window),
                  cornerRadius: 32, scrimOpacity: 0.7, onDismiss: onDismiss) {
            VStack(alignment: .leading, spacing: 0) {
                HStack {
                    Text("system_menu_title")
                        .textStyle(.headlineSmall, weight: .bold)
                        .foregroundStyle(Scheme.onSurface)
                    Spacer()
                    Button(action: onDismiss) {
                        Image(systemName: "xmark")
                            .font(.system(size: 17, weight: .medium))
                            .foregroundStyle(Scheme.onSurfaceVariant)
                            .frame(width: 40, height: 40)
                    }
                    .accessibilityLabel(Text("options_panel_close"))
                }
                Spacer().frame(height: 16)
                profile
                Spacer().frame(height: 12)
                PanelDivider()
                Spacer().frame(height: 12)

                ScrollView {
                    VStack(alignment: .leading, spacing: 4) {
                        SystemMenuItem(text: "settings_text", icon: "gearshape.fill") {
                            onSettings()
                            onDismiss()
                        }
                        SystemMenuItem(text: "app_downloads", icon: "arrow.down.to.line") {
                            onDownloads()
                            onDismiss()
                        }
                        SystemMenuItem(text: "help_and_support", icon: "questionmark.circle.fill") {
                            if let url = URL(string: AppLinks.support) { openURL(url) }
                        }
                        Spacer().frame(height: 16)
                        PanelDivider()
                        Spacer().frame(height: 16)
                        if session.isOffline || !session.isLoggedIn {
                            SystemMenuItem(text: session.isLoggedIn ? "steam_go_online" : "steam_sign_in",
                                           icon: "rectangle.portrait.and.arrow.forward") {
                                onSteamSignIn()
                                onDismiss()
                            }
                        } else {
                            SystemMenuItem(text: "steam_go_offline", icon: "airplane") {
                                session.isOffline = true
                                onDismiss()
                            }
                            SystemMenuItem(text: "steam_sign_out", icon: "rectangle.portrait.and.arrow.right",
                                           isDestructive: true) {
                                onSignOut(.steam)
                                onDismiss()
                            }
                        }
                        Spacer().frame(height: 12)
                        PanelDivider()
                        Spacer().frame(height: 12)
                        if !AppFlags.hideGOG {
                            storeItem(.gog, loggedIn: gog.isLoggedIn,
                                      login: "gog_settings_login_title", logout: "gog_settings_logout_title")
                        }
                        if !AppFlags.hideEpic {
                            storeItem(.epic, loggedIn: epic.isLoggedIn,
                                      login: "epic_settings_login_title", logout: "epic_settings_logout_title")
                        }
                        if !AppFlags.hideAmazon {
                            storeItem(.amazon, loggedIn: amazon.isLoggedIn,
                                      login: "amazon_settings_login_title", logout: "amazon_settings_logout_title")
                        }
                    }
                }
            }
            .padding(24)
        }
    }

    private func storeItem(_ source: GameSource, loggedIn: Bool, login: LocalizedStringKey,
                           logout: LocalizedStringKey) -> some View {
        SystemMenuItem(text: loggedIn ? logout : login,
                       icon: loggedIn ? "rectangle.portrait.and.arrow.right" : "rectangle.portrait.and.arrow.forward",
                       isDestructive: loggedIn) {
            if loggedIn { onSignOut(source) } else { StoreSignIn.shared.present(source) }
            onDismiss()
        }
    }

    private var profile: some View {
        let online = session.isLoggedIn && !session.isOffline
        return HStack(spacing: 12) {
            ZStack {
                Circle().fill(Scheme.surfaceVariant)
                if let avatar = session.avatarURL {
                    RemoteImage([avatar], maxPixel: 160)
                        .clipShape(RoundedRectangle(cornerRadius: 12))
                } else {
                    Image(systemName: "person.fill")
                        .font(.system(size: 20))
                        .foregroundStyle(Scheme.onSurfaceVariant)
                }
            }
            .frame(width: 48, height: 48)
            .clipShape(Circle())

            VStack(alignment: .leading, spacing: 2) {
                Text(session.personaName ?? String(localized: "default_user_name"))
                    .textStyle(.titleMedium, weight: .semibold)
                    .foregroundStyle(Scheme.onSurface)
                    .lineLimit(1)
                HStack(spacing: 6) {
                    Circle()
                        .fill(online ? Pluvia.statusInstalled : Pluvia.statusOffline)
                        .frame(width: 8, height: 8)
                    Text(online ? "status_online" : "status_offline")
                        .textStyle(.bodySmall)
                        .foregroundStyle(Scheme.onSurfaceVariant)
                }
            }
            Spacer(minLength: 0)
        }
        .padding(12)
        .background(Scheme.surfaceContainerHigh, in: RoundedRectangle(cornerRadius: 16))
    }
}

/// `SystemMenuItem`.
private struct SystemMenuItem: View {
    let text: LocalizedStringKey
    let icon: String
    var isDestructive = false
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            HStack(spacing: 16) {
                Image(systemName: icon)
                    .font(.system(size: 22))
                    .frame(width: 28, height: 28)
                Text(text).textStyle(.titleMedium, weight: .regular)
                Spacer(minLength: 0)
            }
            .foregroundStyle(isDestructive ? Pluvia.accentDanger.opacity(0.85) : Scheme.onSurface)
            .padding(.horizontal, 20)
            .padding(.vertical, 16)
            .contentShape(RoundedRectangle(cornerRadius: 16))
        }
        .buttonStyle(MenuItemStyle())
    }
}

private struct MenuItemStyle: ButtonStyle {
    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .background(configuration.isPressed ? Scheme.primaryContainer : .clear,
                        in: RoundedRectangle(cornerRadius: 16))
            .scaleEffect(configuration.isPressed ? 1.02 : 1)
            .animation(.mediumBouncy, value: configuration.isPressed)
    }
}
