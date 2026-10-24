import Foundation
import Observation

/// Where an install has got to, as the Downloads screen and the game page show it.
struct InstallProgress: Equatable {
    var stage: String
    var bytesDone: Int64 = 0
    var bytesTotal: Int64 = 0
    var bytesPerSecond: Double?
    var secondsRemaining: TimeInterval?

    var fraction: Double {
        bytesTotal > 0 ? min(1, Double(bytesDone) / Double(bytesTotal)) : 0
    }
}

/// What a finished install leaves behind for whatever starts the game.
struct InstallOutcome {
    /// What to start, relative to the install folder, best first. Empty when the store
    /// does not say.
    var launchExecutables: [String] = []
    /// Store-specific facts worth keeping with the install (a build id, a version).
    var metadata: [String: String] = [:]
}

/// A store GameNative signs in to: its library, and how to install one of its games.
///
/// Each store is GameNative's corresponding service (`SteamService`, `GOGService`,
/// `EpicService`, `AmazonService`) in Swift.
@MainActor
protocol GameStore: AnyObject {
    var source: GameSource { get }
    var isLoggedIn: Bool { get }
    var games: [LibraryGame] { get }
    var isLoading: Bool { get }
    var libraryError: String? { get }

    func refresh(force: Bool) async
    func signOut()

    /// The folder name the game installs into under the store's install root.
    func installFolderName(for game: LibraryGame) -> String

    /// Downloads `game` into `folder`, reporting progress, until done or cancelled (task
    /// cancellation pauses: what arrived stays for the next run to resume from).
    func install(_ game: LibraryGame, into folder: URL,
                 progress: @escaping @MainActor (InstallProgress) -> Void) async throws -> InstallOutcome
}

extension GameStore {
    func installFolderName(for game: LibraryGame) -> String {
        LibraryFolders.sanitize(game.name, fallback: game.gameId)
    }
}

enum LibraryFolders {
    static var documents: URL {
        FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0]
    }

    static func root(_ source: GameSource) -> URL {
        documents.appendingPathComponent(source.installRoot, isDirectory: true)
    }

    /// A folder name any filesystem accepts.
    static func sanitize(_ name: String, fallback: String) -> String {
        let cleaned = name.components(separatedBy: CharacterSet(charactersIn: "/\\:?%*|\"<>"))
            .joined(separator: " ")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        return cleaned.isEmpty ? fallback : cleaned
    }
}

/// Every store, in GameNative's tab order.
@MainActor
enum Stores {
    static let steam = SteamStore.shared
    static let gog = GOGStore.shared
    static let epic = EpicStore.shared
    static let amazon = AmazonStore.shared
    static let custom = CustomGamesStore.shared

    static var all: [GameStore] { [steam, gog, epic, amazon, custom] }

    static func store(_ source: GameSource) -> GameStore {
        switch source {
        case .steam: steam
        case .gog: gog
        case .epic: epic
        case .amazon: amazon
        case .custom: custom
        }
    }

    static var allGames: [LibraryGame] { all.flatMap(\.games) }

    static func game(_ id: String) -> LibraryGame? {
        allGames.first { $0.id == id }
    }

    static var isLoading: Bool { all.contains(where: \.isLoading) }

    static func refreshAll(force: Bool = false) async {
        await withTaskGroup(of: Void.self) { group in
            for store in all where store.isLoggedIn {
                group.addTask { await store.refresh(force: force) }
            }
        }
    }
}

/// Small helpers the store clients share.
enum HTTP {
    struct Failure: LocalizedError {
        let status: Int
        let body: String
        var errorDescription: String? { "HTTP \(status)" + (body.isEmpty ? "" : ": \(body.prefix(200))") }
    }

    static func data(_ request: URLRequest) async throws -> Data {
        let (data, response) = try await URLSession.shared.data(for: request)
        let status = (response as? HTTPURLResponse)?.statusCode ?? 0
        guard (200...299).contains(status) else {
            throw Failure(status: status, body: String(decoding: data, as: UTF8.self))
        }
        return data
    }

    static func json(_ request: URLRequest) async throws -> Any {
        try JSONSerialization.jsonObject(with: try await data(request))
    }

    static func request(_ url: String, method: String = "GET", headers: [String: String] = [:],
                        body: Data? = nil) throws -> URLRequest {
        guard let url = URL(string: url) else { throw URLError(.badURL) }
        var request = URLRequest(url: url)
        request.httpMethod = method
        request.httpBody = body
        request.timeoutInterval = 30
        for (key, value) in headers { request.setValue(value, forHTTPHeaderField: key) }
        return request
    }

    static func form(_ fields: [String: String]) -> Data {
        var allowed = CharacterSet.alphanumerics
        allowed.insert(charactersIn: "-._~")
        return Data(fields.map { key, value in
            "\(key)=\(value.addingPercentEncoding(withAllowedCharacters: allowed) ?? value)"
        }.joined(separator: "&").utf8)
    }
}

extension Dictionary where Key == String, Value == Any {
    func string(_ key: String) -> String? {
        if let s = self[key] as? String, !s.isEmpty { return s }
        if let n = self[key] as? NSNumber { return n.stringValue }
        return nil
    }
    func dict(_ key: String) -> [String: Any]? { self[key] as? [String: Any] }
    func array(_ key: String) -> [[String: Any]] { self[key] as? [[String: Any]] ?? [] }
    func int64(_ key: String) -> Int64? { (self[key] as? NSNumber)?.int64Value }
}

/// Dates the stores write as text.
enum StoreDate {
    static func parse(_ text: String?) -> Date? {
        guard let text, !text.isEmpty else { return nil }
        let iso = ISO8601DateFormatter()
        iso.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        if let date = iso.date(from: text) { return date }
        iso.formatOptions = [.withInternetDateTime]
        if let date = iso.date(from: text) { return date }
        for format in ["yyyy-MM-dd'T'HH:mm:ssZ", "yyyy-MM-dd", "MMM d, yyyy", "d MMM, yyyy"] {
            let formatter = DateFormatter()
            formatter.locale = Locale(identifier: "en_US_POSIX")
            formatter.dateFormat = format
            if let date = formatter.date(from: text) { return date }
        }
        return nil
    }
}
