import Foundation

/// `StoreGameDetails`: what the game page shows from the public Steam store —
/// screenshots and trailers for the hero, the description, tags and reviews.
///
/// Presentation only. What the account owns and what a download fetches come
/// from PICS; nothing here can change either.
struct StoreDetails: Equatable {
    var description = ""
    var developer: String?
    var releaseDate: String?
    var screenshots: [URL] = []
    var videos: [URL] = []
    var tags: [String] = []
    var reviewPercentage: Int?
    var reviewSummary: String?
    var reviewCount: Int?

    var hasOverview: Bool { !description.isEmpty || reviewPercentage != nil || !tags.isEmpty }
}

enum StoreDetailsService {
    private static var cache: [String: StoreDetails] = [:]

    static func cached(_ id: String) -> StoreDetails? { cache[id] }

    /// What the store's own library record already says: GOG, Epic and Amazon carry their
    /// description, genres and screenshots in it.
    static func local(_ game: LibraryGame) -> StoreDetails {
        var details = StoreDetails()
        details.description = game.summary ?? ""
        details.developer = game.developer
        details.tags = game.genres
        details.screenshots = game.screenshots
        details.reviewPercentage = game.reviewPercentage
        return details
    }

    /// Steam's page comes from the public store, with the review score from the app's PICS
    /// record as GameNative's does; the other stores' pages are their library records.
    static func load(_ game: LibraryGame) async -> StoreDetails {
        if let hit = cache[game.id] { return hit }
        var details = local(game)
        if let appID = game.steamAppID, let store = await appDetails(appID) {
            details = store
            details.reviewPercentage = game.reviewPercentage
        }
        cache[game.id] = details
        return details
    }

    private static func json(_ url: URL) async -> [String: Any]? {
        var request = URLRequest(url: url)
        request.timeoutInterval = 15
        guard let (data, response) = try? await URLSession.shared.data(for: request),
              (response as? HTTPURLResponse)?.statusCode == 200 else { return nil }
        return try? JSONSerialization.jsonObject(with: data) as? [String: Any]
    }

    private static func appDetails(_ appID: Int) async -> StoreDetails? {
        let language = Locale.current.language.languageCode?.identifier == "en" ? "english" : steamLanguage()
        guard let url = URL(string: "https://store.steampowered.com/api/appdetails?appids=\(appID)&l=\(language)"),
              let root = await json(url),
              let entry = root[String(appID)] as? [String: Any],
              entry["success"] as? Bool == true,
              let data = entry["data"] as? [String: Any] else { return nil }

        var details = StoreDetails()
        details.description = plainText(data["about_the_game"] as? String ?? "")
        if details.description.isEmpty {
            details.description = plainText(data["short_description"] as? String ?? "")
        }
        details.developer = (data["developers"] as? [String])?.first
        details.releaseDate = (data["release_date"] as? [String: Any])?["date"] as? String
        details.screenshots = (data["screenshots"] as? [[String: Any]] ?? [])
            .compactMap { ($0["path_full"] as? String).flatMap(URL.init(string:)) }
        details.videos = (data["movies"] as? [[String: Any]] ?? []).compactMap { movie in
            let mp4 = movie["mp4"] as? [String: Any]
            let link = mp4?["max"] as? String ?? mp4?["480"] as? String ?? movie["hls_h264"] as? String
            return link.flatMap { URL(string: $0.replacingOccurrences(of: "http://", with: "https://")) }
        }
        details.tags = (data["genres"] as? [[String: Any]] ?? []).compactMap { $0["description"] as? String }
        return details
    }

    private static func steamLanguage() -> String {
        switch Locale.current.language.languageCode?.identifier {
        case "de": "german"
        case "fr": "french"
        case "es": "spanish"
        case "it": "italian"
        case "ja": "japanese"
        case "ko": "koreana"
        case "pl": "polish"
        case "pt": "brazilian"
        case "ru": "russian"
        case "th": "thai"
        case "uk": "ukrainian"
        case "zh": "schinese"
        default: "english"
        }
    }

    /// The store's descriptions are HTML. The page shows them as text.
    private static func plainText(_ html: String) -> String {
        var text = html
            .replacingOccurrences(of: "<br>", with: "\n")
            .replacingOccurrences(of: "<br />", with: "\n")
            .replacingOccurrences(of: "</p>", with: "\n\n")
            .replacingOccurrences(of: "</li>", with: "\n")
            .replacingOccurrences(of: "<li>", with: "• ")
        text = text.replacingOccurrences(of: "<[^>]+>", with: "", options: .regularExpression)
        let entities = ["&amp;": "&", "&quot;": "\"", "&#39;": "'", "&lt;": "<", "&gt;": ">", "&nbsp;": " "]
        for (entity, value) in entities { text = text.replacingOccurrences(of: entity, with: value) }
        text = text.replacingOccurrences(of: "\n{3,}", with: "\n\n", options: .regularExpression)
        return text.trimmingCharacters(in: .whitespacesAndNewlines)
    }
}
