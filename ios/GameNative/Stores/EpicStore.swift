import Foundation
import Observation

/// Epic: GameNative's `EpicAuthClient`, `EpicManager` and `EpicDownloadManager` in Swift — the
/// Legendary flow. Sign-in uses Epic's own login page and the launcher client id; the library
/// is the library service plus the catalog; installs fetch the build's manifest and hand it
/// to GameNative's Rust engine.
@Observable
@MainActor
final class EpicStore: GameStore {
    static let shared = EpicStore()

    let source = GameSource.epic

    static let clientID = "34a02cf8f4414e29b15921876da36f9a"
    static let clientSecret = "daafbccc737745039dffe53d94fc76cf"
    static let redirectURI = "https://www.epicgames.com/id/api/redirect"
    private static let oauthHost = "https://account-public-service-prod03.ol.epicgames.com"
    private static let libraryURL = "https://library-service.live.use1a.on.epicgames.com/library/api/public/items"
    private static let catalogURL = "https://catalog-public-service-prod06.ol.epicgames.com/catalog/api"
    private static let launcherURL = "https://launcher-public-service-prod06.ol.epicgames.com"
    static let launcherAgent = "UELauncher/11.0.1-14907503+++Portal+Release-Live Windows/10.0.19041.1.256.64bit"
    static let userAgent = "Legendary/0.20.34 (GameNative)"
    private static let keychainAccount = "epic"

    struct Tokens: Codable {
        var accessToken: String
        var refreshToken: String
        var accountID: String
        var displayName: String
        var expiresAt: Date

        var isExpired: Bool { Date() >= expiresAt.addingTimeInterval(-300) }
    }

    /// `EpicGame`, as much of it as the library and the game page use.
    struct Game: Codable {
        var appName: String
        var namespace: String
        var catalogItemId: String
        var title: String
        var description = ""
        var developer = ""
        var artCover = ""
        var artSquare = ""
        var artLogo = ""
        var artPortrait = ""
        var releaseDate = ""
        var genres: [String] = []
        var isDLC = false
        var isMod = false
        var version = ""
        var executable = ""
        var requiresOwnershipToken = false
        var canRunOffline = false
        var cloudSaveFolder = ""
        var thirdPartyManagedApp = ""
    }

    private(set) var tokens: Tokens?
    private var catalog: [String: Game] = [:]
    private(set) var isLoading = false
    var libraryError: String?
    private var lastSync: Date?

    var isLoggedIn: Bool { tokens != nil }

    var games: [LibraryGame] {
        catalog.values.filter { !$0.isDLC && !$0.isMod }.map(Self.libraryGame)
    }

    private init() {
        if let data = Keychain.load(account: Self.keychainAccount) {
            tokens = try? JSONDecoder().decode(Tokens.self, from: data)
        }
        catalog = Self.loadCache() ?? [:]
    }

    // MARK: - Sign-in

    /// `EpicConstants.LoginUrlWithState`.
    static func loginURL(state: String) -> URL {
        let redirect = "\(redirectURI)%3FclientId%3D\(clientID)%26responseType%3Dcode"
        return URL(string: "https://www.epicgames.com/id/login?redirectUrl=\(redirect)&state=\(state)")!
    }

    static func isRedirect(_ url: URL) -> Bool {
        url.scheme == "https" && url.host?.lowercased() == "www.epicgames.com" && url.path == "/id/api/redirect"
    }

    /// Epic's redirect page answers with JSON; GameNative reads `authorizationCode` out of it.
    static let codeScript = "(function(){ try { var j = JSON.parse(document.body && document.body.innerText || '{}'); return j.authorizationCode || null; } catch(e){ return null; } })();"

    func signIn(code: String) async throws {
        store(try await requestTokens(["grant_type": "authorization_code", "code": code, "token_type": "eg1"]))
        await refresh(force: true)
    }

    func signOut() {
        tokens = nil
        catalog = [:]
        lastSync = nil
        Keychain.delete(account: Self.keychainAccount)
        Self.saveCache([:])
    }

    func accessToken() async throws -> String {
        guard let current = tokens else { throw StoreError.notSignedIn("Epic") }
        guard current.isExpired else { return current.accessToken }
        do {
            let refreshed = try await requestTokens(["grant_type": "refresh_token",
                                                     "refresh_token": current.refreshToken, "token_type": "eg1"])
            store(refreshed)
            return refreshed.accessToken
        } catch let failure as HTTP.Failure where (400...403).contains(failure.status) {
            signOut()
            throw StoreError.sessionExpired("Epic")
        }
    }

    private func requestTokens(_ fields: [String: String]) async throws -> Tokens {
        let basic = Data("\(Self.clientID):\(Self.clientSecret)".utf8).base64EncodedString()
        let request = try HTTP.request("\(Self.oauthHost)/account/api/oauth/token", method: "POST",
                                       headers: ["Authorization": "Basic \(basic)", "User-Agent": Self.launcherAgent,
                                                 "Content-Type": "application/x-www-form-urlencoded"],
                                       body: HTTP.form(fields))
        let json = try await HTTP.json(request) as? [String: Any] ?? [:]
        if let error = json.string("errorCode") {
            throw StoreError.download("\(error): \(json.string("errorMessage") ?? "")")
        }
        guard let access = json.string("access_token"), let refreshToken = json.string("refresh_token") else {
            throw StoreError.malformed("Epic")
        }
        let expires = StoreDate.parse(json.string("expires_at"))
            ?? Date().addingTimeInterval(TimeInterval(json.int64("expires_in") ?? 7200))
        return Tokens(accessToken: access, refreshToken: refreshToken, accountID: json.string("account_id") ?? "",
                      displayName: json.string("displayName") ?? "", expiresAt: expires)
    }

    private func store(_ tokens: Tokens) {
        self.tokens = tokens
        if let data = try? JSONEncoder().encode(tokens) { try? Keychain.save(data, account: Self.keychainAccount) }
    }

    private func authorized(_ url: String) async throws -> URLRequest {
        try HTTP.request(url, headers: ["Authorization": "Bearer \(try await accessToken())", "User-Agent": Self.userAgent])
    }

    // MARK: - Library

    /// `EpicManager.refreshLibrary`: the library's records, then the catalog entry of each.
    func refresh(force: Bool) async {
        guard isLoggedIn, !isLoading else { return }
        if !force, let lastSync, Date().timeIntervalSince(lastSync) < 300 { return }
        isLoading = true
        libraryError = nil
        defer { isLoading = false }
        do {
            var records: [[String: Any]] = []
            var cursor: String?
            repeat {
                let page = try await HTTP.json(try await authorized(
                    Self.libraryURL + "?includeMetadata=true" + (cursor.map { "&cursor=\($0)" } ?? ""))) as? [String: Any] ?? [:]
                records += page.array("records")
                let next = page.dict("responseMetadata")?.string("nextCursor")
                cursor = next == cursor ? nil : next
            } while cursor != nil

            let versions = await buildVersions()
            var updated: [String: Game] = [:]
            for record in records {
                guard let appName = record.string("appName"), let namespace = record.string("namespace"),
                      let catalogItemId = record.string("catalogItemId") else { continue }
                let platforms = record["platform"] as? [String] ?? []
                if namespace == "ue" || record.string("sandboxType") == "PRIVATE" || appName == "1" { continue }
                if !platforms.isEmpty && !platforms.contains("Win32") && !platforms.contains("Windows") { continue }
                if var known = catalog[appName], !force {
                    known.version = versions[appName] ?? known.version
                    updated[appName] = known
                    continue
                }
                if var game = try? await fetchCatalogItem(appName: appName, namespace: namespace,
                                                          catalogItemId: catalogItemId,
                                                          country: record.string("country") ?? "US") {
                    game.version = versions[appName] ?? ""
                    updated[appName] = game
                }
            }
            catalog = updated
            lastSync = Date()
            Self.saveCache(updated)
        } catch is CancellationError {
        } catch {
            libraryError = error.localizedDescription
        }
    }

    private func buildVersions() async -> [String: String] {
        guard let request = try? await authorized("\(Self.launcherURL)/launcher/api/public/assets/Windows?label=Live"),
              let assets = try? await HTTP.json(request) as? [[String: Any]] else { return [:] }
        var versions: [String: String] = [:]
        for asset in assets {
            if let name = asset.string("appName"), let version = asset.string("buildVersion") { versions[name] = version }
        }
        return versions
    }

    /// `parseGameFromCatalog`.
    private func fetchCatalogItem(appName: String, namespace: String, catalogItemId: String,
                                  country: String) async throws -> Game {
        let url = "\(Self.catalogURL)/shared/namespace/\(namespace)/bulk/items?id=\(catalogItemId)"
            + "&includeDLCDetails=true&includeMainGameDetails=true&country=\(country)"
        let json = try await HTTP.json(try await authorized(url)) as? [String: Any] ?? [:]
        guard let data = json.dict(catalogItemId) else { throw StoreError.malformed("Epic") }
        var game = Game(appName: appName, namespace: namespace, catalogItemId: catalogItemId,
                        title: data.string("title") ?? appName)
        game.description = data.string("description") ?? ""
        game.developer = data.string("developer") ?? ""
        for image in data.array("keyImages") {
            let url = image.string("url") ?? ""
            switch image.string("type") {
            case "DieselGameBoxTall": game.artCover = url
            case "DieselGameBox": game.artSquare = url
            case "DieselGameBoxLogo": game.artLogo = url
            case "DieselStoreFrontWide": game.artPortrait = url
            case "Thumbnail": if game.artSquare.isEmpty { game.artSquare = url }
            default: break
            }
        }
        game.isDLC = data["mainGameItem"] != nil
        for category in data.array("categories") {
            let path = category.string("path") ?? ""
            if path == "mods" { game.isMod = true }
            if path.hasPrefix("games/") { game.genres.append(String(path.dropFirst(6))) }
        }
        game.releaseDate = data.array("releaseInfo").first?.string("dateAdded") ?? ""
        let attributes = data.dict("customAttributes") ?? [:]
        func attribute(_ name: String) -> String? { attributes.dict(name)?.string("value") }
        game.canRunOffline = attribute("CanRunOffline")?.lowercased() == "true"
        game.requiresOwnershipToken = attribute("OwnershipToken")?.lowercased() == "true"
        game.cloudSaveFolder = attribute("CloudSaveFolder") ?? ""
        game.executable = attribute("MainWindowProcessName") ?? ""
        game.thirdPartyManagedApp = attribute("ThirdPartyManagedApp") ?? attribute("partnerLinkType") ?? ""
        return game
    }

    static func libraryGame(_ epic: Game) -> LibraryGame {
        var game = LibraryGame(source: .epic, gameId: epic.appName, name: epic.title)
        game.capsuleURL = URL(string: epic.artCover.isEmpty ? epic.artSquare : epic.artCover)
        game.headerURL = URL(string: epic.artPortrait.isEmpty ? epic.artSquare : epic.artPortrait)
        game.heroURL = URL(string: epic.artPortrait.isEmpty ? epic.artCover : epic.artPortrait)
        game.iconURL = URL(string: epic.artSquare)
        game.logoURL = URL(string: epic.artLogo)
        game.developer = epic.developer.isEmpty ? nil : epic.developer
        game.releaseDate = StoreDate.parse(epic.releaseDate)
        game.summary = epic.description.isEmpty ? nil : epic.description
        game.genres = epic.genres
        game.extra = ["namespace": epic.namespace, "catalogItemId": epic.catalogItemId, "version": epic.version]
        if !epic.thirdPartyManagedApp.isEmpty { game.extra["thirdParty"] = epic.thirdPartyManagedApp }
        return game
    }

    // MARK: - Install

    /// `EpicDownloadManager.downloadGame`: the build's manifest and CDN mirrors from the
    /// launcher service, the files this language needs, then GameNative's engine.
    func install(_ game: LibraryGame, into folder: URL,
                 progress: @escaping @MainActor (InstallProgress) -> Void) async throws -> InstallOutcome {
        guard let epic = catalog[game.gameId] else { throw StoreError.malformed("Epic") }
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        progress(InstallProgress(stage: String(localized: "epic_fetching_manifest")))

        let manifestAPI = "\(Self.launcherURL)/launcher/api/public/assets/v2/platform/Windows/namespace/"
            + "\(epic.namespace)/catalogItem/\(epic.catalogItemId)/app/\(epic.appName)/label/Live"
        let json = try await HTTP.json(try await authorized(manifestAPI)) as? [String: Any] ?? [:]
        guard let element = json.array("elements").first else { throw StoreError.malformed("Epic") }
        let manifests = element.array("manifests")
        guard let first = manifests.first, var manifestURL = first.string("uri") else { throw StoreError.malformed("Epic") }

        // Every manifest entry is the same build on another CDN; Cloudflare is avoided as
        // GameNative does, unless it is the only one.
        var prefixes: [String] = []
        for manifest in manifests {
            guard let uri = manifest.string("uri"), let range = uri.range(of: "/Builds") else { continue }
            let base = String(uri[..<range.lowerBound])
            guard base.hasPrefix("http") else { continue }
            let cloudDir = String(uri[range.lowerBound...]).components(separatedBy: "/").dropLast().joined(separator: "/")
            prefixes.append(base + cloudDir)
        }
        let preferred = prefixes.filter { !$0.hasPrefix("https://cloudflare.epicgamescdn.com") }
        let cdnPrefixes = preferred.isEmpty ? prefixes : preferred
        guard !cdnPrefixes.isEmpty else { throw StoreError.malformed("Epic") }

        let params = (first["queryParams"] as? [[String: Any]] ?? []).compactMap { param -> String? in
            guard let name = param.string("name"), let value = param.string("value") else { return nil }
            return "\(name)=\(value)"
        }
        if !params.isEmpty { manifestURL += "?" + params.joined(separator: "&") }
        let manifest = try await HTTP.data(try HTTP.request(manifestURL, headers: ["User-Agent": Self.userAgent]))

        progress(InstallProgress(stage: String(localized: "download_verifying_files")))
        let tags = AppLanguage.current.epicInstallTags
        let folderPath = folder.path
        let plan = await Task.detached { NativePlanning.epicPending(manifest: manifest, installDir: folderPath, tags: tags) }.value
        guard let plan else { throw StoreError.malformed("Epic") }

        if !plan.pending.isEmpty {
            let total = plan.bytes
            let result = try await NativeDownload.run(
                .epic(manifest: manifest, installDir: folder.path, cdnPrefixes: cdnPrefixes, pending: plan.pending)
            ) { bytes, _, _, _ in
                Task { @MainActor in
                    progress(InstallProgress(stage: String(localized: "downloading"), bytesDone: Int64(bytes), bytesTotal: total))
                }
            }
            guard result.success else { throw StoreError.download(result.error) }
        }
        try? JSONSerialization.data(withJSONObject: ["appName": epic.appName, "version": epic.version,
                                                     "namespace": epic.namespace, "catalogItemId": epic.catalogItemId,
                                                     "language": AppLanguage.current.rawValue])
            .write(to: folder.appendingPathComponent(".gamenative_epic.json"), options: .atomic)
        return InstallOutcome(launchExecutables: epic.executable.isEmpty ? [] : [epic.executable],
                              metadata: ["version": epic.version])
    }

    // MARK: - Cache

    private static var cacheURL: URL? {
        try? FileManager.default.url(for: .applicationSupportDirectory, in: .userDomainMask, appropriateFor: nil, create: true)
            .appendingPathComponent("epic_library.json")
    }

    private static func loadCache() -> [String: Game]? {
        guard let url = cacheURL, let data = try? Data(contentsOf: url) else { return nil }
        return try? JSONDecoder().decode([String: Game].self, from: data)
    }

    private static func saveCache(_ catalog: [String: Game]) {
        guard let url = cacheURL, let data = try? JSONEncoder().encode(catalog) else { return }
        try? data.write(to: url, options: .atomic)
    }
}
