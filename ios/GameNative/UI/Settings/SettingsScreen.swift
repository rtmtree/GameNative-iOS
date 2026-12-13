import SwiftUI

/// `SettingsScreen`: a header with the back button, then one elevated card
/// per section, each led by a tinted icon tile.
struct SettingsScreen: View {
    let onBack: () -> Void
    let onSignIn: () -> Void

    @State private var session = SteamSession.shared
    @State private var prefs = Prefs.shared
    @State private var gog = GOGStore.shared
    @State private var epic = EpicStore.shared
    @State private var amazon = AmazonStore.shared
    @State private var confirmSignOut: GameSource?
    @State private var showingTabs = false
    @State private var showingLibraries = false
    @State private var confirmReset = false
    @Environment(\.openURL) private var openURL

    var body: some View {
        content.onControllerButton { button in
            if button == .b { onBack() }
        }
    }

    private var content: some View {
        ZStack {
            Color.clear
                .sheet(isPresented: $showingTabs) { tabsSheet.presentationDetents([.medium, .large]) }
                .sheet(isPresented: $showingLibraries) { librariesSheet }
            LinearGradient(colors: [Pluvia.surfacePanel, Scheme.background, Scheme.background],
                           startPoint: .top, endPoint: .bottom)
                .ignoresSafeArea()
            VStack(spacing: 0) {
                header.padding(.horizontal, 16).padding(.vertical, 12)
                ScrollView {
                    VStack(spacing: 16) {
                        Spacer().frame(height: 8)
                        SettingsSection(title: "settings_accounts_title", icon: "person.2.badge.gearshape.fill",
                                        tint: Pluvia.accentCyan) {
                            if session.isLoggedIn {
                                SettingsItem(title: "settings_steam_account",
                                             subtitle: session.personaName ?? session.account?.accountName,
                                             icon: "person.crop.circle")
                                SettingsItem(title: "steam_sign_out", subtitle: nil, icon: "rectangle.portrait.and.arrow.right",
                                             destructive: true) { confirmSignOut = .steam }
                            } else {
                                SettingsItem(title: "steam_sign_in", subtitle: String(localized: "library_source_not_logged_in_steam"),
                                             icon: "rectangle.portrait.and.arrow.forward", action: onSignIn)
                            }
                            if !AppFlags.hideGOG {
                                storeRow(.gog, loggedIn: gog.isLoggedIn, login: "gog_settings_login_title",
                                         logout: "gog_settings_logout_title")
                            }
                            if !AppFlags.hideEpic {
                                storeRow(.epic, loggedIn: epic.isLoggedIn, login: "epic_settings_login_title",
                                         logout: "epic_settings_logout_title")
                            }
                            if !AppFlags.hideAmazon {
                                storeRow(.amazon, loggedIn: amazon.isLoggedIn, login: "amazon_settings_login_title",
                                         logout: "amazon_settings_logout_title")
                            }
                        }
                        SettingsSection(title: "settings_interface_title", icon: "paintpalette.fill",
                                        tint: Pluvia.accentPurple) {
                            SettingsItem(title: "settings_interface_library_tabs_title",
                                         subtitle: String(localized: "settings_interface_library_tabs_subtitle"),
                                         icon: "rectangle.split.3x1") { showingTabs = true }
                            SettingsToggle(title: "settings_interface_show_gamepad_hints_title",
                                           subtitle: "settings_interface_show_gamepad_hints_subtitle",
                                           isOn: $prefs.showGamepadHints)
                            SettingsToggle(title: "settings_interface_swap_face_buttons_title",
                                           subtitle: "settings_interface_swap_face_buttons_subtitle",
                                           isOn: $prefs.swapFaceButtons)
                            SettingsItem(title: "settings_language", subtitle: Locale.current.localizedString(
                                forLanguageCode: Locale.current.language.languageCode?.identifier ?? "en"),
                                         icon: "globe") {
                                if let url = URL(string: UIApplication.openSettingsURLString) { openURL(url) }
                            }
                        }
                        SettingsSection(title: "settings_downloads_title", icon: "arrow.down.circle.fill",
                                        tint: Pluvia.accentCyan) {
                            SettingsToggle(title: "settings_interface_wifi_only_title",
                                           subtitle: "settings_interface_wifi_only_subtitle",
                                           isOn: $prefs.downloadOnWifiOnly)
                            SettingsPicker(title: "settings_download_speed", subtitle: "settings_download_heat_warning",
                                           selection: $prefs.downloadSpeed)
                        }
                        SettingsSection(title: "settings_info_title", icon: "info.circle.fill", tint: Pluvia.accentSuccess) {
                            SettingsItem(title: "settings_version", subtitle: Bundle.main.version, icon: "number")
                            SettingsItem(title: "settings_info_source_title", subtitle: String(localized: "settings_info_source_subtitle"),
                                         icon: "chevron.left.forwardslash.chevron.right") { open(AppLinks.sourceCode) }
                            SettingsItem(title: "settings_based_on", subtitle: String(localized: "settings_based_on_subtitle"),
                                         icon: "heart.fill") { open(AppLinks.upstream) }
                            SettingsItem(title: "settings_info_privacy_title", subtitle: nil, icon: "hand.raised.fill") {
                                open(AppLinks.privacyPolicy)
                            }
                            SettingsItem(title: "settings_info_libraries_title", subtitle: String(localized: "settings_info_libraries_subtitle"),
                                         icon: "books.vertical.fill") { showingLibraries = true }
                        }
                        SettingsSection(title: "settings_debug_title", icon: "ladybug.fill", tint: Pluvia.accentWarning) {
                            SettingsItem(title: "settings_debug_clear_cache_title",
                                         subtitle: String(localized: "settings_debug_clear_cache_subtitle"),
                                         icon: "photo.on.rectangle.angled") {
                                ImageLoader.shared.clear()
                                StoreSignIn.shared.message = String(localized: "settings_debug_cache_cleared")
                            }
                            SettingsItem(title: "settings_debug_clear_prefs_title",
                                         subtitle: String(localized: "settings_debug_clear_prefs_subtitle_ios"),
                                         icon: "trash", destructive: true) { confirmReset = true }
                        }
                        Spacer().frame(height: 32)
                    }
                    .padding(.horizontal, 16)
                }
            }
            if confirmReset {
                MessageDialog(title: "settings_debug_clear_prefs_title",
                              message: String(localized: "settings_debug_clear_prefs_subtitle_ios"),
                              confirm: "settings_debug_clear", dismiss: "cancel", destructive: true,
                              onConfirm: {
                                  confirmReset = false
                                  Stores.all.forEach { $0.signOut() }
                                  Prefs.shared.reset()
                                  exit(0)
                              },
                              onDismiss: { confirmReset = false })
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
        }
    }

    private var tabsSheet: some View {
        VStack(alignment: .leading, spacing: 0) {
            Text("settings_interface_library_tabs_title")
                .textStyle(.headlineSmall, weight: .bold)
                .foregroundStyle(Scheme.onSurface)
                .padding(20)
            ForEach(LibraryTab.allCases.filter { $0 != .all && !AppFlags.isHidden($0) }, id: \.self) { tab in
                SettingsToggle(title: tab.label, subtitle: nil, isOn: Binding(
                    get: { !prefs.hiddenTabs.contains(tab) },
                    set: { if $0 { prefs.hiddenTabs.remove(tab) } else { prefs.hiddenTabs.insert(tab) } }))
            }
            Spacer()
        }
        .background(Scheme.surface.ignoresSafeArea())
        .preferredColorScheme(.dark)
    }

    private var librariesSheet: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 16) {
                Text("settings_info_libraries_title")
                    .textStyle(.headlineSmall, weight: .bold)
                ForEach(Licenses.all, id: \.name) { item in
                    VStack(alignment: .leading, spacing: 2) {
                        Text(item.name).textStyle(.bodyLarge, weight: .semibold)
                        Text(item.detail).textStyle(.bodySmall).foregroundStyle(Pluvia.textMuted)
                    }
                }
            }
            .foregroundStyle(Scheme.onSurface)
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(20)
        }
        .background(Scheme.surface.ignoresSafeArea())
        .preferredColorScheme(.dark)
    }

    private func storeRow(_ source: GameSource, loggedIn: Bool, login: LocalizedStringKey,
                          logout: LocalizedStringKey) -> some View {
        SettingsItem(title: loggedIn ? logout : login,
                     subtitle: loggedIn ? String(localized: "store_signed_in_subtitle") : nil,
                     icon: loggedIn ? "rectangle.portrait.and.arrow.right" : "rectangle.portrait.and.arrow.forward",
                     destructive: loggedIn) {
            if loggedIn { confirmSignOut = source } else { StoreSignIn.shared.present(source) }
        }
    }

    private func open(_ link: String) {
        if let url = URL(string: link) { openURL(url) }
    }

    private var header: some View {
        HStack(spacing: 16) {
            BackButton(action: onBack)
            VStack(alignment: .leading, spacing: 0) {
                Text("settings_title")
                    .textStyle(.headlineSmall, weight: .bold)
                    .tracking(0.5)
                    .foregroundStyle(Scheme.onSurface)
                Text("settings_subtitle")
                    .textStyle(.bodySmall)
                    .foregroundStyle(Pluvia.textMuted)
            }
            Spacer()
            Image(systemName: "gearshape.fill")
                .font(.system(size: 22))
                .foregroundStyle(Pluvia.accentCyan.opacity(0.6))
                .frame(width: 48, height: 48)
                .background(RadialGradient(colors: [Pluvia.accentCyan.opacity(0.2), .clear],
                                           center: .center, startRadius: 0, endRadius: 24))
        }
    }
}

/// `SettingsSection`.
private struct SettingsSection<Content: View>: View {
    let title: LocalizedStringKey
    let icon: String
    let tint: Color
    @ViewBuilder var content: () -> Content

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack(spacing: 12) {
                Image(systemName: icon)
                    .font(.system(size: 17))
                    .foregroundStyle(tint)
                    .frame(width: 36, height: 36)
                    .background(tint.opacity(0.15), in: RoundedRectangle(cornerRadius: 10))
                Text(title)
                    .textStyle(.titleMedium, weight: .semibold)
                    .tracking(0.3)
                    .foregroundStyle(.white)
            }
            .padding(.horizontal, 20)
            .padding(.vertical, 8)
            PanelDivider(color: Pluvia.borderDefault.opacity(0.2))
                .padding(.horizontal, 20)
                .padding(.vertical, 8)
            content()
        }
        .padding(.top, 16)
        .padding(.bottom, 8)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(Pluvia.surfaceElevated, in: RoundedRectangle(cornerRadius: 20))
    }
}

/// `SettingsMenuLink` from compose-settings, in `settingsTileColors()`.
private struct SettingsItem: View {
    let title: LocalizedStringKey
    let subtitle: String?
    var icon: String?
    var destructive = false
    var action: (() -> Void)?

    var body: some View {
        Button { action?() } label: {
            HStack(spacing: 16) {
                if let icon {
                    Image(systemName: icon)
                        .font(.system(size: 18))
                        .foregroundStyle(destructive ? Pluvia.accentDanger : Scheme.onSurfaceVariant)
                        .frame(width: 24)
                }
                VStack(alignment: .leading, spacing: 2) {
                    Text(title)
                        .textStyle(.bodyLarge)
                        .foregroundStyle(destructive ? Pluvia.accentDanger : Scheme.onSurface)
                    if let subtitle {
                        Text(subtitle)
                            .textStyle(.bodyMedium)
                            .foregroundStyle(Pluvia.textMuted)
                    }
                }
                Spacer(minLength: 0)
            }
            .padding(.horizontal, 20)
            .padding(.vertical, 14)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .disabled(action == nil)
    }
}

/// `SettingsSwitch`.
private struct SettingsToggle: View {
    let title: LocalizedStringKey
    let subtitle: LocalizedStringKey?
    @Binding var isOn: Bool

    var body: some View {
        Toggle(isOn: $isOn) {
            VStack(alignment: .leading, spacing: 2) {
                Text(title).textStyle(.bodyLarge).foregroundStyle(Scheme.onSurface)
                if let subtitle {
                    Text(subtitle).textStyle(.bodyMedium).foregroundStyle(Pluvia.textMuted)
                }
            }
        }
        .tint(Pluvia.accentCyan)
        .padding(.horizontal, 20)
        .padding(.vertical, 14)
    }
}

/// `SettingsListDropdown` for the download speed.
private struct SettingsPicker: View {
    let title: LocalizedStringKey
    let subtitle: LocalizedStringKey
    @Binding var selection: DownloadSpeed

    var body: some View {
        HStack {
            VStack(alignment: .leading, spacing: 2) {
                Text(title).textStyle(.bodyLarge).foregroundStyle(Scheme.onSurface)
                Text(subtitle).textStyle(.bodyMedium).foregroundStyle(Pluvia.textMuted)
            }
            Spacer()
            Picker(title, selection: $selection) {
                ForEach(DownloadSpeed.allCases, id: \.self) { speed in
                    Text(speed.label).tag(speed)
                }
            }
            .tint(Pluvia.accentCyan)
        }
        .padding(.horizontal, 20)
        .padding(.vertical, 10)
    }
}

/// "Libraries Used".
enum Licenses {
    struct Item { let name: String; let detail: String }

    static let all: [Item] = [
        Item(name: "GameNative", detail: "GPL-3.0 — the app this is a port of, and its download engine (gn-download)"),
        Item(name: "Zstandard", detail: "BSD — Meta Platforms, Inc."),
        Item(name: "Bricolage Grotesque", detail: "SIL Open Font License 1.1 — Mathieu Triay"),
        Item(name: "reqwest, tokio, rustls, flate2, lzma-rs, ruzstd", detail: "MIT / Apache-2.0 — the Rust crates the download engine is built on"),
        Item(name: "SteamKit / JavaSteam", detail: "LGPL-2.1 / MIT — the reference for the Steam client protocol"),
        Item(name: "Legendary, gogdl, nile", detail: "GPL-3.0 — the references for the Epic, GOG and Amazon flows"),
    ]
}
