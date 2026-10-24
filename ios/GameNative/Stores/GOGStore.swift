import CryptoKit
import Foundation
import Observation

/// GOG: GameNative's `GOGAuthManager`, `GOGManager` and `GOGDownloadManager` in Swift.
///
/// Sign-in is the GOG Galaxy OAuth flow every open-source GOG client uses. The library is
/// `embed.gog.com/user/data/games` plus `api.gog.com/products/<id>` per game. Installs come
/// from the Galaxy content system — gen 2 depot chunks through GameNative's Rust engine, or
/// gen 1 `main.bin` ranges for older builds.
@Observable
@MainActor
final class GOGStore: GameStore {
    static let shared = GOGStore()

    let source = GameSource.gog

    static let clientID = "46899977096215655"
    static let clientSecret = "9d85c43b1482497dbbce61f6e4aa173a433796eeae2ca8c5f6129f2dc4de46d9"
    static let redirectURI = "https://embed.gog.com/on_login_success?origin=client"
    private static let contentSystem = "https://content-system.gog.com"
    private static let cdn = "https://gog-cdn-fastly.gog.com"

    /// The earlier GOG sign-in's Keychain names, so an account carries over.
    private static let keychainService = "com.gamepiisii.gog"
    private static let keychainAccount = "tokens"

    struct Tokens: Codable {
        var accessToken: String
        var refreshToken: String
        var userID: String
        var expiresAt: Date
        var sessionID: String?

        var isExpired: Bool { Date() >= expiresAt.addingTimeInterval(-60) }
    }

    /// What the library keeps per product, so a refresh only asks about new ones.
    struct Product: Codable {
        var id: String
        var title: String
        var slug: String = ""
        var imageURL: String = ""
        var iconURL: String = ""
        var backgroundURL: String = ""
        var verticalCoverURL: String = ""
        var developer: String = ""
        var publisher: String = ""
        var genres: [String] = []
        var description: String = ""
        var releaseDate: String = ""
        var downloadSize: Int64 = 0
        var screenshots: [String] = []
        var exclude = false
    }

    private(set) var tokens: Tokens?
    private(set) var ownedIDs: Set<String> = []
    private var products: [String: Product] = [:]
    private(set) var isLoading = false
    var libraryError: String?
    private var lastSync: Date?

    var isLoggedIn: Bool { tokens != nil }

    var games: [LibraryGame] {
        products.values.filter { !$0.exclude && ownedIDs.contains($0.id) }.map(Self.libraryGame)
    }

    private init() {
        if let data = Keychain.load(account: Self.keychainAccount, service: Self.keychainService) {
            tokens = try? JSONDecoder().decode(Tokens.self, from: data)
        }
        if let cache = Self.loadCache() {
            products = cache.products
            ownedIDs = Set(cache.owned)
        }
    }

    // MARK: - Sign-in

    /// `GOGConstants.GOG_AUTH_LOGIN_URL`.
    static var loginURL: URL {
        var components = URLComponents(string: "https://auth.gog.com/auth")!
        components.queryItems = [
            URLQueryItem(name: "client_id", value: clientID),
            URLQueryItem(name: "redirect_uri", value: redirectURI),
            URLQueryItem(name: "response_type", value: "code"),
            URLQueryItem(name: "layout", value: "galaxy"),
        ]
        return components.url!
    }

    /// The code on a redirect to `embed.gog.com/on_login_success`, in the query or fragment.
    static func authorizationCode(from url: URL) -> String? {
        guard let components = URLComponents(url: url, resolvingAgainstBaseURL: false),
              components.host?.hasSuffix("gog.com") == true,
              components.path.contains("on_login_success") else { return nil }
        if let code = components.queryItems?.first(where: { $0.name == "code" })?.value, !code.isEmpty {
            return code
        }
        var fragment = URLComponents()
        fragment.query = components.fragment
        return fragment.queryItems?.first(where: { $0.name == "code" })?.value
    }

    func signIn(code: String) async throws {
        let tokens = try await requestTokens([
            "client_id": Self.clientID, "client_secret": Self.clientSecret,
            "grant_type": "authorization_code", "code": code, "redirect_uri": Self.redirectURI,
        ])
        store(tokens)
        await refresh(force: true)
    }

    func signOut() {
        tokens = nil
        products = [:]
        ownedIDs = []
        lastSync = nil
        Keychain.delete(account: Self.keychainAccount, service: Self.keychainService)
        Self.saveCache(products: [:], owned: [])
    }

    func accessToken() async throws -> String {
        guard let current = tokens else { throw StoreError.notSignedIn("GOG") }
        guard current.isExpired else { return current.accessToken }
        do {
            let refreshed = try await requestTokens([
                "client_id": Self.clientID, "client_secret": Self.clientSecret,
                "grant_type": "refresh_token", "refresh_token": current.refreshToken,
            ])
            store(refreshed)
            return refreshed.accessToken
        } catch let failure as HTTP.Failure where (400...403).contains(failure.status) {
            signOut()
            throw StoreError.sessionExpired("GOG")
        }
    }

    private func requestTokens(_ query: [String: String]) async throws -> Tokens {
        var components = URLComponents(string: "https://auth.gog.com/token")!
        components.queryItems = query.map { URLQueryItem(name: $0.key, value: $0.value) }
        let json = try await HTTP.json(URLRequest(url: components.url!)) as? [String: Any] ?? [:]
        guard let access = json.string("access_token"), let refreshToken = json.string("refresh_token") else {
            throw StoreError.malformed("GOG")
        }
        return Tokens(accessToken: access, refreshToken: refreshToken, userID: json.string("user_id") ?? "",
                      expiresAt: Date().addingTimeInterval(TimeInterval(json.int64("expires_in") ?? 3600)),
                      sessionID: json.string("session_id"))
    }

    private func store(_ tokens: Tokens) {
        self.tokens = tokens
        if let data = try? JSONEncoder().encode(tokens) {
            try? Keychain.save(data, account: Self.keychainAccount, service: Self.keychainService)
        }
    }

    private func authorized(_ url: String) async throws -> URLRequest {
        try HTTP.request(url, headers: ["Authorization": "Bearer \(try await accessToken())",
                                        "User-Agent": "GameNative/1.0"])
    }

    // MARK: - Library

    func refresh(force: Bool) async {
        guard isLoggedIn, !isLoading else { return }
        if !force, let lastSync, Date().timeIntervalSince(lastSync) < 300 { return }
        isLoading = true
        libraryError = nil
        defer { isLoading = false }
        do {
            let owned = try await HTTP.json(try await authorized("https://embed.gog.com/user/data/games")) as? [String: Any]
            let ids = (owned?["owned"] as? [Any] ?? []).map { "\($0)" }
            ownedIDs = Set(ids)
            for id in ids where products[id] == nil {
                if let product = try? await fetchProduct(id) { products[id] = product }
            }
            lastSync = Date()
            Self.saveCache(products: products, owned: ids)
        } catch is CancellationError {
        } catch {
            libraryError = error.localizedDescription
        }
    }

    /// `GOGApiClient.getGameById` + `transformGameDetails`, and the GamesDB vertical cover.
    private func fetchProduct(_ id: String) async throws -> Product {
        let raw = try await HTTP.json(try await authorized(
            "https://api.gog.com/products/\(id)?expand=downloads,description,screenshots")) as? [String: Any] ?? [:]
        func https(_ s: String?) -> String {
            guard let s, !s.isEmpty else { return "" }
            return s.hasPrefix("//") ? "https:" + s : s
        }
        let images = raw.dict("images") ?? [:]
        let logo = https(images.string("logo2x")).isEmpty ? https(images.string("logo")) : https(images.string("logo2x"))
        var product = Product(id: id, title: raw.string("title") ?? "Unknown")
        product.slug = raw.string("slug") ?? ""
        product.imageURL = logo
        product.iconURL = https(images.string("icon"))
        product.backgroundURL = https(images.string("background")).isEmpty ? logo : https(images.string("background"))
        product.developer = raw.array("developers").first?.string("name") ?? ""
        product.publisher = (raw["publisher"] as? [String: Any])?.string("name") ?? (raw["publisher"] as? String ?? "")
        product.genres = (raw["genres"] as? [Any] ?? []).compactMap { ($0 as? [String: Any])?.string("name") ?? $0 as? String }
        product.description = (raw["description"] as? [String: Any])?.string("lead") ?? (raw["description"] as? String ?? "")
        product.releaseDate = raw.string("release_date") ?? ""
        product.downloadSize = raw.dict("downloads")?.array("installers").first?.int64("total_size") ?? 0
        product.screenshots = raw.array("screenshots").compactMap { shot in
            shot.string("formatter_template_url").map { $0.replacingOccurrences(of: "{formatter}", with: "ggvgl_2x") }
        }
        let isSecret = raw["is_secret"] as? Bool ?? false
        let isDLC = (raw.string("game_type") ?? "dlc") == "dlc"
        let title = product.title
        product.exclude = title == "Unknown Game" || title.hasPrefix("product_title_") || title == "Unknown"
            || product.downloadSize == 0 || isSecret || title.hasSuffix("Amazon Prime") || isDLC
        if !product.exclude { product.verticalCoverURL = await Self.verticalCover(id) }
        return product
    }

    private static func verticalCover(_ id: String) async -> String {
        guard let request = try? HTTP.request("https://gamesdb.gog.com/platforms/gog/external_releases/\(id)"),
              let json = try? await HTTP.json(request) as? [String: Any],
              let format = json.dict("game")?.dict("vertical_cover")?.string("url_format") else { return "" }
        return format.replacingOccurrences(of: "{formatter}", with: "_glx_vertical_cover")
            .replacingOccurrences(of: "{ext}", with: "webp")
    }

    static func libraryGame(_ product: Product) -> LibraryGame {
        var game = LibraryGame(source: .gog, gameId: product.id, name: product.title)
        game.capsuleURL = URL(string: product.verticalCoverURL)
        game.headerURL = URL(string: product.imageURL)
        game.heroURL = URL(string: product.backgroundURL)
        game.iconURL = URL(string: product.iconURL)
        game.installBytes = product.downloadSize > 0 ? product.downloadSize : nil
        game.developer = product.developer.isEmpty ? nil : product.developer
        game.releaseDate = StoreDate.parse(product.releaseDate)
        game.summary = product.description.isEmpty ? nil : product.description
        game.genres = product.genres
        game.screenshots = product.screenshots.compactMap(URL.init(string:))
        if !product.slug.isEmpty { game.extra["slug"] = product.slug }
        return game
    }

    // MARK: - Install

    /// `GOGConstants.getGameInstallPath`: letters, digits and spaces.
    func installFolderName(for game: LibraryGame) -> String {
        let kept = game.name.unicodeScalars.filter { CharacterSet.alphanumerics.contains($0) || $0 == " " }
        return LibraryFolders.sanitize(String(String.UnicodeScalarView(kept)), fallback: game.gameId)
    }

    func install(_ game: LibraryGame, into folder: URL,
                 progress: @escaping @MainActor (InstallProgress) -> Void) async throws -> InstallOutcome {
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        progress(InstallProgress(stage: String(localized: "gog_fetching_builds")))

        // Prefer a gen 2 Windows build; fall back to gen 1.
        var build = try await windowsBuild(game.gameId, generation: 2)
        if build == nil { build = try await windowsBuild(game.gameId, generation: 1) }
        guard let build, let link = build.string("link") else { throw StoreError.noWindowsBuild }
        let generation = (build["generation"] as? NSNumber)?.intValue ?? 2

        progress(InstallProgress(stage: String(localized: "gog_fetching_manifest")))
        let manifestData = Inflate.manifest(try await HTTP.data(try await authorized(link)))
        guard let manifest = try JSONSerialization.jsonObject(with: manifestData) as? [String: Any] else {
            throw StoreError.malformed("GOG")
        }
        let meta = GOGManifest(manifest)
        let depots = meta.depots(for: AppLanguage.current.gogCodes).filter { ownedIDs.contains($0.productId) }
        guard !depots.isEmpty else { throw StoreError.noDepots }

        if generation == 1, let timestamp = meta.timestamp {
            try await installGen1(meta: meta, depots: depots, timestamp: timestamp,
                                  platform: build.string("os") ?? "windows", folder: folder, progress: progress)
        } else {
            try await installGen2(meta: meta, depots: depots, folder: folder, progress: progress)
        }
        try meta.saveInstallInfo(to: folder, buildID: build.string("build_id") ?? "",
                                 version: build.string("version_name") ?? "")
        return InstallOutcome(launchExecutables: [], metadata: ["buildId": build.string("build_id") ?? ""])
    }

    private func windowsBuild(_ id: String, generation: Int) async throws -> [String: Any]? {
        let json = try await HTTP.json(try await authorized(
            "\(Self.contentSystem)/products/\(id)/os/windows/builds?generation=\(generation)")) as? [String: Any]
        return json?.array("items").first {
            ($0["generation"] as? NSNumber)?.intValue == generation
                && ($0.string("os") ?? "windows").lowercased() == "windows"
        }
    }

    /// Secure CDN bases for a product.
    private func secureLinks(_ productID: String, generation: Int, path: String) async throws -> [String] {
        let url = generation == 2
            ? "\(Self.contentSystem)/products/\(productID)/secure_link?_version=2&generation=2&path=\(path)"
            : "\(Self.contentSystem)/products/\(productID)/secure_link?_version=2&type=depot&path=\(path)"
        let json = try await HTTP.json(try await authorized(url)) as? [String: Any] ?? [:]
        return json.array("urls").compactMap { entry in
            guard var format = entry.string("url_format"), let params = entry.dict("parameters") else { return nil }
            for (key, value) in params { format = format.replacingOccurrences(of: "{\(key)}", with: "\(value)") }
            return format.replacingOccurrences(of: "\\/", with: "/")
        }
    }

    /// Gen 2: fetch every depot manifest, then hand each product's manifests and CDN bases to
    /// the engine, base game first, refreshing an expired secure link up to three times.
    private func installGen2(meta: GOGManifest, depots: [GOGManifest.Depot], folder: URL,
                             progress: @escaping @MainActor (InstallProgress) -> Void) async throws {
        var rawByProduct: [String: [String]] = [:]
        var directories: [String] = []
        var links: [(String, String)] = []
        var supportRoots: Set<String> = []
        var totalBytes: Int64 = 0
        let baseOnly = depots.filter { $0.productId == meta.baseProductId || meta.baseProductId.isEmpty }
        for (index, depot) in baseOnly.enumerated() {
            progress(InstallProgress(stage: String(localized: "gog_fetching_depot \(index + 1) \(baseOnly.count)")))
            let hash = depot.manifest
            let path = hash.count >= 4 ? "\(hash.prefix(2))/\(hash.dropFirst(2).prefix(2))/\(hash)" : hash
            let raw = Inflate.manifest(try await HTTP.data(try await authorized("\(Self.cdn)/content-system/v2/meta/\(path)")))
            let text = String(decoding: raw, as: UTF8.self)
            rawByProduct[depot.productId, default: []].append(text)
            if let json = try? JSONSerialization.jsonObject(with: raw) as? [String: Any] {
                let items = (json.dict("depot") ?? json).array("items")
                for item in items {
                    let itemPath = (item.string("path") ?? "").replacingOccurrences(of: "\\", with: "/")
                    switch item.string("type") {
                    case "DepotFile":
                        totalBytes += item.array("chunks").reduce(0) { $0 + ($1.int64("size") ?? 0) }
                        if (item["flags"] as? [String])?.contains("support") == true, itemPath.hasPrefix("app/") {
                            supportRoots.insert(String(itemPath.dropFirst(4).split(separator: "/").first ?? ""))
                        }
                    case "DepotDirectory": directories.append(itemPath)
                    case "DepotLink": links.append((itemPath, item.string("target") ?? ""))
                    default: break
                    }
                }
            }
        }

        let products = rawByProduct.keys.sorted { ($0 == meta.baseProductId ? 0 : 1, $0) < ($1 == meta.baseProductId ? 0 : 1, $1) }
        var done: Int64 = 0
        for product in products {
            var bases = try await secureLinks(product, generation: 2, path: "/")
            var refreshes = 3
            while true {
                let offset = done
                let result = try await NativeDownload.run(
                    .gog(gen: 0, manifests: rawByProduct[product] ?? [], cdnBases: bases,
                         installDir: folder.path, skip: [])) { bytes, _, _, _ in
                    Task { @MainActor in
                        progress(InstallProgress(stage: String(localized: "downloading"),
                                                 bytesDone: offset + Int64(bytes), bytesTotal: totalBytes))
                    }
                }
                if result.success {
                    done += Int64(result.bytesWritten)
                    break
                }
                if result.linkExpired, refreshes > 0 {
                    refreshes -= 1
                    bases = try await secureLinks(product, generation: 2, path: "/")
                    continue
                }
                throw StoreError.download(result.error)
            }
        }

        Self.relocateSupportFiles(in: folder, roots: supportRoots)
        let fm = FileManager.default
        for directory in directories where !directory.isEmpty {
            try? fm.createDirectory(at: folder.appendingPathComponent(directory), withIntermediateDirectories: true)
        }
        for (path, target) in links where !path.isEmpty && !target.isEmpty {
            let link = folder.appendingPathComponent(path)
            try? fm.createDirectory(at: link.deletingLastPathComponent(), withIntermediateDirectories: true)
            try? fm.removeItem(at: link)
            try? fm.createSymbolicLink(atPath: link.path, withDestinationPath: target)
        }
    }

    /// GameNative strips the leading `app/` from support files; the engine writes depot paths
    /// as they are, so they are moved up afterwards.
    private static func relocateSupportFiles(in folder: URL, roots: Set<String>) {
        let fm = FileManager.default
        let app = folder.appendingPathComponent("app")
        for root in roots where !root.isEmpty {
            let source = app.appendingPathComponent(root)
            guard fm.fileExists(atPath: source.path) else { continue }
            merge(source, into: folder.appendingPathComponent(root))
        }
        if (try? fm.contentsOfDirectory(atPath: app.path))?.isEmpty == true { try? fm.removeItem(at: app) }
    }

    private static func merge(_ source: URL, into destination: URL) {
        let fm = FileManager.default
        var isDirectory: ObjCBool = false
        fm.fileExists(atPath: source.path, isDirectory: &isDirectory)
        if isDirectory.boolValue {
            try? fm.createDirectory(at: destination, withIntermediateDirectories: true)
            for child in (try? fm.contentsOfDirectory(atPath: source.path)) ?? [] {
                merge(source.appendingPathComponent(child), into: destination.appendingPathComponent(child))
            }
            try? fm.removeItem(at: source)
        } else {
            try? fm.removeItem(at: destination)
            try? fm.moveItem(at: source, to: destination)
        }
    }

    /// Gen 1: every file is a byte range of the product's `main.bin`, fetched in turn and
    /// checked against its MD5.
    private func installGen1(meta: GOGManifest, depots: [GOGManifest.Depot], timestamp: String, platform: String,
                             folder: URL, progress: @escaping @MainActor (InstallProgress) -> Void) async throws {
        let wanted = depots.filter { $0.productId == meta.baseProductId }
        var files: [(product: String, file: [String: Any])] = []
        for depot in wanted {
            let request = try await authorized(
                "\(Self.cdn)/content-system/v1/manifests/\(depot.productId)/\(platform)/\(timestamp)/\(depot.manifest)")
            let json = try JSONSerialization.jsonObject(with: try await HTTP.data(request)) as? [String: Any] ?? [:]
            for file in (json.dict("depot") ?? json).array("files") where file["directory"] == nil {
                if file["support"] as? Bool == true { continue }
                files.append((depot.productId, file))
            }
        }
        let total = files.reduce(Int64(0)) { $0 + ($1.file.int64("size") ?? 0) }
        var mainBin: [String: String] = [:]
        for product in Set(files.map(\.product)) {
            guard let base = try await secureLinks(product, generation: 1, path: "/\(platform)/\(timestamp)/").first else {
                throw StoreError.noDepots
            }
            if let q = base.firstIndex(of: "?") {
                mainBin[product] = base[..<q].trimmingCharacters(in: CharacterSet(charactersIn: "/")) + "/main.bin" + base[q...]
            } else {
                mainBin[product] = base.trimmingCharacters(in: CharacterSet(charactersIn: "/")) + "/main.bin"
            }
        }

        var done: Int64 = 0
        for (product, file) in files {
            try Task.checkCancellation()
            let path = (file.string("path") ?? "").replacingOccurrences(of: "\\", with: "/")
                .trimmingCharacters(in: CharacterSet(charactersIn: "/"))
            let size = file.int64("size") ?? 0
            let hash = file.string("hash") ?? ""
            let target = folder.appendingPathComponent(path)
            try FileManager.default.createDirectory(at: target.deletingLastPathComponent(), withIntermediateDirectories: true)
            if Self.fileMatches(target, size: size, md5: hash) {
                done += size
                continue
            }
            if size == 0 {
                FileManager.default.createFile(atPath: target.path, contents: nil)
                continue
            }
            guard let url = mainBin[product], let offset = file.int64("offset") else { throw StoreError.malformed("GOG") }
            var request = try HTTP.request(url, headers: ["User-Agent": "GOG Galaxy",
                                                           "Range": "bytes=\(offset)-\(offset + size - 1)"])
            request.timeoutInterval = 120
            let (temp, _) = try await URLSession.shared.download(for: request)
            try? FileManager.default.removeItem(at: target)
            try FileManager.default.moveItem(at: temp, to: target)
            guard Self.fileMatches(target, size: size, md5: hash) else { throw StoreError.download("MD5 mismatch \(path)") }
            done += size
            progress(InstallProgress(stage: String(localized: "downloading"), bytesDone: done, bytesTotal: total))
        }
    }

    nonisolated static func fileMatches(_ url: URL, size: Int64, md5: String) -> Bool {
        guard let attributes = try? FileManager.default.attributesOfItem(atPath: url.path),
              (attributes[.size] as? NSNumber)?.int64Value == size else { return false }
        guard !md5.isEmpty, let handle = try? FileHandle(forReadingFrom: url) else { return md5.isEmpty && size == 0 }
        defer { try? handle.close() }
        var hasher = Insecure.MD5()
        while let chunk = try? handle.read(upToCount: 1 << 20), !chunk.isEmpty { hasher.update(data: chunk) }
        return hasher.finalize().map { String(format: "%02x", $0) }.joined() == md5.lowercased()
    }

    // MARK: - Cache

    private struct Cache: Codable {
        var products: [String: Product]
        var owned: [String]
    }

    private static var cacheURL: URL? {
        try? FileManager.default.url(for: .applicationSupportDirectory, in: .userDomainMask, appropriateFor: nil, create: true)
            .appendingPathComponent("gog_library.json")
    }

    private static func loadCache() -> Cache? {
        guard let url = cacheURL, let data = try? Data(contentsOf: url) else { return nil }
        return try? JSONDecoder().decode(Cache.self, from: data)
    }

    private static func saveCache(products: [String: Product], owned: [String]) {
        guard let url = cacheURL, let data = try? JSONEncoder().encode(Cache(products: products, owned: owned)) else { return }
        try? data.write(to: url, options: .atomic)
    }
}

/// `GOGManifestMeta`: the build manifest, gen 2 or gen 1.
struct GOGManifest {
    struct Depot {
        var productId: String
        var languages: [String]
        var manifest: String
    }

    let raw: [String: Any]
    var baseProductId = ""
    var depots: [Depot] = []
    var timestamp: String?

    init(_ json: [String: Any]) {
        raw = json
        if let product = json.dict("product"), product["depots"] != nil {
            // Gen 1.
            baseProductId = product.string("rootGameID") ?? ""
            timestamp = product.string("timestamp")
            for depot in product.array("depots") where depot["redist"] == nil {
                let ids = depot["gameIDs"] as? [Any] ?? []
                var languages = (depot["languages"] as? [String] ?? []).map { $0 == "Neutral" ? "*" : $0 }
                if languages.isEmpty { languages = ["*"] }
                depots.append(Depot(productId: ids.first.map { "\($0)" } ?? "", languages: languages,
                                    manifest: depot.string("manifest") ?? ""))
            }
        } else {
            baseProductId = json.string("baseProductId") ?? ""
            for depot in json.array("depots") {
                depots.append(Depot(productId: depot.string("productId") ?? "",
                                    languages: depot["languages"] as? [String] ?? [],
                                    manifest: depot.string("manifest") ?? ""))
            }
        }
    }

    /// `filterDepotsByLanguage`: the first requested language any depot has, plus every
    /// language-neutral depot; English when none match; everything when nothing does.
    func depots(for codes: [String]) -> [Depot] {
        let neutral = depots.filter { $0.languages.contains("*") }
        func matching(_ code: String) -> [Depot] {
            depots.filter { $0.languages.contains { $0.caseInsensitiveCompare(code) == .orderedSame } }
        }
        for code in codes + AppLanguage.english.gogCodes {
            let matched = matching(code)
            if !matched.isEmpty {
                return matched + neutral.filter { n in !matched.contains { $0.manifest == n.manifest } }
            }
        }
        return depots
    }

    /// `_gog_manifest.json`, which GameNative's post-install setup reads.
    func saveInstallInfo(to folder: URL, buildID: String, version: String) throws {
        let source = raw.dict("product") ?? raw
        let info: [String: Any] = [
            "version": 2,
            "baseProductId": baseProductId,
            "scriptInterpreter": raw["scriptInterpreter"] as? Bool ?? false,
            "products": raw["products"] ?? [],
            "supportCommands": source["support_commands"] ?? [],
            "dependencies": raw["dependencies"] ?? [],
            "buildId": buildID,
            "versionName": version,
            "language": AppLanguage.current.gogCodes.first ?? "en-US",
        ]
        let data = try JSONSerialization.data(withJSONObject: info)
        try data.write(to: folder.appendingPathComponent("_gog_manifest.json"), options: .atomic)
    }
}

enum StoreError: LocalizedError {
    case notSignedIn(String)
    case sessionExpired(String)
    case malformed(String)
    case noWindowsBuild
    case noDepots
    case download(String)

    var errorDescription: String? {
        switch self {
        case .notSignedIn(let store): String(localized: "store_not_signed_in \(store)")
        case .sessionExpired(let store): String(localized: "store_session_expired \(store)")
        case .malformed(let store): String(localized: "store_unexpected_response \(store)")
        case .noWindowsBuild: String(localized: "store_no_windows_build")
        case .noDepots: String(localized: "store_no_depots")
        case .download(let message): message.isEmpty ? String(localized: "download_failed") : message
        }
    }
}
