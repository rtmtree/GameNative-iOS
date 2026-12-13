import Foundation

// Copied from VNHub (RTMHub-iOS GameReady/HangoverLaunch.swift), which runs
// the same engine: the fixups are the same games refusing to start for the
// same reasons, whichever app starts them.

/// The things a game's own launcher would have done, done by hand.
///
/// These used to live on `Hangover32Engine`, beside the native engine, and the
/// wasm players reached across for them. The native engine is gone; the fixups
/// are not engine work at all — they read a bottle's files and write the file
/// the game is about to look for — so they sit on their own now and both
/// players call them the same way.
///
/// Every one of them is a specific game refusing to start for a specific
/// reason, worked out from what the guest said as it died. The comments are
/// the evidence, and are worth more than the code.
nonisolated enum HangoverLaunch {

    /// The guest's C:\game, the exe's path inside it, and the guest's
    /// Documents folder, for a 32-bit game.
    ///
    /// C:\game is the bottle's game folder, with the exe wherever it sits
    /// inside it -- what Windows and Steam give a game: its install folder,
    /// with the program started in its own subfolder (the engine starts it
    /// there). It used to be the exe's own directory, and a
    /// game whose data sits beside its binaries' folder could not reach it:
    /// `..\data` left the guest's root and the manifest never published it.
    /// Measured on an iPhone Air, 2026-10-26: Don't Starve (bin\ beside
    /// data\) asserted "Missing Shader" after 20 M instructions, Deadlight
    /// (Binaries\Win32\ two levels under Engine\ and its content) exited
    /// before drawing; Azure Striker Gunvolt (exe\ beside data\) and Phantom
    /// Breaker (bin\ beside data\) are laid out the same way.
    ///
    /// Saves stay with the player: a Documents folder beside the exe from
    /// before moves up to the root the first time, unless the root already
    /// has one.
    static func guestLayout(gameRoot: URL, exeURL: URL) -> (root: URL, exe: String, docs: URL) {
        let fm = FileManager.default
        let rootComps = gameRoot.resolvingSymlinksInPath().standardizedFileURL.pathComponents
        let exeComps = exeURL.resolvingSymlinksInPath().standardizedFileURL.pathComponents
        var root = exeURL.deletingLastPathComponent()
        var exe = exeURL.lastPathComponent
        if exeComps.count > rootComps.count + 1, Array(exeComps.prefix(rootComps.count)) == rootComps {
            root = gameRoot
            exe = exeComps.dropFirst(rootComps.count).joined(separator: "/")
        }
        let docs = root.appendingPathComponent("Documents")
        let before = exeURL.deletingLastPathComponent().appendingPathComponent("Documents")
        if before.standardizedFileURL.path != docs.standardizedFileURL.path,
           fm.fileExists(atPath: before.path), !fm.fileExists(atPath: docs.path) {
            do {
                try fm.moveItem(at: before, to: docs)
                print("[launch] Documents moved up to the game folder: \(before.path) -> \(docs.path)")
            } catch {
                print("[launch] Documents NOT moved from \(before.path): \(error)")
            }
        }
        try? fm.createDirectory(at: docs, withIntermediateDirectories: true)
        return (root, exe, docs)
    }

    /// Write the settings file the game's own launcher would have written.
    ///
    /// Steins;Gate will not boot without
    /// `Documents/My Games/mages_steam/STEINS;GATE/eng/config.dat`. Without it
    /// the guest prints "There is an error importing setup files. Please try
    /// again from launcher." and then dies in `Bind_Manager()`. That file
    /// lives in the Windows USER PROFILE rather than the game folder, so it
    /// never comes along when the game is copied onto a device -- and the
    /// launcher's Win32 dialog does not come up under this runtime, so there
    /// is nothing on the device that can create it.
    ///
    /// Confirmed rather than guessed: hiding the file on an install that
    /// works reproduces the device's failure exactly, `Bind_Manager()` and
    /// all, and restoring it clears both errors.
    ///
    /// 72 bytes, little-endian -- width at 0x2C, height at 0x30, and two
    /// flags, taken from a working install. Written only when absent: the
    /// game rewrites this file with the player's own settings and those have
    /// to survive.
    static func seedLauncherConfig(root: URL, docs: URL, args: String?) {
        // Identify the game by its own startup argument OR by the data
        // folders this build ships. The argument alone is not enough: a
        // bottle configured without it needs the file just the same, and
        // whether it is set is up to whoever made the bottle.
        let fm = FileManager.default
        // Three ways in, because no one of them covers the builds that exist.
        // The argument is set only when whoever made the bottle set it. `GATE/`
        // is the Committee of Zero patch's folder, so it recognises a patched
        // copy and misses a plain one -- which is what the Steam tab downloads,
        // and which therefore never got its config written. `USRDIR/script.mpk`
        // is the engine's own data file and identifies the game itself.
        let isSteinsGate = args?.contains("mages_sgate") == true
            || (fm.fileExists(atPath: root.appendingPathComponent("GATE").path)
                && fm.fileExists(atPath: root.appendingPathComponent("USRDIR").path))
            || fm.fileExists(atPath: root.appendingPathComponent("USRDIR/script.mpk").path)
        guard isSteinsGate else { return }
        // `eng` is what the Steam build asks for; it is the path the guest
        // named when it failed.
        let dir = docs.appendingPathComponent("My Games/mages_steam/STEINS;GATE/eng")
        let cfg = dir.appendingPathComponent("config.dat")
        guard !fm.fileExists(atPath: cfg.path) else { return }
        try? fm.createDirectory(at: dir, withIntermediateDirectories: true)

        var bytes = [UInt8](repeating: 0, count: 72)
        func put32(_ v: UInt32, _ off: Int) {
            bytes[off]     = UInt8(v & 0xFF)
            bytes[off + 1] = UInt8((v >> 8) & 0xFF)
            bytes[off + 2] = UInt8((v >> 16) & 0xFF)
            bytes[off + 3] = UInt8((v >> 24) & 0xFF)
        }
        put32(1280, 0x2C)   // width
        put32(720,  0x30)   // height
        put32(1,    0x38)   // the two flags the launcher sets
        put32(1,    0x44)
        try? Data(bytes).write(to: cfg)
    }

    /// The file Prince of Persia's launcher would have left behind.
    ///
    /// The Sands of Time does not probe the card itself. Its launcher runs the
    /// DirectX detection tests, writes what it found to `Hardware.ini`, and
    /// only then starts the game; `GameSettingsMgr::FindAvailableDisplayMode`
    /// reads its resolution list straight out of that file. The engine starts
    /// the game directly — there is no launcher — so the file never exists,
    /// the mode list is empty, and the game logs
    ///
    ///   [Fatal] GameSettingsMgr::FindAvailableDisplayMode() - Unable to find
    ///   a display mode
    ///
    /// then calls ExitProcess(1001) after loading its textures and before
    /// drawing a single frame. That is a clean exit with no error, which is
    /// why it read as the engine giving up rather than the game.
    ///
    /// Seeding it is the launcher's job done by hand. The modes listed are the
    /// ones this engine's D3D9 actually advertises, at both depths the game
    /// looks for; the capability block is the one from an install where the
    /// game runs. Written only when absent, so a player's own edits survive.
    static func seedPrinceOfPersiaHardware(root: URL) {
        let fm = FileManager.default
        let names = Set(((try? fm.contentsOfDirectory(atPath: root.path)) ?? [])
                            .map { $0.lowercased() })
        // By the launcher resources rather than the exe: the bottle may be set
        // to start either POP.EXE or the launcher beside it.
        guard names.contains("poplauncherres.dll") || names.contains("pop.exe") else { return }
        guard !names.contains("hardware.ini") else { return }

        let modes = [(640, 480), (800, 600), (1024, 768), (1280, 1024)]
        let resolutions = ([16, 32].flatMap { depth in
            modes.map { "\($0.0),\($0.1),\(depth)" }
        }).joined(separator: ", ")

        let formats = """
        TextureFormats=D3DFMT_A8R8G8B8, D3DFMT_X8R8G8B8, D3DFMT_R5G6B5, \
        D3DFMT_A1R5G5B5, D3DFMT_X1R5G5B5, D3DFMT_DXT1, D3DFMT_DXT3, D3DFMT_DXT5
        RenderTargets=D3DFMT_A8R8G8B8, D3DFMT_R5G6B5
        BufferDepths=D3DFMT_D16, D3DFMT_D24X8, D3DFMT_D24S8
        """

        let ini = """
        [CONFIG]
        Version=1
        DontDisplayErrors=0
        [VIDEO]
        Description=Hangover-32 Direct3D 9
        Resolutions=\(resolutions)
        AdapterFormats=D3DFMT_R5G6B5, D3DFMT_X8R8G8B8
        [D3DFMT_R5G6B5]
        \(formats)
        [D3DFMT_X8R8G8B8]
        \(formats)
        [CAPS]
        NonPow2Textures=0
        StreamsCount=16
        PureDevice=1
        WFog=1
        ZFog=1
        PixelFog=1
        FogRange=1
        VertexFog=1
        ZBias=0
        SquareOnlyTextures=0
        CanStretchRect=1
        AlphaPalette=1
        MaxVertexShaderConst=256
        FullscreenGamma=1
        AllowDisableVSync=1
        ShadowScaling=1
        ColorDiffusion=1
        ForceVSFog=1
        InvertFogRange=0
        ZEnableFix=0

        """
        try? ini.write(to: root.appendingPathComponent("Hardware.ini"),
                       atomically: true, encoding: .utf8)
    }

    /// The startup argument the game's own launcher would have passed.
    ///
    /// STEINS;GATE's Game.exe compares lpCmdLine byte-for-byte against
    /// "mages_sgate" and otherwise puts up "Please launch from launcher." and
    /// quits -- the check is at 0x0046f780 in its decrypted .text, and its one
    /// caller passes WinMain's third argument. It is a hand-off token, not a
    /// licence check, and Launcher.exe is a themed GDI+ dialog app with 349
    /// imports this engine does not have, so running the real launcher to
    /// obtain it is not an option.
    ///
    /// Supplied here rather than relying on the bottle's startupArgs, for the
    /// same reason seedLauncherConfig identifies the game by its data files: a
    /// bottle made by the Steam tab has no arguments set, and whoever made it
    /// had no way to know this one was needed.
    /// The real Unreal binary behind a root stub launcher, if this is one.
    ///
    /// Narrow on purpose: only when the chosen exe sits AT THE ROOT (an exe
    /// already under `Binaries/Win64` is the real one), an `Engine` directory
    /// sits beside it, and a `-Win64-Shipping.exe` is actually there.
    static func unrealShippingExecutable(gameRoot: URL, chosen: String) -> String? {
        guard !chosen.contains("/") else { return nil }
        let fm = FileManager.default
        guard fm.fileExists(atPath: gameRoot.appendingPathComponent("Engine").path)
        else { return nil }
        let project = (chosen as NSString).deletingPathExtension
        let dir = "\(project)/Binaries/Win64"
        guard let names = try? fm.contentsOfDirectory(
            atPath: gameRoot.appendingPathComponent(dir).path) else { return nil }
        guard let shipping = names.first(where: {
            $0.lowercased().hasSuffix("-win64-shipping.exe")
        }) else { return nil }
        return "\(dir)/\(shipping)"
    }

    /// Write the main.conf the game's own launcher would have written.
    ///
    /// Sonic the Hedgehog 4: Episode I is started through SonicLauncher.exe,
    /// a Java program in an exe wrapper (Launch4j) that this runtime cannot
    /// run. The launcher writes main.conf beside the game, and the game reads
    /// it before anything else: without it, "Couldn't open main.conf ." and
    /// three frames.
    ///
    /// The format is the game's own reader (Sonic_vis.exe at 0x45a780): 53
    /// bytes, little-endian. Magic 0x0132DE9D; width and height (u16);
    /// fullscreen, language (0 English, 1 German, ...), input (1 keyboard,
    /// 0 pad), vibration and display adapter (u8); nine DirectInput key codes
    /// for left, right, up, down, A, B, X, Y and Start (u32); end marker
    /// 0x6A5. The keys are the ones the on-screen pads press -- the arrows,
    /// Z X C V, Enter. Measured on the Mac harness, 2026-10-26: "Configuration
    /// read in successfully" and the title screen, 24 000 frames in 12 G
    /// instructions. A main.conf already there is the player's and is kept.
    static func seedSonic4MainConf(root: URL) {
        let fm = FileManager.default
        let names = Set(((try? fm.contentsOfDirectory(atPath: root.path)) ?? []).map { $0.lowercased() })
        guard names.contains("soniclauncher.exe"),
              names.contains("sonic_vis.exe") || names.contains("sonic_xp.exe"),
              !names.contains("main.conf") else { return }
        var b = Data()
        func u8(_ v: UInt8) { b.append(v) }
        func u16(_ v: UInt16) { withUnsafeBytes(of: v.littleEndian) { b.append(contentsOf: $0) } }
        func u32(_ v: UInt32) { withUnsafeBytes(of: v.littleEndian) { b.append(contentsOf: $0) } }
        u32(0x0132DE9D)
        u16(1280); u16(720)
        u8(1)          // fullscreen
        u8(0)          // English
        u8(1)          // keyboard
        u8(1)          // vibration
        u8(0)          // the first adapter
        // DIK_LEFT, DIK_RIGHT, DIK_UP, DIK_DOWN; A B X Y = Z X C V; Start = Enter.
        for key: UInt32 in [0xCB, 0xCD, 0xC8, 0xD0, 0x2C, 0x2D, 0x2E, 0x2F, 0x1C] { u32(key) }
        u32(0x6A5)
        do {
            try b.write(to: root.appendingPathComponent("main.conf"))
            print("[launch] wrote main.conf (\(b.count) bytes), as the Java launcher would have")
        } catch {
            print("[launch] main.conf NOT written: \(error)")
        }
    }

    /// The game a launcher this runtime cannot run would have started.
    ///
    /// SonicLauncher.exe (Sonic the Hedgehog 4: Episode I, and the bottle's
    /// startup exe, since Steam launches it) is a Java program in an exe
    /// wrapper: with no Java here it exits 1 after 0.8 M instructions, three
    /// frames and nothing on screen (iPhone Air, 2026-10-26). What it would
    /// start is Sonic_vis.exe beside it -- Sonic_xp.exe on XP -- with the
    /// main.conf seedSonic4MainConf writes. Any other exe is returned as is.
    static func standInForLauncher(exeURL: URL) -> URL {
        guard exeURL.lastPathComponent.lowercased() == "soniclauncher.exe" else { return exeURL }
        let dir = exeURL.deletingLastPathComponent()
        let names = (try? FileManager.default.contentsOfDirectory(atPath: dir.path)) ?? []
        for want in ["sonic_vis.exe", "sonic_xp.exe"] {
            if let name = names.first(where: { $0.lowercased() == want }) {
                print("[launch] \(exeURL.lastPathComponent) is a Java launcher; starting \(name) as it would")
                return dir.appendingPathComponent(name)
            }
        }
        return exeURL
    }

    static func launchArguments(root: URL, args: String?) -> String? {
        let token = "mages_sgate"
        if args?.contains(token) == true { return args }
        let fm = FileManager.default
        guard fm.fileExists(atPath: root.appendingPathComponent("USRDIR/script.mpk").path)
        else { return args }
        guard let existing = args, !existing.isEmpty else { return token }
        return "\(existing) \(token)"
    }

    /// The lines in the console that say why a run ended.
    ///
    /// Not the tail. A game that dumps its heap on the way out pushes every
    /// useful line off the end — Prince of Persia prints thousands of pool
    /// allocations as it exits, so the last twelve lines were twelve addresses
    /// and a byte count, under which sat the sound driver it could not open
    /// and the message box saying so.
    ///
    /// The engine marks the lines worth reading, so they are picked out by
    /// their marker: what the guest itself put on screen first, then what the
    /// engine could not give it. The tail is still there underneath for when
    /// nothing is marked at all.
    static func diagnosis(inConsole console: String) -> [String] {
        let lines = console.split(separator: "\n", omittingEmptySubsequences: true).map(String.init)

        // The guest's own words, in the order it said them.
        var said = lines.filter { $0.contains("[MessageBox]") }
        // Then what the engine refused it, which is usually why it said them.
        let refusals = lines.filter {
            $0.contains("NOT REGISTERED") || $0.contains("unimplemented import")
                || $0.contains("cannot resolve") || $0.contains("[chain]")
        }
        said += refusals.suffix(4)
        // And how the run ended, which the engine prints for exactly this.
        said += lines.filter { $0.contains("run ended") }

        guard said.isEmpty else { return dedupe(said, limit: 10) }
        return lines.suffix(12)
    }

    /// The same line twice is the same fact twice; a console repeats itself.
    private static func dedupe(_ lines: [String], limit: Int) -> [String] {
        var seen = Set<String>()
        var kept: [String] = []
        for line in lines where seen.insert(line).inserted {
            kept.append(line)
            if kept.count == limit { break }
        }
        return kept
    }
}
