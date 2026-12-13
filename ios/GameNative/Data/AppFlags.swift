import Foundation

/// What this build offers. GameNative shows every store and every game; GameNative32 runs
/// 32-bit Windows games on the Hangover engine, so it hides the stores it does not offer and
/// lists only the Steam games it can run.
///
/// A store flag can be overridden at launch for testing, as any user default can:
/// `-hideGOG NO` shows GOG in a GameNative32 build.
enum AppFlags {
    #if GAMENATIVE32
    private static let hideStoresByDefault = true
    /// The Steam library lists only games with a 32-bit Windows build. Shown in the library's
    /// filters as a filter that is on and cannot be turned off.
    static let steam32BitOnly = true
    /// The library's Compatibility tab: the published list of how games run on this engine.
    static let showsCompatibility = true
    #else
    private static let hideStoresByDefault = false
    static let steam32BitOnly = false
    static let showsCompatibility = false
    #endif

    static var hideGOG: Bool { flag("hideGOG") }
    static var hideEpic: Bool { flag("hideEpic") }
    static var hideAmazon: Bool { flag("hideAmazon") }

    static func isHidden(_ source: GameSource) -> Bool {
        switch source {
        case .gog: hideGOG
        case .epic: hideEpic
        case .amazon: hideAmazon
        case .steam, .custom: false
        }
    }

    static func isHidden(_ tab: LibraryTab) -> Bool {
        if tab == .compatibility { return !showsCompatibility }
        return tab.source.map(isHidden) ?? false
    }

    /// Whether the library lists a game: a hidden store's games are not listed, nor, with
    /// `steam32BitOnly`, a game Steam's catalogue says is 64-bit only or an install found to be
    /// (`WindowsArch.isKnown64Bit`).
    static func lists(_ game: LibraryGame) -> Bool {
        if isHidden(game.source) { return false }
        if steam32BitOnly, game.source == .steam, game.extra["64bitOnly"] == "1" { return false }
        if steam32BitOnly, game.source != .custom, WindowsArch.isKnown64Bit(game.id) { return false }
        return true
    }

    private static func flag(_ key: String) -> Bool {
        UserDefaults.standard.object(forKey: key) == nil ? hideStoresByDefault : UserDefaults.standard.bool(forKey: key)
    }
}
