import SwiftUI

@main
struct GameNativeApp: App {
    init() {
        // Touch the shared state once at launch so the network monitor is
        // running and any paused download is listed before a screen asks.
        _ = NetworkMonitor.shared
        _ = DownloadManager.shared
        #if GAMENATIVE32
        // GameNative32: Play runs the game on the Hangover 32-bit engine.
        GameLaunch.launcher = EngineLauncher.shared
        #endif
    }

    var body: some Scene {
        WindowGroup {
            RootView()
                .preferredColorScheme(.dark)
        }
    }
}

/// `PluviaMain`'s routes: sign-in, then home (library or downloads), with
/// settings over the top.
struct RootView: View {
    private enum Route { case home, settings }
    private enum HomeDestination { case library, downloads }

    @State private var session = SteamSession.shared
    @State private var signIn = StoreSignIn.shared
    @State private var prefs = Prefs.shared
    @State private var route: Route = .home
    @State private var destination: HomeDestination = .library
    /// Sign-in opened from inside the app ("Sign in to Steam"), as opposed to
    /// the first screen of a signed-out launch.
    @State private var showingLogin = false

    var body: some View {
        GeometryReader { geometry in
            ZStack {
                Scheme.background.ignoresSafeArea()
                if needsLogin {
                    UserLoginScreen(onContinueOffline: {
                        prefs.skippedLogin = true
                        showingLogin = false
                    })
                    .transition(.opacity)
                } else {
                    switch route {
                    case .home:
                        switch destination {
                        case .library:
                            LibraryScreen(onSettings: { route = .settings },
                                          onDownloads: { destination = .downloads },
                                          onSteamSignIn: steamSignIn)
                        case .downloads:
                            DownloadsScreen(onBack: { destination = .library })
                                .transition(.move(edge: .trailing))
                        }
                    case .settings:
                        SettingsScreen(onBack: { route = .home }, onSignIn: steamSignIn)
                            .transition(.move(edge: .trailing))
                    }
                }
            }
            .overlay(alignment: .bottom) {
                if let message = signIn.message {
                    Snackbar(text: message) { signIn.message = nil }
                        .padding(.bottom, 16)
                }
            }
            .fullScreenCover(item: $signIn.presenting) { source in
                StoreSignInSheet(source: source)
                    .preferredColorScheme(.dark)
            }
            .environment(\.windowSize, geometry.size)
            .environment(\.safeInsets, geometry.safeAreaInsets)
            .environment(\.windowWidthClass, WindowWidthClass(width: geometry.size.width))
            .animation(.easeInOut(duration: 0.25), value: needsLogin)
            .animation(.easeInOut(duration: 0.25), value: route)
            .animation(.easeInOut(duration: 0.25), value: destination)
        }
        .onChange(of: session.isLoggedIn) { _, loggedIn in
            if loggedIn { showingLogin = false }
        }
    }

    private var needsLogin: Bool {
        if session.isLoggedIn { return false }
        // Signing in to another store from the login screen counts as getting past it.
        if !showingLogin && Stores.all.contains(where: { $0.source != .custom && !AppFlags.isHidden($0.source) && $0.isLoggedIn }) { return false }
        return showingLogin || !prefs.skippedLogin
    }

    private func steamSignIn() {
        if session.isLoggedIn {
            session.isOffline = false
            Task { await session.refreshLibrary(force: true) }
        } else {
            route = .home
            showingLogin = true
        }
    }
}
