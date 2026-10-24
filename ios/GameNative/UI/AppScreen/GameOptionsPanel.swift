import AVFoundation
import SwiftUI

struct GameOption: Identifiable {
    let title: LocalizedStringKey
    let icon: String
    var isDestructive = false
    let action: () -> Void
    let id = UUID()
}

struct GameOptionSection: Identifiable {
    let title: LocalizedStringKey
    let options: [GameOption]
    let id = UUID()
}

/// `GameOptionsPanel`: "Game Options", grouped, sliding in from the right.
struct GameOptionsPanel: View {
    let isOpen: Bool
    let onDismiss: () -> Void
    let sections: [GameOptionSection]

    @Environment(\.windowSize) private var window

    var body: some View {
        ZStack(alignment: .trailing) {
            if isOpen {
                Color.black.opacity(0.5)
                    .ignoresSafeArea()
                    .onTapGesture(perform: onDismiss)
                    .transition(.opacity)
                ScrollView {
                    VStack(alignment: .leading, spacing: 0) {
                        Text("game_options_title")
                            .textStyle(.headlineSmall, weight: .bold)
                            .foregroundStyle(Scheme.onSurface)
                            .padding(.horizontal, 24)
                            .padding(.vertical, 8)
                        Spacer().frame(height: 16)
                        ForEach(sections.filter { !$0.options.isEmpty }) { section in
                            Text(section.title)
                                .textStyle(.labelMedium, weight: .semibold)
                                .foregroundStyle(Scheme.primary)
                                .padding(.horizontal, 24)
                                .padding(.vertical, 8)
                            ForEach(section.options) { option in
                                Button {
                                    option.action()
                                    onDismiss()
                                } label: {
                                    HStack(spacing: 16) {
                                        Image(systemName: option.icon)
                                            .font(.system(size: 20))
                                            .frame(width: 24, height: 24)
                                            .foregroundStyle(option.isDestructive ? Pluvia.accentDanger : Scheme.onSurfaceVariant)
                                        Text(option.title)
                                            .textStyle(.bodyLarge)
                                            .foregroundStyle(option.isDestructive ? Pluvia.accentDanger : Scheme.onSurface)
                                        Spacer(minLength: 0)
                                    }
                                    .padding(.horizontal, 16)
                                    .padding(.vertical, 14)
                                    .contentShape(RoundedRectangle(cornerRadius: 12))
                                }
                                .buttonStyle(PressScaleStyle(scale: 1.02))
                                .padding(.horizontal, 16)
                                .padding(.vertical, 2)
                            }
                            PanelDivider(color: Scheme.outlineVariant.opacity(0.5))
                                .padding(.horizontal, 24)
                                .padding(.vertical, 8)
                            Spacer().frame(height: 8)
                        }
                    }
                    .padding(.vertical, 24)
                    .safeAreaPadding(.top)
                }
                .frame(width: adaptivePanelWidth(360, in: window))
                .frame(maxHeight: .infinity)
                .background(
                    LinearGradient(colors: [Scheme.surface.opacity(0.95), Scheme.surface],
                                   startPoint: .leading, endPoint: .trailing)
                        .ignoresSafeArea()
                )
                .transition(.move(edge: .trailing).combined(with: .opacity))
            }
        }
        .animation(isOpen ? .mediumBouncy : .panelOut, value: isOpen)
    }
}

// MARK: - Store media

enum HeroMedia: Equatable {
    case image(URL, fallback: URL?)
    case video(URL)
}

/// `StoreMediaPage`: one page of the hero carousel.
struct StoreMediaPage: View {
    let media: HeroMedia
    let active: Bool
    let muted: Bool
    let autoplay: Bool
    let fit: Bool

    var body: some View {
        ZStack {
            Color.black
            switch media {
            case .image(let url, let fallback):
                RemoteImage([url, fallback], contentMode: fit ? .fit : .fill, maxPixel: 1600) {
                    ProgressView().tint(.white)
                }
            case .video(let url):
                VideoHero(url: url, playing: active && autoplay, muted: muted, fit: fit)
            }
        }
        .clipped()
    }
}

/// `VideoHero`: a muted, looping trailer that plays only on the visible page.
struct VideoHero: UIViewRepresentable {
    let url: URL
    let playing: Bool
    let muted: Bool
    let fit: Bool

    func makeUIView(context: Context) -> PlayerView {
        let view = PlayerView()
        let player = AVQueuePlayer()
        context.coordinator.looper = AVPlayerLooper(player: player, templateItem: AVPlayerItem(url: url))
        view.playerLayer.player = player
        view.backgroundColor = .black
        return view
    }

    func updateUIView(_ view: PlayerView, context: Context) {
        view.playerLayer.videoGravity = fit ? .resizeAspect : .resizeAspectFill
        guard let player = view.playerLayer.player else { return }
        player.isMuted = muted
        if playing { player.play() } else { player.pause() }
    }

    static func dismantleUIView(_ view: PlayerView, coordinator: Coordinator) {
        view.playerLayer.player?.pause()
        coordinator.looper = nil
    }

    func makeCoordinator() -> Coordinator { Coordinator() }

    final class Coordinator {
        var looper: AVPlayerLooper?
    }

    final class PlayerView: UIView {
        override static var layerClass: AnyClass { AVPlayerLayer.self }
        var playerLayer: AVPlayerLayer { layer as! AVPlayerLayer }
    }
}

/// `FullscreenStoreMediaDialog`.
struct FullscreenStoreMedia: View {
    let media: [HeroMedia]
    @State var page: Int
    let gameName: String
    let onDismiss: (Int) -> Void

    var body: some View {
        ZStack {
            Color.black.ignoresSafeArea()
            TabView(selection: $page) {
                ForEach(Array(media.enumerated()), id: \.offset) { index, item in
                    StoreMediaPage(media: item, active: index == page, muted: false, autoplay: true, fit: true)
                        .tag(index)
                }
            }
            .tabViewStyle(.page(indexDisplayMode: .never))
            .ignoresSafeArea()

            VStack {
                HStack {
                    circleButton("xmark", label: "library_store_media_close") { onDismiss(page) }
                    Spacer()
                    Text("library_store_media_page \(page + 1) \(media.count)")
                        .textStyle(.labelMedium)
                        .foregroundStyle(.white)
                        .padding(.horizontal, 12)
                        .padding(.vertical, 7)
                        .background(.black.opacity(0.62), in: RoundedRectangle(cornerRadius: 10))
                }
                .padding(.horizontal, 12)
                .padding(.vertical, 8)
                Spacer()
            }
            HStack {
                if page > 0 {
                    circleButton("chevron.left", label: "library_store_media_previous") {
                        withAnimation { page -= 1 }
                    }
                }
                Spacer()
                if page < media.count - 1 {
                    circleButton("chevron.right", label: "library_store_media_next") {
                        withAnimation { page += 1 }
                    }
                }
            }
            .padding(12)
        }
    }

    private func circleButton(_ icon: String, label: LocalizedStringKey, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Image(systemName: icon)
                .font(.system(size: 17, weight: .semibold))
                .foregroundStyle(.white)
                .frame(width: 48, height: 48)
                .background(.black.opacity(0.62), in: Circle())
        }
        .accessibilityLabel(Text(label))
    }
}
