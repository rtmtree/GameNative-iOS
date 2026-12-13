import SwiftUI

// Shared pieces of GameNative's UI: ui/component/*.kt and the private helpers
// several screens repeat (the round back button, section headers).

/// `BackButton` from Settings and Downloads: a 44pt circle on the elevated
/// surface with a hairline border.
struct BackButton: View {
    var accent: Color = Pluvia.accentCyan
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            Image(systemName: "chevron.left")
                .font(.system(size: 18, weight: .semibold))
                .foregroundStyle(.white.opacity(0.8))
                .frame(width: 44, height: 44)
                .background(Pluvia.surfaceElevated, in: Circle())
                .overlay(Circle().stroke(Pluvia.borderDefault.opacity(0.3), lineWidth: 1))
        }
        .buttonStyle(PressScaleStyle(scale: 1.1))
        .accessibilityLabel(Text("back"))
    }
}

/// Stands in for Compose's focus scale: the same spring, on press.
struct PressScaleStyle: ButtonStyle {
    var scale: CGFloat = 1.04

    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .scaleEffect(configuration.isPressed ? scale : 1)
            .animation(.mediumBouncy, value: configuration.isPressed)
    }
}

/// `InfoCard`: a label over a value on `surfaceContainerHigh`.
struct InfoCard: View {
    let label: LocalizedStringKey
    var value: String?
    var statusColor: Color?
    var isCompact = true

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            Text(label)
                .textStyle(.labelMedium, weight: .medium)
                .foregroundStyle(Scheme.onSurfaceVariant)
            if let value {
                HStack(spacing: 10) {
                    if let statusColor {
                        Circle().fill(statusColor).frame(width: 10, height: 10)
                    }
                    Text(value)
                        .textStyle(isCompact ? .bodyLarge : .titleMedium, weight: .semibold)
                        .foregroundStyle(statusColor ?? Scheme.onSurface)
                        .lineLimit(2)
                }
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(isCompact ? 14 : 18)
        .frame(maxHeight: .infinity, alignment: .topLeading)
        .background(Scheme.surfaceContainerHigh, in: RoundedRectangle(cornerRadius: 16))
        .shadow(color: .black.opacity(0.25), radius: 2, y: 1)
    }
}

/// `OptionSectionHeader`: an uppercase, letter-spaced primary label.
struct OptionSectionHeader: View {
    let text: LocalizedStringKey

    var body: some View {
        Text(text)
            .textCase(.uppercase)
            .textStyle(.labelMedium)
            .tracking(0.75)
            .foregroundStyle(Scheme.primary.opacity(0.8))
            .padding(.horizontal, 16)
            .padding(.vertical, 8)
            .frame(maxWidth: .infinity, alignment: .leading)
    }
}

/// `OptionListItem`: a checkable row with an optional icon.
struct OptionListItem: View {
    let text: LocalizedStringKey
    let selected: Bool
    var icon: String?
    var trailingText: String?
    /// On, and cannot be turned off: a filter the build imposes.
    var locked: Bool = false
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            HStack(spacing: 0) {
                if let icon {
                    Image(systemName: icon)
                        .font(.system(size: 18))
                        .frame(width: 22, height: 22)
                    Spacer().frame(width: 14)
                }
                Text(text).textStyle(.bodyLarge)
                Spacer(minLength: 8)
                if let trailingText {
                    Text(trailingText)
                        .textStyle(.labelMedium)
                        .foregroundStyle(Scheme.onSurfaceVariant)
                        .padding(.trailing, selected ? 8 : 0)
                }
                if locked {
                    Image(systemName: "lock.fill")
                        .font(.system(size: 13, weight: .semibold))
                        .foregroundStyle(Scheme.primary)
                        .padding(.trailing, 6)
                }
                if selected {
                    Image(systemName: "checkmark")
                        .font(.system(size: 16, weight: .semibold))
                        .foregroundStyle(Scheme.primary)
                }
            }
            .foregroundStyle(selected ? Scheme.primary : Scheme.onSurfaceVariant)
            .padding(.horizontal, 16)
            .padding(.vertical, 14)
            .background(selected ? Scheme.primary.opacity(0.12) : .clear, in: RoundedRectangle(cornerRadius: 12))
            .contentShape(RoundedRectangle(cornerRadius: 12))
            .opacity(locked ? 0.7 : 1)
        }
        .buttonStyle(PressScaleStyle(scale: locked ? 1 : 1.02))
        .disabled(locked)
    }
}

/// `OptionRadioItem`: a radio row with an optional icon.
struct OptionRadioItem: View {
    let text: LocalizedStringKey
    let selected: Bool
    var icon: String?
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            HStack(spacing: 0) {
                ZStack {
                    Circle()
                        .stroke(selected ? Scheme.primary : Scheme.outline.opacity(0.5), lineWidth: 2)
                        .frame(width: 20, height: 20)
                    if selected {
                        Circle().fill(Scheme.primary).frame(width: 10, height: 10)
                    }
                }
                Spacer().frame(width: 14)
                if let icon {
                    Image(systemName: icon)
                        .font(.system(size: 17))
                        .frame(width: 20, height: 20)
                    Spacer().frame(width: 12)
                }
                Text(text).textStyle(.bodyLarge)
                Spacer(minLength: 0)
            }
            .foregroundStyle(selected ? Scheme.primary : Scheme.onSurfaceVariant)
            .padding(.horizontal, 16)
            .padding(.vertical, 14)
            .background(selected ? Scheme.primary.opacity(0.12) : .clear, in: RoundedRectangle(cornerRadius: 12))
            .contentShape(RoundedRectangle(cornerRadius: 12))
        }
        .buttonStyle(PressScaleStyle(scale: 1.02))
    }
}

/// A Material 3 filled button: primary container, 8pt corners in GameNative.
struct FilledButton: View {
    let title: LocalizedStringKey
    var enabled = true
    var color: Color = Scheme.primary
    var height: CGFloat = 48
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            Text(title)
                .textStyle(.bodyLarge, weight: .bold)
                .foregroundStyle(Scheme.onPrimary.opacity(enabled ? 1 : 0.6))
                .frame(maxWidth: .infinity, minHeight: height)
                .background(enabled ? color : color.opacity(0.5), in: RoundedRectangle(cornerRadius: 8))
        }
        .buttonStyle(PressScaleStyle(scale: 0.98))
        .disabled(!enabled)
    }
}

/// `HorizontalDivider` in GameNative's panels: outlineVariant at 30%.
struct PanelDivider: View {
    var color: Color = Scheme.outlineVariant.opacity(0.3)

    var body: some View {
        Rectangle().fill(color).frame(height: 1)
    }
}

/// `MessageDialog`: a Material 3 alert dialog.
struct MessageDialog: View {
    let title: LocalizedStringKey
    var message: String?
    let confirm: LocalizedStringKey
    var dismiss: LocalizedStringKey?
    var destructive = false
    let onConfirm: () -> Void
    var onDismiss: () -> Void = {}

    var body: some View {
        ZStack {
            Color.black.opacity(0.5)
                .ignoresSafeArea()
                .onTapGesture(perform: onDismiss)
            VStack(alignment: .leading, spacing: 16) {
                Text(title)
                    .textStyle(.headlineSmall, weight: .regular)
                    .foregroundStyle(Scheme.onSurface)
                if let message {
                    Text(message)
                        .textStyle(.bodyMedium)
                        .foregroundStyle(Scheme.onSurfaceVariant)
                }
                HStack(spacing: 8) {
                    Spacer()
                    if let dismiss {
                        Button(action: onDismiss) {
                            Text(dismiss).textStyle(.labelLarge).padding(.horizontal, 12).padding(.vertical, 10)
                        }
                        .foregroundStyle(Scheme.primary)
                    }
                    Button(action: onConfirm) {
                        Text(confirm).textStyle(.labelLarge).padding(.horizontal, 12).padding(.vertical, 10)
                    }
                    .foregroundStyle(destructive ? Pluvia.accentDanger : Scheme.primary)
                }
            }
            .padding(24)
            .frame(maxWidth: 380)
            .background(Scheme.surfaceContainerHigh, in: RoundedRectangle(cornerRadius: 28))
            .padding(.horizontal, 32)
        }
        .transition(.opacity)
    }
}

/// The sliding panels GameNative overlays on the library: a scrim that
/// dismisses on tap, and a panel sliding in from one edge.
struct SidePanel<Content: View>: View {
    enum Edge { case leading, trailing }

    let isOpen: Bool
    let edge: Edge
    let width: CGFloat
    var cornerRadius: CGFloat = 24
    var scrimOpacity: Double = 0.6
    let onDismiss: () -> Void
    @ViewBuilder var content: () -> Content

    var body: some View {
        ZStack(alignment: edge == .leading ? .leading : .trailing) {
            if isOpen {
                Color.black.opacity(scrimOpacity)
                    .ignoresSafeArea()
                    .contentShape(Rectangle())
                    .onTapGesture(perform: onDismiss)
                    .transition(.opacity)
                content()
                    .frame(width: width)
                    .frame(maxHeight: .infinity)
                    .background(
                        UnevenRoundedRectangle(
                            topLeadingRadius: edge == .trailing ? cornerRadius : 0,
                            bottomLeadingRadius: edge == .trailing ? cornerRadius : 0,
                            bottomTrailingRadius: edge == .leading ? cornerRadius : 0,
                            topTrailingRadius: edge == .leading ? cornerRadius : 0)
                        .fill(Scheme.surface)
                        .shadow(color: .black.opacity(0.5), radius: 24)
                        .ignoresSafeArea()
                    )
                    .transition(.move(edge: edge == .leading ? .leading : .trailing))
            }
        }
        .animation(isOpen ? .panelIn : .panelOut, value: isOpen)
        .allowsHitTesting(isOpen)
    }
}

/// `SkeletonText` / `GameSkeletonLoader`'s pulse.
struct Shimmer: ViewModifier {
    @State private var dim = true

    func body(content: Content) -> some View {
        content
            .opacity(dim ? 0.1 : 0.25)
            .animation(.easeInOut(duration: 1.5).repeatForever(autoreverses: true), value: dim)
            .onAppear { dim = false }
    }
}

extension View {
    func shimmer() -> some View { modifier(Shimmer()) }
}

/// `FlowRow`: children laid out left to right, wrapping.
struct FlowLayout: Layout {
    var spacing: CGFloat = 8
    var lineSpacing: CGFloat = 8
    var alignment: HorizontalAlignment = .leading

    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
        let rows = arrange(proposal: proposal, subviews: subviews)
        let height = rows.reduce(0) { $0 + $1.height } + CGFloat(max(0, rows.count - 1)) * lineSpacing
        let width = rows.map(\.width).max() ?? 0
        return CGSize(width: proposal.width ?? width, height: height)
    }

    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
        var y = bounds.minY
        for row in arrange(proposal: proposal, subviews: subviews) {
            var x = alignment == .center ? bounds.minX + (bounds.width - row.width) / 2 : bounds.minX
            for index in row.indices {
                let size = subviews[index].sizeThatFits(.unspecified)
                subviews[index].place(at: CGPoint(x: x, y: y), proposal: ProposedViewSize(size))
                x += size.width + spacing
            }
            y += row.height + lineSpacing
        }
    }

    private struct Row { var indices: [Int] = []; var width: CGFloat = 0; var height: CGFloat = 0 }

    private func arrange(proposal: ProposedViewSize, subviews: Subviews) -> [Row] {
        let maxWidth = proposal.width ?? .infinity
        var rows: [Row] = [Row()]
        for index in subviews.indices {
            let size = subviews[index].sizeThatFits(.unspecified)
            let extra = rows[rows.count - 1].indices.isEmpty ? size.width : size.width + spacing
            if rows[rows.count - 1].width + extra > maxWidth, !rows[rows.count - 1].indices.isEmpty {
                rows.append(Row())
            }
            let added = rows[rows.count - 1].indices.isEmpty ? size.width : size.width + spacing
            rows[rows.count - 1].indices.append(index)
            rows[rows.count - 1].width += added
            rows[rows.count - 1].height = max(rows[rows.count - 1].height, size.height)
        }
        return rows.filter { !$0.indices.isEmpty }
    }
}

/// The Steam mark GameNative draws on every card's corner.
struct SteamIcon: View {
    var size: CGFloat = 12

    var body: some View {
        Image("SteamLogo")
            .renderingMode(.template)
            .resizable()
            .aspectRatio(contentMode: .fit)
            .frame(width: size, height: size)
    }
}

/// `FormatUtils.formatBytes`.
enum ByteFormat {
    static func string(_ bytes: Int64) -> String {
        let formatter = ByteCountFormatter()
        formatter.countStyle = .file
        formatter.allowedUnits = [.useKB, .useMB, .useGB, .useTB]
        // "0 KB" rather than "Zero KB", which reads as prose.
        formatter.allowsNonnumericFormatting = false
        return formatter.string(fromByteCount: bytes)
    }
}
