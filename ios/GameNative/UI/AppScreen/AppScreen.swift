import AVFoundation
import SwiftUI

/// `AppScreenContent` for a Steam game: a full-bleed hero carousel of store
/// media with parallax, the title and an action bar laid over it, and the
/// details below on the plain background.
struct AppScreen: View {
    let game: LibraryGame
    let onBack: () -> Void

    @State private var downloads = DownloadManager.shared
    @State private var network = NetworkMonitor.shared
    @State private var prefs = Prefs.shared
    @State private var store: StoreDetails
    @State private var heroPage = 0
    @State private var fullscreenPage: Int?
    @State private var optionsVisible = false
    @State private var scrollOffset: CGFloat = 0
    @State private var dialog: Dialog?
    @State private var achievements: [Achievement] = []

    @Environment(\.windowSize) private var window
    @Environment(\.safeInsets) private var insets
    @Environment(\.openURL) private var openURL

    private enum Dialog: Identifiable {
        case uninstall, cancelDownload, launchFailed(String)
        var id: String {
            switch self {
            case .uninstall: "uninstall"
            case .cancelDownload: "cancel"
            case .launchFailed(let message): message
            }
        }
    }

    init(game: LibraryGame, onBack: @escaping () -> Void) {
        self.game = game
        self.onBack = onBack
        _store = State(initialValue: StoreDetailsService.cached(game.id) ?? StoreDetailsService.local(game))
    }

    // MARK: Download state (DownloadDisplayDetails)

    private var item: DownloadItem? { downloads.item(game.id) }
    private var isInstalled: Bool { downloads.isInstalled(game.id) }
    private var isDownloading: Bool { item?.status == .downloading }
    private var hasPartialDownload: Bool {
        guard let status = item?.status else { return false }
        return status == .paused || status == .resumable || status == .failed
    }
    private var progress: Double { item?.progress?.fraction ?? 0 }
    private var downloadAllowed: Bool { !prefs.downloadOnWifiOnly || network.hasWifiOrEthernet }
    private var isPortrait: Bool { window.height >= window.width }

    private var heroMedia: [HeroMedia] {
        var media: [HeroMedia] = []
        if let hero = game.heroURL { media.append(.image(hero, fallback: game.headerURL)) }
        media += store.videos.map { .video($0) }
        media += store.screenshots.map { .image($0, fallback: nil) }
        return media
    }

    var body: some View {
        ZStack {
            Scheme.background.ignoresSafeArea()
            ScrollView {
                VStack(spacing: 0) {
                    hero
                    details
                }
                .background(GeometryReader { proxy in
                    Color.clear.preference(key: ScrollOffsetKey.self,
                                           value: -proxy.frame(in: .named("appScroll")).minY)
                })
            }
            .coordinateSpace(name: "appScroll")
            .onPreferenceChange(ScrollOffsetKey.self) { scrollOffset = $0 }
            .ignoresSafeArea(edges: .top)

            GameOptionsPanel(isOpen: optionsVisible, onDismiss: { optionsVisible = false },
                             sections: optionSections)

            VStack {
                Spacer()
                GamepadActionBar(actions: [
                    .init(button: .start, label: isInstalled ? "run_app" : isDownloading ? "pause_download"
                          : hasPartialDownload ? "resume_download" : "install_app"),
                    .init(button: .select, label: "options"),
                    .init(button: .b, label: "back"),
                ])
                .opacity(optionsVisible ? 0 : 1)
            }
            if let dialog { dialogView(dialog) }
            if let page = fullscreenPage {
                FullscreenStoreMedia(media: heroMedia, page: page, gameName: game.name) { last in
                    heroPage = last
                    fullscreenPage = nil
                }
                .transition(.opacity)
            }
        }
        .onControllerButton { button in
            switch button {
            case .start, .a:
                guard !optionsVisible, dialog == nil else { return }
                if isDownloading { downloads.pause(game.id) }
                else if hasPartialDownload { downloads.resume(game.id) }
                else if primaryEnabled { onPrimary() }
            case .select: optionsVisible.toggle()
            case .b:
                if dialog != nil { dialog = nil }
                else if fullscreenPage != nil { fullscreenPage = nil }
                else if optionsVisible { optionsVisible = false }
                else { onBack() }
            default: break
            }
        }
        .task {
            store = await StoreDetailsService.load(game)
            if let appID = game.steamAppID, let loaded = await SteamSession.shared.achievements(appID: appID) {
                achievements = loaded
            }
        }
    }

    // MARK: - Hero

    private var hero: some View {
        heroOverlay
            .frame(maxWidth: .infinity, alignment: .leading)
            .background {
                ZStack(alignment: .top) {
                    heroPager
                        .offset(y: max(0, scrollOffset) * 0.5)
                    LinearGradient(colors: [.clear, .black.opacity(0.3), .black.opacity(0.85)],
                                   startPoint: .top, endPoint: .bottom)
                    LinearGradient(colors: [.black.opacity(0.5), .black.opacity(0.15), .clear],
                                   startPoint: .top, endPoint: .bottom)
                        .frame(height: 120)
                }
                .clipped()
            }
            .overlay(alignment: .topLeading) {
                ActionIconButton(icon: "arrow.left", label: "back", action: onBack)
                    .padding(16)
                    .padding(.top, insets.top)
                    .padding(.leading, insets.leading)
            }
            .overlay(alignment: .topTrailing) {
                if !heroMedia.isEmpty {
                    HStack(spacing: 8) {
                        if heroMedia.count > 1 {
                            Text("library_store_media_page \(heroPage + 1) \(heroMedia.count)")
                                .textStyle(.labelSmall)
                                .foregroundStyle(.white)
                                .padding(.horizontal, 9)
                                .padding(.vertical, 5)
                                .background(.black.opacity(0.62), in: RoundedRectangle(cornerRadius: 10))
                        }
                        Button { fullscreenPage = heroPage } label: {
                            Image(systemName: "arrow.up.left.and.arrow.down.right")
                                .font(.system(size: 16, weight: .semibold))
                                .foregroundStyle(.white)
                                .frame(width: 40, height: 40)
                                .background(.black.opacity(0.62), in: Circle())
                        }
                        .accessibilityLabel(Text("library_store_media_fullscreen"))
                    }
                    .padding(16)
                    .padding(.top, insets.top)
                    .padding(.trailing, insets.trailing)
                }
            }
    }

    @ViewBuilder private var heroPager: some View {
        let media = heroMedia
        if media.isEmpty {
            LinearGradient(colors: [Scheme.primary, Scheme.primaryContainer], startPoint: .top, endPoint: .bottom)
        } else {
            TabView(selection: $heroPage) {
                ForEach(Array(media.enumerated()), id: \.offset) { index, item in
                    StoreMediaPage(media: item,
                                   active: fullscreenPage == nil && index == heroPage && scrollOffset < 300,
                                   muted: true, autoplay: network.hasWifiOrEthernet, fit: false)
                        .tag(index)
                }
            }
            .tabViewStyle(.page(indexDisplayMode: .never))
        }
    }

    private var heroOverlay: some View {
        VStack(alignment: .leading, spacing: 0) {
            Text(game.name)
                .textStyle(.headlineMedium, weight: .bold)
                .foregroundStyle(.white)
                .lineLimit(2)
                .shadow(color: .black.opacity(0.6), radius: 4, y: 2)
            Text("\(developer) • \(releaseYear)")
                .textStyle(.bodyMedium)
                .foregroundStyle(.white.opacity(0.85))
            Spacer().frame(height: 16)
            actionBar
        }
        .padding(.top, 128 + insets.top)
        .padding(.leading, 20 + insets.leading)
        .padding(.trailing, 20 + insets.trailing)
        .padding(.bottom, 16)
    }

    private var actionBar: some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack(spacing: 12) {
                if isDownloading || hasPartialDownload {
                    PrimaryActionButton(text: isDownloading ? "pause_download" : "resume_download",
                                        enabled: isDownloading || downloadAllowed,
                                        isInstalled: false, isDownloading: isDownloading,
                                        progress: progress) {
                        if isDownloading { downloads.pause(game.id) } else { downloads.resume(game.id) }
                    }
                } else {
                    PrimaryActionButton(text: primaryLabel, enabled: primaryEnabled,
                                        isInstalled: isInstalled, isDownloading: false, progress: 0,
                                        action: onPrimary)
                }

                if isDownloading && !isPortrait {
                    downloadText.padding(.horizontal, 8)
                }
                Spacer(minLength: 0)

                ActionIconButton(icon: "gearshape.fill", label: "options") { optionsVisible = true }
                if isInstalled || hasPartialDownload {
                    ActionIconButton(icon: "trash.fill", label: isInstalled ? "uninstall" : "delete_app") {
                        dialog = isInstalled ? .uninstall : .cancelDownload
                    }
                }
            }
            if isDownloading && isPortrait {
                downloadText.padding(.top, 8)
            }
            if case .failed = item?.status, let message = item?.message {
                Text(message)
                    .textStyle(.bodySmall)
                    .foregroundStyle(.white.opacity(0.8))
                    .padding(.top, 8)
            }
        }
        .padding(12)
        .background(.black.opacity(0.5), in: RoundedRectangle(cornerRadius: 12))
    }

    private var downloadText: some View {
        let progress = item?.progress
        let sizeText: String = {
            guard let progress, progress.bytesTotal > 0 else {
                return progress?.stage ?? String(localized: "downloading")
            }
            return "\(ByteFormat.string(progress.bytesDone)) / \(ByteFormat.string(progress.bytesTotal))"
        }()
        let etaText: String? = progress?.secondsRemaining.map {
            let seconds = Int($0)
            return String(localized: "download_time_left \(seconds / 60) \(seconds % 60)")
        }
        return Group {
            if isPortrait {
                HStack {
                    Text(sizeText).textStyle(.bodySmall).foregroundStyle(.white.opacity(0.9))
                    Spacer()
                    if let etaText { Text(etaText).textStyle(.labelSmall).foregroundStyle(.white.opacity(0.65)) }
                }
            } else {
                VStack(alignment: .leading) {
                    Text(sizeText).textStyle(.bodySmall).foregroundStyle(.white.opacity(0.9))
                    if let etaText { Text(etaText).textStyle(.labelSmall).foregroundStyle(.white.opacity(0.65)) }
                }
            }
        }
        .lineLimit(1)
    }

    private var primaryLabel: LocalizedStringKey {
        if isInstalled { return "run_app" }
        if !network.hasInternet { return "library_need_internet" }
        if !network.hasWifiOrEthernet && prefs.downloadOnWifiOnly { return "library_wifi_only_enabled" }
        return "install_app"
    }

    private var primaryEnabled: Bool {
        isInstalled || (downloadAllowed && network.hasInternet && Stores.store(game.source).isLoggedIn)
    }

    private func onPrimary() {
        if isInstalled {
            play()
        } else {
            downloads.download(game)
        }
    }

    private func play() {
        guard let installed = downloads.installedGame(game) else { return }
        guard let launcher = GameLaunch.launcher else {
            dialog = .launchFailed(GameLaunchError.unavailable.localizedDescription)
            return
        }
        prefs.lastPlayed[game.id] = Date()
        Task {
            do {
                try await launcher.launch(installed)
            } catch {
                dialog = .launchFailed(error.localizedDescription)
            }
        }
    }

    // MARK: - Details

    private var developer: String {
        game.developer ?? store.developer ?? String(localized: "library_compatibility_unknown")
    }

    private var releaseYear: String {
        if let date = releaseDateValue { return date.formatted(.dateTime.year()) }
        // The store writes its date as text ("25 Jan, 2018"); the year is the
        // four digits in it.
        guard let text = store.releaseDate,
              let match = text.range(of: #"\d{4}"#, options: .regularExpression) else { return "" }
        return String(text[match])
    }

    private var releaseDateValue: Date? { game.releaseDate }

    private var details: some View {
        VStack(alignment: .leading, spacing: 0) {
            if store.hasOverview {
                StoreDetailsSection(details: store)
                Spacer().frame(height: 22)
            }

            Text("game_information")
                .textStyle(.titleMedium, weight: .semibold)
                .foregroundStyle(Scheme.onSurface)
                .padding(.bottom, 12)

            HStack(spacing: 12) {
                InfoCard(label: "status",
                         value: String(localized: isInstalled ? "installed" : isDownloading ? "installing" : "not_installed"),
                         statusColor: isInstalled ? Pluvia.statusInstalled : isDownloading ? Scheme.tertiary : nil)
                InfoCard(label: "size", value: sizeText)
            }
            .fixedSize(horizontal: false, vertical: true)
            Spacer().frame(height: 10)
            HStack(spacing: 12) {
                InfoCard(label: "developer", value: developer)
                InfoCard(label: "release_date",
                         value: releaseDateValue?.formatted(.dateTime.month(.abbreviated).day(.twoDigits).year())
                            ?? store.releaseDate ?? String(localized: "library_compatibility_unknown"))
            }
            .fixedSize(horizontal: false, vertical: true)
            if isInstalled {
                Spacer().frame(height: 10)
                InfoCard(label: "location",
                         value: "Files › \(Bundle.main.displayName) › \(game.source.installRoot)/\(downloads.folder(for: game).lastPathComponent)")
            }
            if let last = prefs.lastPlayed[game.id] {
                Spacer().frame(height: 10)
                InfoCard(label: "last_played", value: last.formatted(.relative(presentation: .named)))
            }
            if !achievements.isEmpty {
                AchievementsSection(achievements: achievements)
            }
        }
        .padding(20)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(Scheme.background)
    }

    /// The store's page for this game, where it has one.
    private var storePage: URL? {
        switch game.source {
        case .steam: URL(string: "https://store.steampowered.com/app/\(game.gameId)")
        case .gog: game.extra["slug"].flatMap { URL(string: "https://www.gog.com/game/\($0)") }
        case .epic: URL(string: "https://store.epicgames.com/browse?q=\(game.name.addingPercentEncoding(withAllowedCharacters: .urlQueryAllowed) ?? "")")
        case .amazon: URL(string: "https://gaming.amazon.com/home")
        case .custom: nil
        }
    }

    private var sizeText: String {
        if isInstalled, let size = downloads.installs[game.id]?.sizeBytes, size > 0 {
            return ByteFormat.string(size)
        }
        if let size = game.installBytes, size > 0 { return ByteFormat.string(size) }
        return String(localized: "library_compatibility_unknown")
    }

    // MARK: - Options

    private var optionSections: [GameOptionSection] {
        let isFavorite = prefs.favorites.contains(game.id)
        var quick: [GameOption] = [
            GameOption(title: isFavorite ? "option_remove_from_favorites" : "option_add_to_favorites",
                       icon: isFavorite ? "star.fill" : "star") { prefs.toggleFavorite(game.id) },
        ]
        if let page = storePage {
            quick.append(GameOption(title: "option_open_store_page", icon: "arrow.up.right.square") { openURL(page) })
        }
        var management: [GameOption] = []
        if isInstalled {
            if let files = URL(string: "shareddocuments://" + downloads.folder(for: game).path) {
                quick.append(GameOption(title: "option_open_install_folder", icon: "folder") { openURL(files) })
            }
            if game.source != .custom {
                management.append(GameOption(title: "option_verify_files", icon: "checkmark.shield") {
                    downloads.verify(game)
                })
            }
            management.append(GameOption(title: "uninstall", icon: "trash", isDestructive: true) {
                dialog = .uninstall
            })
        }
        return [GameOptionSection(title: "game_options_quick_actions", options: quick),
                GameOptionSection(title: "game_options_game_management", options: management)]
    }

    @ViewBuilder private func dialogView(_ dialog: Dialog) -> some View {
        switch dialog {
        case .uninstall:
            MessageDialog(title: "uninstall", message: String(localized: "uninstall_confirm \(game.name)"),
                          confirm: "uninstall", dismiss: "cancel", destructive: true,
                          onConfirm: {
                              downloads.uninstall(game)
                              self.dialog = nil
                          },
                          onDismiss: { self.dialog = nil })
        case .cancelDownload:
            MessageDialog(title: "cancel_download_prompt_title",
                          message: String(localized: "downloads_cancel_confirm \(game.name)"),
                          confirm: "yes", dismiss: "no", destructive: true,
                          onConfirm: {
                              downloads.cancel(game.id)
                              self.dialog = nil
                          },
                          onDismiss: { self.dialog = nil })
        case .launchFailed(let message):
            MessageDialog(title: "run_app", message: message, confirm: "ok",
                          onConfirm: { self.dialog = nil }, onDismiss: { self.dialog = nil })
        }
    }
}

private struct ScrollOffsetKey: PreferenceKey {
    static let defaultValue: CGFloat = 0
    static func reduce(value: inout CGFloat, nextValue: () -> CGFloat) { value = nextValue() }
}

/// `PrimaryActionButton`: Play (green), Install (blue) or the download's
/// pause-and-progress (cyan).
private struct PrimaryActionButton: View {
    let text: LocalizedStringKey
    let enabled: Bool
    let isInstalled: Bool
    let isDownloading: Bool
    let progress: Double
    let action: () -> Void

    private var color: Color {
        isDownloading ? Pluvia.statusDownloading : isInstalled ? Pluvia.statusInstalled : Pluvia.statusAvailable
    }

    var body: some View {
        Button(action: action) {
            Group {
                if isDownloading {
                    HStack(spacing: 8) {
                        Image(systemName: "pause.fill").font(.system(size: 14))
                        ZStack(alignment: .leading) {
                            Capsule().fill(.white.opacity(0.3))
                            Capsule().fill(.white).frame(width: 80 * progress)
                        }
                        .frame(width: 80, height: 4)
                        Text("\(Int((progress * 100).rounded()))%")
                            .textStyle(.titleSmall, weight: .bold)
                            .monospacedDigit()
                            .frame(width: 40, alignment: .trailing)
                    }
                    .animation(.linear(duration: 0.2), value: progress)
                } else {
                    HStack(spacing: 10) {
                        Image(systemName: isInstalled ? "play.fill" : "icloud.and.arrow.down.fill")
                            .font(.system(size: 20))
                        Text(text).textStyle(.titleMedium, weight: .bold)
                    }
                }
            }
            .foregroundStyle(.white)
            .lineLimit(1)
            .padding(.horizontal, 24)
            .padding(.vertical, 14)
            .frame(minHeight: 52)
            .background(enabled ? color : color.opacity(0.5), in: RoundedRectangle(cornerRadius: 8))
        }
        .buttonStyle(PressScaleStyle(scale: 1.04))
        .disabled(!enabled)
    }
}

/// `ActionIconButton`: a 48pt translucent square on the hero.
private struct ActionIconButton: View {
    let icon: String
    let label: LocalizedStringKey
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            Image(systemName: icon)
                .font(.system(size: 20, weight: .semibold))
                .foregroundStyle(.white)
                .frame(width: 48, height: 48)
                .background(.white.opacity(0.1), in: RoundedRectangle(cornerRadius: 8))
        }
        .buttonStyle(PressScaleStyle(scale: 1.1))
        .accessibilityLabel(Text(label))
    }
}

/// `StoreDetailsSection`: "About This Game", collapsed until tapped, holding
/// the review card, the description and the genre chips.
private struct StoreDetailsSection: View {
    let details: StoreDetails
    @State private var expanded = false

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            Button { withAnimation(.easeInOut(duration: 0.2)) { expanded.toggle() } } label: {
                HStack {
                    Text("recommended_about_heading")
                        .textStyle(.titleSmall, weight: .semibold)
                        .foregroundStyle(Scheme.onSurface)
                    Spacer()
                    Image(systemName: expanded ? "chevron.up" : "chevron.down")
                        .foregroundStyle(Scheme.onSurfaceVariant)
                }
                .padding(.vertical, 8)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)

            if expanded {
                if let percentage = details.reviewPercentage {
                    reviewCard(percentage).padding(.top, 4)
                }
                if !details.description.isEmpty {
                    Text(details.description)
                        .textStyle(.bodyMedium)
                        .foregroundStyle(Scheme.onSurfaceVariant)
                        .padding(.top, details.reviewPercentage == nil ? 4 : 12)
                }
                if !details.tags.isEmpty {
                    FlowLayout(spacing: 8, lineSpacing: 8) {
                        ForEach(details.tags, id: \.self) { tag in
                            Text(tag)
                                .textStyle(.labelMedium)
                                .foregroundStyle(Scheme.onSecondaryContainer)
                                .padding(.horizontal, 11)
                                .padding(.vertical, 6)
                                .background(Scheme.secondaryContainer, in: Capsule())
                        }
                    }
                    .padding(.top, 12)
                }
            }
        }
    }

    /// Steam's own wording for a score, as GameNative maps it.
    private static func summary(_ percentage: Int) -> LocalizedStringKey {
        switch percentage {
        case 95...: "review_overwhelmingly_positive"
        case 80...: "review_very_positive"
        case 70...: "review_mostly_positive"
        case 40...: "review_mixed"
        case 20...: "review_mostly_negative"
        default: "review_overwhelmingly_negative"
        }
    }

    private func reviewCard(_ percentage: Int) -> some View {
        let color: Color = percentage >= 70 ? Color(hex: 0x4CAF50) : percentage >= 40 ? Color(hex: 0xB9A074) : Pluvia.accentDanger
        return HStack(spacing: 12) {
            Text("\(percentage)%")
                .textStyle(.titleMedium, weight: .bold)
                .foregroundStyle(color)
                .padding(.horizontal, 12)
                .padding(.vertical, 8)
                .background(color.opacity(0.15), in: RoundedRectangle(cornerRadius: 9))
            VStack(alignment: .leading) {
                Text(details.reviewSummary.map { LocalizedStringKey($0) } ?? Self.summary(percentage))
                    .textStyle(.bodyMedium, weight: .semibold)
                    .foregroundStyle(Scheme.onSurface)
                if let count = details.reviewCount {
                    Text("recommended_review_count \(count.formatted())")
                        .textStyle(.bodySmall)
                        .foregroundStyle(Scheme.onSurfaceVariant)
                }
            }
            Spacer(minLength: 0)
        }
        .padding(14)
        .background(Scheme.surfaceContainerHigh, in: RoundedRectangle(cornerRadius: 14))
    }
}
