import SwiftUI

/// `AchievementsRow`: an InfoCard of achievement icons, as many as fit with a "+N" stack in
/// the last slot, over a gradient progress bar and "unlocked / total (percent)".
struct AchievementsSection: View {
    let achievements: [Achievement]
    @State private var showingAll = false

    private var sorted: [Achievement] {
        achievements.sorted {
            if $0.isUnlocked != $1.isUnlocked { return $0.isUnlocked }
            return ($0.unlockTime ?? .distantPast) > ($1.unlockTime ?? .distantPast)
        }
    }

    var body: some View {
        let unlocked = achievements.filter(\.isUnlocked).count
        let total = achievements.count
        Button { showingAll = true } label: {
            VStack(alignment: .leading, spacing: 6) {
                HStack(spacing: 2) {
                    Text("achievements")
                        .textStyle(.labelMedium, weight: .medium)
                        .foregroundStyle(Scheme.onSurfaceVariant)
                    Image(systemName: "chevron.right")
                        .font(.system(size: 11, weight: .semibold))
                        .foregroundStyle(Scheme.onSurfaceVariant)
                }
                VStack(alignment: .leading, spacing: 10) {
                    GeometryReader { geometry in
                        iconStrip(width: geometry.size.width)
                    }
                    .frame(height: iconSize(for: 320))
                    HStack(spacing: 8) {
                        GradientProgressBar(progress: total > 0 ? Double(unlocked) / Double(total) : 0, height: 8)
                        Text("achievements_progress_count \(unlocked) \(total) \(total > 0 ? unlocked * 100 / total : 0)")
                            .textStyle(.labelLarge, weight: .bold)
                            .monospacedDigit()
                            .foregroundStyle(Scheme.onSurface)
                            .lineLimit(1)
                            .fixedSize()
                        if total > 0 && unlocked == total {
                            Image(systemName: "star.fill")
                                .font(.system(size: 14))
                                .foregroundStyle(Color(hex: 0xFFD700))
                                .accessibilityLabel(Text("achievements_complete"))
                        }
                    }
                }
            }
            .padding(14)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(Scheme.surfaceContainerHigh, in: RoundedRectangle(cornerRadius: 16))
        }
        .buttonStyle(PressScaleStyle(scale: 1.01))
        .padding(.top, 10)
        .padding(.bottom, 36)
        .sheet(isPresented: $showingAll) {
            AchievementsList(achievements: sorted)
                .presentationDetents([.medium, .large])
                .presentationBackground(Scheme.surface)
                .preferredColorScheme(.dark)
        }
    }

    private func iconSize(for width: CGFloat) -> CGFloat { 48 }

    private func iconStrip(width: CGFloat) -> some View {
        let minimum: CGFloat = 48, spacing: CGFloat = 8
        let total = sorted.count
        let fit = max(1, Int((width + spacing) / (minimum + spacing)))
        let slots = min(fit, total)
        let size = total >= fit ? (width - spacing * CGFloat(slots - 1)) / CGFloat(max(slots, 1)) : minimum
        let showStack = total > slots
        let shown = showStack ? max(0, slots - 1) : slots
        return HStack(spacing: spacing) {
            ForEach(sorted.prefix(shown)) { achievement in
                AchievementIcon(achievement: achievement, size: size, corner: 8, masked: achievement.isHiddenLocked)
            }
            if showStack {
                ZStack {
                    AchievementIcon(achievement: sorted[shown], size: size, corner: 8, masked: sorted[shown].isHiddenLocked)
                    Color.black.opacity(0.55)
                    Text("+\(total - shown)")
                        .textStyle(.labelLarge, weight: .semibold)
                        .foregroundStyle(.white)
                }
                .frame(width: size, height: size)
                .clipShape(RoundedRectangle(cornerRadius: 8))
            }
        }
    }
}

/// `AchievementIcon`: grey while locked, a padlock in place of a secret one's art.
struct AchievementIcon: View {
    let achievement: Achievement
    let size: CGFloat
    let corner: CGFloat
    var masked = false

    var body: some View {
        ZStack {
            Scheme.surface
            if masked {
                Image(systemName: "lock.fill")
                    .font(.system(size: size / 3))
                    .foregroundStyle(Scheme.onSurfaceVariant)
            } else {
                RemoteImage([achievement.previewIcon], maxPixel: 128)
                    .saturation(achievement.isUnlocked ? 1 : 0)
            }
        }
        .frame(width: size, height: size)
        .clipShape(RoundedRectangle(cornerRadius: corner))
    }
}

/// `AchievementsDialog`: every achievement, unlocked first, with secret locked ones summed
/// up in one row.
private struct AchievementsList: View {
    let achievements: [Achievement]

    var body: some View {
        let hidden = achievements.filter(\.isHiddenLocked)
        ScrollView {
            VStack(alignment: .leading, spacing: 8) {
                Text("achievements")
                    .textStyle(.headlineSmall, weight: .bold)
                    .foregroundStyle(Scheme.onSurface)
                    .padding(.bottom, 8)
                ForEach(achievements.filter { !$0.isHiddenLocked }) { achievement in
                    row(achievement)
                }
                if !hidden.isEmpty {
                    HStack(spacing: 12) {
                        Text("+\(hidden.count)")
                            .textStyle(.titleMedium, weight: .semibold)
                            .foregroundStyle(Scheme.onSurfaceVariant)
                            .frame(width: 40, height: 40)
                            .background(Scheme.surface, in: RoundedRectangle(cornerRadius: 6))
                        VStack(alignment: .leading, spacing: 2) {
                            Text("achievements_hidden_remaining \(hidden.count)")
                                .textStyle(.bodyMedium, weight: .semibold)
                            Text("achievements_hidden_subtitle")
                                .textStyle(.bodySmall)
                                .foregroundStyle(Scheme.onSurfaceVariant)
                        }
                    }
                    .padding(12)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .background(Scheme.surfaceContainerHigh, in: RoundedRectangle(cornerRadius: 12))
                }
            }
            .padding(20)
        }
        .foregroundStyle(Scheme.onSurface)
    }

    private func row(_ achievement: Achievement) -> some View {
        HStack(spacing: 12) {
            AchievementIcon(achievement: achievement, size: 40, corner: 6)
            VStack(alignment: .leading, spacing: 2) {
                Text(achievement.displayName)
                    .textStyle(.bodyMedium, weight: .semibold)
                    .lineLimit(1)
                if !achievement.description.isEmpty {
                    Text(achievement.description)
                        .textStyle(.bodySmall)
                        .foregroundStyle(Scheme.onSurfaceVariant)
                        .lineLimit(2)
                }
                if let time = achievement.unlockTime {
                    Text("achievements_unlocked_at \(time.formatted(date: .abbreviated, time: .omitted)) \(time.formatted(date: .omitted, time: .shortened))")
                        .textStyle(.labelSmall)
                        .foregroundStyle(Pluvia.statusInstalled)
                }
            }
            Spacer(minLength: 0)
        }
        .padding(12)
        .background(Scheme.surfaceContainerHigh, in: RoundedRectangle(cornerRadius: 12))
    }
}

/// `GradientProgressBar`: the brand gradient over a faint track.
struct GradientProgressBar: View {
    let progress: Double
    var height: CGFloat = 6

    var body: some View {
        GeometryReader { geometry in
            ZStack(alignment: .leading) {
                Capsule().fill(Scheme.onSurface.opacity(0.15))
                if progress > 0 {
                    Capsule()
                        .fill(LinearGradient(colors: Pluvia.brandGradient, startPoint: .leading, endPoint: .trailing))
                        .frame(width: max(height, geometry.size.width * min(1, progress)))
                }
            }
        }
        .frame(height: height)
    }
}
