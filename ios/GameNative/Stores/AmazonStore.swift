import CryptoKit
import Foundation
import Observation

/// Amazon: GameNative's `AmazonAuthManager`, `AmazonApiClient` and `AmazonDownloadManager` in
/// Swift — the nile flow. Sign-in registers this device with Amazon through the Amazon Games
/// launcher's PKCE login; the library is the distribution service's entitlements; installs
/// fetch `manifest.proto` and hand GameNative's Rust engine the per-file plan.
@Observable
@MainActor
final class AmazonStore: GameStore {
    static let shared = AmazonStore()

    let source = GameSource.amazon

    private static let deviceType = "A2UMVHOX7UP4V7"
    private static let marketplace = "ATVPDKIKX0DER"
    private static let appName = "AGSLauncher for Windows"
    private static let appVersion = "1.0.0"
    private static let webAgent = "Mozilla/5.0 (Windows NT 10.0; Win64; x64; rv:128.0) Gecko/20100101 Firefox/128.0"
    private static let gamingAgent = "com.amazon.agslauncher.win/3.0.9202.1"
    private static let keyID = "d5dc8b8b-86c8-4fc4-ae93-18c0def5314d"
    private static let entitlementsURL = "https://gaming.amazon.com/api/distribution/entitlements"
    private static let distributionURL = "https://gaming.amazon.com/api/distribution/v2/public"
    private static let keychainAccount = "amazon"

    struct Credentials: Codable {
        var accessToken: String
        var refreshToken: String
        var deviceSerial: String
        var clientID: String
        var expiresAt: Date

        var isExpired: Bool { Date() >= expiresAt.addingTimeInterval(-300) }
    }

    /// `AmazonGame`.
    struct Game: Codable {
        var productId: String
        var entitlementId: String
        var title: String
        var artURL = ""
        var heroURL = ""
        var developer = ""
        var publisher = ""
        var releaseDate = ""
        var downloadSize: Int64 = 0
        var versionId = ""
    }

    /// The verifier and device identity of a sign-in in progress.
    private struct PendingLogin {
        var verifier: String
        var serial: String
        var clientID: String
    }

    private(set) var credentials: Credentials?
    private var library: [String: Game] = [:]
    private var pending: PendingLogin?
    private(set) var isLoading = false
    var libraryError: String?
    private var lastSync: Date?

    var isLoggedIn: Bool { credentials != nil }
    var games: [LibraryGame] { library.values.map(Self.libraryGame) }

    private init() {
        if let data = Keychain.load(account: Self.keychainAccount) {
            credentials = try? JSONDecoder().decode(Credentials.self, from: data)
        }
        library = Self.loadCache() ?? [:]
    }

    // MARK: - Sign-in

    /// `AmazonAuthManager.startAuthFlow`: a fresh device serial and PKCE pair, and the
    /// Amazon sign-in page that hands back an authorization code.
    func startLogin() -> URL {
        let serial = UUID().uuidString.replacingOccurrences(of: "-", with: "").uppercased()
        let clientID = Data("\(serial)#\(Self.deviceType)".utf8).map { String(format: "%02x", $0) }.joined()
        var random = [UInt8](repeating: 0, count: 32)
        _ = SecRandomCopyBytes(kSecRandomDefault, random.count, &random)
        let verifier = Self.base64URL(Data(random))
        let challenge = Self.base64URL(Data(SHA256.hash(data: Data(verifier.utf8))))
        pending = PendingLogin(verifier: verifier, serial: serial, clientID: clientID)

        var components = URLComponents(string: "https://www.amazon.com/ap/signin")!
        components.queryItems = [
            ("openid.ns", "http://specs.openid.net/auth/2.0"),
            ("openid.claimed_id", "http://specs.openid.net/auth/2.0/identifier_select"),
            ("openid.identity", "http://specs.openid.net/auth/2.0/identifier_select"),
            ("openid.mode", "checkid_setup"),
            ("openid.oa2.scope", "device_auth_access"),
            ("openid.ns.oa2", "http://www.amazon.com/ap/ext/oauth/2"),
            ("openid.oa2.response_type", "code"),
            ("openid.oa2.code_challenge_method", "S256"),
            ("openid.oa2.client_id", "device:\(clientID)"),
            ("language", "en_US"),
            ("marketPlaceId", Self.marketplace),
            ("openid.return_to", "https://www.amazon.com"),
            ("openid.pape.max_auth_age", "0"),
            ("openid.ns.pape", "http://specs.openid.net/extensions/pape/1.0"),
            ("openid.assoc_handle", "amzn_sonic_games_launcher"),
            ("pageId", "amzn_sonic_games_launcher"),
            ("openid.oa2.code_challenge", challenge),
        ].map { URLQueryItem(name: $0.0, value: $0.1) }
        return components.url!
    }

    /// The redirect back to amazon.com carries `openid.oa2.authorization_code`.
    static func authorizationCode(from url: URL) -> String? {
        let text = url.absoluteString
        guard text.hasPrefix("https://www.amazon.com/") || text.hasPrefix("https://amazon.com/"),
              text.contains("openid.assoc_handle=amzn_sonic_games_launcher") else { return nil }
        return URLComponents(url: url, resolvingAgainstBaseURL: false)?
            .queryItems?.first { $0.name == "openid.oa2.authorization_code" }?.value
    }

    /// `AmazonAuthClient.registerDevice`.
    func signIn(code: String) async throws {
        guard let pending else { throw StoreError.malformed("Amazon") }
        let body: [String: Any] = [
            "auth_data": [
                "authorization_code": code, "client_domain": "DeviceLegacy", "client_id": pending.clientID,
                "code_algorithm": "SHA-256", "code_verifier": pending.verifier, "use_global_authentication": false,
            ],
            "registration_data": [
                "app_name": Self.appName, "app_version": Self.appVersion, "device_model": "Windows",
                "device_name": NSNull(), "device_serial": pending.serial, "device_type": Self.deviceType,
                "domain": "Device", "os_version": "10.0.19044.0",
            ],
            "requested_extensions": ["customer_info", "device_info"],
            "requested_token_type": ["bearer", "mac_dms"],
            "user_context_map": [String: String](),
        ]
        let request = try HTTP.request("https://api.amazon.com/auth/register", method: "POST",
                                       headers: ["User-Agent": Self.webAgent, "Content-Type": "application/json",
                                                 "Accept": "application/json"],
                                       body: try JSONSerialization.data(withJSONObject: body))
        let json = try await HTTP.json(request) as? [String: Any] ?? [:]
        guard let bearer = json.dict("response")?.dict("success")?.dict("tokens")?.dict("bearer"),
              let access = bearer.string("access_token"), let refreshToken = bearer.string("refresh_token") else {
            throw StoreError.malformed("Amazon")
        }
        store(Credentials(accessToken: access, refreshToken: refreshToken, deviceSerial: pending.serial,
                          clientID: pending.clientID,
                          expiresAt: Date().addingTimeInterval(TimeInterval(Int(bearer.string("expires_in") ?? "") ?? 3600))))
        self.pending = nil
        await refresh(force: true)
    }

    func signOut() {
        if let credentials {
            // `deregisterDevice`: best effort, the local sign-out happens either way.
            let request = try? HTTP.request("https://api.amazon.com/auth/deregister", method: "POST",
                                            headers: ["User-Agent": Self.webAgent, "Content-Type": "application/json",
                                                      "Authorization": "Bearer \(credentials.accessToken)"],
                                            body: Data(#"{"requested_extensions":["device_info","customer_info"]}"#.utf8))
            if let request { Task { _ = try? await HTTP.data(request) } }
        }
        credentials = nil
        library = [:]
        lastSync = nil
        Keychain.delete(account: Self.keychainAccount)
        Self.saveCache([:])
    }

    private func bearerToken() async throws -> String {
        guard let current = credentials else { throw StoreError.notSignedIn("Amazon") }
        guard current.isExpired else { return current.accessToken }
        let body: [String: Any] = ["source_token": current.refreshToken, "source_token_type": "refresh_token",
                                   "requested_token_type": "access_token", "app_name": Self.appName,
                                   "app_version": Self.appVersion]
        let request = try HTTP.request("https://api.amazon.com/auth/token", method: "POST",
                                       headers: ["User-Agent": Self.webAgent, "Content-Type": "application/json",
                                                 "Accept": "application/json",
                                                 "x-amzn-identity-auth-domain": "api.amazon.com"],
                                       body: try JSONSerialization.data(withJSONObject: body))
        do {
            let json = try await HTTP.json(request) as? [String: Any] ?? [:]
            guard let access = json.string("access_token") else { throw StoreError.malformed("Amazon") }
            var refreshed = current
            refreshed.accessToken = access
            refreshed.expiresAt = Date().addingTimeInterval(TimeInterval(json.int64("expires_in") ?? 3600))
            store(refreshed)
            return access
        } catch let failure as HTTP.Failure where (400...403).contains(failure.status) {
            signOut()
            throw StoreError.sessionExpired("Amazon")
        }
    }

    private func store(_ credentials: Credentials) {
        self.credentials = credentials
        if let data = try? JSONEncoder().encode(credentials) { try? Keychain.save(data, account: Self.keychainAccount) }
    }

    /// The distribution service's JSON-RPC shape.
    private func call(_ url: String, target: String, body: [String: Any]) async throws -> [String: Any] {
        let request = try HTTP.request(url, method: "POST", headers: [
            "X-Amz-Target": target, "x-amzn-token": try await bearerToken(), "User-Agent": Self.gamingAgent,
            "Content-Type": "application/json", "Content-Encoding": "amz-1.0",
        ], body: try JSONSerialization.data(withJSONObject: body))
        return try await HTTP.json(request) as? [String: Any] ?? [:]
    }

    // MARK: - Library

    /// `AmazonApiClient.getEntitlements`, every page.
    func refresh(force: Bool) async {
        guard let credentials, !isLoading else { return }
        if !force, let lastSync, Date().timeIntervalSince(lastSync) < 300 { return }
        isLoading = true
        libraryError = nil
        defer { isLoading = false }
        do {
            let hardwareHash = SHA256.hash(data: Data(credentials.deviceSerial.utf8))
                .map { String(format: "%02X", $0) }.joined()
            var games: [String: Game] = [:]
            var nextToken: String?
            repeat {
                let page = try await call(Self.entitlementsURL,
                                          target: "com.amazon.animusdistributionservice.entitlement.AnimusEntitlementsService.GetEntitlements",
                                          body: ["Operation": "GetEntitlements", "clientId": "Sonic", "syncPoint": NSNull(),
                                                 "nextToken": nextToken.map { $0 as Any } ?? NSNull(), "maxResults": 50,
                                                 "productIdFilter": NSNull(), "keyId": Self.keyID,
                                                 "hardwareHash": hardwareHash])
                for entitlement in page.array("entitlements") {
                    if let game = Self.parse(entitlement) { games[game.productId] = game }
                }
                nextToken = page.string("nextToken")
            } while nextToken != nil
            library = games
            lastSync = Date()
            Self.saveCache(games)
        } catch is CancellationError {
        } catch {
            libraryError = error.localizedDescription
        }
    }

    private static func parse(_ entitlement: [String: Any]) -> Game? {
        guard let product = entitlement.dict("product"), let productId = product.string("id"),
              let entitlementId = entitlement.string("id") else { return nil }
        let productDetail = product.dict("productDetail")
        let details = productDetail?.dict("details")
        var game = Game(productId: productId, entitlementId: entitlementId, title: product.string("title") ?? productId)
        game.developer = details?.string("developer") ?? ""
        game.publisher = details?.string("publisher") ?? ""
        game.releaseDate = details?.string("releaseDate") ?? ""
        game.downloadSize = details?.int64("fileSize") ?? 0
        game.artURL = productDetail?.string("iconUrl") ?? details?.string("logoUrl") ?? ""
        game.heroURL = heroURL(details)
        return game
    }

    /// `AmazonArtwork.resolveAppHeroUrl`.
    private static func heroURL(_ details: [String: Any]?) -> String {
        details?.string("backgroundUrl1") ?? details?.string("backgroundUrl2") ?? ""
    }

    static func libraryGame(_ amazon: Game) -> LibraryGame {
        var game = LibraryGame(source: .amazon, gameId: amazon.productId, name: amazon.title)
        game.capsuleURL = URL(string: amazon.artURL)
        game.headerURL = URL(string: amazon.heroURL.isEmpty ? amazon.artURL : amazon.heroURL)
        game.heroURL = URL(string: amazon.heroURL)
        game.iconURL = URL(string: amazon.artURL)
        game.installBytes = amazon.downloadSize > 0 ? amazon.downloadSize : nil
        game.developer = amazon.developer.isEmpty ? nil : amazon.developer
        game.releaseDate = StoreDate.parse(amazon.releaseDate)
        game.extra = ["entitlementId": amazon.entitlementId]
        return game
    }

    // MARK: - Install

    /// `AmazonDownloadManager.downloadGame`: the download spec, its `manifest.proto`, then
    /// GameNative's engine over the plan built from it.
    func install(_ game: LibraryGame, into folder: URL,
                 progress: @escaping @MainActor (InstallProgress) -> Void) async throws -> InstallOutcome {
        guard let amazon = library[game.gameId] else { throw StoreError.malformed("Amazon") }
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        progress(InstallProgress(stage: String(localized: "amazon_fetching_download")))
        let spec = try await call(Self.distributionURL,
                                  target: "com.amazon.animusdistributionservice.external.AnimusDistributionService.GetGameDownload",
                                  body: ["entitlementId": amazon.entitlementId, "Operation": "GetGameDownload"])
        guard let downloadURL = spec.string("downloadUrl") else { throw StoreError.malformed("Amazon") }
        let manifestURL: String
        if let q = downloadURL.firstIndex(of: "?") {
            manifestURL = downloadURL[..<q] + "/manifest.proto" + downloadURL[q...]
        } else {
            manifestURL = downloadURL + "/manifest.proto"
        }
        progress(InstallProgress(stage: String(localized: "amazon_fetching_manifest")))
        let manifest = try await HTTP.data(try HTTP.request(manifestURL))
        let plan = try NativePlanning.amazonPlan(manifest: manifest, downloadURL: downloadURL)
        let total = plan.bytes
        let result = try await NativeDownload.run(.amazon(planJSON: plan.plan, installDir: folder.path)) { bytes, _, _, _ in
            Task { @MainActor in
                progress(InstallProgress(stage: String(localized: "downloading"), bytesDone: Int64(bytes), bytesTotal: total))
            }
        }
        guard result.success else { throw StoreError.download(result.error) }
        library[game.gameId]?.versionId = spec.string("versionId") ?? ""
        Self.saveCache(library)
        return InstallOutcome(metadata: ["versionId": spec.string("versionId") ?? ""])
    }

    /// `AmazonConstants.getGameInstallPath`.
    func installFolderName(for game: LibraryGame) -> String {
        let kept = game.name.unicodeScalars.filter {
            CharacterSet.alphanumerics.contains($0) || " -_".unicodeScalars.contains($0)
        }
        return LibraryFolders.sanitize(String(String.UnicodeScalarView(kept)), fallback: "game_\(game.gameId)")
    }

    private static func base64URL(_ data: Data) -> String {
        data.base64EncodedString().replacingOccurrences(of: "+", with: "-")
            .replacingOccurrences(of: "/", with: "_").replacingOccurrences(of: "=", with: "")
    }

    // MARK: - Cache

    private static var cacheURL: URL? {
        try? FileManager.default.url(for: .applicationSupportDirectory, in: .userDomainMask, appropriateFor: nil, create: true)
            .appendingPathComponent("amazon_library.json")
    }

    private static func loadCache() -> [String: Game]? {
        guard let url = cacheURL, let data = try? Data(contentsOf: url) else { return nil }
        return try? JSONDecoder().decode([String: Game].self, from: data)
    }

    private static func saveCache(_ library: [String: Game]) {
        guard let url = cacheURL, let data = try? JSONEncoder().encode(library) else { return }
        try? data.write(to: url, options: .atomic)
    }
}
