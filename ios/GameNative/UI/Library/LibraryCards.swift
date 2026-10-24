import SwiftUI

/// `GridViewCard`: hero (460:215, the store header) or capsule (2:3, the
/// library portrait), with a bottom gradient carrying the title and status
/// icons and the source mark in the top-right corner.
struct GridViewCard: View {
    let item: LibraryItem
    let paneType: PaneType

    @State private var imageFailed = false

    private var isCapsule: Bool { paneType == .gridCapsule }
    private var aspect: CGFloat { isCapsule ? 2.0 / 3.0 : 460.0 / 215.0 }

    private var urls: [URL?] {
        isCapsule ? [item.game.capsuleURL, item.game.headerURL] : [item.game.headerURL, item.game.heroURL]
    }

    var body: some View {
        Color.clear
            .aspectRatio(aspect, contentMode: .fit)
            .overlay {
                ZStack(alignment: .bottomLeading) {
                    if isCapsule {
                        // `CapsuleFallbackBackdrop`: the art blurred behind itself, so a
                        // cover that is not quite 2:3 never letterboxes onto black.
                        RemoteImage(urls, maxPixel: 300)
                            .scaleEffect(1.08)
                            .blur(radius: 14)
                            .overlay(LinearGradient(stops: [.init(color: .black.opacity(0.28), location: 0),
                                                            .init(color: .black.opacity(0.12), location: 0.45),
                                                            .init(color: .black.opacity(0.34), location: 1)],
                                                    startPoint: .top, endPoint: .bottom))
                    }
                    RemoteImage(urls, maxPixel: isCapsule ? 600 : 920) { ok in imageFailed = !ok }
                        .opacity(imageFailed ? 0.1 : 1)

                    if imageFailed {
                        Scheme.surfaceVariant.opacity(0.9)
                        Text(item.name)
                            .textStyle(.titleMedium, weight: .bold)
                            .foregroundStyle(Scheme.onSurfaceVariant)
                            .multilineTextAlignment(.center)
                            .padding(16)
                            .frame(maxWidth: .infinity, maxHeight: .infinity)
                    }

                    LinearGradient(colors: [.clear, .black.opacity(0.85)], startPoint: .top, endPoint: .bottom)
                        .frame(height: isCapsule ? 80 : 56)
                        .frame(maxHeight: .infinity, alignment: .bottom)

                    HStack(alignment: .center) {
                        Text(item.name)
                            .textStyle(.labelMedium, weight: .semibold)
                            .foregroundStyle(.white)
                            .lineLimit(isCapsule ? 2 : 1)
                            .frame(maxWidth: .infinity, alignment: .leading)
                        GridStatusIcons(item: item)
                    }
                    .padding(.horizontal, 10)
                    .padding(.vertical, isCapsule ? 12 : 8)
                }
                .overlay(alignment: .topTrailing) {
                    SteamIcon(size: isCapsule ? 14 : 12)
                        .foregroundStyle(Scheme.onSurface)
                        .opacity(0.7)
                        .frame(width: 20, height: 20)
                        .padding(isCapsule ? 10 : 8)
                }
            }
            .clipShape(RoundedRectangle(cornerRadius: 12))
            .overlay {
                if item.isFavorite {
                    // `favoriteInnerGlow`.
                    RoundedRectangle(cornerRadius: 12)
                        .strokeBorder(Color(hex: 0xFFC107).opacity(0.55), lineWidth: 1.5)
                        .shadow(color: Color(hex: 0xFFC107).opacity(0.5), radius: 6)
                }
            }
            .overlay(alignment: .topLeading) {
                if item.isFavorite {
                    Image(systemName: "star.fill")
                        .font(.system(size: 10, weight: .bold))
                        .foregroundStyle(.black)
                        .frame(width: 20, height: 20)
                        .background(Color(hex: 0xFFC107), in: Circle())
                        .padding(isCapsule ? 8 : 6)
                }
            }
            .padding(.vertical, 4)
            .contentShape(Rectangle())
    }
}

/// `GridStatusIcons`: the installed check in a dark disc.
struct GridStatusIcons: View {
    let item: LibraryItem

    var body: some View {
        if item.isInstalled {
            Image(systemName: "checkmark")
                .font(.system(size: 9, weight: .black))
                .foregroundStyle(Pluvia.statusInstalled)
                .frame(width: 20, height: 20)
                .background(.black.opacity(0.5), in: Circle())
                .accessibilityLabel(Text("library_installed"))
        }
    }
}

/// `ListViewCard`: icon, name, and an install badge.
struct ListViewCard: View {
    let item: LibraryItem

    var body: some View {
        HStack(spacing: 12) {
            RemoteImage([item.game.iconURL, item.game.capsuleURL], maxPixel: 160) {
                Image(systemName: "questionmark")
                    .foregroundStyle(Scheme.onSurfaceVariant)
            }
            .frame(width: 52, height: 52)
            .background(Scheme.surfaceVariant)
            .clipShape(RoundedRectangle(cornerRadius: 10))

            VStack(alignment: .leading, spacing: 4) {
                Text(item.name)
                    .textStyle(.titleSmall, weight: .semibold)
                    .foregroundStyle(Scheme.onSurface)
                    .lineLimit(1)
                InstallStatusBadge(item: item)
            }
            .frame(maxWidth: .infinity, alignment: .leading)

            if item.isFavorite {
                Image(systemName: "star.fill")
                    .font(.system(size: 14))
                    .foregroundStyle(Color(hex: 0xFFC107))
            }
        }
        .padding(12)
        .background(Scheme.surfaceVariant.opacity(0.15), in: RoundedRectangle(cornerRadius: 14))
        .padding(.vertical, 4)
        .contentShape(Rectangle())
    }
}

/// `InstallStatusBadge`.
private struct InstallStatusBadge: View {
    let item: LibraryItem
    @State private var downloads = DownloadManager.shared

    var body: some View {
        let downloading = downloads.item(item.appID)?.status == .downloading
        HStack(spacing: 4) {
            Circle()
                .fill(downloading ? Pluvia.statusDownloading
                      : item.isInstalled ? Pluvia.statusInstalled : Pluvia.statusOffline)
                .frame(width: 8, height: 8)
            Text(downloading ? "installing" : item.isInstalled ? "installed" : "not_installed")
                .textStyle(.labelSmall)
                .foregroundStyle(downloading ? Pluvia.statusDownloading
                                 : item.isInstalled ? Pluvia.statusInstalled : Scheme.onSurfaceVariant)
            if let size = item.game.installBytes, size > 0 {
                Text("• \(ByteFormat.string(size))")
                    .textStyle(.labelSmall)
                    .foregroundStyle(Scheme.onSurfaceVariant)
            }
        }
    }
}

/// `GameSkeletonLoader`.
struct GameSkeletonLoader: View {
    let paneType: PaneType

    var body: some View {
        switch paneType {
        case .list:
            HStack(spacing: 12) {
                RoundedRectangle(cornerRadius: 10).frame(width: 52, height: 52)
                VStack(alignment: .leading, spacing: 6) {
                    RoundedRectangle(cornerRadius: 4).frame(height: 14)
                    RoundedRectangle(cornerRadius: 4).frame(width: 90, height: 10)
                }
            }
            .foregroundStyle(Scheme.onSurfaceVariant)
            .shimmer()
            .padding(12)
            .padding(.vertical, 4)
        default:
            RoundedRectangle(cornerRadius: 12)
                .fill(Scheme.onSurfaceVariant)
                .aspectRatio(paneType == .gridCapsule ? 2.0 / 3.0 : 460.0 / 215.0, contentMode: .fit)
                .shimmer()
                .padding(.vertical, 4)
        }
    }
}
