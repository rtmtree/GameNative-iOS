import Foundation
import Observation

/// The published compatibility list (`RTM-WIN/compatibility-list`, the list VNHub and RTMHub32
/// read): how each title runs on the Hangover 32-bit engine. It is fetched from the repository
/// rather than shipped, so an edit merged there reaches every installed app; the last copy
/// fetched is kept, so the tab still has a list offline.
///
/// `-compatListURL <url>` reads another file (a test, or a branch of the repository).
enum CompatibilityList {
    static let repositoryURL = URL(string: "https://github.com/RTM-WIN/compatibility-list")!
    /// GameNative32 runs 32-bit games only, so it reads the 32-bit list.
    static let fileName = "pc-32bit.json"

    static var url: URL {
        UserDefaults.standard.string(forKey: "compatListURL").flatMap(URL.init(string:))
            ?? URL(string: "https://raw.githubusercontent.com/RTM-WIN/compatibility-list/main/\(fileName)")!
    }

    /// The schema this build reads. A higher version means a field was renamed or removed
    /// (the repository's README): the list is refused rather than misread.
    static let supportedSchema = 1

    struct Document: Codable, Equatable {
        var schemaVersion: Int
        var platform: String
        var platformName: String?
        var updated: String?
        var entries: [Entry]
    }

    struct Entry: Codable, Equatable, Identifiable {
        /// Stable; the repository never reuses one.
        var id: String
        var title: String
        var steamAppID: Int?
        var year: Int?
        /// "x86" or "x64".
        var arch: String?
        var status: String
        var notes: String?
        var isVN: Bool?
        var downloadSource: String?
        var testOnDevice: String?
    }

    /// A status the app presents. An unknown one is shown as written, not dropped: the list may
    /// add a value before the app knows it.
    enum Status: Hashable {
        case playable, inMenu, intro, boots, unplayable
        case other(String)

        init(_ raw: String) {
            switch raw.lowercased() {
            case "playable": self = .playable
            case "in-menu", "in menu", "menu": self = .inMenu
            case "intro": self = .intro
            case "boots": self = .boots
            case "unplayable": self = .unplayable
            default: self = .other(raw)
            }
        }

        /// The order the filter chips and the summary list them in.
        var rank: Int {
            switch self {
            case .playable: 0
            case .inMenu: 1
            case .intro: 2
            case .boots: 3
            case .unplayable: 4
            case .other: 5
            }
        }
    }

    enum Failure: LocalizedError {
        case offline, unreadable, tooNew(Int)

        var errorDescription: String? {
            switch self {
            case .offline: "Could not reach the compatibility list. Check your connection."
            case .unreadable: "The compatibility list could not be read."
            case .tooNew(let v): "This list (version \(v)) needs a newer version of the app."
            }
        }
    }

    static func decode(_ data: Data) throws -> Document {
        guard let document = try? JSONDecoder().decode(Document.self, from: data) else { throw Failure.unreadable }
        guard document.schemaVersion <= supportedSchema else { throw Failure.tooNew(document.schemaVersion) }
        return document
    }

    static func fetch() async throws -> (Document, Data) {
        var request = URLRequest(url: url)
        // Small and rarely changed, but a stale copy after an engine update is the wrong answer.
        request.cachePolicy = .reloadRevalidatingCacheData
        request.timeoutInterval = 20
        let data: Data
        do {
            let (body, response) = try await URLSession.shared.data(for: request)
            if let http = response as? HTTPURLResponse, !(200...299).contains(http.statusCode) { throw Failure.unreadable }
            data = body
        } catch let failure as Failure {
            throw failure
        } catch is CancellationError {
            throw CancellationError()
        } catch {
            throw Failure.offline
        }
        return (try decode(data), data)
    }

    /// The entries a status filter and a search leave, in the file's order (whoever keeps the
    /// list decides what leads).
    static func filter(_ entries: [Entry], status: Status?, query: String) -> [Entry] {
        let needle = query.trimmingCharacters(in: .whitespacesAndNewlines)
        return entries.filter { entry in
            if let status, Status(entry.status) != status { return false }
            if needle.isEmpty { return true }
            return entry.title.localizedCaseInsensitiveContains(needle)
                || (entry.notes?.localizedCaseInsensitiveContains(needle) ?? false)
        }
    }

    /// A title reduced to letters and digits, for matching a list entry to a game added by
    /// folder name ("Doki Doki Literature Club" is "Doki Doki Literature Club!").
    static func matchKey(_ title: String) -> String {
        String(title.lowercased().unicodeScalars.filter(CharacterSet.alphanumerics.contains).map(Character.init))
    }
}

/// The list the Compatibility tab shows: the last copy fetched, refreshed when the tab opens.
@Observable
final class CompatibilityStore {
    static let shared = CompatibilityStore()

    private(set) var document: CompatibilityList.Document?
    private(set) var isLoading = false
    /// Why the last refresh failed, while it is still failing.
    private(set) var error: String?
    private var loadedAt: Date?

    private static var cacheURL: URL {
        FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("compat-\(CompatibilityList.fileName)")
    }

    private init() {
        document = (try? Data(contentsOf: Self.cacheURL)).flatMap { try? CompatibilityList.decode($0) }
    }

    /// The entries this app can run at all: 64-bit titles are left out, since this build runs
    /// 32-bit games only.
    var entries: [CompatibilityList.Entry] {
        (document?.entries ?? []).filter { $0.arch?.lowercased() != "x64" }
    }

    /// Fetches the list, at most every five minutes unless `force`.
    func load(force: Bool = false) async {
        guard !isLoading else { return }
        if !force, document != nil, let loadedAt, Date().timeIntervalSince(loadedAt) < 300 { return }
        isLoading = true
        defer { isLoading = false }
        do {
            let (document, data) = try await CompatibilityList.fetch()
            self.document = document
            error = nil
            loadedAt = Date()
            try? data.write(to: Self.cacheURL, options: .atomic)
        } catch is CancellationError {
        } catch {
            self.error = error.localizedDescription
        }
    }
}
