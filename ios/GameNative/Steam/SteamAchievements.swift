import Foundation

/// One achievement as the game page shows it (GameNative's `Achievement`).
struct Achievement: Identifiable, Equatable {
    var name: String
    var displayName: String
    var description: String
    var isUnlocked: Bool
    var unlockTime: Date?
    var hidden: Bool
    var icon: URL?
    var iconGray: URL?

    var id: String { name }
    var isHiddenLocked: Bool { hidden && !isUnlocked }
    var previewIcon: URL? { isUnlocked ? (icon ?? iconGray) : (iconGray ?? icon) }
}

extension SteamCMClient {

    /// `SteamUserStats.getUserStats` + `getExpandedAchievements`: the account's stats for
    /// `appID`, with the schema that names them, read the way JavaSteam reads them.
    func achievements(appID: UInt32, steamID: UInt64, language: String) async throws -> [Achievement] {
        var body = ProtoWire.Writer()
        body.fixed64(1, UInt64(appID))                       // game_id
        body.varint(2, 0)                                    // crc_stats
        body.varint(3, 0)                                    // schema_local_version
        body.fixed64(4, steamID)                             // steam_id_for_user
        let response = try await request(.clientGetUserStats, body: body.data,
                                         expecting: .clientGetUserStatsResponse,
                                         describing: "user stats request")

        var eresult: Int32 = 2
        var schema = Data()
        var unlocks: [UInt32: [UInt32]] = [:]
        var reader = ProtoWire.Reader(response.body)
        while let field = reader.next() {
            switch field.field {
            case 2: eresult = Int32(truncatingIfNeeded: field.value.int)
            case 4: schema = field.value.data
            case 6:
                var block = ProtoWire.Reader(field.value.data)
                var id: UInt32 = 0
                var times: [UInt32] = []
                while let entry = block.next() {
                    switch (entry.field, entry.value) {
                    case (1, _): id = UInt32(truncatingIfNeeded: entry.value.uint)
                    case (2, .bytes(let packed)):
                        // Packed when a client sends it so; four bytes per bit either way.
                        var i = packed.startIndex
                        while i + 4 <= packed.endIndex {
                            times.append(packed[i..<i + 4].withUnsafeBytes { $0.loadUnaligned(as: UInt32.self) })
                            i += 4
                        }
                    case (2, _): times.append(UInt32(truncatingIfNeeded: entry.value.uint))
                    default: break
                    }
                }
                unlocks[id] = times
            default: break
            }
        }
        guard eresult == 1 else { throw CMError.requestFailed("user stats request", eresult) }
        guard let tree = SteamKeyValue.parseBinary(schema) else { return [] }
        return Self.achievements(schema: tree, unlocks: unlocks, appID: appID, language: language)
    }

    /// Walks `<appid>/stats/<id>/bits/<bit>` — the schema's achievement entries — pairing each
    /// with the unlock time Steam sent for the same stat id and bit.
    private static func achievements(schema: SteamKeyValue, unlocks: [UInt32: [UInt32]], appID: UInt32,
                                     language: String) -> [Achievement] {
        let root = schema["stats"] ?? schema.children.values.first?["stats"]
        guard let stats = root?.children else { return [] }
        let iconBase = "https://steamcdn-a.akamaihd.net/steamcommunity/public/images/apps/\(appID)/"
        var out: [Achievement] = []
        for (statKey, stat) in stats.sorted(by: { (Int($0.key) ?? 0) < (Int($1.key) ?? 0) }) {
            guard let bits = stat["bits"]?.children, let statID = UInt32(statKey) else { continue }
            for (bitKey, bit) in bits.sorted(by: { (Int($0.key) ?? 0) < (Int($1.key) ?? 0) }) {
                guard let bitIndex = Int(bitKey) else { continue }
                let display = bit["display"]
                func localized(_ key: String) -> String {
                    let node = display?[key]
                    return node?[language]?.stringValue ?? node?["english"]?.stringValue ?? node?.stringValue ?? ""
                }
                let time = unlocks[statID].flatMap { bitIndex < $0.count ? $0[bitIndex] : nil } ?? 0
                let name = bit["name"]?.stringValue ?? "\(statID)_\(bitIndex)"
                out.append(Achievement(
                    name: name,
                    displayName: localized("name").isEmpty ? name : localized("name"),
                    description: localized("desc"),
                    isUnlocked: time > 0,
                    unlockTime: time > 0 ? Date(timeIntervalSince1970: TimeInterval(time)) : nil,
                    hidden: (display?["hidden"]?.intValue ?? Int64(display?["hidden"]?.stringValue ?? "0") ?? 0) != 0,
                    icon: display?["icon"]?.stringValue.flatMap { URL(string: iconBase + $0) },
                    iconGray: display?["icon_gray"]?.stringValue.flatMap { URL(string: iconBase + $0) }))
            }
        }
        return out
    }
}

extension SteamSession {
    /// `fetchAchievementsForDisplay`.
    func achievements(appID: Int) async -> [Achievement]? {
        guard let token = refreshToken, let steamID, !isOffline else { return nil }
        let client = SteamCMClient()
        defer { client.disconnect() }
        do {
            try await Self.logOn(client, steamID: steamID, token: token)
            return try await client.achievements(appID: UInt32(appID), steamID: steamID,
                                                 language: AppLanguage.current.steamName)
        } catch {
            return nil
        }
    }
}
