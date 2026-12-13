#if DEBUG
import Foundation

/// `-gn32SelfTest` (debug builds): the Steam work that needs no account, checked on the
/// device -- the schema GameNative32 writes for the engine, the achievement bitmasks it would
/// upload, the gbe files' round trip, the cloud file names and the local scan, and a zipped
/// cloud download. Prints one `[selftest]` line per check.
enum SteamSelfTest {
    static func runIfAsked() {
        guard ProcessInfo.processInfo.arguments.contains("-gn32SelfTest") else { return }
        var failures = 0
        func check(_ ok: Bool, _ what: String) {
            print("[selftest] \(ok ? "ok  " : "FAIL") \(what)")
            if !ok { failures += 1 }
        }
        let tmp = FileManager.default.temporaryDirectory.appendingPathComponent("gn32-selftest-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: tmp) }

        // The schema, as GetUserStats sends it: two stats and an achievement block of two bits.
        func node(_ d: [String: SteamKeyValue]) -> SteamKeyValue { .node(d) }
        let schema = node(["480": node(["stats": node([
            "1": node(["name": .string("NumGames"), "type": .string("1"), "default": .string("0")]),
            "2": node(["name": .string("FeetTraveled"), "type": .string("2"), "default": .string("0.5")]),
            "3": node(["type": .string("4"), "bits": node([
                "0": node(["name": .string("ACH_WIN_ONE_GAME"), "display": node([
                    "name": node(["english": .string("Winner")]), "desc": node(["english": .string("Win one game.")]),
                    "hidden": .string("0"), "icon": .string("a.jpg"), "icon_gray": .string("ag.jpg")])]),
                "1": node(["name": .string("ACH_WIN_100_GAMES"), "display": node([
                    "name": node(["english": .string("Champion")]), "hidden": .string("1")])]),
            ])]),
        ])])])
        let snap = SteamUserStatsSnapshot(crc: 7, schema: schema, stats: [1: 3], blocks: [3: [1_700_000_000, 0]])
        check(snap.achievementBits.map(\.name) == ["ACH_WIN_ONE_GAME", "ACH_WIN_100_GAMES"], "achievement bits in schema order")
        check(snap.plainStats.map(\.name) == ["NumGames", "FeetTraveled"] && snap.plainStats.map(\.type) == ["int", "float"],
              "plain stats and their types")
        check(snap.mask(3) == 1, "block mask from unlock times")
        check(SteamPlaySession.defaultBits(snap.plainStats[1]) == Float(0.5).bitPattern, "float stat default bits")

        let settings = tmp.appendingPathComponent("settings")
        do {
            try GoldbergFiles.writeSchema(snap, to: settings, appID: 480)
            let arr = try JSONSerialization.jsonObject(with: Data(contentsOf: settings.appendingPathComponent("achievements.json"))) as? [[String: Any]]
            check(arr?.count == 2 && arr?.first?["name"] as? String == "ACH_WIN_ONE_GAME"
                  && (arr?.first?["displayName"] as? [String: String])?["english"] == "Winner"
                  && arr?.last?["hidden"] as? Int == 1, "steam_settings/achievements.json as GameNative writes it")
            let stats = try JSONSerialization.jsonObject(with: Data(contentsOf: settings.appendingPathComponent("stats.json"))) as? [[String: Any]]
            check(stats?.count == 2 && stats?.last?["default"] as? String == "0.5", "steam_settings/stats.json")
        } catch { check(false, "schema written: \(error)") }

        let ud = tmp.appendingPathComponent("userdata")
        do {
            try GoldbergFiles.writeEarned(["ACH_WIN_ONE_GAME": 1_700_000_000], to: ud)
            try GoldbergFiles.writeStat("NumGames", 7, to: ud)
            check(GoldbergFiles.readEarned(ud) == ["ACH_WIN_ONE_GAME": 1_700_000_000], "achievements.json round trip")
            check(GoldbergFiles.readStats(ud) == ["numgames": 7], "stats/<name> round trip")
        } catch { check(false, "gbe files written: \(error)") }

        // Steam Cloud: an Auto-Cloud pattern in the profile and a remote/ file.
        let container = GameContainer(id: "SELFTEST_\(UUID().uuidString.prefix(8))")
        defer { try? FileManager.default.removeItem(at: container.root) }
        let steamID: UInt64 = 76_561_198_000_000_042
        let account = UInt32(truncatingIfNeeded: steamID)
        let save = container.profile.appendingPathComponent("AppData/Roaming/RenPy/X/persistent")
        let remote = container.steamUserData(accountID: account, appID: 480).appendingPathComponent("remote/slot1.sav")
        let fm = FileManager.default
        for f in [save, remote] {
            try? fm.createDirectory(at: f.deletingLastPathComponent(), withIntermediateDirectories: true)
            try? Data("save".utf8).write(to: f)
        }
        let info = node(["ufs": node(["savefiles": node(["0": node([
            "root": .string("WinAppDataRoaming"), "path": .string("RenPy/{Steam3AccountID}/../X"),
            "pattern": .string("*"), "recursive": .string("1"),
        ])])])])
        let plainInfo = node(["ufs": node(["savefiles": node(["0": node([
            "root": .string("WinAppDataRoaming"), "path": .string("RenPy/X"), "pattern": .string("*"), "recursive": .string("1"),
        ])])])])
        check(SteamCloudSync.savePatterns(in: info).count == 1, "ufs save pattern read")
        let cloud = SteamCloudSync(appID: 480, steamID: steamID, container: container, gameFolder: tmp, appInfo: plainInfo)
        check(cloud.debugLocalNames() == ["%WinAppDataRoaming%RenPy/X/persistent", "slot1.sav"], "local files named as Android uploads them")
        check(cloud.debugResolve("%WinAppDataRoaming%RenPy/X/persistent")?.standardizedFileURL == save.standardizedFileURL,
              "an Auto-Cloud name resolves into the profile")
        check(cloud.debugResolve("%WinAppDataRoaming%/RenPy/X/persistent")?.standardizedFileURL == save.standardizedFileURL,
              "the joined spelling resolves to the same file")
        check(cloud.debugResolve("slot1.sav")?.standardizedFileURL == remote.standardizedFileURL, "a bare name resolves into remote/")
        check(cloud.debugResolve("%WinAppDataRoaming%../../etc") == nil, "a name that leaves its folder is refused")

        let zip = Data(base64Encoded: "UEsDBBQAAAAIANR7XF1BHFt7FgAAACEAAAAJAAAAc2xvdDEuc2F2y0jNyclXSM7JL01RKE4sS1XIQBMAAFBLAQIUAxQAAAAIANR7XF1BHFt7FgAAACEAAAAJAAAAAAAAAAAAAACAAQAAAABzbG90MS5zYXZQSwUGAAAAAAEAAQA3AAAAPQAAAAAA")!
        check(SteamCloudSync.unzipSingle(zip).flatMap { String(data: $0, encoding: .utf8) } == "hello cloud save hello cloud save",
              "a zipped cloud download unzips")

        // 32-bit games only (WindowsArch): a program's header, then the install rule.
        func pe(_ machine: UInt16) -> Data {
            var b = [UInt8](repeating: 0, count: 0x200)
            b[0] = 0x4D; b[1] = 0x5A; b[0x3C] = 0x80
            b[0x80] = 0x50; b[0x81] = 0x45
            b[0x84] = UInt8(machine & 0xFF); b[0x85] = UInt8(machine >> 8)
            return Data(b)
        }
        check(WindowsArch.of(header: pe(0x014C)) == .x86 && WindowsArch.of(header: pe(0x8664)) == .x64
              && WindowsArch.of(header: Data("not a program".utf8)) == nil, "a program's machine from its header")
        let arches: [String: WindowsArch] = ["game.exe": .x64, "game32.exe": .x86, "_commonredist/vcredist_x86.exe": .x86,
                                             "launcher.exe": .x86, "tool64.exe": .x64]
        final class Box: @unchecked Sendable { var verdict = WindowsArch.Verdict.unknown }
        func verdict(_ launch: [String], _ others: [String]) -> WindowsArch.Verdict {
            let box = Box()
            let done = DispatchSemaphore(value: 0)
            Task.detached {
                box.verdict = await WindowsArch.verdict(launch: launch, others: others) { arches[$0] }
                done.signal()
            }
            done.wait()
            return box.verdict
        }
        check(verdict(["game.exe"], ["game32.exe"]) == .only64Bit("game.exe"), "a 64-bit launch entry refuses the game")
        check(verdict(["game.exe", "game32.exe"], []) == .thirtyTwoBit, "a 32-bit launch entry among them installs it")
        check(verdict(["missing.exe"], ["_commonredist/vcredist_x86.exe", "tool64.exe"]) == .only64Bit("tool64.exe"),
              "with no readable launch entry, a 32-bit redistributable does not count")
        check(verdict([], ["launcher.exe"]) == .thirtyTwoBit && verdict([], []) == .unknown, "the folder's own programs decide")
        let folder = tmp.appendingPathComponent("Game Folder")
        try? fm.createDirectory(at: folder.appendingPathComponent("Bin"), withIntermediateDirectories: true)
        try? pe(0x8664).write(to: folder.appendingPathComponent("Bin/Game.exe"))
        check(WindowsArch.verdict(folder: folder, launch: ["bin\\game.exe"], others: []) == .only64Bit("game.exe"),
              "an install on disk, its launch entry matched without case")
        try? pe(0x014C).write(to: folder.appendingPathComponent("Bin/Game.exe"))
        check(WindowsArch.verdict(folder: folder, launch: ["bin/game.exe"], others: []) == .thirtyTwoBit, "a 32-bit install on disk")
        print("[selftest] \(failures == 0 ? "PASSED" : "FAILED (\(failures))")")
    }
}
#endif
