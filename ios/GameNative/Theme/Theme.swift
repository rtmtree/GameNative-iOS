import SwiftUI

// GameNative's palette (ui/theme/Color.kt and Theme.kt), one to one. The app is
// dark only, as GameNative is: `PluviaTheme` always picks the dark scheme.

extension Color {
    init(hex: UInt32, alpha: Double = 1) {
        self.init(.sRGB,
                  red: Double((hex >> 16) & 0xFF) / 255,
                  green: Double((hex >> 8) & 0xFF) / 255,
                  blue: Double(hex & 0xFF) / 255,
                  opacity: alpha)
    }
}

/// Material 3 dark color scheme as GameNative configures it, with the app icon's green as the
/// primary in place of GameNative's purple (0xA21CAF). The green is light, so what is drawn on
/// it is dark: white on it would be about 2:1, this about 8:1.
enum Scheme {
    static let primary = Color(hex: 0x84C139)
    static let onPrimary = Color(hex: 0x10210A)
    static let primaryContainer = primary.opacity(0.2)
    static let onPrimaryContainer = Color(hex: 0xFAFAFA)

    static let secondary = Color(hex: 0x27272A)
    static let secondaryContainer = secondary.opacity(0.8)
    static let onSecondaryContainer = Color(hex: 0xFAFAFA)

    static let tertiary = Color(hex: 0x00D4FF)

    static let background = Color(hex: 0x09090B)
    static let onBackground = Color(hex: 0xFAFAFA)
    static let surface = Color(hex: 0x09090B)
    static let onSurface = Color(hex: 0xFAFAFA)
    static let surfaceVariant = Color(hex: 0x27272A)
    static let onSurfaceVariant = Color(hex: 0x94969C)
    static let surfaceContainerHigh = Color(hex: 0x27272A)
    static let surfaceContainerHighest = Color(hex: 0x27272A).opacity(0.9)

    static let error = Color(hex: 0x7F1D1D)
    static let errorContainer = error.opacity(0.2)
    static let outline = Color(hex: 0x94969C)
    static let outlineVariant = Color(hex: 0x27272A)
    static let scrim = Color.black.opacity(0.5)
}

/// `PluviaTheme.colors`: the app's own colors beyond the Material scheme.
enum Pluvia {
    static let statusInstalled = Color(hex: 0x4CAF50)
    static let statusDownloading = Color(hex: 0x00BCD4)
    static let statusAvailable = Color(hex: 0x2196F3)
    static let statusAway = Color(hex: 0xFF9800)
    static let statusOffline = Color(hex: 0x9E9E9E)

    static let accentCyan = Color(hex: 0x00D4FF)
    static let accentPurple = Color(hex: 0x8B5CF6)
    static let accentPink = Color(hex: 0xEC4899)
    static let accentSuccess = Color(hex: 0x10B981)
    static let accentWarning = Color(hex: 0xF59E0B)
    static let accentDanger = Color(hex: 0xEF4444)

    static let surfacePanel = Color(hex: 0x12121A)
    static let surfaceElevated = Color(hex: 0x1A1A24)
    static let borderDefault = Color(hex: 0x3A3A4A)
    static let textMuted = Color(hex: 0x94969C)

    /// The icon's sky and grass.
    static let brandGradient = [accentCyan, Scheme.primary]
}

// MARK: - Typography

/// GameNative's Material type scale, set in Bricolage Grotesque. Sizes are in
/// points where Android has sp, which is the same number on both.
enum TextStyle {
    case displayLarge, displayMedium, displaySmall
    case headlineLarge, headlineMedium, headlineSmall
    case titleLarge, titleMedium, titleSmall
    case bodyLarge, bodyMedium, bodySmall
    case labelLarge, labelMedium, labelSmall

    var size: CGFloat {
        switch self {
        case .displayLarge: 57
        case .displayMedium: 45
        case .displaySmall: 36
        case .headlineLarge: 32
        case .headlineMedium: 28
        case .headlineSmall: 24
        case .titleLarge: 22
        case .titleMedium: 16
        case .titleSmall: 14
        case .bodyLarge: 16
        case .bodyMedium: 14
        case .bodySmall: 12
        case .labelLarge: 14
        case .labelMedium: 12
        case .labelSmall: 11
        }
    }

    var weight: Font.Weight {
        switch self {
        case .displayLarge, .displayMedium: .bold
        case .displaySmall, .headlineLarge, .headlineMedium: .semibold
        case .bodyLarge, .bodyMedium, .bodySmall: .regular
        default: .medium
        }
    }

    var tracking: CGFloat {
        switch self {
        case .displayLarge: -0.25
        case .titleMedium: 0.15
        case .titleSmall, .labelLarge: 0.1
        case .bodyLarge, .labelMedium, .labelSmall: 0.5
        case .bodyMedium: 0.25
        case .bodySmall: 0.4
        default: 0
        }
    }
}

extension Font {
    static func bricolage(_ size: CGFloat, weight: Font.Weight = .regular) -> Font {
        let name: String
        switch weight {
        case .ultraLight, .thin, .light: name = "BricolageGrotesque-Light"
        case .medium: name = "BricolageGrotesque-Medium"
        case .semibold: name = "BricolageGrotesque-SemiBold"
        case .bold: name = "BricolageGrotesque-Bold"
        case .heavy, .black: name = "BricolageGrotesque-ExtraBold"
        default: name = "BricolageGrotesque-Regular"
        }
        return .custom(name, size: size)
    }
}

extension View {
    /// `style = MaterialTheme.typography.x`, optionally with a weight override
    /// the way Compose's `fontWeight =` does.
    func textStyle(_ style: TextStyle, weight: Font.Weight? = nil) -> some View {
        font(.bricolage(style.size, weight: weight ?? style.weight))
            .tracking(style.tracking)
    }
}

// MARK: - Window size classes

/// `rememberWindowWidthClass()`: Material's breakpoints on the window width.
enum WindowWidthClass {
    case compact, medium, expanded

    init(width: CGFloat) {
        self = width < 600 ? .compact : (width < 840 ? .medium : .expanded)
    }

    var horizontalPadding: CGFloat {
        switch self { case .compact: 12; case .medium: 16; case .expanded: 20 }
    }

    var gridSpacing: CGFloat {
        switch self { case .compact: 8; case .medium: 10; case .expanded: 12 }
    }
}

private struct WindowWidthClassKey: EnvironmentKey {
    static let defaultValue = WindowWidthClass.compact
}

private struct WindowSizeKey: EnvironmentKey {
    static let defaultValue = CGSize(width: 390, height: 844)
}

private struct SafeInsetsKey: EnvironmentKey {
    static let defaultValue = EdgeInsets()
}

extension EnvironmentValues {
    var windowWidthClass: WindowWidthClass {
        get { self[WindowWidthClassKey.self] }
        set { self[WindowWidthClassKey.self] = newValue }
    }

    var windowSize: CGSize {
        get { self[WindowSizeKey.self] }
        set { self[WindowSizeKey.self] = newValue }
    }

    /// The window's safe-area insets, for full-bleed screens (the game page's
    /// hero) that still have to keep their buttons clear of the status bar.
    var safeInsets: EdgeInsets {
        get { self[SafeInsetsKey.self] }
        set { self[SafeInsetsKey.self] = newValue }
    }
}

/// `adaptivePanelWidth`: a side panel's preferred width, capped to a share of
/// the window so it never covers a phone.
func adaptivePanelWidth(_ preferred: CGFloat, in window: CGSize, maxFraction: CGFloat = 0.85) -> CGFloat {
    min(preferred, window.width * maxFraction)
}

// MARK: - Motion

extension Animation {
    /// `Spring.DampingRatioMediumBouncy` + `StiffnessMedium`.
    static let mediumBouncy = Animation.interpolatingSpring(stiffness: 1500, damping: 2 * 0.5 * sqrt(1500))
    /// `Spring.DampingRatioLowBouncy` + `StiffnessMediumLow`, the panels' slide.
    static let panelIn = Animation.interpolatingSpring(stiffness: 400, damping: 2 * 0.75 * sqrt(400))
    /// `Spring.DampingRatioNoBouncy` + `StiffnessMedium`.
    static let panelOut = Animation.interpolatingSpring(stiffness: 1500, damping: 2 * sqrt(1500))
}
