import Foundation

/// What CPU a Windows program is built for, read from its PE header, and whether a game is one
/// GameNative32 can install.
///
/// GameNative32 runs 32-bit (i386) Windows games only (`AppFlags.steam32BitOnly`), and Steam's
/// catalogue says a game is 64-bit only for few of the games that are: most carry no `osarch` at
/// all. So the programs themselves decide. A Steam download reads the first piece of each program
/// before it fetches anything else (`SteamDownloader`); a finished install of any store and a
/// folder added as a custom game are read on disk (`DownloadManager`, `CustomGamesStore`).
nonisolated enum WindowsArch: Equatable, Sendable {
    case x86, x64, other

    /// The machine of the PE image whose first bytes are `header`, or nil when they are not the
    /// start of one or end before its NT header.
    static func of(header: Data) -> WindowsArch? {
        let b = [UInt8](header.prefix(1 << 20))
        guard b.count >= 0x40, b[0] == 0x4D, b[1] == 0x5A else { return nil }
        let lfanew = Int(b[0x3C]) | Int(b[0x3D]) << 8 | Int(b[0x3E]) << 16 | Int(b[0x3F]) << 24
        guard lfanew >= 0x40, lfanew + 6 <= b.count,
              b[lfanew] == 0x50, b[lfanew + 1] == 0x45, b[lfanew + 2] == 0, b[lfanew + 3] == 0 else { return nil }
        switch UInt16(b[lfanew + 4]) | UInt16(b[lfanew + 5]) << 8 {
        case 0x014C: return .x86
        case 0x8664: return .x64
        default: return .other
        }
    }

    /// The same for a program on disk.
    static func of(fileAt url: URL) -> WindowsArch? {
        guard let h = try? FileHandle(forReadingFrom: url) else { return nil }
        defer { try? h.close() }
        return (try? h.read(upToCount: 64 << 10)).flatMap(of(header:))
    }

    /// Whether a game can be installed here.
    enum Verdict: Equatable, Sendable {
        /// A program it would run is 32-bit.
        case thirtyTwoBit
        /// Its programs are 64-bit: the first one read.
        case only64Bit(String)
        /// No program could be read; the launch is left to say.
        case unknown
    }

    /// The store's launch entries decide when any of them can be read: allowed when one is
    /// 32-bit, as the launcher runs the first 32-bit one. With none readable, the other programs
    /// decide (helpers that ship with 64-bit games as 32-bit builds left out: redistributable
    /// installers, crash reporters, uninstallers). `arch` reads one program by its relative path.
    static func verdict(launch: [String], others: [String], arch: (String) async -> WindowsArch?) async -> Verdict {
        func judge(_ paths: [String]) async -> Verdict {
            var first64: String?
            for path in paths {
                switch await arch(path) {
                case .x86: return .thirtyTwoBit
                case .x64: if first64 == nil { first64 = name(path) }
                default: continue
                }
            }
            return first64.map(Verdict.only64Bit) ?? .unknown
        }
        let byLaunch = await judge(launch)
        if byLaunch != .unknown { return byLaunch }
        return await judge(others.filter { !isHelper($0) })
    }

    /// The verdict for an install folder: `launch` the store's launch entries, `others` the
    /// folder's own programs (`CustomGamesStore.executables(in:)`). The same rule as above.
    static func verdict(folder: URL, launch: [String], others: [String]) -> Verdict {
        func judge(_ paths: [String]) -> Verdict {
            var first64: String?
            for path in paths {
                switch resolve(path, in: folder).flatMap(of(fileAt:)) {
                case .x86: return .thirtyTwoBit
                case .x64: if first64 == nil { first64 = name(path) }
                default: continue
                }
            }
            return first64.map(Verdict.only64Bit) ?? .unknown
        }
        let byLaunch = judge(launch)
        if byLaunch != .unknown { return byLaunch }
        return judge(others.filter { !isHelper($0) })
    }

    /// A program's file name, from a path with either separator (stores write Windows ones).
    static func name(_ path: String) -> String {
        path.split(whereSeparator: { $0 == "/" || $0 == "\\" }).last.map(String.init) ?? path
    }

    /// A 32-bit helper a 64-bit game can ship, which says nothing about the game.
    static func isHelper(_ path: String) -> Bool {
        let p = path.lowercased()
        let words = ["redist", "directx", "dxsetup", "vcredist", "dotnet", "physx", "crashhandler",
                     "crashreport", "unins", "setup", "installer", "easyanticheat", "battleye"]
        return words.contains { p.contains($0) }
    }

    /// `relative` under `folder`, each component matched without regard to case, as Windows
    /// matches it.
    static func resolve(_ relative: String, in folder: URL) -> URL? {
        let fm = FileManager.default
        var url = folder
        for comp in relative.split(whereSeparator: { $0 == "/" || $0 == "\\" }).map(String.init) where comp != "." {
            let direct = url.appendingPathComponent(comp)
            if fm.fileExists(atPath: direct.path) { url = direct; continue }
            guard let match = (try? fm.contentsOfDirectory(atPath: url.path))?
                .first(where: { $0.caseInsensitiveCompare(comp) == .orderedSame }) else { return nil }
            url = url.appendingPathComponent(match)
        }
        return url
    }

    /// The refusal, as the person reads it.
    static func refusal(_ program: String) -> String {
        "\(program) is a 64-bit program. This app runs 32-bit Windows games only, so the game was not installed."
    }

    // MARK: - Games found 64-bit

    /// Steam games an install found to be 64-bit only, which the library then leaves out.
    private static let known64Key = "gn32.known64BitGames"
    static func isKnown64Bit(_ gameID: String) -> Bool {
        (UserDefaults.standard.stringArray(forKey: known64Key) ?? []).contains(gameID)
    }
    static func markKnown64Bit(_ gameID: String) {
        var ids = UserDefaults.standard.stringArray(forKey: known64Key) ?? []
        guard !ids.contains(gameID) else { return }
        ids.append(gameID)
        UserDefaults.standard.set(ids, forKey: known64Key)
    }
}
