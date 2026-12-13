import Foundation

/// The account's stats for an app as Steam keeps them: every stat's value, every achievement
/// block's per-bit unlock times, and the schema that names both.
///
/// An achievement is one bit of an achievement block, a stat whose schema entry has `bits`;
/// unlocking it is storing the block's new bitmask. That is how GameNative's Android upload
/// (`storeAchievementUnlocks`, `achievementPushBitmasks`) does it too.
nonisolated struct SteamUserStatsSnapshot {
    struct AchievementBit {
        let name: String
        let block: UInt32
        let bit: Int
        let display: SteamKeyValue?
    }
    struct Stat {
        let id: UInt32
        let name: String
        /// "int", "float" or "avgrate", as GameNative's stats.json spells them.
        let type: String
        let defaultValue: String
    }

    var crc: UInt32 = 0
    var stats: [UInt32: UInt32] = [:]
    var blocks: [UInt32: [UInt32]] = [:]
    var achievementBits: [AchievementBit] = []
    var plainStats: [Stat] = []

    /// The bitmask Steam has for a block: the bits whose unlock time is set.
    func mask(_ block: UInt32) -> UInt32 {
        var m: UInt32 = 0
        for (i, t) in (blocks[block] ?? []).enumerated() where i < 32 && t != 0 { m |= 1 << UInt32(i) }
        return m
    }

    func unlockTime(_ a: AchievementBit) -> UInt32 {
        guard let times = blocks[a.block], a.bit < times.count else { return 0 }
        return times[a.bit]
    }

    init() {}

    init(crc: UInt32, schema: SteamKeyValue?, stats: [UInt32: UInt32], blocks: [UInt32: [UInt32]]) {
        self.crc = crc
        self.stats = stats
        self.blocks = blocks
        guard let schema else { return }
        let root = schema["stats"] ?? schema.children.values.first?["stats"]
        for (key, node) in (root?.children ?? [:]).sorted(by: { (Int($0.key) ?? 0) < (Int($1.key) ?? 0) }) {
            guard let id = UInt32(key) else { continue }
            if let bits = node["bits"]?.children, !bits.isEmpty {
                for (bitKey, bit) in bits.sorted(by: { (Int($0.key) ?? 0) < (Int($1.key) ?? 0) }) {
                    guard let index = Int(bitKey), index < 32, let name = bit["name"]?.stringValue else { continue }
                    achievementBits.append(AchievementBit(name: name, block: id, bit: index, display: bit["display"]))
                }
                continue
            }
            guard let name = node["name"]?.stringValue else { continue }
            let type: String
            switch node["type"]?.stringValue?.lowercased() {
            case "1", "int": type = "int"
            case "2", "float": type = "float"
            case "3", "avgrate": type = "avgrate"
            default: continue
            }
            plainStats.append(Stat(id: id, name: name, type: type, defaultValue: node["default"]?.stringValue ?? "0"))
        }
    }
}

extension SteamCMClient {

    /// `ClientGetUserStats`: the account's stats for `appID`, with the schema.
    func userStatsSnapshot(appID: UInt32, steamID: UInt64) async throws -> SteamUserStatsSnapshot {
        var body = ProtoWire.Writer()
        body.fixed64(1, UInt64(appID))                       // game_id
        body.fixed64(4, steamID)                             // steam_id_for_user
        let response = try await request(.clientGetUserStats, body: body.data,
                                         expecting: .clientGetUserStatsResponse,
                                         describing: "user stats request")
        var eresult: Int64 = 2
        var crc: UInt32 = 0
        var schema = Data()
        var stats: [UInt32: UInt32] = [:]
        var blocks: [UInt32: [UInt32]] = [:]
        var reader = ProtoWire.Reader(response.body)
        while let field = reader.next() {
            switch field.field {
            case 2: eresult = field.value.int
            case 3: crc = UInt32(truncatingIfNeeded: field.value.uint)
            case 4: schema = field.value.data
            case 5:
                var s = ProtoWire.Reader(field.value.data)
                var id: UInt32 = 0, value: UInt32 = 0
                while let e = s.next() {
                    if e.field == 1 { id = UInt32(truncatingIfNeeded: e.value.uint) }
                    if e.field == 2 { value = UInt32(truncatingIfNeeded: e.value.uint) }
                }
                stats[id] = value
            case 6:
                var b = ProtoWire.Reader(field.value.data)
                var id: UInt32 = 0
                var times: [UInt32] = []
                while let e = b.next() {
                    switch (e.field, e.value) {
                    case (1, _): id = UInt32(truncatingIfNeeded: e.value.uint)
                    case (2, .bytes(let packed)):
                        var i = packed.startIndex
                        while i + 4 <= packed.endIndex {
                            times.append(packed[i..<i + 4].withUnsafeBytes { $0.loadUnaligned(as: UInt32.self) })
                            i += 4
                        }
                    case (2, _): times.append(UInt32(truncatingIfNeeded: e.value.uint))
                    default: break
                    }
                }
                blocks[id] = times
            default: break
            }
        }
        guard eresult == 1 else { throw CMError.requestFailed("user stats request", Int32(truncatingIfNeeded: eresult)) }
        return SteamUserStatsSnapshot(crc: crc, schema: SteamKeyValue.parseBinary(schema), stats: stats, blocks: blocks)
    }

    /// `ClientStoreUserStats2`: new values for stats (achievement blocks included). Returns
    /// Steam's result and the stats' new CRC.
    func storeUserStats(appID: UInt32, steamID: UInt64, crc: UInt32,
                        stats: [(id: UInt32, value: UInt32)]) async throws -> (eresult: Int32, crc: UInt32) {
        var body = ProtoWire.Writer()
        body.fixed64(1, UInt64(appID))                       // game_id
        body.fixed64(2, steamID)                             // settor_steam_id
        body.fixed64(3, steamID)                             // settee_steam_id
        body.varintAlways(4, UInt64(crc))                    // crc_stats
        for s in stats {
            var entry = ProtoWire.Writer()
            entry.varintAlways(1, UInt64(s.id))
            entry.varintAlways(2, UInt64(s.value))
            body.message(6, entry.data)
        }
        let response = try await request(.clientStoreUserStats2, body: body.data,
                                         expecting: .clientStoreUserStatsResponse,
                                         describing: "store user stats")
        var eresult: Int64 = 2
        var newCRC: UInt32 = 0
        var reader = ProtoWire.Reader(response.body)
        while let field = reader.next() {
            if field.field == 2 { eresult = field.value.int }
            if field.field == 3 { newCRC = UInt32(truncatingIfNeeded: field.value.uint) }
        }
        return (Int32(truncatingIfNeeded: eresult), newCRC)
    }
}

/// The achievement and stat files, in the format Android GameNative's Steam emulator (gbe)
/// keeps them and the engine reads and writes them (hangover-RTM steam32.cpp):
///
///   `<settings>/achievements.json`, `<settings>/stats.json`  the schema (GameNative's
///   `steam_settings`, as `StatsAchievementsGenerator` writes it)
///   `<userdata>/achievements.json`  `{"NAME": {"earned": true, "earned_time": <unix>}}`
///   `<userdata>/stats/<name>`  4 bytes, little-endian
nonisolated enum GoldbergFiles {

    static func writeSchema(_ snapshot: SteamUserStatsSnapshot, to dir: URL, appID: UInt32) throws {
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        func texts(_ node: SteamKeyValue?) -> Any {
            guard let node else { return [String: String]() }
            if let s = node.stringValue { return s }
            var out: [String: String] = [:]
            for (lang, value) in node.children { if let s = value.stringValue { out[lang] = s } }
            return out
        }
        var achievements: [[String: Any]] = []
        for a in snapshot.achievementBits {
            let hidden = a.display?["hidden"]?.intValue ?? Int64(a.display?["hidden"]?.stringValue ?? "0") ?? 0
            achievements.append([
                "name": a.name,
                "displayName": texts(a.display?["name"]),
                "description": texts(a.display?["desc"]),
                "hidden": hidden != 0 ? 1 : 0,
                "icon": a.display?["icon"]?.stringValue ?? "",
                "icon_gray": a.display?["icon_gray"]?.stringValue ?? "",
            ])
        }
        let stats: [[String: Any]] = snapshot.plainStats.map {
            ["id": Int($0.id), "name": $0.name, "type": $0.type, "default": $0.defaultValue, "global": "0"]
        }
        try JSONSerialization.data(withJSONObject: achievements, options: [.prettyPrinted, .sortedKeys])
            .write(to: dir.appendingPathComponent("achievements.json"), options: .atomic)
        try JSONSerialization.data(withJSONObject: stats, options: [.prettyPrinted, .sortedKeys])
            .write(to: dir.appendingPathComponent("stats.json"), options: .atomic)
        try "\(appID)\n".write(to: dir.appendingPathComponent("steam_appid.txt"), atomically: true, encoding: .utf8)
    }

    /// The unlocked achievements, by name, with their unlock times.
    static func readEarned(_ userdata: URL) -> [String: UInt32] {
        guard let data = try? Data(contentsOf: userdata.appendingPathComponent("achievements.json")),
              let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else { return [:] }
        var out: [String: UInt32] = [:]
        for (name, value) in json {
            guard let entry = value as? [String: Any], (entry["earned"] as? Bool) == true else { continue }
            out[name] = UInt32(truncatingIfNeeded: (entry["earned_time"] as? NSNumber)?.int64Value ?? 0)
        }
        return out
    }

    static func writeEarned(_ earned: [String: UInt32], to userdata: URL) throws {
        try FileManager.default.createDirectory(at: userdata, withIntermediateDirectories: true)
        var json: [String: Any] = [:]
        for (name, time) in earned { json[name] = ["earned": true, "earned_time": Int(time)] }
        try JSONSerialization.data(withJSONObject: json, options: [.prettyPrinted, .sortedKeys])
            .write(to: userdata.appendingPathComponent("achievements.json"), options: .atomic)
    }

    /// The stats' current values, by lowercased name.
    static func readStats(_ userdata: URL) -> [String: UInt32] {
        let dir = userdata.appendingPathComponent("stats", isDirectory: true)
        var out: [String: UInt32] = [:]
        for name in (try? FileManager.default.contentsOfDirectory(atPath: dir.path)) ?? [] where !name.hasPrefix(".") {
            guard let d = try? Data(contentsOf: dir.appendingPathComponent(name)), d.count == 4 else { continue }
            out[name.lowercased()] = d.withUnsafeBytes { $0.loadUnaligned(as: UInt32.self).littleEndian }
        }
        return out
    }

    static func writeStat(_ name: String, _ bits: UInt32, to userdata: URL) throws {
        let dir = userdata.appendingPathComponent("stats", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        try withUnsafeBytes(of: bits.littleEndian) { Data($0) }.write(to: dir.appendingPathComponent(name), options: .atomic)
    }
}
