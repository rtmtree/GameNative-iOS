import SwiftUI

/// `HomeDownloadsScreen`: Storage Manager and Downloads, as a tab row in
/// portrait and a sidebar in landscape, each in a rounded panel.
struct DownloadsScreen: View {
    let onBack: () -> Void

    private enum Section: CaseIterable {
        case storage, downloads

        var title: LocalizedStringKey {
            self == .storage ? "settings_storage_manage_title" : "downloads_section_title"
        }

        var icon: String { self == .storage ? "externaldrive.fill" : "arrow.down.to.line" }
    }

    @State private var section: Section = .storage
    @State private var selected: LibraryGame?
    @State private var downloads = DownloadManager.shared
    @State private var confirmCancel: DownloadItem?
    @State private var confirmUninstall: LibraryGame?

    @Environment(\.windowSize) private var window
    private var isPortrait: Bool { window.height >= window.width }

    var body: some View {
        content
            .onControllerButton { button in
                guard button == .b, selected == nil else { return }
                if confirmCancel != nil { confirmCancel = nil } else if confirmUninstall != nil { confirmUninstall = nil } else { onBack() }
            }
    }

    private var content: some View {
        ZStack {
            Scheme.background.ignoresSafeArea()
            if let selected {
                AppScreen(game: selected, onBack: { self.selected = nil })
            } else {
                VStack(alignment: .leading, spacing: 0) {
                    HStack(spacing: 16) {
                        BackButton(accent: Pluvia.accentPurple, action: onBack)
                        Text(section.title)
                            .textStyle(.headlineSmall, weight: .bold)
                            .tracking(0.5)
                            .foregroundStyle(Scheme.onSurface)
                    }
                    .padding(.horizontal, 16)
                    .padding(.vertical, 12)

                    if isPortrait { tabRow.padding(.horizontal, 16) }
                    HStack(spacing: 16) {
                        if !isPortrait { sidebar.frame(width: 96) }
                        Group {
                            switch section {
                            case .downloads: downloadsContent
                            case .storage: storageContent
                            }
                        }
                        .padding(20)
                        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
                        .background(Pluvia.surfacePanel.opacity(0.94), in: RoundedRectangle(cornerRadius: 24))
                        .shadow(color: .black.opacity(0.35), radius: 12)
                    }
                    .padding(.horizontal, 16)
                    .padding(.vertical, isPortrait ? 0 : 8)
                    .padding(.bottom, 8)
                }
            }

            if let item = confirmCancel {
                MessageDialog(title: "cancel_download_prompt_title",
                              message: String(localized: "downloads_cancel_confirm \(item.name)"),
                              confirm: "yes", dismiss: "no", destructive: true,
                              onConfirm: {
                                  downloads.cancel(item.id)
                                  confirmCancel = nil
                              },
                              onDismiss: { confirmCancel = nil })
            }
            if let game = confirmUninstall {
                MessageDialog(title: "uninstall",
                              message: String(localized: "uninstall_confirm \(game.name)"),
                              confirm: "uninstall", dismiss: "cancel", destructive: true,
                              onConfirm: {
                                  downloads.uninstall(game)
                                  confirmUninstall = nil
                              },
                              onDismiss: { confirmUninstall = nil })
            }
        }
    }

    // MARK: Navigation

    private var tabRow: some View {
        HStack(spacing: 10) {
            ForEach(Section.allCases, id: \.self) { item in
                let isSelected = item == section
                Button { section = item } label: {
                    HStack(spacing: 8) {
                        Image(systemName: item.icon).font(.system(size: 17))
                        Text(item.title)
                            .textStyle(.labelLarge)
                            .lineLimit(1)
                            .minimumScaleFactor(0.8)
                    }
                    .foregroundStyle(isSelected ? Pluvia.accentPurple : Scheme.onSurfaceVariant)
                    .frame(maxWidth: .infinity)
                    .padding(.horizontal, 16)
                    .padding(.vertical, 12)
                    .background(isSelected ? Pluvia.accentPurple.opacity(0.16) : Pluvia.surfacePanel.opacity(0.88),
                                in: RoundedRectangle(cornerRadius: 16))
                    .overlay(RoundedRectangle(cornerRadius: 16)
                        .stroke(isSelected ? Pluvia.accentPurple.opacity(0.45) : Scheme.outlineVariant.opacity(0.15),
                                lineWidth: isSelected ? 1.5 : 1))
                }
                .buttonStyle(.plain)
            }
        }
        .padding(.vertical, 8)
    }

    private var sidebar: some View {
        VStack(spacing: 8) {
            ForEach(Section.allCases, id: \.self) { item in
                let isSelected = item == section
                Button { section = item } label: {
                    Image(systemName: item.icon)
                        .font(.system(size: 19))
                        .foregroundStyle(isSelected ? Pluvia.accentPurple : Scheme.onSurfaceVariant)
                        .frame(width: 42, height: 42)
                        .background(isSelected ? Pluvia.accentPurple.opacity(0.14) : Scheme.surfaceVariant.opacity(0.45),
                                    in: Circle())
                        .frame(maxWidth: .infinity)
                        .padding(.vertical, 18)
                        .background {
                            if isSelected {
                                RoundedRectangle(cornerRadius: 18)
                                    .fill(LinearGradient(colors: [Pluvia.accentPurple.opacity(0.12), Pluvia.accentPurple.opacity(0.05)],
                                                         startPoint: .leading, endPoint: .trailing))
                            }
                        }
                        .overlay(RoundedRectangle(cornerRadius: 18)
                            .stroke(isSelected ? Pluvia.accentPurple.opacity(0.32) : Scheme.outlineVariant.opacity(0.15), lineWidth: 1))
                }
                .buttonStyle(.plain)
                .accessibilityLabel(Text(item.title))
            }
            Spacer()
        }
        .padding(12)
        .background(Pluvia.surfacePanel.opacity(0.88), in: RoundedRectangle(cornerRadius: 24))
    }

    // MARK: Downloads

    private var downloadsContent: some View {
        let items = downloads.orderedItems
        let active = items.filter(\.canPause).count
        let resumable = items.filter(\.canResume).count
        let finished = items.filter(\.isFinished).count
        return VStack(alignment: .leading, spacing: 0) {
            Text("downloads_summary \(active) \(resumable) \(finished)")
                .textStyle(.bodyMedium)
                .foregroundStyle(Scheme.onSurfaceVariant)
            Spacer().frame(height: 10)
            PanelDivider()
            Spacer().frame(height: 16)
            if items.isEmpty {
                VStack(spacing: 8) {
                    Image(systemName: "arrow.down.to.line")
                        .font(.system(size: 56))
                        .foregroundStyle(Scheme.onSurface.opacity(0.4))
                    Text("downloads_empty")
                        .textStyle(.bodyLarge)
                        .foregroundStyle(Scheme.onSurface.opacity(0.6))
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                FlowLayout(spacing: 10, lineSpacing: 10) {
                    toolbarButton(active > 0 ? "downloads_pause_all" : "downloads_resume_all",
                                  icon: active > 0 ? "pause.fill" : "play.fill",
                                  enabled: active > 0 || resumable > 0,
                                  background: Scheme.secondaryContainer, foreground: Scheme.onSecondaryContainer) {
                        if active > 0 { downloads.pauseAll() } else { downloads.resumeAll() }
                    }
                    toolbarButton("downloads_cancel_all", icon: "trash.fill", enabled: items.contains(where: \.canCancel),
                                  background: Pluvia.accentDanger.opacity(0.2), foreground: Pluvia.accentDanger) {
                        downloads.cancelAll()
                    }
                    toolbarButton("downloads_clear_finished", icon: nil, enabled: finished > 0,
                                  background: Scheme.surfaceVariant, foreground: Scheme.onSurfaceVariant) {
                        downloads.clearFinished()
                    }
                }
                Spacer().frame(height: 16)
                ScrollView {
                    LazyVStack(spacing: 12) {
                        ForEach(items) { item in
                            DownloadItemCard(item: item,
                                             onOpen: { selected = Stores.game(item.id) },
                                             onPause: { downloads.pause(item.id) },
                                             onResume: { downloads.resume(item.id) },
                                             onCancel: { confirmCancel = item })
                        }
                    }
                    .padding(.bottom, 24)
                }
            }
        }
    }

    private func toolbarButton(_ title: LocalizedStringKey, icon: String?, enabled: Bool,
                               background: Color, foreground: Color, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            HStack(spacing: 6) {
                if let icon { Image(systemName: icon).font(.system(size: 13)) }
                Text(title).textStyle(.labelLarge)
            }
            .foregroundStyle(foreground.opacity(enabled ? 1 : 0.38))
            .padding(.horizontal, 24)
            .padding(.vertical, 10)
            .background(background.opacity(enabled ? 1 : 0.5), in: RoundedRectangle(cornerRadius: 16))
            .overlay(RoundedRectangle(cornerRadius: 16).stroke(Scheme.outlineVariant.opacity(0.2), lineWidth: 1))
        }
        .buttonStyle(.plain)
        .disabled(!enabled)
    }

    // MARK: Storage

    private var storageContent: some View {
        let installed = downloads.installs.values.sorted { $0.sizeBytes > $1.sizeBytes }
        let used = installed.reduce(0) { $0 + $1.sizeBytes }
        return VStack(alignment: .leading, spacing: 0) {
            HStack(spacing: 16) {
                storageStat("storage_used", ByteFormat.string(used))
                if let free = DownloadManager.availableBytes {
                    storageStat("storage_free", ByteFormat.string(free))
                }
            }
            Spacer().frame(height: 16)
            PanelDivider()
            Spacer().frame(height: 16)
            if installed.isEmpty {
                VStack(spacing: 8) {
                    Image(systemName: "externaldrive")
                        .font(.system(size: 56))
                        .foregroundStyle(Scheme.onSurface.opacity(0.4))
                    Text("storage_empty")
                        .textStyle(.bodyLarge)
                        .foregroundStyle(Scheme.onSurface.opacity(0.6))
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                ScrollView {
                    LazyVStack(spacing: 12) {
                        ForEach(installed, id: \.id) { record in
                            storageRow(record)
                        }
                    }
                    .padding(.bottom, 24)
                }
            }
        }
    }

    private func storageStat(_ label: LocalizedStringKey, _ value: String) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            Text(label).textStyle(.labelMedium).foregroundStyle(Scheme.onSurfaceVariant)
            Text(value).textStyle(.titleLarge, weight: .semibold).foregroundStyle(Scheme.onSurface)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(14)
        .background(Scheme.surfaceContainerHigh, in: RoundedRectangle(cornerRadius: 16))
    }

    private func storageRow(_ record: InstallRecord) -> some View {
        let game = Stores.game(record.id)
        return HStack(spacing: 12) {
            Button { selected = game } label: {
                HStack(spacing: 12) {
                    RemoteImage([game?.capsuleURL, game?.headerURL], maxPixel: 200)
                        .frame(width: 44, height: 66)
                        .background(Scheme.surfaceVariant)
                        .clipShape(RoundedRectangle(cornerRadius: 8))
                    VStack(alignment: .leading, spacing: 4) {
                        Text(game?.name ?? record.folderName)
                            .textStyle(.titleMedium)
                            .foregroundStyle(Scheme.onSurface)
                            .lineLimit(1)
                        Text(ByteFormat.string(record.sizeBytes))
                            .textStyle(.labelMedium)
                            .foregroundStyle(Scheme.onSurfaceVariant)
                    }
                    Spacer(minLength: 0)
                }
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            DownloadActionButton(icon: "trash.fill", label: "uninstall") { confirmUninstall = game }
        }
        .padding(16)
        .background(Scheme.surfaceVariant.opacity(0.6), in: RoundedRectangle(cornerRadius: 16))
    }
}

/// `DownloadItemCard`.
private struct DownloadItemCard: View {
    let item: DownloadItem
    let onOpen: () -> Void
    let onPause: () -> Void
    let onResume: () -> Void
    let onCancel: () -> Void

    private var progressColor: Color {
        switch item.status {
        case .completed: Pluvia.accentSuccess
        case .cancelled, .failed: Pluvia.accentDanger
        case .paused, .resumable: Pluvia.accentWarning
        case .downloading: Pluvia.statusDownloading
        }
    }

    private var statusLabel: LocalizedStringKey {
        switch item.status {
        case .downloading: "download_status_downloading"
        case .paused: "download_status_paused"
        case .resumable: "download_status_resumable"
        case .completed: "download_status_completed"
        case .cancelled: "download_status_cancelled"
        case .failed: "download_status_failed"
        }
    }

    var body: some View {
        let game = Stores.game(item.id)
        HStack(alignment: .top, spacing: 14) {
            Button(action: onOpen) {
                RemoteImage([game?.capsuleURL, game?.headerURL], maxPixel: 200)
                    .frame(width: 56, height: 84)
                    .background(Scheme.surfaceVariant)
                    .clipShape(RoundedRectangle(cornerRadius: 10))
            }
            .buttonStyle(.plain)

            VStack(alignment: .leading, spacing: 0) {
                HStack {
                    Text(item.name)
                        .textStyle(.titleMedium)
                        .foregroundStyle(Scheme.onSurface)
                        .lineLimit(1)
                    Spacer()
                    if let progress = item.progress, progress.bytesTotal > 0 {
                        Text("\(Int(progress.fraction * 100))%")
                            .textStyle(.labelMedium)
                            .foregroundStyle(progressColor)
                    }
                }
                if let progress = item.progress, progress.bytesTotal > 0 {
                    ProgressView(value: progress.fraction)
                        .progressViewStyle(.linear)
                        .tint(progressColor)
                        .scaleEffect(x: 1, y: 1.5)
                        .padding(.top, 8)
                }
                FlowLayout(spacing: 8, lineSpacing: 8) {
                    chip(Text(item.source.displayName), background: item.source.chipBackground,
                         foreground: item.source.chipForeground)
                    chip(Text(statusLabel), background: progressColor.opacity(0.16), foreground: progressColor)
                    if let progress = item.progress, progress.bytesTotal > 0 {
                        chip(Text("\(ByteFormat.string(progress.bytesDone)) / \(ByteFormat.string(progress.bytesTotal))"),
                             background: Scheme.surfaceVariant, foreground: Scheme.onSurfaceVariant)
                    }
                    if let seconds = item.progress?.secondsRemaining, item.status == .downloading {
                        chip(Text("download_time_left \(Int(seconds) / 60) \(Int(seconds) % 60)"),
                             background: Scheme.surfaceVariant, foreground: Scheme.onSurfaceVariant)
                    }
                }
                .padding(.top, 10)
                if let message = item.message ?? (item.status == .downloading ? item.progress?.stage : nil) {
                    Text(message)
                        .textStyle(.bodySmall)
                        .foregroundStyle(Scheme.onSurfaceVariant)
                        .lineLimit(2)
                        .padding(.top, 8)
                }
            }

            if item.canPause || item.canResume || item.canCancel {
                VStack(spacing: 8) {
                    if item.canResume {
                        DownloadActionButton(icon: "play.fill", label: "resume_download", action: onResume)
                    } else if item.canPause {
                        DownloadActionButton(icon: "pause.fill", label: "pause_download", action: onPause)
                    }
                    if item.canCancel {
                        DownloadActionButton(icon: "trash.fill", label: "delete", action: onCancel)
                    }
                }
            }
        }
        .padding(16)
        .background(Scheme.surfaceVariant.opacity(0.6), in: RoundedRectangle(cornerRadius: 16))
    }

    private func chip(_ text: Text, background: Color, foreground: Color) -> some View {
        text
            .textStyle(.labelSmall)
            .foregroundStyle(foreground)
            .padding(.horizontal, 10)
            .padding(.vertical, 5)
            .background(background, in: Capsule())
    }
}

private struct DownloadActionButton: View {
    let icon: String
    let label: LocalizedStringKey
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            Image(systemName: icon)
                .font(.system(size: 16, weight: .semibold))
                .foregroundStyle(Scheme.onSurface)
                .frame(width: 40, height: 40)
                .background(Scheme.surfaceContainerHigh, in: Circle())
        }
        .buttonStyle(PressScaleStyle(scale: 1.1))
        .accessibilityLabel(Text(label))
    }
}

private extension GameSource {
    /// `sourceContainerColor` / `sourceContentColor`.
    var chipBackground: Color {
        switch self {
        case .steam: Color(hex: 0x1B2838)
        case .gog: Color(hex: 0x86328A).opacity(0.25)
        case .epic: Color(hex: 0x2A2A2A)
        case .amazon: Color(hex: 0xFF9900).opacity(0.2)
        case .custom: Scheme.surfaceVariant
        }
    }

    var chipForeground: Color {
        switch self {
        case .steam: Color(hex: 0x66C0F4)
        case .gog: Color(hex: 0xD38BFF)
        case .epic: .white
        case .amazon: Color(hex: 0xFF9900)
        case .custom: Scheme.onSurfaceVariant
        }
    }
}
