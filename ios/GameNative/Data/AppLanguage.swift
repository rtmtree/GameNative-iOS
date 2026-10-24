import Foundation

/// GameNative's "container language", which picks the language files a GOG or Epic install
/// fetches. Here it follows the app's language, falling back to English.
enum AppLanguage: String, CaseIterable {
    case arabic, bulgarian, schinese, tchinese, czech, danish, dutch, english, finnish, french, german, greek,
         hungarian, italian, japanese, koreana, norwegian, polish, portuguese, brazilian, romanian, russian,
         spanish, latam, swedish, thai, turkish, ukrainian, vietnamese

    static var current: AppLanguage {
        let locale = Locale.current
        let code = locale.language.languageCode?.identifier ?? "en"
        let region = locale.region?.identifier
        let script = locale.language.script?.identifier
        switch code {
        case "ar": return .arabic
        case "bg": return .bulgarian
        case "zh": return script == "Hant" || region == "TW" || region == "HK" ? .tchinese : .schinese
        case "cs": return .czech
        case "da": return .danish
        case "nl": return .dutch
        case "fi": return .finnish
        case "fr": return .french
        case "de": return .german
        case "el": return .greek
        case "hu": return .hungarian
        case "it": return .italian
        case "ja": return .japanese
        case "ko": return .koreana
        case "nb", "no", "nn": return .norwegian
        case "pl": return .polish
        case "pt": return region == "BR" ? .brazilian : .portuguese
        case "ro": return .romanian
        case "ru": return .russian
        case "es": return region == "ES" || region == nil ? .spanish : .latam
        case "sv": return .swedish
        case "th": return .thai
        case "tr": return .turkish
        case "uk": return .ukrainian
        case "vi": return .vietnamese
        default: return .english
        }
    }

    /// `GOGConstants.CONTAINER_LANGUAGE_TO_GOG_CODES`.
    var gogCodes: [String] {
        switch self {
        case .arabic: ["arabic", "ar"]
        case .bulgarian: ["bulgarian", "bg-BG", "bg", "bl"]
        case .schinese: ["schinese", "zh-Hans", "zh_Hans", "zh", "cn"]
        case .tchinese: ["tchinese", "zh-Hant", "zh_Hant"]
        case .czech: ["czech", "cs-CZ", "cz"]
        case .danish: ["danish", "da-DK", "da"]
        case .dutch: ["dutch", "nl-NL", "nl"]
        case .english: ["english", "en-US", "en"]
        case .finnish: ["finnish", "fi-FI", "fi"]
        case .french: ["french", "fr-FR", "fr"]
        case .german: ["german", "de-DE", "de"]
        case .greek: ["greek", "el-GR", "gk", "el-GK"]
        case .hungarian: ["hungarian", "hu-HU", "hu"]
        case .italian: ["italian", "it-IT", "it"]
        case .japanese: ["japanese", "ja-JP", "jp"]
        case .koreana: ["koreana", "ko-KR", "ko"]
        case .norwegian: ["norwegian", "nb-NO", "no"]
        case .polish: ["polish", "pl-PL", "pl"]
        case .portuguese: ["portuguese", "pt-PT", "pt"]
        case .brazilian: ["brazilian", "pt-BR", "br"]
        case .romanian: ["romanian", "ro-RO", "ro"]
        case .russian: ["russian", "ru-RU", "ru"]
        case .spanish: ["spanish", "es-ES", "es"]
        case .latam: ["latam", "es-MX", "es_mx"]
        case .swedish: ["swedish", "sv-SE", "sv"]
        case .thai: ["thai", "th-TH", "th"]
        case .turkish: ["turkish", "tr-TR", "tr"]
        case .ukrainian: ["ukrainian", "uk-UA", "uk"]
        case .vietnamese: ["vietnamese", "vi-VN", "vi"]
        }
    }

    /// `EpicConstants.CONTAINER_LANGUAGE_TO_EPIC_INSTALL_TAGS`.
    var epicInstallTags: [String] {
        switch self {
        case .arabic: ["Arabic", "ar"]
        case .bulgarian: ["Bulgarian", "bg-BG", "bg"]
        case .schinese: ["Chinese", "ChineseSimplified", "zh-Hans", "zh_Hans", "zh"]
        case .tchinese: ["ChineseTraditional", "zh-Hant", "zh_Hant"]
        case .czech: ["Czech", "cs-CZ", "cs"]
        case .danish: ["Danish", "da-DK", "da"]
        case .dutch: ["Dutch", "nl-NL", "nl"]
        case .english: ["English", "en-US", "en"]
        case .finnish: ["Finnish", "fi-FI", "fi"]
        case .french: ["French", "fr-FR", "fr"]
        case .german: ["German", "de-DE", "de"]
        case .greek: ["Greek", "el-GR", "el"]
        case .hungarian: ["Hungarian", "hu-HU", "hu"]
        case .italian: ["Italian", "it-IT", "it"]
        case .japanese: ["Japanese", "ja-JP", "ja"]
        case .koreana: ["Korean", "ko-KR", "ko"]
        case .norwegian: ["Norwegian", "nb-NO", "no"]
        case .polish: ["Polish", "pl-PL", "pl"]
        case .portuguese: ["Portuguese", "pt-PT", "pt"]
        case .brazilian: ["PortugueseBrazilian", "Brazilian", "pt-BR", "br"]
        case .romanian: ["Romanian", "ro-RO", "ro"]
        case .russian: ["Russian", "ru-RU", "ru"]
        case .spanish: ["Spanish", "es-ES", "es"]
        case .latam: ["SpanishLatinAmerica", "Latam", "es-MX", "es_mx"]
        case .swedish: ["Swedish", "sv-SE", "sv"]
        case .thai: ["Thai", "th-TH", "th"]
        case .turkish: ["Turkish", "tr-TR", "tr"]
        case .ukrainian: ["Ukrainian", "uk-UA", "uk"]
        case .vietnamese: ["Vietnamese", "vi-VN", "vi"]
        }
    }

    /// The Steam store's language name, for store pages.
    var steamName: String {
        switch self {
        case .koreana: "koreana"
        case .latam: "latam"
        default: rawValue
        }
    }
}
