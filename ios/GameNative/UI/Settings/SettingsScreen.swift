import SwiftUI

/// `SettingsScreen`: a header with the back button, then one elevated card
/// per section, each led by a tinted icon tile.
struct SettingsScreen: View {
    let onBack: () -> Void
    let onSignIn: () -> Void

    @State private var session = SteamSession.shared
    @State private var prefs = Prefs.shared
    @State private var confirmSignOut = false
    @Environment(\.openURL) private var openURL

    var body: some View {
        ZStack {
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
                                             destructive: true) { confirmSignOut = true }
                            } else {
                                SettingsItem(title: "steam_sign_in", subtitle: String(localized: "library_source_not_logged_in_steam"),
                                             icon: "rectangle.portrait.and.arrow.forward", action: onSignIn)
                            }
                        }
                        SettingsSection(title: "settings_interface_title", icon: "paintpalette.fill",
                                        tint: Pluvia.accentPurple) {
                            SettingsToggle(title: "settings_download_wifi_only",
                                           subtitle: "settings_download_wifi_only_subtitle",
                                           isOn: $prefs.downloadOnWifiOnly)
                        }
                        SettingsSection(title: "settings_info_title", icon: "info.circle.fill", tint: Pluvia.accentSuccess) {
                            SettingsItem(title: "settings_version", subtitle: Bundle.main.version, icon: "number")
                            SettingsItem(title: "settings_source_code", subtitle: String(localized: "settings_source_code_subtitle"),
                                         icon: "chevron.left.forwardslash.chevron.right") { open(AppLinks.sourceCode) }
                            SettingsItem(title: "settings_based_on", subtitle: String(localized: "settings_based_on_subtitle"),
                                         icon: "heart.fill") { open(AppLinks.upstream) }
                            SettingsItem(title: "login_privacy_policy", subtitle: nil, icon: "hand.raised.fill") {
                                open(AppLinks.privacyPolicy)
                            }
                        }
                        Spacer().frame(height: 32)
                    }
                    .padding(.horizontal, 16)
                }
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
    let subtitle: LocalizedStringKey
    @Binding var isOn: Bool

    var body: some View {
        Toggle(isOn: $isOn) {
            VStack(alignment: .leading, spacing: 2) {
                Text(title).textStyle(.bodyLarge).foregroundStyle(Scheme.onSurface)
                Text(subtitle).textStyle(.bodyMedium).foregroundStyle(Pluvia.textMuted)
            }
        }
        .tint(Pluvia.accentCyan)
        .padding(.horizontal, 20)
        .padding(.vertical, 14)
    }
}
