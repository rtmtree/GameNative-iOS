import Foundation
import UIKit

/// The Steam side of one play session of a Steam game, as GameNative's `SteamService` runs it
/// around a launch on Android:
///
/// - Before the game (`prepare`): the account's facts and ownership ticket for the engine's
///   Steamworks layer; achievements and stats from an earlier session that never reached
///   Steam go up; the schema and the account's unlocks are written where the engine reads
///   them; cloud saves come down (`SteamCloudSync`).
/// - While it runs (`gameStarted`): Steam is told the game is being played, which is what
///   counts playtime and shows "In-Game"; a new unlock shows a banner over the game.
/// - After it (`finish`): new unlocks and stats go up, cloud saves go up, and Steam is told
///   the game stopped.
///
/// Each step works offline: what could not be sent is sent at the next session.
@MainActor
final class SteamPlaySession {
    let appID: UInt32
    let game: InstalledGame
    let container: GameContainer

    private let session = SteamSession.shared
    private var playClient: SteamCMClient?
    private var toastTimer: Timer?
    private var announced: Set<String> = []
    private var displayNames: [String: String] = [:]

    init(appID: UInt32, game: InstalledGame, container: GameContainer) {
        self.appID = appID
        self.game = game
        self.container = container
    }

    var steamID: UInt64? { session.steamID }
    /// Steam3's account id: the SteamID's low 32 bits, the `<account>` in `userdata/<account>`.
    var accountID: UInt32 { UInt32(truncatingIfNeeded: steamID ?? 0) }
    var canReachSteam: Bool { session.isLoggedIn && !session.isOffline && NetworkMonitor.shared.hasInternet }
    var userData: URL { container.steamUserData(accountID: accountID, appID: appID) }
    /// GameNative's `steam_settings`: the achievement and stat schema the engine reads.
    var settings: URL { container.root.appendingPathComponent("steam/settings-\(appID)", isDirectory: true) }
    private var statsBaselineURL: URL { container.root.appendingPathComponent("steam/stats-\(appID).json") }

    // MARK: - Before the game

    /// Everything before the game starts. Returns the engine's environment for the account.
    /// `chooseCloud` is asked when a cloud save and this device's both changed.
    func prepare(chooseCloud: @escaping (Int) async -> Bool) async -> [String: String] {
        var env = ["HG_STEAM_APPID": String(appID), "HG_STEAM_OWNED": "1", "HG_STEAM_LANG": "english"]
        if let steamID { env["HG_STEAM_ID"] = String(steamID) }
        if let persona = session.personaName.map(Self.sanitized), !persona.isEmpty { env["HG_STEAM_PERSONA"] = persona }

        if canReachSteam, let steamID, let token = session.refreshToken {
            let client = SteamCMClient()
            do {
                try await Self.withTimeout(seconds: 20) { try await SteamSession.logOn(client, steamID: steamID, token: token) }
                await fetchTicket(client)
                await syncStatsBefore(client, steamID: steamID)
                let info = try? await Self.appInfo(client, appID: appID)
                let cloud = SteamCloudSync(appID: appID, steamID: steamID, container: container,
                                           gameFolder: game.folder, appInfo: info)
                _ = await cloud.syncDown(client, chooseCloud: chooseCloud)
            } catch {
                SteamLog.log("play \(appID): Steam not reached before the game: \(error)")
            }
            client.disconnect()
        }

        let ticket = container.ticket(appID: appID)
        if FileManager.default.fileExists(atPath: ticket.path) {
            env["HG_STEAM_TICKET"] = ticket.path
            env["STEAM_OWNERSHIP_TICKET"] = ticket.path
        }
        if FileManager.default.fileExists(atPath: settings.appendingPathComponent("achievements.json").path) {
            env["HG_STEAM_SETTINGS"] = settings.path
        }
        announced = Set(GoldbergFiles.readEarned(userData).keys)
        if displayNames.isEmpty { loadDisplayNames() }
        return env
    }

    /// Valve's signed proof the account owns the app, for a DRM wrapper that asks Steam for
    /// one. The last one fetched stays for offline play.
    private func fetchTicket(_ client: SteamCMClient) async {
        let url = container.ticket(appID: appID)
        do {
            let data = try await client.appOwnershipTicket(appID: appID)
            guard data.count >= 24 else { return }
            try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
            try data.write(to: url, options: [.atomic, .completeFileProtectionUntilFirstUserAuthentication])
        } catch {
            SteamLog.log("play \(appID): ownership ticket not fetched: \(error)")
        }
    }

    /// Unlocks and stats an earlier session left unsent go up first; then the schema, the
    /// account's unlocks (with this device's) and its stat values are written for the engine.
    private func syncStatsBefore(_ client: SteamCMClient, steamID: UInt64) async {
        guard var snapshot = try? await client.userStatsSnapshot(appID: appID, steamID: steamID) else { return }
        if let after = await uploadStats(client, steamID: steamID, snapshot: snapshot) { snapshot = after }
        guard !snapshot.achievementBits.isEmpty || !snapshot.plainStats.isEmpty else { return }
        do {
            try GoldbergFiles.writeSchema(snapshot, to: settings, appID: appID)
            var earned = GoldbergFiles.readEarned(userData)
            for a in snapshot.achievementBits {
                let t = snapshot.unlockTime(a)
                if t != 0, earned.keys.first(where: { $0.caseInsensitiveCompare(a.name) == .orderedSame }) == nil {
                    earned[a.name] = t
                }
            }
            try GoldbergFiles.writeEarned(earned, to: userData)
            var baseline: [String: UInt32] = [:]
            for s in snapshot.plainStats {
                let value = snapshot.stats[s.id] ?? Self.defaultBits(s)
                try GoldbergFiles.writeStat(s.name, value, to: userData)
                baseline[s.name.lowercased()] = value
            }
            saveBaseline(baseline)
        } catch {
            SteamLog.log("play \(appID): achievement files not written: \(error)")
        }
        for a in snapshot.achievementBits {
            displayNames[a.name.lowercased()] = Self.localized(a.display?["name"]) ?? a.name
        }
    }

    /// What this device unlocked or changed that Steam does not have yet, stored. Returns the
    /// account's stats after the store, or nil when there was nothing to send or it failed.
    @discardableResult
    private func uploadStats(_ client: SteamCMClient, steamID: UInt64,
                             snapshot: SteamUserStatsSnapshot) async -> SteamUserStatsSnapshot? {
        let earned = Set(GoldbergFiles.readEarned(userData).keys.map { $0.lowercased() })
        var masks: [UInt32: UInt32] = [:]
        for a in snapshot.achievementBits where earned.contains(a.name.lowercased()) {
            masks[a.block, default: snapshot.mask(a.block)] |= 1 << UInt32(a.bit)
        }
        var push: [(id: UInt32, value: UInt32)] = masks.filter { $0.value != snapshot.mask($0.key) }
            .map { (id: $0.key, value: $0.value) }
        let local = GoldbergFiles.readStats(userData)
        let baseline = loadBaseline()
        for s in snapshot.plainStats {
            let key = s.name.lowercased()
            // Changed here since the account's values were written: the game set it.
            guard let value = local[key], value != baseline[key], value != snapshot.stats[s.id] else { continue }
            push.append((id: s.id, value: value))
        }
        guard !push.isEmpty else { return nil }
        do {
            let (eresult, _) = try await client.storeUserStats(appID: appID, steamID: steamID,
                                                               crc: snapshot.crc, stats: push)
            SteamLog.log("play \(appID): stored \(push.count) stat(s), result \(eresult)")
            guard eresult == 1 else { return nil }
            var updated = baseline
            for s in snapshot.plainStats { if let v = local[s.name.lowercased()] { updated[s.name.lowercased()] = v } }
            saveBaseline(updated)
            return try? await client.userStatsSnapshot(appID: appID, steamID: steamID)
        } catch {
            SteamLog.log("play \(appID): stats not stored: \(error)")
            return nil
        }
    }

    /// The banner's names from the schema an earlier session wrote, for a session that could
    /// not reach Steam.
    private func loadDisplayNames() {
        guard let data = try? Data(contentsOf: settings.appendingPathComponent("achievements.json")),
              let list = try? JSONSerialization.jsonObject(with: data) as? [[String: Any]] else { return }
        for entry in list {
            guard let name = entry["name"] as? String else { continue }
            let display = (entry["displayName"] as? String)
                ?? (entry["displayName"] as? [String: String]).flatMap { $0["english"] ?? $0.values.first }
            displayNames[name.lowercased()] = display ?? name
        }
    }

    // MARK: - While it runs

    /// The game is on screen.
    func gameStarted() {
        toastTimer = Timer.scheduledTimer(withTimeInterval: 2, repeats: true) { [weak self] _ in
            Task { @MainActor in self?.checkUnlocks() }
        }
        guard canReachSteam, let steamID, let token = session.refreshToken else { return }
        let client = SteamCMClient()
        playClient = client
        Task {
            do {
                try await SteamSession.logOn(client, steamID: steamID, token: token)
                try await client.post(.clientGamesPlayedWithDataBlob, body: Self.gamesPlayed(appID: appID))
                SteamLog.log("play \(appID): now playing")
            } catch {
                SteamLog.log("play \(appID): now-playing not sent: \(error)")
            }
        }
    }

    /// A banner over the game for each achievement the engine wrote since the last look, as
    /// GameNative's AchievementWatcher shows one on Android.
    private func checkUnlocks() {
        let earned = GoldbergFiles.readEarned(userData).keys
        for name in earned where !announced.contains(name) {
            announced.insert(name)
            PlayerToast.shared.show("Achievement unlocked: \(displayNames[name.lowercased()] ?? name)")
        }
    }

    // MARK: - After the game

    /// The game has ended and its files are on disk.
    func finish() async {
        toastTimer?.invalidate()
        toastTimer = nil
        let background = UIApplication.shared.beginBackgroundTask(withName: "GameNative32 sync")
        defer { UIApplication.shared.endBackgroundTask(background) }
        if let c = playClient {
            try? await c.post(.clientGamesPlayedWithDataBlob, body: Self.gamesPlayed(appID: nil))
            c.disconnect()
            playClient = nil
        }
        guard canReachSteam, let steamID, let token = session.refreshToken else { return }
        let client = SteamCMClient()
        defer { client.disconnect() }
        do {
            try await Self.withTimeout(seconds: 20) { try await SteamSession.logOn(client, steamID: steamID, token: token) }
            if let snapshot = try? await client.userStatsSnapshot(appID: appID, steamID: steamID) {
                await uploadStats(client, steamID: steamID, snapshot: snapshot)
            }
            let info = try? await Self.appInfo(client, appID: appID)
            let cloud = SteamCloudSync(appID: appID, steamID: steamID, container: container,
                                       gameFolder: game.folder, appInfo: info)
            let result = await cloud.syncUp(client)
            if result.uploaded > 0 {
                PlayerToast.shared.show("Saved \(result.uploaded) file(s) to Steam Cloud")
            }
        } catch {
            SteamLog.log("play \(appID): Steam not reached after the game: \(error)")
        }
    }

    // MARK: - Helpers

    /// `ClientGamesPlayedWithDataBlob`: the game being played, or none.
    static func gamesPlayed(appID: UInt32?) -> Data {
        var body = ProtoWire.Writer()
        if let appID {
            var game = ProtoWire.Writer()
            game.fixed64(2, UInt64(appID))                   // game_id
            game.string(7, "GameNative32")                   // game_extra_info
            body.message(1, game.data)
        }
        body.varintAlways(2, 16)                             // client_os_type: Windows 10
        return body.data
    }

    static func appInfo(_ client: SteamCMClient, appID: UInt32) async throws -> SteamKeyValue {
        let tokens = try await client.accessTokens(appIDs: [appID])
        return try await client.productInfo(appID: appID, accessToken: tokens[appID] ?? 0)
    }

    static func defaultBits(_ s: SteamUserStatsSnapshot.Stat) -> UInt32 {
        if s.type == "int" { return UInt32(bitPattern: Int32(Double(s.defaultValue) ?? 0)) }
        return Float(Double(s.defaultValue) ?? 0).bitPattern
    }

    static func localized(_ node: SteamKeyValue?) -> String? {
        guard let node else { return nil }
        if let s = node.stringValue { return s }
        return node["english"]?.stringValue ?? node.children.values.compactMap(\.stringValue).first
    }

    private func loadBaseline() -> [String: UInt32] {
        guard let data = try? Data(contentsOf: statsBaselineURL) else { return [:] }
        return (try? JSONDecoder().decode([String: UInt32].self, from: data)) ?? [:]
    }

    private func saveBaseline(_ baseline: [String: UInt32]) {
        try? FileManager.default.createDirectory(at: statsBaselineURL.deletingLastPathComponent(), withIntermediateDirectories: true)
        try? JSONEncoder().encode(baseline).write(to: statsBaselineURL, options: .atomic)
    }

    /// A persona name as an environment value: no `,` or `=`, which the web player's
    /// `K=V,K=V` form would split on.
    static func sanitized(_ value: String) -> String {
        String(value.unicodeScalars.filter { $0 != "," && $0 != "=" }).trimmingCharacters(in: .whitespacesAndNewlines)
    }

    struct TimedOut: Error {}

    static func withTimeout<T: Sendable>(seconds: Double, _ work: @escaping @Sendable () async throws -> T) async throws -> T {
        try await withThrowingTaskGroup(of: T.self) { group in
            group.addTask { try await work() }
            group.addTask {
                try await Task.sleep(nanoseconds: UInt64(seconds * 1e9))
                throw TimedOut()
            }
            defer { group.cancelAll() }
            guard let first = try await group.next() else { throw TimedOut() }
            return first
        }
    }
}

/// A one-line banner over the player: an achievement unlocked, saves sent to the cloud.
@MainActor
final class PlayerToast: ObservableObject {
    static let shared = PlayerToast()
    @Published private(set) var text: String?
    private var hide: Task<Void, Never>?

    func show(_ message: String) {
        text = message
        hide?.cancel()
        hide = Task { [weak self] in
            try? await Task.sleep(nanoseconds: 4_000_000_000)
            if !Task.isCancelled { self?.text = nil }
        }
    }
}
