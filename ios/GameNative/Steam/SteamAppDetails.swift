import Foundation

extension SteamCMClient {

    /// The parts of an app's PICS `common` block the library shows.
    ///
    /// GameNative builds its cards from the same fields (`library_assets_full`
    /// for the capsule and hero, `header_image` for the wide card), so reading
    /// them here keeps the art identical without a second request per game.
    struct AppDetails: Codable, Equatable {
        /// PICS `common.type`, lowercased: game, application, demo, tool.
        var type: String = "game"
        /// Paths under `store_item_assets/steam/apps/<appid>/`.
        var capsulePath: String?
        var heroPath: String?
        var logoPath: String?
        /// Path under the classic `steam/apps/<appid>/` CDN folder.
        var headerPath: String?
        var developer: String?
        var publisher: String?
        /// Unix seconds; 0 when Steam does not say.
        var releaseDate: Int64 = 0
        /// `common.clienticon`, the hash of the small square icon.
        var clientIcon: String?
        /// `config.installdir`: the folder Steam itself installs into, under
        /// `steamapps/common`.
        var installDir: String?
        /// `common.review_percentage`: the share of positive reviews, 1–100,
        /// which is what GameNative's review card shows.
        var reviewPercentage: Int?

        init(tree: SteamKeyValue) {
            let common = tree["common"]
            type = common?["type"]?.stringValue?.lowercased() ?? "game"
            let assets = common?["library_assets_full"]
            capsulePath = Self.image(assets?["library_capsule"]?["image"])
            heroPath = Self.image(assets?["library_hero"]?["image"])
            logoPath = Self.image(assets?["library_logo"]?["image"])
            headerPath = Self.image(common?["header_image"])
            developer = tree["extended"]?["developer"]?.stringValue
                ?? common?["associations"].flatMap { Self.association("developer", in: $0) }
            publisher = tree["extended"]?["publisher"]?.stringValue
                ?? common?["associations"].flatMap { Self.association("publisher", in: $0) }
            releaseDate = common?["steam_release_date"]?.intValue
                ?? common?["original_release_date"]?.intValue ?? 0
            clientIcon = common?["clienticon"]?.stringValue
            installDir = tree["config"]?["installdir"]?.stringValue
            if let percentage = common?["review_percentage"]?.intValue, (1...100).contains(percentage) {
                reviewPercentage = Int(percentage)
            }
        }

        /// English if there is one, otherwise whichever language Steam gave.
        private static func image(_ node: SteamKeyValue?) -> String? {
            guard let node else { return nil }
            if let english = node["english"]?.stringValue, !english.isEmpty { return english }
            return node.children.values.lazy.compactMap(\.stringValue).first { !$0.isEmpty }
        }

        /// `common.associations` is index → { type, name }.
        private static func association(_ type: String, in node: SteamKeyValue) -> String? {
            node.children.values.first { $0["type"]?.stringValue == type }?["name"]?.stringValue
        }
    }
}
