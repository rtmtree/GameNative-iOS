import SwiftUI
import UIKit

enum EngineLaunchError: LocalizedError {
    case noExecutable
    case only64Bit(String)
    case alreadyRunning

    var errorDescription: String? {
        switch self {
        case .noExecutable:
            return "This game has no Windows program GameNative32 can find to start."
        case .only64Bit(let exe):
            return "\(exe) is a 64-bit program. GameNative32 runs 32-bit games only."
        case .alreadyRunning:
            return "A game is still running."
        }
    }
}

/// Play, for GameNative32: runs an installed game on the Hangover 32-bit engine, with its
/// files in a GameNative container (`GameContainer`).
///
/// Two players: Hybrid, the default -- the engine as wasm in a web view for the CPU, its GL
/// drawn natively (`Hangover32WebPlayerView`) -- and the native engine in this process
/// (`Hangover32PlayerView`), which `-gn32Engine native` (or that user default) picks.
///
/// Before the game: the container, the Steam account's facts and ownership ticket for the
/// engine's Steamworks layer, and the Steam session's pre-launch work (cloud saves down,
/// achievements seeded -- `SteamPlaySession`). After it: that session's post-game work
/// (achievements and cloud saves up, playtime).
@MainActor
final class EngineLauncher: GameLauncher {
    static let shared = EngineLauncher()

    private init() {
        #if DEBUG
        SteamSelfTest.runIfAsked()
        Self.playIfAsked()
        #endif
    }

    #if DEBUG
    /// `-gn32Play <game id>` (debug builds): plays an installed game a few seconds after start,
    /// as its Play button does, so a run on a device can be followed from the console with no tap.
    private static func playIfAsked() {
        let args = ProcessInfo.processInfo.arguments
        guard let i = args.firstIndex(of: "-gn32Play"), i + 1 < args.count else { return }
        let id = args[i + 1]
        Task { @MainActor in
            try? await Task.sleep(nanoseconds: 4_000_000_000)
            guard let game = Stores.game(id), let installed = DownloadManager.shared.installedGame(game) else {
                print("[gn32Play] \(id): not an installed game")
                return
            }
            print("[gn32Play] playing \(installed.name)")
            do {
                try await EngineLauncher.shared.launch(installed)
            } catch {
                print("[gn32Play] could not start: \(error.localizedDescription)")
            }
        }
    }
    #endif

    private var presented: UIViewController?
    private var session: SteamPlaySession?

    func launch(_ game: InstalledGame) async throws {
        guard presented == nil, !Hangover32Engine.shared.running else { throw EngineLaunchError.alreadyRunning }
        let exeRel = try Self.executable(for: game)
        guard let exe = PEImage.resolve(exeRel, in: game.folder) else { throw EngineLaunchError.noExecutable }

        let container = GameContainer(id: game.id)
        try container.prepare()

        var env = engineEnvironment(container)
        var steam: SteamPlaySession?
        if game.source == .steam, let appID = Self.steamAppID(game) {
            let s = SteamPlaySession(appID: appID, game: game, container: container)
            env.merge(await s.prepare(chooseCloud: { [weak self] count in
                await self?.askCloudChoice(count, game: game.name) ?? true
            })) { $1 }
            steam = s
            // A SteamStub-wrapped program: Valve's client, fetched the first time one is
            // played, and the engine's client-host switches (`SteamClientFiles`). Without the
            // files the game still starts, and the wrapper says why it stops.
            if SteamClientFiles.isWrapped(folder: game.folder, launch: exe) {
                if !SteamClientFiles.isInstalled {
                    do { try await SteamClientFiles.install() } catch {
                        print("[gn32] Steam client files not fetched: \(error.localizedDescription)")
                    }
                }
                if SteamClientFiles.isInstalled { env.merge(SteamClientFiles.environment) { $1 } }
            }
        }

        // The launcher fixups VNHub applies: a launcher this engine cannot run swapped for the
        // game it starts, the start token a game expects from its launcher, and the settings
        // files a launcher would have written (into the profile's Documents, where the game
        // looks for them in this layout).
        let target = HangoverLaunch.standInForLauncher(exeURL: exe)
        let exeDir = target.deletingLastPathComponent()
        let args = HangoverLaunch.launchArguments(root: exeDir, args: nil)
        HangoverLaunch.seedLauncherConfig(root: exeDir, docs: container.documents, args: args)
        HangoverLaunch.seedPrinceOfPersiaHardware(root: exeDir)
        HangoverLaunch.seedSonic4MainConf(root: exeDir)
        if Self.hybrid, let exeRel = Self.relativePath(of: target, in: game.folder) {
            var published: [String: URL] = [:]
            let run = WebEngineRun(title: game.name, exe: exeRel, args: args,
                                   environment: webEnvironment(env, container: container, published: &published),
                                   session: EngineWebServer.Session(
                                       gameRoot: game.folder, driveC: container.driveC,
                                       registry: container.wine.appendingPathComponent(EngineWebServer.registryName),
                                       logs: container.root.appendingPathComponent("logs", isDirectory: true),
                                       extra: published))
            return presentWeb(run, steam: steam)
        }
        let exeName = target.lastPathComponent
        let run = EngineRun(title: game.name, exe: target, root: game.folder, docs: container.documents,
                            commandLine: args.map { "\(exeName) \($0)" } ?? exeName, environment: env)
        present(run, steam: steam)
    }

    /// Hybrid unless `gn32Engine` says native, or the build has no web engine.
    static var hybrid: Bool {
        UserDefaults.standard.string(forKey: "gn32Engine") != "native" && EngineWebServer.shared.isAvailable
    }

    // MARK: - The run

    private func present(_ run: EngineRun, steam: SteamPlaySession?) {
        session = steam
        let engine = Hangover32Engine.shared
        engine.onRunEnded = { [weak self] in self?.runEnded() }
        let view = Hangover32PlayerView(run: run) { [weak self] in self?.dismissPlayer() }
            .preferredColorScheme(.dark)
        let host = PlayerHostingController(rootView: AnyView(view))
        host.modalPresentationStyle = .fullScreen
        presented = host
        UIApplication.shared.isIdleTimerDisabled = true
        steam?.gameStarted()
        Self.topViewController()?.present(host, animated: true)
    }

    private func presentWeb(_ run: WebEngineRun, steam: SteamPlaySession?) {
        session = steam
        let view = Hangover32WebPlayerView(run: run) { [weak self] in self?.dismissWebPlayer() }
            .preferredColorScheme(.dark)
        let host = PlayerHostingController(rootView: AnyView(view))
        host.modalPresentationStyle = .fullScreen
        presented = host
        UIApplication.shared.isIdleTimerDisabled = true
        steam?.gameStarted()
        Self.topViewController()?.present(host, animated: true)
    }

    /// The web player closes after its saves are written back, so the session can finish now.
    private func dismissWebPlayer() {
        UIApplication.shared.isIdleTimerDisabled = false
        presented?.dismiss(animated: true)
        presented = nil
        finishSession()
    }

    private func dismissPlayer() {
        UIApplication.shared.isIdleTimerDisabled = false
        presented?.dismiss(animated: true)
        presented = nil
        // A run that already ended has nothing more to report.
        if !Hangover32Engine.shared.running { finishSession() }
    }

    /// The engine handed back: the game's files are closed and on disk.
    private func runEnded() {
        if presented == nil { finishSession() }
    }

    private func finishSession() {
        guard let s = session else { return }
        session = nil
        Task { await s.finish() }
    }

    /// A save changed both here and in Steam Cloud since they last matched: which to keep.
    private func askCloudChoice(_ count: Int, game: String) async -> Bool {
        await withCheckedContinuation { (done: CheckedContinuation<Bool, Never>) in
            let alert = UIAlertController(
                title: "Save conflict",
                message: "\(count) save file(s) of \(game) changed both on this device and in Steam Cloud. "
                    + "Which saves do you want to keep?",
                preferredStyle: .alert)
            alert.addAction(UIAlertAction(title: "Steam Cloud", style: .default) { _ in done.resume(returning: true) })
            alert.addAction(UIAlertAction(title: "This device", style: .default) { _ in done.resume(returning: false) })
            guard let top = Self.topViewController() else { return done.resume(returning: true) }
            top.present(alert, animated: true)
        }
    }

    // MARK: - Choosing the program

    /// The store's launch entries first, in its order, then any program in the folder: the
    /// first that is a 32-bit Windows image.
    static func executable(for game: InstalledGame) throws -> String {
        var seen = Set<String>()
        let candidates = (game.launchExecutables + CustomGamesStore.executables(in: game.folder))
            .filter { seen.insert($0.lowercased()).inserted }
        var first64: String?
        for rel in candidates {
            guard let url = PEImage.resolve(rel, in: game.folder) else { continue }
            switch PEImage.machine(of: url) {
            case .i386: return rel
            case .amd64: if first64 == nil { first64 = url.lastPathComponent }
            default: continue
            }
        }
        if let exe = first64 { throw EngineLaunchError.only64Bit(exe) }
        throw EngineLaunchError.noExecutable
    }

    static func steamAppID(_ game: InstalledGame) -> UInt32? {
        game.id.split(separator: "_").last.flatMap { UInt32($0) }
    }

    // MARK: - The engine's environment

    private func engineEnvironment(_ container: GameContainer) -> [String: String] {
        var env = [
            // The GameNative layout: saves into the container's drive_c, as on Android.
            "HG32_DRIVE_C": container.driveC.path,
            "HG32_USER": GameContainer.user,
        ]
        // Wine's core, as VNHub runs it by default: the runtime system32 the engine searches
        // after the game's own and the system directory, where the in-process server and
        // win32u read their NLS tables, and that server's own writable prefix.
        if let rt = Bundle.main.url(forResource: "Runtime32", withExtension: nil),
           FileManager.default.fileExists(atPath: rt.appendingPathComponent("ntdll.dll").path) {
            env["HG32_RUNTIME_SYSDIR"] = rt.path
            env["HGW_NLSDIR"] = rt.path
            env["HG32_PREFIX"] = container.serverPrefix.path
            for k in ["HG32_NTDLL", "HG32_KERNELBASE", "HG32_WINE_GDI", "HG32_WINE_USER"] { env[k] = "1" }
        }
        return env
    }

    /// The same environment for the wasm engine, whose files are the page's: drive_c at
    /// /drive_c, Wine's core named by the page itself (`core=wine`), and the Steam session's
    /// files outside the container's drive_c (the ownership ticket, the achievement schema)
    /// published under /windows/hgsteam.
    private func webEnvironment(_ env: [String: String], container: GameContainer,
                                published: inout [String: URL]) -> [String: String] {
        let native: Set = ["HG32_DRIVE_C", "HG32_RUNTIME_SYSDIR", "HGW_NLSDIR", "HG32_PREFIX",
                           "HG32_NTDLL", "HG32_KERNELBASE", "HG32_WINE_GDI", "HG32_WINE_USER"]
        var out = ["HG32_DRIVE_C": "/drive_c"]
        published = [:]
        let fm = FileManager.default
        for (key, value) in env where !native.contains(key) {
            guard value.hasPrefix("/") else { out[key] = value; continue }
            let url = URL(fileURLWithPath: value)
            var isDir: ObjCBool = false
            guard fm.fileExists(atPath: url.path, isDirectory: &isDir) else { continue }
            let name = url.lastPathComponent
            if isDir.boolValue {
                for f in (try? fm.contentsOfDirectory(atPath: url.path)) ?? [] where !f.hasPrefix(".") {
                    published["\(name)/\(f)"] = url.appendingPathComponent(f)
                }
            } else {
                published[name] = url
            }
            out[key] = "/windows/hgsteam/\(name)"
        }
        return out
    }

    /// `url`'s path under `root`, or nil when it is not under it.
    static func relativePath(of url: URL, in root: URL) -> String? {
        let base = root.resolvingSymlinksInPath().standardizedFileURL.pathComponents
        let comps = url.resolvingSymlinksInPath().standardizedFileURL.pathComponents
        guard comps.count > base.count, Array(comps.prefix(base.count)) == base else { return nil }
        return comps.dropFirst(base.count).joined(separator: "/")
    }

    private static func topViewController() -> UIViewController? {
        let scenes = UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }
        let scene = scenes.first { $0.activationState == .foregroundActive } ?? scenes.first
        var vc = scene?.keyWindow?.rootViewController ?? scene?.windows.first?.rootViewController
        while let next = vc?.presentedViewController { vc = next }
        return vc
    }
}

/// The player's controller: the home indicator and status bar out of the way of the game.
private final class PlayerHostingController: UIHostingController<AnyView> {
    /// Landscape, as Android GameNative runs a game: the on-screen controller's profiles are
    /// laid out for it.
    override var supportedInterfaceOrientations: UIInterfaceOrientationMask { .landscape }
    override var preferredInterfaceOrientationForPresentation: UIInterfaceOrientation { .landscapeRight }
    override var prefersHomeIndicatorAutoHidden: Bool { true }
    override var prefersStatusBarHidden: Bool { true }
    override var preferredScreenEdgesDeferringSystemGestures: UIRectEdge { .all }
}
