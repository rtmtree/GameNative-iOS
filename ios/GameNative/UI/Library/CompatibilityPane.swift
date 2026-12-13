import SwiftUI

/// A list entry's game in this library, when there is one: a Steam game by app id, a custom
/// game by its title.
struct CompatibilityMatch {
    let game: LibraryGame
    let isInstalled: Bool

    /// Each entry's game, keyed by entry id.
    static func index(_ entries: [CompatibilityList.Entry]) -> [String: CompatibilityMatch] {
        let downloads = DownloadManager.shared
        let games = Stores.all.filter { !AppFlags.isHidden($0.source) }.flatMap(\.games).filter(AppFlags.lists)
        var bySteamID: [Int: LibraryGame] = [:]
        var byTitle: [String: LibraryGame] = [:]
        for game in games {
            if let id = game.steamAppID { bySteamID[id] = game }
            if game.source == .custom { byTitle[CompatibilityList.matchKey(game.name)] = game }
        }
        var out: [String: CompatibilityMatch] = [:]
        for entry in entries {
            guard let game = entry.steamAppID.flatMap({ bySteamID[$0] }) ?? byTitle[CompatibilityList.matchKey(entry.title)]
            else { continue }
            out[entry.id] = CompatibilityMatch(game: game, isInstalled: downloads.isInstalled(game.id))
        }
        return out
    }
}

/// The Compatibility tab: the published list (`CompatibilityList`) of how games run on this
/// app's engine, under the tab bar like the other tabs. The status leads each row, since the
/// question a reader brings is "will my game run?"; the library's search filters it, the chips
/// filter by status (`filter`, kept by the library so its search bar counts the same rows), and
/// an entry that is in the library opens its game page.
struct CompatibilityPane: View {
    let query: String
    @Binding var filter: CompatibilityList.Status?
    let matches: [String: CompatibilityMatch]
    let onNavigate: (LibraryGame) -> Void

    @State private var store = CompatibilityStore.shared
    @Environment(\.windowWidthClass) private var widthClass

    var body: some View {
        Group {
            if let document = store.document {
                list(document)
            } else if let error = store.error, !store.isLoading {
                failed(error)
            } else {
                VStack(spacing: 14) {
                    ProgressView().tint(Scheme.primary)
                    Text("compat_loading").textStyle(.bodyMedium).foregroundStyle(Scheme.onSurfaceVariant)
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            }
        }
        .task { await store.load() }
    }

    // MARK: - The list

    private func list(_ document: CompatibilityList.Document) -> some View {
        let entries = store.entries
        let shown = CompatibilityList.filter(entries, status: filter, query: query)
        return ScrollView {
            LazyVStack(alignment: .leading, spacing: 10) {
                header(document, count: entries.count)
                chips(entries)
                ForEach(shown) { entry in row(entry) }
                if shown.isEmpty {
                    Text("compat_no_matches")
                        .textStyle(.bodyMedium)
                        .foregroundStyle(Scheme.onSurfaceVariant)
                        .frame(maxWidth: .infinity)
                        .padding(.vertical, 24)
                }
                Link(destination: CompatibilityList.repositoryURL) {
                    Label("compat_contribute", systemImage: "arrow.up.right.square")
                        .textStyle(.labelMedium)
                        .foregroundStyle(Scheme.onSurfaceVariant)
                }
                .padding(.top, 8)
            }
            // Under the tab bar, or under the search bar and its result count.
            .padding(.top, query.isEmpty ? 80 : 112)
            .padding(.horizontal, widthClass.horizontalPadding)
            .padding(.bottom, 24)
        }
        .refreshable { await store.load(force: true) }
    }

    private func header(_ document: CompatibilityList.Document, count: Int) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            Text(document.platformName ?? document.platform)
                .textStyle(.titleLarge)
                .foregroundStyle(Scheme.onSurface)
            if let updated = document.updated {
                Text("compat_summary \(updated) \(count)")
                    .textStyle(.bodySmall)
                    .foregroundStyle(Scheme.onSurfaceVariant)
            }
            Text("compat_note")
                .textStyle(.bodySmall)
                .foregroundStyle(Scheme.onSurfaceVariant.opacity(0.8))
            // The list on screen is the last one fetched; this refresh failed.
            if store.error != nil {
                Label("compat_cached", systemImage: "wifi.exclamationmark")
                    .textStyle(.labelSmall)
                    .foregroundStyle(Pluvia.accentWarning)
            }
        }
        .padding(.bottom, 4)
    }

    /// All, then each status the list uses, with its count. A second tap clears it.
    private func chips(_ entries: [CompatibilityList.Entry]) -> some View {
        let counts = Dictionary(grouping: entries, by: { CompatibilityList.Status($0.status) }).mapValues(\.count)
        let statuses = counts.keys.sorted { ($0.rank, $0.sortName) < ($1.rank, $1.sortName) }
        return ScrollView(.horizontal, showsIndicators: false) {
            HStack(spacing: 8) {
                chip(Text("compat_filter_all"), count: entries.count, selected: filter == nil, color: Scheme.onSurface) {
                    filter = nil
                }
                ForEach(statuses, id: \.self) { status in
                    chip(status.label, count: counts[status] ?? 0, selected: filter == status, color: status.color) {
                        filter = filter == status ? nil : status
                    }
                }
            }
        }
        .padding(.bottom, 4)
    }

    private func chip(_ label: Text, count: Int, selected: Bool, color: Color, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            HStack(spacing: 6) {
                Circle().fill(color).frame(width: 7, height: 7)
                label.textStyle(.labelMedium, weight: selected ? .bold : .medium)
                Text(verbatim: "\(count)").textStyle(.labelMedium).opacity(0.7)
            }
            .foregroundStyle(selected ? Scheme.onPrimary : Scheme.onSurface.opacity(0.8))
            .padding(.horizontal, 12)
            .padding(.vertical, 7)
            .background(selected ? Scheme.primary : Scheme.surfaceVariant.opacity(0.5), in: Capsule())
        }
        .buttonStyle(.plain)
    }

    @ViewBuilder private func row(_ entry: CompatibilityList.Entry) -> some View {
        let match = matches[entry.id]
        if let match {
            Button { onNavigate(match.game) } label: { card(entry, match: match) }
                .buttonStyle(PressScaleStyle(scale: 1.015))
        } else {
            card(entry, match: nil)
        }
    }

    private func card(_ entry: CompatibilityList.Entry, match: CompatibilityMatch?) -> some View {
        let status = CompatibilityList.Status(entry.status)
        return HStack(spacing: 14) {
            Image(systemName: status.symbol)
                .font(.system(size: 22))
                .foregroundStyle(status.color)
                .frame(width: 26)
            VStack(alignment: .leading, spacing: 4) {
                // One text, so a title that wraps keeps its year after its last word.
                (Text(entry.title)
                    .font(.bricolage(TextStyle.titleMedium.size, weight: TextStyle.titleMedium.weight))
                    .foregroundColor(Scheme.onSurface)
                 + Text(verbatim: entry.year.map { "  \(String($0))" } ?? "")
                    .font(.bricolage(TextStyle.bodySmall.size))
                    .foregroundColor(Scheme.onSurfaceVariant))
                    .lineLimit(2)
                HStack(spacing: 6) {
                    status.label
                        .textStyle(.labelMedium, weight: .semibold)
                        .foregroundStyle(status.color)
                    if let notes = entry.notes, !notes.isEmpty {
                        Text(verbatim: "·").foregroundStyle(Scheme.onSurfaceVariant)
                        Text(notes)
                            .textStyle(.bodySmall)
                            .foregroundStyle(Scheme.onSurfaceVariant)
                            .lineLimit(2)
                    }
                }
            }
            Spacer(minLength: 0)
            if let match {
                HStack(spacing: 6) {
                    Text(match.isInstalled ? "installed" : "compat_in_library")
                        .textStyle(.labelSmall, weight: .semibold)
                        .foregroundStyle(match.isInstalled ? Pluvia.statusInstalled : Scheme.onSurfaceVariant)
                        .padding(.horizontal, 8)
                        .padding(.vertical, 4)
                        .background((match.isInstalled ? Pluvia.statusInstalled : Scheme.onSurfaceVariant).opacity(0.15),
                                    in: Capsule())
                    Image(systemName: "chevron.right")
                        .font(.system(size: 12, weight: .semibold))
                        .foregroundStyle(Scheme.onSurfaceVariant)
                }
            }
        }
        .padding(14)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(Pluvia.surfaceElevated, in: RoundedRectangle(cornerRadius: 14))
        .overlay(RoundedRectangle(cornerRadius: 14).stroke(Pluvia.borderDefault.opacity(0.5), lineWidth: 1))
        .contentShape(RoundedRectangle(cornerRadius: 14))
    }

    private func failed(_ error: String) -> some View {
        VStack(spacing: 16) {
            Image(systemName: "wifi.exclamationmark")
                .font(.system(size: 40))
                .foregroundStyle(Scheme.onSurfaceVariant)
            Text("compat_unavailable")
                .textStyle(.titleMedium)
                .foregroundStyle(Scheme.onSurface)
            Text(error)
                .textStyle(.bodySmall)
                .foregroundStyle(Scheme.onSurfaceVariant)
                .multilineTextAlignment(.center)
            Button { Task { await store.load(force: true) } } label: {
                Text("compat_retry")
                    .textStyle(.labelLarge)
                    .foregroundStyle(Scheme.onPrimary)
                    .padding(.horizontal, 24)
                    .padding(.vertical, 10)
                    .background(Scheme.primary, in: Capsule())
            }
        }
        .padding(32)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

}

private extension CompatibilityList.Status {
    var label: Text {
        switch self {
        case .playable: Text("compat_status_playable")
        case .inMenu: Text("compat_status_in_menu")
        case .intro: Text("compat_status_intro")
        case .boots: Text("compat_status_boots")
        case .unplayable: Text("compat_status_unplayable")
        case .other(let raw): Text(verbatim: raw.capitalized)
        }
    }

    var color: Color {
        switch self {
        case .playable: Pluvia.accentSuccess
        case .inMenu, .intro: Pluvia.accentWarning
        case .boots, .unplayable: Pluvia.accentDanger
        case .other: Scheme.onSurfaceVariant
        }
    }

    var symbol: String {
        switch self {
        case .playable: "checkmark.circle.fill"
        case .inMenu, .intro: "circle.lefthalf.filled"
        case .boots, .unplayable: "xmark.circle.fill"
        case .other: "questionmark.circle"
        }
    }

    var sortName: String {
        if case .other(let raw) = self { return raw.lowercased() }
        return ""
    }
}
