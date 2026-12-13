import Compression
import Foundation

/// A minimal Steam client — the protocol the desktop client speaks, not the web
/// site.
///
/// This exists because downloading a game is the one thing Steam exposes no web
/// surface for at all. Owning it, listing it, showing its art: all readable over
/// HTTPS. Getting the bytes means being a client: connect to a CM server, log
/// on, ask which depots an app has, get their decryption keys, then pull chunks
/// from the CDN. GameNative does this by adopting JavaSteam; there is no Swift
/// equivalent, so this is that port, kept to the messages the download path
/// actually needs.
///
/// **Phase A** is this file: reach a CM, log on, and read what the account owns.
/// Depot keys, manifests and chunks come after, and none of them are reachable
/// until this part is solid.
///
/// WebSocket rather than TCP on purpose: the TCP transport opens with Steam's
/// own RSA/AES channel-encryption handshake, and `wss://` makes that TLS's
/// problem instead of ours.
final class SteamCMClient {

    enum CMError: LocalizedError {
        case noServers
        case notConnected
        case logonFailed(Int32)
        case timedOut(String)
        case requestFailed(String, Int32)
        case payloadOverHTTP(String)
        case loggedOff(Int32)

        var errorDescription: String? {
            switch self {
            case .noServers:
                return "Steam listed no connection servers."
            case .notConnected:
                return "Not connected to Steam."
            case .logonFailed(let result):
                return "Steam refused the logon (EResult \(result))."
            case .timedOut(let what):
                return "Timed out waiting for \(what)."
            case .requestFailed(let what, let result):
                return "Steam refused the \(what) (EResult \(result))."
            case .payloadOverHTTP(let host):
                return "Steam sent this app's details over HTTP (\(host)) instead of inline, which is not read yet."
            case .loggedOff(let result):
                return "Steam ended the session (EResult \(result))."
            }
        }
    }

    /// The messages this phase needs. Values are Steam's own, from
    /// `emsg.steamd`; the high bit marks a protobuf body.
    enum EMsg: UInt32 {
        case multi = 1
        case clientHeartBeat = 703
        case clientLogOnResponse = 751
        case clientLoggedOff = 757
        case clientLicenseList = 780
        case clientLogon = 5514
        case clientGetDepotDecryptionKey = 5438
        case clientGetDepotDecryptionKeyResponse = 5439
        case clientGetAppOwnershipTicket = 857
        case clientGetAppOwnershipTicketResponse = 858
        case clientGetUserStats = 818
        case clientGetUserStatsResponse = 819
        case clientStoreUserStatsResponse = 821
        case clientStoreUserStats2 = 5466
        case clientGamesPlayedWithDataBlob = 5410
        case clientPICSProductInfoRequest = 8903
        case clientPICSProductInfoResponse = 8904
        case clientPICSAccessTokenRequest = 8905
        case clientPICSAccessTokenResponse = 8906
        case serviceMethodResponse = 147
        case serviceMethodCallFromClient = 151
    }

    private static let protobufMask: UInt32 = 0x8000_0000
    /// `MsgClientLogon.CurrentProtocol`. Steam rejects a logon that claims an
    /// older protocol than the fields it sends.
    private static let currentProtocol: UInt64 = 65581

    /// SteamKit's `LoginID`: what Steam tells two sessions on one account apart
    /// by, when they come from the same public IP.
    ///
    /// It rides in `obfuscated_private_ip`, and Steam allows one session per
    /// value. Leaving it out made every connection this app opens the same
    /// session, so the second logon ended the first with EResult 34
    /// (`LogonSessionReplaced`) -- which is what happened at every app start,
    /// where the D3DX fetch and the library refresh log on a second apart.
    /// One per connection, so each of them is its own session.
    private let loginID = UInt32.random(in: 1 ... .max)
    /// `MsgClientLogon.ObfuscationMask`, XORed over the id as Valve's client does.
    private static let loginIDMask: UInt32 = 0xBAAD_F00D

    /// SteamID layout: accountid | instance << 32 | type << 52 | universe << 56.
    ///
    /// An anonymous user is universe 1 (Public), type 10 (`AnonUser`) and
    /// nothing else. Type **7 is Clan**, and Steam's answer to a logon claiming
    /// to be a clan is to say nothing at all and then drop the connection —
    /// which surfaces as "Socket is not connected" with no hint of the cause.
    static let anonymousSteamID: UInt64 = (1 << 56) | (10 << 52)

    struct Message {
        let emsg: UInt32
        let header: Data
        let body: Data
    }

    struct LogonResult {
        let eresult: Int32
        let steamID: UInt64
        var isOK: Bool { eresult == 1 }
    }

    /// Request/response pairs are matched by job id, not by arrival order —
    /// Steam interleaves, and a PICS reply can land behind a heartbeat.
    private var nextJobID: UInt64 = 1

    private var socket: URLSessionWebSocketTask?

    /// Keeps the connection alive for as long as a request takes.
    ///
    /// Steam expects to hear from a client every few seconds and closes a
    /// connection that goes quiet — it does not say so first, so the symptom is
    /// the next read failing with "Socket is not connected". That is fine for a
    /// logon and a licence list, which are over in a moment, and fatal for
    /// `ownedApps`, which walks PICS in dozens of round trips and easily runs
    /// past the interval.
    private var heartbeat: Task<Void, Never>?
    private let session: URLSession
    private(set) var sessionID: Int32 = 0
    private(set) var steamID: UInt64 = 0

    init(session: URLSession = .shared) {
        self.session = session
    }

    // MARK: - Connecting

    /// Steam's own directory of connection servers, ordered by load. Public,
    /// unauthenticated, and the supported way to find a CM — hard-coding one
    /// works right up until that machine is drained.
    static func fetchServers(session: URLSession = .shared) async throws -> [String] {
        var components = URLComponents(string:
            "https://api.steampowered.com/ISteamDirectory/GetCMListForConnect/v1/")!
        components.queryItems = [
            URLQueryItem(name: "cellid", value: "0"),
            URLQueryItem(name: "cmtype", value: "websockets"),
            URLQueryItem(name: "format", value: "json")
        ]

        struct Payload: Decodable {
            struct Response: Decodable {
                struct Server: Decodable {
                    let endpoint: String
                    let wtd_load: Double?
                }
                let serverlist: [Server]
            }
            let response: Response
        }

        let (data, _) = try await session.data(from: components.url!)
        let payload = try JSONDecoder().decode(Payload.self, from: data)
        let servers = payload.response.serverlist
            .sorted { ($0.wtd_load ?? .greatestFiniteMagnitude) < ($1.wtd_load ?? .greatestFiniteMagnitude) }
            .map(\.endpoint)
        guard !servers.isEmpty else { throw CMError.noServers }
        return servers
    }

    func connect(to endpoint: String) throws {
        guard let url = URL(string: "wss://\(endpoint)/cmsocket/") else { throw CMError.noServers }
        let task = session.webSocketTask(with: url)
        // Steam's messages are small; the default 1 MB cap is only a risk for a
        // big PICS response, which is later phases' problem.
        task.maximumMessageSize = 8 * 1024 * 1024
        task.resume()
        socket = task
    }

    func disconnect() {
        heartbeat?.cancel()
        heartbeat = nil
        socket?.cancel(with: .goingAway, reason: nil)
        socket = nil
    }

    // MARK: - Logging on

    /// Logs on without an account.
    ///
    /// Anonymous accounts own nothing, so this proves the transport rather than
    /// the library: framing, protobuf, the header round-trip and the CM's
    /// willingness to talk to us — everything the authenticated path also needs,
    /// with nothing of anyone's to get wrong.
    func logOnAnonymous() async throws -> LogonResult {
        var body = ProtoWire.Writer()
        body.varint(1, Self.currentProtocol)                 // protocol_version
        body.varint(7, 16)                                   // client_os_type: MacOS
        body.string(6, "english")                            // client_language
        body.varint(100, 1)                                  // client_instance_id
        body.bool(102, true)                                 // supports_rate_limit_response
        return try await performLogon(body: body.data, steamID: Self.anonymousSteamID)
    }

    /// Logs on as a real account, with a token from Steam's auth service.
    ///
    /// The token has to be one Steam issued *for a client* — a web session's is
    /// not the same audience, which is why acquiring it is its own step.
    func logOn(steamID: UInt64, accessToken: String) async throws -> LogonResult {
        var body = ProtoWire.Writer()
        body.varint(1, Self.currentProtocol)
        body.varint(7, 16)
        body.string(6, "english")
        body.varint(100, 1)
        body.bool(102, true)
        body.string(108, accessToken)                        // access_token
        body.bool(8, true)                                   // should_remember_password
        var privateIP = ProtoWire.Writer()
        privateIP.fixed32(1, loginID ^ Self.loginIDMask)     // CMsgIPAddress.v4
        body.message(11, privateIP.data)                     // obfuscated_private_ip
        return try await performLogon(body: body.data, steamID: steamID)
    }

    private func performLogon(body: Data, steamID: UInt64) async throws -> LogonResult {
        try await send(emsg: .clientLogon, body: body, steamID: steamID)

        // The response can arrive behind other traffic, and inside a Multi.
        let deadline = Date().addingTimeInterval(20)
        while Date() < deadline {
            let message = try await receive(until: deadline, describing: "the logon response")
            guard message.emsg == EMsg.clientLogOnResponse.rawValue else { continue }

            var eresult: Int32 = 0
            var suppliedSteamID: UInt64 = 0
            // How often Steam wants to hear from us. Absent on a refusal, and
            // 9 seconds in practice.
            var heartbeatSeconds: Int32 = 9
            var reader = ProtoWire.Reader(message.body)
            while let field = reader.next() {
                switch field.field {
                case 1: eresult = Int32(truncatingIfNeeded: field.value.int)
                case 2: heartbeatSeconds = Int32(truncatingIfNeeded: field.value.int)
                case 20: suppliedSteamID = field.value.uint
                default: break
                }
            }

            // The session id rides in the header and every later message needs it.
            var headerReader = ProtoWire.Reader(message.header)
            while let field = headerReader.next() {
                switch field.field {
                case 1: if suppliedSteamID == 0 { suppliedSteamID = field.value.uint }
                case 2: sessionID = Int32(truncatingIfNeeded: field.value.int)
                default: break
                }
            }

            self.steamID = suppliedSteamID
            let result = LogonResult(eresult: eresult, steamID: suppliedSteamID)
            guard result.isOK else { throw CMError.logonFailed(eresult) }
            SteamLog.log("logon ok, heartbeat every \(heartbeatSeconds)s")
            startHeartbeat(every: TimeInterval(heartbeatSeconds))
            return result
        }
        throw CMError.timedOut("the logon response")
    }

    /// One entitlement: a package, and the token needed to read its contents.
    struct Licence: Equatable {
        let packageID: UInt32
        /// PICS will not describe a package without this, and it comes free
        /// with the licence, so no separate token request is needed.
        let accessToken: UInt64
    }

    /// What the account has a licence for.
    ///
    /// Steam pushes this unprompted shortly after a successful logon, so it is
    /// waited for rather than requested.
    func awaitLicenses(timeout: TimeInterval = 20) async throws -> [Licence] {
        let deadline = Date().addingTimeInterval(timeout)
        while Date() < deadline {
            let message = try await receive(until: deadline, describing: "the licence list")
            guard message.emsg == EMsg.clientLicenseList.rawValue else { continue }
            return Self.licences(fromLicenseList: message.body)
        }
        throw CMError.timedOut("the licence list")
    }

    static func licences(fromLicenseList body: Data) -> [Licence] {
        var licences: [Licence] = []
        var reader = ProtoWire.Reader(body)
        while let field = reader.next() {
            guard field.field == 2 else { continue }         // repeated License
            var packageID: UInt32 = 0
            var token: UInt64 = 0
            var license = ProtoWire.Reader(field.value.data)
            while let entry = license.next() {
                switch entry.field {
                case 1: packageID = UInt32(truncatingIfNeeded: entry.value.uint)
                case 17: token = entry.value.uint            // access_token
                default: break
                }
            }
            licences.append(Licence(packageID: packageID, accessToken: token))
        }
        return licences
    }

    /// Every app the account owns, by way of the packages it has licences for.
    ///
    /// This replaces scraping the games list out of Steam's website. The web
    /// page is Valve's to restyle whenever it likes — and it did — while this is
    /// the same route the desktop client takes and answers with ids rather than
    /// markup. It costs two PICS round-trips: packages to learn their app ids,
    /// then apps to learn their names.
    struct OwnedApps {
        var appIDs: Set<UInt32> = []
        var names: [UInt32: String] = [:]
        /// Install size per app, summed over the depots that would actually be
        /// installed. Free: this pass already holds every app's tree, so the
        /// alternative was asking Steam for all of it a second time.
        var sizes: [UInt32: Int64] = [:]
        /// Apps Steam's own tags describe as the kind of thing a phone can
        /// run: a visual novel, something 2D, something drawn rather than
        /// rendered.
        var lowEnd: Set<UInt32> = []
        /// Apps Steam's tags call a visual novel specifically.
        var visualNovel: Set<UInt32> = []
        /// Apps whose Windows build the catalogue says is 64-bit only.
        var sixtyFourBitOnly: Set<UInt32> = []
        /// demo appID -> the app it is a demo of, so it can borrow its tags.
        var demoParents: [UInt32: UInt32] = [:]
        /// What the library cards and the game page show: type, store art,
        /// developer and release date, all from the same `common` block.
        var details: [UInt32: AppDetails] = [:]
        /// Package trees PICS actually returned, which is the first thing to
        /// diverge when this comes back empty.
        var packageTrees = 0
        var appTrees = 0

        var note: String {
            "packages→\(packageTrees) trees · apps \(appIDs.count) · named \(names.count)"
        }
    }

    /// PICS `common.type` values that mean "something a person installs and
    /// then runs".
    ///
    /// Deliberately not the whole list. An account owns plenty that nobody
    /// launches — `dlc`, `music`, `video`, `config`, `tool` — and putting those
    /// on the shelf is noise, not generosity.
    ///
    /// `demo` belongs here and was missing. Steam types a demo `demo`, never
    /// `game`, so every demo in the account was dropped one line after its
    /// package had already listed it.
    ///
    /// `tool` is kept as well: the library's App Type filter lets a player ask
    /// for tools, and it starts with only games selected.
    static let installableTypes: Set<String> = ["game", "application", "demo", "tool"]

    func ownedApps(licences: [Licence]) async throws -> OwnedApps {
        var outcome = OwnedApps()
        // In batches: one request naming every package is large enough that
        // Steam answers it over several messages, and each batch is simpler.
        for batch in stride(from: 0, to: licences.count, by: 50).map({
            Array(licences[$0 ..< min($0 + 50, licences.count)])
        }) {
            var body = ProtoWire.Writer()
            for licence in batch {
                var package = ProtoWire.Writer()
                package.varint(1, UInt64(licence.packageID))
                package.varint(2, licence.accessToken)
                body.message(1, package.data)                // repeated packages
            }
            let trees = try await picsProductInfo(body: body.data, field: 3,
                                                  expecting: batch.count, isPackage: true)
            outcome.packageTrees += trees.count
            for tree in trees.values {
                // A package lists its apps as a node of index → appid.
                for value in tree["appids"]?.children.values ?? [:].values {
                    if let id = value.intValue, id > 0 { outcome.appIDs.insert(UInt32(id)) }
                }
            }
        }
        guard !outcome.appIDs.isEmpty else { return outcome }
        SteamLog.log("packages gave \(outcome.appIDs.count) app ids")

        let sorted = outcome.appIDs.sorted()
        for batch in stride(from: 0, to: sorted.count, by: 50).map({
            Array(sorted[$0 ..< min($0 + 50, sorted.count)])
        }) {
            let tokens = try await accessTokens(appIDs: batch)
            var body = ProtoWire.Writer()
            for appID in batch {
                var app = ProtoWire.Writer()
                app.varint(1, UInt64(appID))
                app.varint(2, tokens[appID] ?? 0)
                body.message(2, app.data)                    // repeated apps
            }
            let trees = try await picsProductInfo(body: body.data, field: 1, expecting: batch.count)
            outcome.appTrees += trees.count
            for (appID, tree) in trees {
                // Prefer things a person installs, but never filter the shelf
                // down to nothing: an app whose type PICS did not give us is
                // still an app the account owns, and showing it beats showing
                // an empty library.
                let type = tree["common"]?["type"]?.stringValue?.lowercased()
                if let type, !Self.installableTypes.contains(type) { continue }
                outcome.names[appID] = tree.appName ?? "App \(appID)"
                outcome.details[appID] = AppDetails(tree: tree)
                if let size = Self.installSize(of: tree) { outcome.sizes[appID] = size }
                if Self.looksLowEnd(tree) { outcome.lowEnd.insert(appID) }
                if Self.looksVisualNovel(tree) { outcome.visualNovel.insert(appID) }
                if tree.isKnown64BitOnly { outcome.sixtyFourBitOnly.insert(appID) }
                // A DEMO carries no tags of its own -- they live on the game
                // it is a demo OF. Iwakura Aria Trial ver. (3481060) has an
                // empty tag set and points at Iwakura Aria (3197710), which
                // is where "Visual Novel" is; without this the demo of a
                // visual novel is not a visual novel, which is not what
                // anyone means. `common/parent` is the same link the store
                // shows as "fullgame".
                if type == "demo", let parent = tree["common"]?["parent"]?.intValue,
                   parent > 0 {
                    outcome.demoParents[appID] = UInt32(parent)
                }
            }
        }
        // Optional: without it the demos are untagged, which is where they were before. It is
        // the step Steam was seen not to answer, so it is bounded short and never fails the
        // library.
        do {
            try await inheritDemoTags(&outcome)
        } catch {
            SteamLog.log("demos: left untagged (\(error.localizedDescription))")
        }
        return outcome
    }

    /// Give every demo the tags of the game it demonstrates.
    ///
    /// A second PICS pass, and only over parents that are not already in the
    /// library -- a demo of something the account also owns costs nothing.
    /// Bounded by the number of demos, batched like everything else, and
    /// entirely skippable: a failure here leaves the demos untagged, which is
    /// where they were before.
    private func inheritDemoTags(_ outcome: inout OwnedApps) async throws {
        let wanted = Set(outcome.demoParents.values).subtracting(outcome.appIDs)
        guard !wanted.isEmpty else {
            // Every parent is already owned, so its tags are already known.
            for (demo, parent) in outcome.demoParents {
                if outcome.lowEnd.contains(parent) { outcome.lowEnd.insert(demo) }
                if outcome.visualNovel.contains(parent) { outcome.visualNovel.insert(demo) }
            }
            return
        }
        SteamLog.log("demos: asking about \(wanted.count) parent app(s) for tags")
        var lowEnd = outcome.lowEnd, vn = outcome.visualNovel
        let sorted = wanted.sorted()
        for batch in stride(from: 0, to: sorted.count, by: 50).map({
            Array(sorted[$0 ..< min($0 + 50, sorted.count)])
        }) {
            let tokens = try await accessTokens(appIDs: batch)
            var body = ProtoWire.Writer()
            for appID in batch {
                var app = ProtoWire.Writer()
                app.varint(1, UInt64(appID))
                app.varint(2, tokens[appID] ?? 0)
                body.message(2, app.data)
            }
            let trees = try await picsProductInfo(body: body.data, field: 1,
                                                  expecting: batch.count, timeout: 15)
            for (appID, tree) in trees {
                if Self.looksLowEnd(tree) { lowEnd.insert(appID) }
                if Self.looksVisualNovel(tree) { vn.insert(appID) }
            }
        }
        for (demo, parent) in outcome.demoParents {
            if lowEnd.contains(parent) { outcome.lowEnd.insert(demo) }
            if vn.contains(parent) { outcome.visualNovel.insert(demo) }
        }
    }

    /// Steam tags that mean a game is drawn rather than rendered.
    ///
    /// Ids, not names: `common.store_tags` carries ids, and the names are
    /// per-language. Taken from Steam's own tag list rather than typed from
    /// memory, and checked against real apps — Steins;Gate, Terraria and
    /// Hollow Knight all match; Cyberpunk, Portal 2, CS2, Dota and Witcher 3
    /// all do not.
    ///
    /// Deliberately narrow. "Casual", "Anime" and "Puzzle" describe how a game
    /// feels or looks and say nothing about what it asks of a GPU — Steins;Gate
    /// is tagged Casual and so are plenty of 3D games. What is here is either a
    /// statement that the game is 2D or a genre that has never been anything
    /// else.
    static let lowEndTags: Set<Int> = [
        3799,   // Visual Novel
        3871,   // 2D
        3964,   // Pixel Graphics
        3798,   // Side Scroller
        1698,   // Point & Click
        1738,   // Hidden Object
        31275,  // Text-Based
        11014,  // Interactive Fiction
        4486,   // Choose Your Own Adventure
        9551,   // Dating Sim
        31579,  // Otome
        1666,   // Card Game
        1770,   // Board Game
        1665,   // Match 3
        4004,   // Retro
    ]

    static func looksLowEnd(_ tree: SteamKeyValue) -> Bool {
        !tree.storeTags.isDisjoint(with: lowEndTags)
    }

    /// Steam tags that mean the game IS a visual novel, rather than merely
    /// undemanding.
    ///
    /// A subset of `lowEndTags` on purpose, and a small one. "2D", "Point &
    /// Click" and "Text-Based" describe plenty of things nobody would call a
    /// visual novel, and a filter that answered with them would be the
    /// low-end filter under a second name. Otome is here because on Steam it
    /// is a visual-novel sub-genre and nothing else; it is in practice always
    /// tagged Visual Novel too, so it costs nothing and covers the case where
    /// it is not.
    static let visualNovelTags: Set<Int> = [
        3799,   // Visual Novel
        31579,  // Otome
    ]

    static func looksVisualNovel(_ tree: SteamKeyValue) -> Bool {
        !tree.storeTags.isDisjoint(with: visualNovelTags)
    }

    /// What this app installs to, counting only the depots a download would
    /// actually fetch — the same rule the downloader applies, so the number on
    /// the shelf is the number the progress bar counts up to. Nil when Steam
    /// listed no sizes, which is different from an app that installs nothing.
    static func installSize(of tree: SteamKeyValue, language: String = "english") -> Int64? {
        let sizes = tree.depots().filter {
            $0.manifestID != 0 && $0.fromApp == nil && $0.isInstalled(language: language)
        }.compactMap { $0.sizeOnDisk }
        guard !sizes.isEmpty else { return nil }
        return sizes.reduce(0) { $0 + Int64($1) }
    }

    /// Sends one PICS product-info request and collects every response Steam
    /// splits it across, keyed by id.
    private func picsProductInfo(body: Data, field: Int, expecting count: Int,
                                 isPackage: Bool = false,
                                 timeout: TimeInterval = 60) async throws -> [UInt32: SteamKeyValue] {
        let jobID = nextJobID
        nextJobID += 1
        try await send(emsg: .clientPICSProductInfoRequest, body: body,
                       steamID: steamID, jobIDSource: jobID)

        var trees: [UInt32: SteamKeyValue] = [:]
        let deadline = Date().addingTimeInterval(timeout)
        while Date() < deadline {
            let message: Message
            do {
                message = try await receive(until: deadline, describing: "the product info response")
            } catch CMError.timedOut(_) where !trees.isEmpty {
                return trees                                  // what arrived, as below
            }
            guard message.emsg == EMsg.clientPICSProductInfoResponse.rawValue else { continue }

            var target: UInt64 = 0
            var header = ProtoWire.Reader(message.header)
            while let entry = header.next() {
                if entry.field == 11 { target = entry.value.uint }
            }
            // Steam leaves jobid_target unset on some replies; the exact-match
            // requirement here is what would drop every one of them.
            guard target == jobID || target == 0 || target == UInt64.max else { continue }

            var pending = false
            var reader = ProtoWire.Reader(message.body)
            while let entry = reader.next() {
                switch entry.field {
                case field:
                    var id: UInt32 = 0
                    var buffer = Data()
                    var item = ProtoWire.Reader(entry.value.data)
                    while let part = item.next() {
                        switch part.field {
                        case 1: id = UInt32(truncatingIfNeeded: part.value.uint)
                        case 5: buffer = part.value.data
                        default: break
                        }
                    }
                    let parsed = isPackage ? SteamKeyValue.parsePackage(buffer)
                                           : SteamKeyValue.parse(buffer)
                    if id != 0, !buffer.isEmpty, let tree = parsed {
                        trees[id] = tree
                    }
                case 6: pending = entry.value.uint != 0      // response_pending
                default: break
                }
            }
            if !pending || trees.count >= count { return trees }
        }
        // Returning what was collected on a timeout is how an empty library
        // gets reported as a fact rather than as the failure it is.
        guard !trees.isEmpty else { throw CMError.timedOut("the product info response") }
        return trees
    }

    // MARK: - PICS

    /// Access tokens for apps whose details are not public.
    ///
    /// Steam answers a product-info request for a gated app with
    /// `missing_token` rather than an error, so the token is asked for first.
    /// An app that needs none simply comes back without one.
    func accessTokens(appIDs: [UInt32]) async throws -> [UInt32: UInt64] {
        var body = ProtoWire.Writer()
        for appID in appIDs { body.varintAlways(2, UInt64(appID)) }   // repeated appids

        let response = try await request(.clientPICSAccessTokenRequest,
                                         body: body.data,
                                         expecting: .clientPICSAccessTokenResponse,
                                         describing: "access token request")

        var tokens: [UInt32: UInt64] = [:]
        var reader = ProtoWire.Reader(response.body)
        while let field = reader.next() {
            guard field.field == 3 else { continue }          // app_access_tokens
            var appID: UInt32 = 0
            var token: UInt64 = 0
            var pair = ProtoWire.Reader(field.value.data)
            while let entry = pair.next() {
                switch entry.field {
                case 1: appID = UInt32(truncatingIfNeeded: entry.value.uint)
                case 2: token = entry.value.uint
                default: break
                }
            }
            if appID != 0 { tokens[appID] = token }
        }
        return tokens
    }

    /// An app's details — the tree that names its depots.
    func productInfo(appID: UInt32, accessToken: UInt64 = 0) async throws -> SteamKeyValue {
        var app = ProtoWire.Writer()
        app.varint(1, UInt64(appID))
        app.varint(2, accessToken)

        var body = ProtoWire.Writer()
        body.message(2, app.data)                             // repeated apps
        body.bool(7, true)                                    // single_response

        let response = try await request(.clientPICSProductInfoRequest,
                                         body: body.data,
                                         expecting: .clientPICSProductInfoResponse,
                                         describing: "product info request")

        var buffer = Data()
        var httpHost = ""
        var missingToken = false
        var reader = ProtoWire.Reader(response.body)
        while let field = reader.next() {
            switch field.field {
            case 1:                                           // repeated apps
                var app = ProtoWire.Reader(field.value.data)
                while let entry = app.next() {
                    switch entry.field {
                    case 3: missingToken = entry.value.uint != 0
                    case 5: buffer = entry.value.data
                    default: break
                    }
                }
            case 8: httpHost = field.value.string
            default: break
            }
        }

        if missingToken { throw CMError.requestFailed("product info request (needs a token)", 0) }
        guard !buffer.isEmpty else {
            // Steam moves large payloads to HTTP rather than inlining them.
            throw CMError.payloadOverHTTP(httpHost.isEmpty ? "an unnamed host" : httpHost)
        }
        guard let parsed = SteamKeyValue.parse(buffer) else {
            throw CMError.requestFailed("product info request (unreadable payload)", 0)
        }
        return parsed
    }

    /// The AES key a depot's chunks are encrypted with. Only issued for a depot
    /// the logged-on account has a licence for, which is what makes downloading
    /// with an anonymous session impossible for anything but free apps.
    func depotKey(depotID: UInt32, appID: UInt32) async throws -> Data {
        var body = ProtoWire.Writer()
        body.varint(1, UInt64(depotID))
        body.varint(2, UInt64(appID))

        let response = try await request(.clientGetDepotDecryptionKey,
                                         body: body.data,
                                         expecting: .clientGetDepotDecryptionKeyResponse,
                                         describing: "depot key request")

        var eresult: Int32 = 0
        var key = Data()
        var reader = ProtoWire.Reader(response.body)
        while let field = reader.next() {
            switch field.field {
            case 1: eresult = Int32(truncatingIfNeeded: field.value.int)
            case 3: key = field.value.data
            default: break
            }
        }
        guard eresult == 1, !key.isEmpty else {
            throw CMError.requestFailed("depot key request", eresult)
        }
        return key
    }

    /// A Valve-signed proof that the signed-in account owns `appID`.
    ///
    /// This is the app *ownership* ticket -- `ClientGetAppOwnershipTicket`, not
    /// the auth-session ticket used for multiplayer. It is a blob Steam signs
    /// with its own key; a SteamStub-wrapped game's launcher asks the running
    /// Steam client for exactly this to decide whether to start. It is a
    /// signature only Steam can produce, which is why it has to come from Steam
    /// over the session the user is already logged into. Owning the game is
    /// what makes the request succeed; nothing here forges anything.
    func appOwnershipTicket(appID: UInt32) async throws -> Data {
        var body = ProtoWire.Writer()
        body.varint(1, UInt64(appID))                        // app_id

        let response = try await request(.clientGetAppOwnershipTicket,
                                         body: body.data,
                                         expecting: .clientGetAppOwnershipTicketResponse,
                                         describing: "app ownership ticket request")

        var eresult: Int32 = 0
        var ticket = Data()
        var reader = ProtoWire.Reader(response.body)
        while let field = reader.next() {
            switch field.field {
            case 1: eresult = Int32(truncatingIfNeeded: field.value.int)   // eresult
            case 3: ticket = field.value.data                              // ticket
            default: break
            }
        }
        guard eresult == 1, !ticket.isEmpty else {
            throw CMError.requestFailed("app ownership ticket request", eresult)
        }
        return ticket
    }

    /// The code that authorises one manifest download.
    ///
    /// Steam stopped serving depot manifests to anyone who asks: the CDN wants a
    /// per-request code, issued only to a session that holds the licence. This
    /// is the point where owning the game starts to matter — everything before
    /// it works anonymously, and nothing after it does.
    func manifestRequestCode(appID: UInt32, depotID: UInt32, manifestID: UInt64,
                             branch: String = "public") async throws -> UInt64 {
        var body = ProtoWire.Writer()
        body.varint(1, UInt64(appID))
        body.varint(2, UInt64(depotID))
        body.varint(3, manifestID)
        body.string(4, branch)

        let response = try await serviceMethod("ContentServerDirectory.GetManifestRequestCode#1",
                                                body: body.data,
                                                describing: "manifest request code")

        var code: UInt64 = 0
        var reader = ProtoWire.Reader(response.body)
        while let field = reader.next() {
            if field.field == 1 { code = field.value.uint }
        }
        // Zero means Steam declined without saying so in an eresult, which in
        // practice means this account cannot download this depot.
        guard code != 0 else { throw CMError.requestFailed("manifest request code", 0) }
        return code
    }

    /// Calls one of Steam's RPC services over the CM connection.
    ///
    /// Unlike the numbered messages, these are addressed by name in the header's
    /// `target_job_name` and all come back as `ServiceMethodResponse`, so the
    /// job id is the only thing distinguishing one reply from another.
    func serviceMethod(_ name: String, body: Data,
                               describing what: String,
                               timeout: TimeInterval = 20) async throws -> Message {
        let jobID = nextJobID
        nextJobID += 1
        try await send(emsg: .serviceMethodCallFromClient, body: body,
                       steamID: steamID, jobIDSource: jobID, targetJobName: name)

        let deadline = Date().addingTimeInterval(timeout)
        while Date() < deadline {
            let message = try await receive(until: deadline, describing: what)
            guard message.emsg == EMsg.serviceMethodResponse.rawValue else { continue }

            var target: UInt64 = 0
            var eresult: Int32 = 1
            var reader = ProtoWire.Reader(message.header)
            while let field = reader.next() {
                switch field.field {
                case 11: target = field.value.uint
                case 13: eresult = Int32(truncatingIfNeeded: field.value.int)
                default: break
                }
            }
            guard target == jobID else { continue }
            guard eresult == 1 else { throw CMError.requestFailed(what, eresult) }
            return message
        }
        throw CMError.timedOut(what)
    }

    // MARK: - Jobs

    /// Sends a request and waits for the reply Steam tags with the same job id.
    func request(_ emsg: EMsg, body: Data, expecting: EMsg,
                         describing what: String,
                         timeout: TimeInterval = 20) async throws -> Message {
        let jobID = nextJobID
        nextJobID += 1
        try await send(emsg: emsg, body: body, steamID: steamID, jobIDSource: jobID)

        let deadline = Date().addingTimeInterval(timeout)
        while Date() < deadline {
            let message = try await receive(until: deadline, describing: what)
            guard message.emsg == expecting.rawValue else { continue }
            // jobid_target on the reply is the jobid_source we sent.
            var reader = ProtoWire.Reader(message.header)
            var target: UInt64 = 0
            while let field = reader.next() {
                if field.field == 11 { target = field.value.uint }
            }
            guard target == jobID || target == 0 else { continue }
            return message
        }
        throw CMError.timedOut(what)
    }

    /// Sends a message Steam does not answer (the games-played report).
    func post(_ emsg: EMsg, body: Data) async throws {
        try await send(emsg: emsg, body: body, steamID: steamID)
    }

    // MARK: - Framing

    /// `MsgHdrProtoBuf`: the EMsg with the protobuf bit set, the header's length,
    /// the header, then the body.
    static func frame(emsg: EMsg, body: Data, steamID: UInt64, sessionID: Int32,
                      jobIDSource: UInt64 = 0,
                      targetJobName: String? = nil) -> Data {
        var header = ProtoWire.Writer()
        header.fixed64(1, steamID)                           // steamid
        header.varint(2, UInt64(bitPattern: Int64(sessionID)))
        header.fixed64(10, jobIDSource)                      // jobid_source
        header.string(12, targetJobName)                     // target_job_name
        let headerData = header.data

        var frame = Data()
        frame.append(littleEndian: emsg.rawValue | Self.protobufMask)
        frame.append(littleEndian: UInt32(headerData.count))
        frame.append(headerData)
        frame.append(body)
        return frame
    }

    private func send(emsg: EMsg, body: Data, steamID: UInt64,
                      jobIDSource: UInt64 = 0,
                      targetJobName: String? = nil) async throws {
        guard let socket else { throw CMError.notConnected }
        try await socket.send(.data(Self.frame(emsg: emsg, body: body, steamID: steamID,
                                               sessionID: sessionID,
                                               jobIDSource: jobIDSource,
                                               targetJobName: targetJobName)))
    }

    /// Sends `ClientHeartBeat` for as long as the connection is open.
    ///
    /// The socket and the one frame it repeats are captured by value, so the
    /// loop never reads or writes anything a request in flight is also using —
    /// the alternative is a second writer into this object's state for the sake
    /// of a message whose contents never change.
    private func startHeartbeat(every seconds: TimeInterval) {
        heartbeat?.cancel()
        guard let socket, seconds > 0 else { return }
        let beat = Self.frame(emsg: .clientHeartBeat, body: Data(),
                              steamID: steamID, sessionID: sessionID)
        heartbeat = Task.detached(priority: .utility) {
            while !Task.isCancelled {
                try? await Task.sleep(nanoseconds: UInt64(seconds * 1_000_000_000))
                guard !Task.isCancelled else { return }
                // A failed beat means the connection is already gone; the read
                // side is where that gets reported.
                do { try await socket.send(.data(beat)) } catch { return }
            }
        }
    }

    /// One message, with `Multi` containers unwrapped.
    ///
    /// Steam batches: several messages arrive inside one `Multi`, gzipped when
    /// it is worth it. Unwrapping here means nothing above this line has to know
    /// that happens.
    private var pending: [Message] = []

    /// `receive()`, ended at `deadline`.
    ///
    /// The waits above look at the clock only when a message arrives, so a reply Steam never
    /// sends was waited for forever: after sign-in the library sat on one PICS request and
    /// showed nothing. A socket read cannot be cancelled, so at the deadline the connection is
    /// dropped -- the read throws, and the wait reports the timeout. The client is done after
    /// that, as after any other failure.
    private var deadlinePassed = false
    private func receive(until deadline: Date, describing what: String) async throws -> Message {
        if !pending.isEmpty { return try await receive() }
        let wait = deadline.timeIntervalSinceNow
        guard wait > 0 else { throw CMError.timedOut(what) }
        deadlinePassed = false
        let watchdog = Task { [weak self] in
            try? await Task.sleep(nanoseconds: UInt64(wait * 1_000_000_000))
            guard !Task.isCancelled, let self else { return }
            self.deadlinePassed = true
            SteamLog.log("no reply in time: \(what)")
            self.disconnect()
        }
        defer { watchdog.cancel() }
        do {
            return try await receive()
        } catch {
            if deadlinePassed { throw CMError.timedOut(what) }
            throw error
        }
    }

    private func receive() async throws -> Message {
        while true {
            // Anything already unpacked from a `Multi` comes first, and goes
            // through the same check as a message read straight off the socket.
            // Steam batches almost everything — including the notice that it is
            // about to hang up — so a check that only covers unbatched messages
            // covers nothing at all.
            if !pending.isEmpty {
                let message = pending.removeFirst()
                try Self.checkNotLoggedOff(message)
                return message
            }
            guard let socket else { throw CMError.notConnected }

            let frame: URLSessionWebSocketTask.Message
            do {
                frame = try await socket.receive()
            } catch {
                let reason = socket.closeReason.flatMap { String(data: $0, encoding: .utf8) } ?? ""
                SteamLog.log("read failed: \(error.localizedDescription) "
                             + "(close \(socket.closeCode.rawValue) \(reason))")
                throw error
            }
            guard case .data(let data) = frame else { continue }
            guard let message = Self.decode(frame: data) else { continue }

            if message.emsg == EMsg.multi.rawValue {
                pending.append(contentsOf: Self.expand(multi: message.body))
                continue
            }
            try Self.checkNotLoggedOff(message)
            return message
        }
    }

    /// Steam ending the session is the answer to whatever was being waited for.
    ///
    /// Without this the notice is discarded as "not the message I wanted", the
    /// wait keeps going, and the failure that gets reported is the socket dying
    /// underneath it — which says nothing about why.
    private static func checkNotLoggedOff(_ message: Message) throws {
        guard message.emsg == EMsg.clientLoggedOff.rawValue else { return }
        var eresult: Int32 = 0
        var reader = ProtoWire.Reader(message.body)
        while let field = reader.next() {
            if field.field == 1 { eresult = Int32(truncatingIfNeeded: field.value.int) }
        }
        throw CMError.loggedOff(eresult)
    }

    static func decode(frame: Data) -> Message? {
        guard frame.count >= 8 else { return nil }
        let raw = ProtoWire.littleEndian32(frame)
        let headerLength = Int(ProtoWire.littleEndian32(Data(frame[(frame.startIndex + 4)...])))
        guard raw & protobufMask != 0, frame.count >= 8 + headerLength else { return nil }

        let start = frame.startIndex
        let header = Data(frame[(start + 8) ..< (start + 8 + headerLength)])
        let body = Data(frame[(start + 8 + headerLength)...])
        return Message(emsg: raw & ~protobufMask, header: header, body: body)
    }

    /// `CMsgMulti`: `size_unzipped` = 1, `message_body` = 2. A non-zero
    /// `size_unzipped` means the body is gzip.
    static func expand(multi body: Data) -> [Message] {
        var sizeUnzipped: UInt64 = 0
        var payload = Data()
        var reader = ProtoWire.Reader(body)
        while let field = reader.next() {
            switch field.field {
            case 1: sizeUnzipped = field.value.uint
            case 2: payload = field.value.data
            default: break
            }
        }
        if sizeUnzipped > 0 {
            guard let inflated = gunzip(payload, expecting: Int(sizeUnzipped)) else { return [] }
            payload = inflated
        }

        // Each entry is a u32 length followed by that many bytes.
        var messages: [Message] = []
        var offset = payload.startIndex
        while payload.endIndex - offset >= 4 {
            let length = Int(ProtoWire.littleEndian32(Data(payload[offset...])))
            offset += 4
            guard length >= 0, payload.endIndex - offset >= length else { break }
            if let message = decode(frame: Data(payload[offset ..< offset + length])) {
                messages.append(message)
            }
            offset += length
        }
        return messages
    }

    /// gzip, via `Compression`'s raw deflate with the header stepped over —
    /// there is no gzip mode in the framework.
    static func gunzip(_ data: Data, expecting size: Int) -> Data? {
        guard data.count > 18, data[data.startIndex] == 0x1F,
              data[data.startIndex + 1] == 0x8B else { return nil }

        var offset = data.startIndex + 10
        let flags = data[data.startIndex + 3]
        if flags & 0x08 != 0 {                               // original file name
            while offset < data.endIndex, data[offset] != 0 { offset += 1 }
            offset += 1
        }
        guard offset < data.endIndex else { return nil }
        // The last 8 bytes are the CRC and the original size.
        let deflated = Data(data[offset ..< (data.endIndex - 8)])

        let capacity = max(size, 1)
        var output = Data(count: capacity)
        let written = output.withUnsafeMutableBytes { out -> Int in
            deflated.withUnsafeBytes { input -> Int in
                guard let outBase = out.bindMemory(to: UInt8.self).baseAddress,
                      let inBase = input.bindMemory(to: UInt8.self).baseAddress else { return 0 }
                return compression_decode_buffer(outBase, capacity,
                                                 inBase, deflated.count,
                                                 nil, COMPRESSION_ZLIB)
            }
        }
        guard written > 0 else { return nil }
        return output.prefix(written)
    }
}

private extension Data {
    /// `Data` has its own `withUnsafeBytes`, so the global one has to be named
    /// through `Swift.` to build the four bytes of a little-endian word.
    mutating func append(littleEndian value: UInt32) {
        Swift.withUnsafeBytes(of: value.littleEndian) { append(contentsOf: $0) }
    }
}
