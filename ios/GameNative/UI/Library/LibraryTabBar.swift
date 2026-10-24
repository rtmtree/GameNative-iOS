import SwiftUI

/// `LibraryTabBar`: Options, the scrolling tab strip with its sliding pill,
/// Search and Menu, over a gradient that fades into the grid. Compact under
/// 600pt, expanded above — the two GameNative draws.
struct LibraryTabBar: View {
    let currentTab: LibraryTab
    let tabs: [LibraryTab]
    let counts: [LibraryTab: Int]
    let onTabSelected: (LibraryTab) -> Void
    let onOptionsClick: () -> Void
    let onSearchClick: () -> Void
    let onAddGameClick: () -> Void
    let onMenuClick: () -> Void

    @Environment(\.windowWidthClass) private var widthClass
    @Namespace private var pill

    private var isCompact: Bool { widthClass == .compact }

    var body: some View {
        HStack(spacing: isCompact ? 4 : 8) {
            iconButton("slider.horizontal.3", label: "options", action: onOptionsClick)
            tabStrip
            iconButton("magnifyingglass", label: "search", action: onSearchClick)
            iconButton("plus", label: "action_add_game", action: onAddGameClick)
            iconButton("line.3.horizontal", label: "menu", action: onMenuClick)
        }
        .padding(.horizontal, isCompact ? 8 : 12)
        .padding(.top, 8)
        .padding(.bottom, isCompact ? 12 : 20)
        .background(
            LinearGradient(colors: [Scheme.surface.opacity(isCompact ? 0.95 : 0.98),
                                    Scheme.surface.opacity(isCompact ? 0.8 : 0.85),
                                    .clear],
                           startPoint: .top, endPoint: .bottom)
                .ignoresSafeArea(edges: .top)
        )
    }

    private var tabStrip: some View {
        ScrollViewReader { proxy in
            ScrollView(.horizontal, showsIndicators: false) {
                HStack(spacing: isCompact ? 0 : 8) {
                    ForEach(tabs, id: \.self) { tab in
                        tabItem(tab).id(tab)
                    }
                }
                .padding(4)
                .frame(minWidth: 0)
            }
            .background(stripBackground)
            .clipShape(RoundedRectangle(cornerRadius: isCompact ? 20 : 24))
            .onChange(of: currentTab) { _, tab in
                withAnimation(.mediumBouncy) { proxy.scrollTo(tab, anchor: .center) }
            }
            .onAppear { proxy.scrollTo(currentTab, anchor: .center) }
        }
    }

    @ViewBuilder private var stripBackground: some View {
        if isCompact {
            Scheme.surfaceVariant.opacity(0.4)
        } else {
            LinearGradient(colors: [Scheme.surfaceVariant.opacity(0.3), Scheme.surfaceVariant.opacity(0.4),
                                    Scheme.surfaceVariant.opacity(0.3)],
                           startPoint: .leading, endPoint: .trailing)
        }
    }

    private func tabItem(_ tab: LibraryTab) -> some View {
        let selected = tab == currentTab
        let count = counts[tab] ?? 0
        let color = selected ? Scheme.onPrimary : Scheme.onSurface.opacity(isCompact ? 0.7 : 0.6)
        let style: TextStyle = isCompact ? .labelMedium : .labelLarge
        return Button {
            onTabSelected(tab)
        } label: {
            Group {
                if let icon = tab.icon {
                    HStack(spacing: 4) {
                        Image(systemName: icon).font(.system(size: isCompact ? 16 : 18))
                        if count > 0 {
                            Text("(\(count))").textStyle(style, weight: selected ? .bold : .medium)
                        }
                    }
                } else if count > 0 {
                    Text("library_tab_with_count \(Text(tab.label)) \(count)")
                        .textStyle(style, weight: selected ? .bold : .medium)
                } else {
                    Text(tab.label).textStyle(style, weight: selected ? .bold : .medium)
                }
            }
            .lineLimit(1)
            .foregroundStyle(color)
            .padding(.horizontal, tab.icon != nil ? (isCompact ? 8 : 10) : (isCompact ? 14 : 20))
            .padding(.vertical, isCompact ? 8 : 10)
            .frame(minHeight: isCompact ? 0 : 40)
            .background {
                if selected {
                    RoundedRectangle(cornerRadius: isCompact ? 16 : 20)
                        .fill(isCompact
                              ? AnyShapeStyle(Scheme.primary)
                              : AnyShapeStyle(LinearGradient(colors: [Scheme.primary, Scheme.primary.opacity(0.9)],
                                                             startPoint: .leading, endPoint: .trailing)))
                        .matchedGeometryEffect(id: "pill", in: pill)
                }
            }
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .animation(.mediumBouncy, value: currentTab)
    }

    private func iconButton(_ symbol: String, label: LocalizedStringKey, action: @escaping () -> Void) -> some View {
        let size: CGFloat = isCompact ? 36 : 44
        return Button(action: action) {
            Image(systemName: symbol)
                .font(.system(size: isCompact ? 17 : 19, weight: .medium))
                .foregroundStyle(Scheme.onSurface.opacity(0.8))
                .frame(width: size, height: size)
                .background {
                    if isCompact {
                        Circle().fill(Scheme.surfaceVariant.opacity(0.5))
                    } else {
                        Circle().fill(RadialGradient(colors: [Scheme.surfaceVariant.opacity(0.4),
                                                              Scheme.surfaceVariant.opacity(0.2)],
                                                     center: .center, startRadius: 0, endRadius: size / 2))
                    }
                }
                .opacity(isCompact ? 1 : 0.85)
        }
        .buttonStyle(PressScaleStyle(scale: 1.15))
        .accessibilityLabel(Text(label))
    }
}

/// `LibrarySearchBar`: replaces the tab bar while searching.
struct LibrarySearchBar: View {
    @Binding var query: String
    let resultCount: Int
    let onDismiss: () -> Void

    @FocusState private var focused: Bool

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 12) {
                Button(action: onDismiss) {
                    Image(systemName: "chevron.left")
                        .font(.system(size: 15, weight: .semibold))
                        .foregroundStyle(Scheme.onSurfaceVariant)
                        .frame(width: 36, height: 36)
                        .background(Scheme.surfaceVariant.opacity(0.5), in: Circle())
                }
                .accessibilityLabel(Text("library_search_close"))
                Image(systemName: "magnifyingglass")
                    .font(.system(size: 18))
                    .foregroundStyle(focused ? Scheme.primary : Scheme.onSurfaceVariant)
                TextField("", text: $query,
                          prompt: Text("library_search_placeholder").foregroundColor(Scheme.onSurfaceVariant.opacity(0.6)))
                    .textStyle(.bodyLarge)
                    .foregroundStyle(Scheme.onSurface)
                    .tint(Scheme.primary)
                    .focused($focused)
                    .submitLabel(.search)
                    .autocorrectionDisabled()
                    .onSubmit { focused = false }
                if !query.isEmpty {
                    Button { query = "" } label: {
                        Image(systemName: "xmark")
                            .font(.system(size: 13, weight: .semibold))
                            .foregroundStyle(Scheme.onSurfaceVariant)
                            .frame(width: 32, height: 32)
                            .background(Scheme.surfaceVariant.opacity(0.5), in: Circle())
                    }
                }
            }
            .padding(.horizontal, 16)
            .padding(.vertical, 12)
            .background(
                LinearGradient(colors: [Scheme.surfaceVariant.opacity(0.5), Scheme.surfaceVariant.opacity(0.6),
                                        Scheme.surfaceVariant.opacity(0.5)],
                               startPoint: .leading, endPoint: .trailing),
                in: RoundedRectangle(cornerRadius: 24))
            .overlay(RoundedRectangle(cornerRadius: 24)
                .stroke(focused ? Scheme.primary.opacity(0.5) : .clear, lineWidth: 2))

            if !query.isEmpty {
                Text(resultCount == 1 ? "search_results_one \(resultCount)" : "search_results_many \(resultCount)")
                    .textStyle(.labelMedium)
                    .foregroundStyle(Scheme.primary)
                    .padding(.leading, 8)
            }
        }
        .padding(.top, 8)
        .padding(.bottom, 20)
        .padding(.horizontal, 12)
        .background(
            LinearGradient(colors: [Scheme.surface.opacity(0.98), Scheme.surface.opacity(0.85), .clear],
                           startPoint: .top, endPoint: .bottom)
                .ignoresSafeArea(edges: .top)
        )
        .onAppear { focused = true }
    }
}
