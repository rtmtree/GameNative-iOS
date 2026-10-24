import SwiftUI

/// `LibraryListPane`: the adaptive grid for hero and capsule, one column for
/// list, scrolling under the tab bar. Shows a skeleton while the first read
/// is in flight.
struct LibraryListPane: View {
    let items: [LibraryItem]
    let paneType: PaneType
    let isLoading: Bool
    var focusedID: String?
    var onColumns: (Int) -> Void = { _ in }
    let onNavigate: (LibraryItem) -> Void
    let onRefresh: () async -> Void

    @Environment(\.windowWidthClass) private var widthClass

    /// How many columns the adaptive grid lays out at this width.
    private func columnCount(width: CGFloat) -> Int {
        let spacing = widthClass.gridSpacing
        let minimum: CGFloat = switch paneType {
        case .gridHero: widthClass == .compact ? 160 : (widthClass == .medium ? 180 : 200)
        case .gridCapsule: widthClass == .expanded ? 150 : 130
        default: .infinity
        }
        guard minimum.isFinite else { return 1 }
        let available = width - widthClass.horizontalPadding * 2
        return max(1, Int((available + spacing) / (minimum + spacing)))
    }

    private var columns: [GridItem] {
        let spacing = widthClass.gridSpacing
        switch paneType {
        case .gridHero:
            let min: CGFloat = widthClass == .compact ? 160 : (widthClass == .medium ? 180 : 200)
            return [GridItem(.adaptive(minimum: min), spacing: spacing)]
        case .gridCapsule:
            return [GridItem(.adaptive(minimum: widthClass == .expanded ? 150 : 130), spacing: spacing)]
        default:
            return [GridItem(.flexible())]
        }
    }

    var body: some View {
        ScrollViewReader { proxy in
        ScrollView {
            LazyVGrid(columns: columns, spacing: 0) {
                if items.isEmpty && isLoading {
                    ForEach(0..<12, id: \.self) { _ in GameSkeletonLoader(paneType: paneType) }
                } else {
                    ForEach(items) { item in
                        Button { onNavigate(item) } label: {
                            if paneType == .list {
                                ListViewCard(item: item)
                            } else {
                                GridViewCard(item: item, paneType: paneType)
                            }
                        }
                        .buttonStyle(PressScaleStyle(scale: paneType == .list ? 1.015 : 1.03))
                        .focusRing(item.id == focusedID, cornerRadius: paneType == .list ? 14 : 12)
                        .scaleEffect(item.id == focusedID ? (paneType == .list ? 1.015 : 1.03) : 1)
                        .id(item.id)
                        .contextMenu { FavoriteMenuItem(id: item.id) }
                    }
                }
            }
            .padding(.top, 80)
            .padding(.horizontal, widthClass.horizontalPadding)
            .padding(.bottom, 24)
            .animation(.easeOut(duration: 0.3), value: items.map(\.id))
        }
        .scrollIndicators(.automatic)
        .refreshable { await onRefresh() }
        .onChange(of: focusedID) { _, id in
            if let id { withAnimation { proxy.scrollTo(id, anchor: .center) } }
        }
        }
        .background(GeometryReader { geometry in
            Color.clear
                .onAppear { onColumns(columnCount(width: geometry.size.width)) }
                .onChange(of: geometry.size.width) { _, width in onColumns(columnCount(width: width)) }
        })
    }
}

/// The context-menu entry GameNative puts on the X button.
struct FavoriteMenuItem: View {
    let id: String
    @State private var prefs = Prefs.shared

    var body: some View {
        let isFavorite = prefs.favorites.contains(id)
        Button {
            prefs.toggleFavorite(id)
        } label: {
            Label(isFavorite ? "option_remove_from_favorites" : "option_add_to_favorites",
                  systemImage: isFavorite ? "star.slash" : "star")
        }
    }
}

/// `LibraryCarouselPane`: tilted 2:3 covers that snap to the centre, over a
/// blurred backdrop of whichever game has settled there.
struct LibraryCarouselPane: View {
    let items: [LibraryItem]
    /// The centred card, which a controller's left and right move.
    @Binding var centered: String?
    let onNavigate: (LibraryItem) -> Void

    @Environment(\.windowSize) private var window
    @State private var backdrop: LibraryItem?

    var body: some View {
        GeometryReader { geometry in
            let isLandscape = geometry.size.width > geometry.size.height
            let available = (geometry.size.height - 64 - 32) * (isLandscape ? 1 : 0.5)
            let cardHeight = max(160, available - 32)
            let cardWidth = cardHeight * 2 / 3
            ZStack {
                LibraryDynamicBackdrop(item: backdrop)
                if items.isEmpty {
                    Text("library_no_items")
                        .textStyle(.bodyLarge)
                        .foregroundStyle(Scheme.onSurfaceVariant)
                        .padding(24)
                        .background(Scheme.surfaceVariant, in: RoundedRectangle(cornerRadius: 16))
                } else {
                    ScrollView(.horizontal, showsIndicators: false) {
                        LazyHStack(spacing: cardWidth * -0.11) {
                            ForEach(items) { item in
                                Button { onNavigate(item) } label: {
                                    CarouselCard(item: item, width: cardWidth, height: cardHeight)
                                }
                                .buttonStyle(.plain)
                                .zIndex(item.id == centered ? 20 : 0)
                                .visualEffect { [paneWidth = geometry.size.width] content, proxy in
                                    // Measured against the pane, which the scroll view fills:
                                    // zero is a card sitting in the middle of the screen.
                                    let frame = proxy.frame(in: .named("carousel"))
                                    let distance = (frame.midX - paneWidth / 2) / max(cardWidth, 1)
                                    let clamped = max(-2.5, min(2.5, distance))
                                    // `CAROUSEL_TILT_ANGLE`, reached one step from the centre.
                                    let tilt = max(-1, min(1, clamped))
                                    return content
                                        .rotation3DEffect(.degrees(Double(-tilt) * 30.06),
                                                          axis: (x: 0, y: 1, z: 0), perspective: 0.6)
                                        .scaleEffect(1 - min(abs(clamped), 2) * 0.08)
                                        .offset(x: -clamped * cardWidth * 0.028)
                                }
                                .id(item.id)
                            }
                        }
                        .scrollTargetLayout()
                        .padding(.vertical, 16)
                    }
                    .coordinateSpace(name: "carousel")
                    .contentMargins(.horizontal, (geometry.size.width - cardWidth) / 2, for: .scrollContent)
                    .scrollTargetBehavior(.viewAligned)
                    .scrollPosition(id: $centered, anchor: .center)
                    .padding(.top, 64)
                    .padding(.bottom, 24)
                }
            }
        }
        .onAppear { if centered == nil { centered = items.first?.id } }
        .task(id: centered) {
            // `settledBackdropItem`: only once scrolling has stopped for a beat.
            try? await Task.sleep(for: .milliseconds(200))
            backdrop = items.first { $0.id == centered } ?? items.first
        }
    }
}

private struct CarouselCard: View {
    let item: LibraryItem
    let width: CGFloat
    let height: CGFloat

    var body: some View {
        VStack(spacing: 10) {
            RemoteImage([item.game.capsuleURL, item.game.headerURL], maxPixel: 700) {
                ZStack {
                    Scheme.surfaceVariant
                    Text(item.name)
                        .textStyle(.titleMedium, weight: .bold)
                        .foregroundStyle(Scheme.onSurfaceVariant)
                        .multilineTextAlignment(.center)
                        .padding(16)
                }
            }
            .frame(width: width, height: height)
            .clipShape(RoundedRectangle(cornerRadius: 16))
            .overlay(alignment: .bottomTrailing) {
                GridStatusIcons(item: item).padding(10)
            }
            .shadow(color: .black.opacity(0.5), radius: 16, y: 8)
        }
    }
}

/// `LibraryDynamicBackdrop`: the settled game's hero, blurred and darkened.
struct LibraryDynamicBackdrop: View {
    let item: LibraryItem?

    var body: some View {
        ZStack {
            Scheme.background
            if let item {
                RemoteImage([item.game.heroURL, item.game.headerURL], maxPixel: 800)
                    .blur(radius: 24)
                    .opacity(0.55)
                    .id(item.id)
                    .transition(.opacity)
            }
            LinearGradient(colors: [Scheme.background.opacity(0.4), Scheme.background.opacity(0.85)],
                           startPoint: .top, endPoint: .bottom)
        }
        .ignoresSafeArea()
        .animation(.easeInOut(duration: 0.5), value: item?.id)
    }
}

/// `LibrarySourceNotLoggedInSplash`.
struct LibrarySourceNotLoggedInSplash: View {
    let message: LocalizedStringKey
    let button: LocalizedStringKey
    let action: () -> Void

    var body: some View {
        VStack(spacing: 32) {
            Text(message)
                .textStyle(.titleLarge)
                .foregroundStyle(Scheme.onSurface)
                .multilineTextAlignment(.center)
            Button(action: action) {
                Text(button)
                    .textStyle(.labelLarge)
                    .foregroundStyle(Scheme.onPrimary)
                    .padding(.horizontal, 24)
                    .padding(.vertical, 10)
                    .background(Scheme.primary, in: Capsule())
            }
            .padding(.horizontal, 24)
        }
        .padding(32)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(Scheme.surface)
    }
}

/// `LibraryFavoritesEmptyState`.
struct LibraryFavoritesEmptyState: View {
    let title: LocalizedStringKey
    let message: LocalizedStringKey
    var actionLabel: LocalizedStringKey?
    var action: (() -> Void)?

    var body: some View {
        VStack(spacing: 0) {
            Image(systemName: "star")
                .font(.system(size: 48))
                .foregroundStyle(Scheme.primary.opacity(0.6))
                .padding(.bottom, 16)
            Text(title)
                .textStyle(.titleLarge, weight: .semibold)
                .foregroundStyle(Scheme.onSurface)
                .multilineTextAlignment(.center)
            Text(message)
                .textStyle(.bodyMedium)
                .foregroundStyle(Scheme.onSurfaceVariant)
                .multilineTextAlignment(.center)
                .padding(.top, 8)
                .frame(maxWidth: 480)
            if let actionLabel, let action {
                Button(action: action) {
                    Text(actionLabel)
                        .textStyle(.labelLarge)
                        .foregroundStyle(Scheme.onPrimary)
                        .padding(.horizontal, 24)
                        .padding(.vertical, 10)
                        .background(Scheme.primary, in: Capsule())
                }
                .padding(.top, 24)
            }
        }
        .padding(32)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }
}
