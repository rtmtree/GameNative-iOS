import CryptoKit
import Foundation

/// Steam Cloud for one app, synced the way GameNative's `SteamAutoCloud` does on Android,
/// against the container's GameNative layout:
///
/// - The files are the app's Auto-Cloud save patterns (`ufs/savefiles`: a root such as
///   `WinAppDataRoaming`, a path, a pattern) resolved with `GameContainer.folder(forCloudRoot:)`,
///   plus every file under `userdata/<account>/<app>/remote` (ISteamRemoteStorage).
/// - Before the game: files that changed in the cloud since the last sync come down. A file
///   that changed both here and in the cloud is a conflict, and the player chooses.
/// - After the game: files that changed here since the last sync go up in one upload batch,
///   and files deleted here are deleted in the cloud.
///
/// What was last synced (each file's SHA-1 and the app's change number) is kept in the
/// container, beside drive_c, so a session that ended offline or was killed is uploaded next
/// time. Steam's own conflict checks still apply on its side.
nonisolated final class SteamCloudSync {
    struct Result {
        var downloaded = 0
        var uploaded = 0
        var deleted = 0
        var conflicts = 0
        var error: String?
    }

    /// A save pattern from the app's `ufs` config.
    struct Pattern {
        let root: String
        let path: String
        let pattern: String
        let recursive: Bool
    }

    private struct CloudFile {
        let request: String       // the name Steam's file calls take
        let key: String           // normalised, for comparing with local names
        let sha: Data
        let timestamp: UInt64
        let local: URL
    }

    private struct LocalFile {
        let upload: String        // the name an upload uses (Android's prefixPath)
        let key: String
        let url: URL
        let sha: Data
        let size: Int
        let mtime: Date
    }

    private struct State: Codable {
        var changeNumber: UInt64 = 0
        var files: [String: String] = [:]   // normalised name -> SHA-1 hex
    }

    let appID: UInt32
    let steamID: UInt64
    let container: GameContainer
    let gameFolder: URL
    private let patterns: [Pattern]

    var accountID: UInt32 { UInt32(truncatingIfNeeded: steamID) }
    private var stateURL: URL { container.root.appendingPathComponent("steam/cloud-\(appID).json") }
    private var remoteDir: URL { container.steamUserData(accountID: accountID, appID: appID).appendingPathComponent("remote", isDirectory: true) }

    init(appID: UInt32, steamID: UInt64, container: GameContainer, gameFolder: URL, appInfo: SteamKeyValue?) {
        self.appID = appID
        self.steamID = steamID
        self.container = container
        self.gameFolder = gameFolder
        patterns = Self.savePatterns(in: appInfo)
    }

    /// `ufs/savefiles`, Windows ones only (an entry with no platforms is for every platform).
    static func savePatterns(in appInfo: SteamKeyValue?) -> [Pattern] {
        let ufs = appInfo?["ufs"] ?? appInfo?.children.values.first?["ufs"]
        guard let files = ufs?["savefiles"]?.children else { return [] }
        var out: [Pattern] = []
        for (_, f) in files.sorted(by: { (Int($0.key) ?? 0) < (Int($1.key) ?? 0) }) {
            guard let root = f["root"]?.stringValue, !root.isEmpty else { continue }
            if let platforms = f["platforms"]?.children, !platforms.isEmpty,
               !platforms.values.contains(where: { ($0.stringValue ?? "").caseInsensitiveCompare("windows") == .orderedSame }) {
                continue
            }
            let path = (f["path"]?.stringValue ?? "").replacingOccurrences(of: "\\", with: "/")
            out.append(Pattern(root: root, path: path, pattern: f["pattern"]?.stringValue ?? "*",
                               recursive: (f["recursive"]?.intValue ?? 0) != 0))
        }
        return out
    }

    // MARK: - Before the game

    /// Brings down what changed in the cloud. `chooseCloud` is asked once when files changed
    /// on both sides: true keeps the cloud's copies, false keeps this device's (which then go
    /// up after the game).
    func syncDown(_ client: SteamCMClient, chooseCloud: (Int) async -> Bool) async -> Result {
        var result = Result()
        do {
            var state = loadState()
            let (change, cloud) = try await changelist(client)
            let local = scanLocal()
            var download: [CloudFile] = []
            var conflicted: [CloudFile] = []
            for f in cloud {
                let recorded = state.files[f.key]
                guard let l = local[f.key] else {
                    // Missing here. Deleted here since the last sync, with the cloud's copy
                    // unchanged: leave it, and the upload after the game deletes it there.
                    if recorded == nil || recorded != f.sha.hex { download.append(f) }
                    continue
                }
                if l.sha == f.sha { state.files[f.key] = f.sha.hex; continue }
                if recorded == l.sha.hex { download.append(f) }            // only the cloud changed
                else if recorded == f.sha.hex { continue }                  // only this device changed
                else { conflicted.append(f) }                               // both, or never synced
            }
            if !conflicted.isEmpty {
                result.conflicts = conflicted.count
                if await chooseCloud(conflicted.count) {
                    download += conflicted
                } else {
                    // This device's copies stand; recording the cloud's makes them "changed
                    // here" for the upload after the game.
                    for f in conflicted { state.files[f.key] = f.sha.hex }
                }
            }
            for f in download {
                try await downloadFile(client, f)
                state.files[f.key] = f.sha.hex
                result.downloaded += 1
            }
            state.changeNumber = change
            saveState(state)
            SteamLog.log("cloud \(appID): \(cloud.count) in the cloud, \(result.downloaded) down, \(result.conflicts) conflicts")
        } catch {
            result.error = "\(error)"
            SteamLog.log("cloud \(appID): sync down failed: \(error)")
        }
        return result
    }

    // MARK: - After the game

    /// Sends up what changed here since the last sync, and deletes there what was deleted here.
    func syncUp(_ client: SteamCMClient) async -> Result {
        var result = Result()
        do {
            var state = loadState()
            let (change, cloud) = try await changelist(client)
            let cloudByKey = Dictionary(cloud.map { ($0.key, $0) }, uniquingKeysWith: { a, _ in a })
            let local = scanLocal()
            var upload: [LocalFile] = []
            for l in local.values.sorted(by: { $0.key < $1.key }) {
                let there = cloudByKey[l.key]
                if there?.sha == l.sha { state.files[l.key] = l.sha.hex; continue }
                let recorded = state.files[l.key]
                // Changed here since the last sync. A file the cloud changed meanwhile and this
                // device did not is left for the next sync down.
                if recorded == nil || recorded != l.sha.hex { upload.append(l) }
            }
            var delete: [CloudFile] = []
            for (key, sha) in state.files where local[key] == nil {
                if let there = cloudByKey[key], there.sha.hex == sha { delete.append(there) }
                else if cloudByKey[key] == nil { state.files[key] = nil }
            }
            if !upload.isEmpty || !delete.isEmpty {
                let batch = try await beginBatch(client, upload: upload.map(\.upload), delete: delete.map(\.request))
                var failed = false
                for l in upload {
                    do {
                        try await uploadFile(client, l, batch: batch)
                        state.files[l.key] = l.sha.hex
                        result.uploaded += 1
                    } catch {
                        failed = true
                        SteamLog.log("cloud \(appID): upload of \(l.upload) failed: \(error)")
                    }
                }
                for f in delete {
                    var body = ProtoWire.Writer()
                    body.varint(1, UInt64(appID))
                    body.string(2, f.request)
                    body.varint(4, batch)
                    if (try? await client.serviceMethod("Cloud.ClientDeleteFile#1", body: body.data, describing: "cloud delete")) != nil {
                        state.files[f.key] = nil
                        result.deleted += 1
                    } else { failed = true }
                }
                var done = ProtoWire.Writer()
                done.varint(1, UInt64(appID))
                done.varint(2, batch)
                done.varintAlways(3, failed ? 2 : 1)
                _ = try? await client.serviceMethod("Cloud.CompleteAppUploadBatchBlocking#1", body: done.data,
                                                    describing: "cloud batch complete")
            }
            state.changeNumber = change
            saveState(state)
            SteamLog.log("cloud \(appID): \(result.uploaded) up, \(result.deleted) deleted")
        } catch {
            result.error = "\(error)"
            SteamLog.log("cloud \(appID): sync up failed: \(error)")
        }
        return result
    }

    // MARK: - The cloud's side

    private func changelist(_ client: SteamCMClient) async throws -> (UInt64, [CloudFile]) {
        var body = ProtoWire.Writer()
        body.varint(1, UInt64(appID))
        body.varint(2, 0)                                    // synced_change_number: the whole list
        let response = try await client.serviceMethod("Cloud.GetAppFileChangelist#1", body: body.data,
                                                      describing: "cloud file list")
        var change: UInt64 = 0
        var prefixes: [String] = []
        var raw: [(name: String, sha: Data, time: UInt64, prefix: Int?)] = []
        var reader = ProtoWire.Reader(response.body)
        while let field = reader.next() {
            switch field.field {
            case 1: change = field.value.uint
            case 4: prefixes.append(field.value.string)
            case 2:
                var f = ProtoWire.Reader(field.value.data)
                var name = "", sha = Data(), time: UInt64 = 0, prefix: Int?
                var persisted = true
                while let e = f.next() {
                    switch e.field {
                    case 1: name = e.value.string
                    case 2: sha = e.value.data
                    case 3: time = e.value.uint
                    case 5: persisted = e.value.uint == 0            // k_ECloudStoragePersistStatePersisted
                    case 7: prefix = Int(e.value.uint)
                    default: break
                    }
                }
                if persisted && !name.isEmpty { raw.append((name, sha, time, prefix)) }
            default: break
            }
        }
        var files: [CloudFile] = []
        for r in raw {
            let prefix = r.prefix.flatMap { $0 < prefixes.count ? prefixes[$0] : nil } ?? ""
            // Paths.get(prefix, name), as Android names a file it downloads.
            let request = prefix.isEmpty ? r.name : prefix.strippingTrailing("/") + "/" + r.name
            guard let (key, local) = resolve(request) else {
                SteamLog.log("cloud \(appID): no local folder for \(request)")
                continue
            }
            files.append(CloudFile(request: request, key: key, sha: r.sha, timestamp: r.time, local: local))
        }
        return (change, files)
    }

    /// A cloud name's normalised key and its file in the container: `%Root%rest` under the
    /// root's folder, a bare name under `remote/`.
    private func resolve(_ cloudName: String) -> (String, URL)? {
        let name = cloudName.replacingOccurrences(of: "\\", with: "/")
        if name.hasPrefix("%"), let end = name.dropFirst().firstIndex(of: "%") {
            let root = String(name[name.index(after: name.startIndex)..<end])
            let rest = String(name[name.index(after: end)...]).strippingLeading("/")
            guard !rest.isEmpty, safe(rest),
                  let folder = container.folder(forCloudRoot: root, gameFolder: gameFolder, accountID: accountID, appID: appID)
            else { return nil }
            return ("%\(root)%/\(rest)".lowercased(), folder.appendingPathComponent(rest))
        }
        let rest = name.strippingLeading("/")
        guard !rest.isEmpty, safe(rest) else { return nil }
        return ("%steamuserdata%/\(rest)".lowercased(), remoteDir.appendingPathComponent(rest))
    }

    private func safe(_ relative: String) -> Bool {
        !relative.split(separator: "/").contains("..")
    }

    private func downloadFile(_ client: SteamCMClient, _ f: CloudFile) async throws {
        var body = ProtoWire.Writer()
        body.varint(1, UInt64(appID))
        body.string(2, f.request)
        let response = try await client.serviceMethod("Cloud.ClientFileDownload#1", body: body.data,
                                                      describing: "cloud file download")
        var size: UInt64 = 0, rawSize: UInt64 = 0
        var host = "", path = "", https = false
        var headers: [(String, String)] = []
        var reader = ProtoWire.Reader(response.body)
        while let field = reader.next() {
            switch field.field {
            case 2: size = field.value.uint
            case 3: rawSize = field.value.uint
            case 7: host = field.value.string
            case 8: path = field.value.string
            case 9: https = field.value.uint != 0
            case 10:
                var h = ProtoWire.Reader(field.value.data)
                var n = "", v = ""
                while let e = h.next() { if e.field == 1 { n = e.value.string } else if e.field == 2 { v = e.value.string } }
                headers.append((n, v))
            default: break
            }
        }
        guard !host.isEmpty, let url = URL(string: "\(https ? "https" : "http")://\(host)\(path)") else {
            throw SteamCMClient.CMError.requestFailed("cloud file download (no host)", 2)
        }
        var request = URLRequest(url: url)
        for (n, v) in headers { request.setValue(v, forHTTPHeaderField: n) }
        let (data, http) = try await URLSession.shared.data(for: request)
        guard (http as? HTTPURLResponse)?.statusCode == 200 else {
            throw SteamCMClient.CMError.requestFailed("cloud file download (HTTP)", 2)
        }
        // A file Steam stored compressed comes as a zip of one entry.
        let bytes = size != rawSize && rawSize > 0 ? (Self.unzipSingle(data) ?? data) : data
        let fm = FileManager.default
        try fm.createDirectory(at: f.local.deletingLastPathComponent(), withIntermediateDirectories: true)
        try bytes.write(to: f.local, options: .atomic)
        if f.timestamp > 0 {
            try? fm.setAttributes([.modificationDate: Date(timeIntervalSince1970: TimeInterval(f.timestamp))], ofItemAtPath: f.local.path)
        }
    }

    private func beginBatch(_ client: SteamCMClient, upload: [String], delete: [String]) async throws -> UInt64 {
        var body = ProtoWire.Writer()
        body.varint(1, UInt64(appID))
        body.string(2, "GameNative32")                        // machine_name
        for n in upload { body.string(3, n) }
        for n in delete { body.string(4, n) }
        body.varint(5, Self.clientID)
        let response = try await client.serviceMethod("Cloud.BeginAppUploadBatch#1", body: body.data,
                                                      describing: "cloud upload batch")
        var batch: UInt64 = 0
        var reader = ProtoWire.Reader(response.body)
        while let field = reader.next() { if field.field == 1 { batch = field.value.uint } }
        return batch
    }

    private func uploadFile(_ client: SteamCMClient, _ l: LocalFile, batch: UInt64) async throws {
        let data = try Data(contentsOf: l.url)
        var body = ProtoWire.Writer()
        body.varint(1, UInt64(appID))
        body.varintAlways(2, UInt64(data.count))              // file_size
        body.varintAlways(3, UInt64(data.count))              // raw_file_size
        body.bytes(4, l.sha)
        body.varint(5, UInt64(max(0, l.mtime.timeIntervalSince1970)))
        body.string(6, l.upload)
        body.varint(13, batch)
        let response = try await client.serviceMethod("Cloud.ClientBeginFileUpload#1", body: body.data,
                                                      describing: "cloud upload begin")
        var blocks: [ProtoWire.Reader] = []
        var reader = ProtoWire.Reader(response.body)
        while let field = reader.next() { if field.field == 2 { blocks.append(ProtoWire.Reader(field.value.data)) } }
        var ok = true
        for var block in blocks {
            var host = "", path = "", https = false, offset: UInt64 = 0, length: UInt64 = 0
            var explicitBody = Data()
            var headers: [(String, String)] = []
            while let e = block.next() {
                switch e.field {
                case 1: host = e.value.string
                case 2: path = e.value.string
                case 3: https = e.value.uint != 0
                case 5:
                    var h = ProtoWire.Reader(e.value.data)
                    var n = "", v = ""
                    while let x = h.next() { if x.field == 1 { n = x.value.string } else if x.field == 2 { v = x.value.string } }
                    headers.append((n, v))
                case 6: offset = e.value.uint
                case 7: length = e.value.uint
                case 8: explicitBody = e.value.data
                default: break
                }
            }
            guard let url = URL(string: "\(https ? "https" : "http")://\(host)\(path)") else { ok = false; break }
            var request = URLRequest(url: url)
            request.httpMethod = "PUT"
            for (n, v) in headers { request.setValue(v, forHTTPHeaderField: n) }
            let start = Int(offset), end = min(data.count, Int(offset + length))
            request.httpBody = !explicitBody.isEmpty ? explicitBody : (start < end ? data.subdata(in: start..<end) : Data())
            let (_, http) = try await URLSession.shared.data(for: request)
            let status = (http as? HTTPURLResponse)?.statusCode ?? 0
            if !(200...299).contains(status) { ok = false; break }
        }
        var commit = ProtoWire.Writer()
        commit.bool(1, ok)
        commit.varint(2, UInt64(appID))
        commit.bytes(3, l.sha)
        commit.string(4, l.upload)
        _ = try await client.serviceMethod("Cloud.ClientCommitFileUpload#1", body: commit.data,
                                           describing: "cloud upload commit")
        if !ok { throw SteamCMClient.CMError.requestFailed("cloud upload (HTTP)", 2) }
    }

    #if DEBUG
    /// For SteamSelfTest: the local files' upload names, and where a cloud name lands.
    func debugLocalNames() -> [String] { scanLocal().values.map(\.upload).sorted() }
    func debugResolve(_ cloudName: String) -> URL? { resolve(cloudName)?.1 }
    #endif

    // MARK: - This device's side

    private func scanLocal() -> [String: LocalFile] {
        var out: [String: LocalFile] = [:]
        let fm = FileManager.default
        func add(_ url: URL, upload: String) {
            guard let data = try? Data(contentsOf: url), let (key, _) = resolve(upload) else { return }
            let mtime = (try? fm.attributesOfItem(atPath: url.path)[.modificationDate] as? Date) ?? Date()
            out[key] = LocalFile(upload: upload, key: key, url: url, sha: Data(Insecure.SHA1.hash(data: data)),
                                 size: data.count, mtime: mtime)
        }
        for p in patterns where p.root.caseInsensitiveCompare("SteamUserData") != .orderedSame {
            guard let rootFolder = container.folder(forCloudRoot: p.root, gameFolder: gameFolder,
                                                    accountID: accountID, appID: appID) else { continue }
            let path = substitute(p.path).strippingLeading("/").strippingTrailing("/")
            let base = path.isEmpty || path == "." ? rootFolder : rootFolder.appendingPathComponent(path)
            let prefix = path.isEmpty || path == "." ? "%\(p.root)%" : "%\(p.root)%\(path)"
            for rel in files(in: base, pattern: p.pattern, recursive: p.recursive) {
                add(base.appendingPathComponent(rel), upload: path.isEmpty || path == "." ? prefix + rel : prefix + "/" + rel)
            }
        }
        for rel in files(in: remoteDir, pattern: "*", recursive: true) {
            add(remoteDir.appendingPathComponent(rel), upload: rel)
        }
        return out
    }

    /// Files under `dir` matching `pattern`, relative to it ('/' separated). Recursive scans go
    /// five levels down, as Android's do.
    private func files(in dir: URL, pattern: String, recursive: Bool) -> [String] {
        let fm = FileManager.default
        var out: [String] = []
        func walk(_ d: URL, _ rel: String, _ depth: Int) {
            for name in (try? fm.contentsOfDirectory(atPath: d.path)) ?? [] where !name.hasPrefix(".") {
                let url = d.appendingPathComponent(name)
                var isDir: ObjCBool = false
                guard fm.fileExists(atPath: url.path, isDirectory: &isDir) else { continue }
                let r = rel.isEmpty ? name : rel + "/" + name
                if isDir.boolValue {
                    if recursive && depth < 5 { walk(url, r, depth + 1) }
                } else if fnmatch(pattern, name, FNM_CASEFOLD) == 0 || pattern == "*" {
                    out.append(r)
                }
            }
        }
        walk(dir, "", 0)
        return out
    }

    /// `{64BitSteamID}` and `{Steam3AccountID}` in a save path, as Android substitutes them.
    private func substitute(_ path: String) -> String {
        path.replacingOccurrences(of: "{64BitSteamID}", with: String(steamID), options: .caseInsensitive)
            .replacingOccurrences(of: "{Steam3AccountID}", with: String(accountID), options: .caseInsensitive)
    }

    private func loadState() -> State {
        guard let data = try? Data(contentsOf: stateURL) else { return State() }
        return (try? JSONDecoder().decode(State.self, from: data)) ?? State()
    }

    private func saveState(_ state: State) {
        try? FileManager.default.createDirectory(at: stateURL.deletingLastPathComponent(), withIntermediateDirectories: true)
        try? JSONEncoder().encode(state).write(to: stateURL, options: .atomic)
    }

    /// This install's id for Steam's upload batches, made once.
    static var clientID: UInt64 {
        let key = "gamenative32.cloudClientID"
        if let s = UserDefaults.standard.string(forKey: key), let v = UInt64(s) { return v }
        let v = UInt64.random(in: 1...UInt64.max)
        UserDefaults.standard.set(String(v), forKey: key)
        return v
    }

    /// The one entry of a zip archive, stored or deflated.
    static func unzipSingle(_ zip: Data) -> Data? {
        let z = [UInt8](zip)
        guard z.count >= 30, z[0] == 0x50, z[1] == 0x4B, z[2] == 0x03, z[3] == 0x04 else { return nil }
        func u16(_ o: Int) -> Int { Int(z[o]) | Int(z[o + 1]) << 8 }
        func u32(_ o: Int) -> Int { u16(o) | u16(o + 2) << 16 }
        let method = u16(8)
        let start = 30 + u16(26) + u16(28)
        var compressed = u32(18)
        if compressed == 0 || start + compressed > z.count { compressed = z.count - start }
        guard start <= z.count else { return nil }
        let body = Data(z[start..<start + compressed])
        switch method {
        case 0: return body
        case 8: return Inflate.raw(body)
        default: return nil
        }
    }
}

private extension Data {
    var hex: String { map { String(format: "%02x", $0) }.joined() }
}

private extension String {
    func strippingLeading(_ c: Character) -> String {
        var s = Substring(self)
        while s.first == c { s = s.dropFirst() }
        return String(s)
    }
    func strippingTrailing(_ c: Character) -> String {
        var s = Substring(self)
        while s.last == c { s = s.dropLast() }
        return String(s)
    }
}
