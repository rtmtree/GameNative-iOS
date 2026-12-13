import Foundation
import Network

/// The Hybrid player's loopback server (VNHub's LocalWebServer, cut down to the 32-bit
/// player's routes). The page and its wasm engine come from the bundle's Hangover32Web; the
/// game's files and the container's drive_c are published in one manifest and served by
/// range; what the engine writes comes back here and lands where the native engine would have
/// written it:
///
///   GET  /manifest32                   {files:[{p,s,m}]}: the game root as plain paths, then
///                                      drive_c/..., the registry, windows/runtime32/...
///                                      (Wine's core) and windows/hgsteam/... (Steam's
///                                      ticket and achievement schema)
///   GET  /g32/<rel>[?from=&to=]        one of those files, whole or a byte range
///   POST /fs32/write?path=             a file the guest wrote: game/<p> into the game folder,
///                                      drive_c/<p> into the container (HG32_DRIVE_C's paths)
///   POST /fs32/delete?path=, /fs32/rename?from=&to=
///   POST|GET /gstore/<id>, POST /gstore/batch?g=   the engine's evicted granules
///   GET  anything else                 the page, from the bundle
///
/// The page is cross-origin isolated (COOP/COEP), so every answer says so. The hot routes
/// (granules, game file ranges) also come through `hgu://` (HangoverSchemeHandler), which
/// calls the same methods.
nonisolated final class EngineWebServer: @unchecked Sendable {
    static let shared = EngineWebServer()

    struct Session {
        /// The guest's game folder: the manifest's plain paths, and game/<p> writes.
        let gameRoot: URL
        /// The container's drive_c: drive_c/<p> in both directions.
        let driveC: URL
        /// The engine's registry, which it keeps beside drive_c.
        let registry: URL
        /// Where the page's own files go (its probe/ logs and captures).
        let logs: URL
        /// windows/hgsteam/<name> -> the file it publishes.
        let extra: [String: URL]
    }

    private let queue = DispatchQueue(label: "gn32.webserver")
    private var listener: NWListener?
    private var connections: [ObjectIdentifier: NWConnection] = [:]
    private var pending: [ObjectIdentifier: Data] = [:]
    private let lock = NSLock()
    private var current: Session?
    private var session: Session? { lock.lock(); defer { lock.unlock() }; return current }
    private let web = Bundle.main.url(forResource: "Hangover32Web", withExtension: nil)
    private let runtime32 = Bundle.main.url(forResource: "Runtime32", withExtension: nil)
    static let registryName = ".hangover-registry"

    var isAvailable: Bool {
        guard let web else { return false }
        return FileManager.default.fileExists(atPath: web.appendingPathComponent("hangover32.wasm").path)
    }

    /// Starts serving `session`; the page's address.
    func start(_ session: Session) throws -> URL {
        stop()
        guard isAvailable else {
            throw NSError(domain: "EngineWebServer", code: 1, userInfo: [
                NSLocalizedDescriptionKey: "The Hybrid engine is not in this build (Vendor/Hangover32Web)."])
        }
        lock.lock()
        current = Session(gameRoot: session.gameRoot.resolvingSymlinksInPath().standardizedFileURL,
                          driveC: session.driveC.resolvingSymlinksInPath().standardizedFileURL,
                          registry: session.registry, logs: session.logs, extra: session.extra)
        lock.unlock()

        let params = NWParameters.tcp
        params.requiredInterfaceType = .loopback
        let listener = try NWListener(using: params, on: .any)
        let ready = DispatchSemaphore(value: 0)
        listener.newConnectionHandler = { [weak self] c in
            guard let self else { return }
            self.connections[ObjectIdentifier(c)] = c
            c.start(queue: self.queue)
            self.receive(on: c)
        }
        listener.stateUpdateHandler = { state in
            switch state {
            case .ready, .failed: ready.signal()
            default: break
            }
        }
        listener.start(queue: queue)
        _ = ready.wait(timeout: .now() + 2)
        queue.sync { self.listener = listener }
        guard let port = listener.port else {
            throw NSError(domain: "EngineWebServer", code: 2, userInfo: [
                NSLocalizedDescriptionKey: "Could not open the engine's local server."])
        }
        return URL(string: "http://127.0.0.1:\(port.rawValue)/index32.html")!
    }

    func stop() {
        queue.sync {
            listener?.cancel()
            listener = nil
            for c in connections.values { c.cancel() }
            connections.removeAll()
            pending.removeAll()
        }
        granuleStoreClose()
        lock.lock(); current = nil; lock.unlock()
    }

    // MARK: - Paths

    /// The file a manifest path names, for reading.
    func fileURL(rel: String) -> URL? {
        guard let s = session, !rel.isEmpty, !rel.contains("..") else { return nil }
        if rel.hasPrefix("drive_c/") { return s.driveC.appendingPathComponent(String(rel.dropFirst(8))) }
        if rel == Self.registryName { return s.registry }
        if rel.hasPrefix("windows/runtime32/") {
            let name = String(rel.dropFirst("windows/runtime32/".count))
            guard !name.contains("/"), let rt = runtime32 else { return nil }
            return rt.appendingPathComponent(name)
        }
        if rel.hasPrefix("windows/hgsteam/") { return s.extra[String(rel.dropFirst("windows/hgsteam/".count))] }
        return s.gameRoot.appendingPathComponent(rel)
    }

    /// The file a write-back path names: the engine's tree-named paths, or the page's own.
    private func writableURL(_ rel: String) -> URL? {
        guard let s = session, !rel.isEmpty, !rel.contains("..") else { return nil }
        if rel.hasPrefix("game/") { return s.gameRoot.appendingPathComponent(String(rel.dropFirst(5))) }
        if rel.hasPrefix("drive_c/") { return s.driveC.appendingPathComponent(String(rel.dropFirst(8))) }
        if rel == Self.registryName { return s.registry }
        return s.logs.appendingPathComponent(rel)
    }

    func g32Whole(rel: String) -> Data? {
        fileURL(rel: rel).flatMap { try? Data(contentsOf: $0) }
    }

    func g32Range(rel: String, from: UInt64, to: UInt64) -> Data? {
        guard to >= from, let url = fileURL(rel: rel), let h = try? FileHandle(forReadingFrom: url) else { return nil }
        defer { try? h.close() }
        do {
            try h.seek(toOffset: from)
            return try h.read(upToCount: Int(to - from + 1)) ?? Data()
        } catch { return nil }
    }

    // MARK: - The manifest

    private func manifest() -> Data {
        guard let s = session else { return Data("{\"files\":[]}".utf8) }
        var files: [[String: Any]] = []
        func add(_ dir: URL, prefix: String, skip: (String) -> Bool) {
            let fm = FileManager.default
            let base = dir.standardizedFileURL.pathComponents
            guard let e = fm.enumerator(at: dir, includingPropertiesForKeys: [.isRegularFileKey, .fileSizeKey,
                                                                              .contentModificationDateKey]) else { return }
            for case let u as URL in e {
                guard let v = try? u.resourceValues(forKeys: [.isRegularFileKey, .fileSizeKey, .contentModificationDateKey]),
                      v.isRegularFile == true else { continue }
                let comps = u.standardizedFileURL.pathComponents
                guard comps.count > base.count, Array(comps.prefix(base.count)) == base else { continue }
                let rel = comps.dropFirst(base.count).joined(separator: "/")
                if skip(rel) { continue }
                var entry: [String: Any] = ["p": prefix + rel, "s": v.fileSize ?? 0]
                if let d = v.contentModificationDate { entry["m"] = Int64(d.timeIntervalSince1970 * 1000) }
                files.append(entry)
            }
        }
        add(s.gameRoot, prefix: "") { rel in
            rel.hasPrefix("__MACOSX") || rel.hasSuffix(".DS_Store")
        }
        // Preloaded whole by the page, so not Windows' own directory, nor the profile's Temp.
        add(s.driveC, prefix: "drive_c/") { rel in
            rel.lowercased().hasPrefix("windows/") || rel.hasSuffix(".DS_Store")
                || rel.range(of: #"^users/[^/]+/AppData/Local/Temp/"#, options: .regularExpression) != nil
        }
        if let v = try? s.registry.resourceValues(forKeys: [.fileSizeKey]), let size = v.fileSize {
            files.append(["p": Self.registryName, "s": size])
        }
        if let rt = runtime32, let names = try? FileManager.default.contentsOfDirectory(atPath: rt.path) {
            for name in names.sorted() where !name.hasPrefix(".") {
                guard let v = try? rt.appendingPathComponent(name).resourceValues(forKeys: [.isRegularFileKey, .fileSizeKey]),
                      v.isRegularFile == true, let size = v.fileSize else { continue }
                files.append(["p": "windows/runtime32/\(name)", "s": size])
            }
        }
        for (name, url) in s.extra.sorted(by: { $0.key < $1.key }) {
            guard let v = try? url.resourceValues(forKeys: [.fileSizeKey]), let size = v.fileSize else { continue }
            files.append(["p": "windows/hgsteam/\(name)", "s": size])
        }
        return (try? JSONSerialization.data(withJSONObject: ["files": files])) ?? Data("{\"files\":[]}".utf8)
    }

    // MARK: - Granules

    // The engine's evicted 64 KB granules, in a file in Caches: kept here they would only move
    // the memory kill from WebContent to the app.
    private var granuleSlot: [Int: Int] = [:]
    private var granuleNextSlot = 0
    private var granuleFile: FileHandle?
    private var granuleFileURL: URL?
    private var granuleHigh = 0
    private let granuleQueue = DispatchQueue(label: "gn32.granules")
    private static let granuleSize = 64 * 1024

    var granuleStoreStatus: (live: Int, high: Int) {
        granuleQueue.sync { (granuleNextSlot * Self.granuleSize, granuleHigh) }
    }

    func granulePut(ids: [Int], body: Data) -> Bool {
        granuleQueue.sync { () -> Bool in
            guard !ids.isEmpty, body.count == ids.count * Self.granuleSize, let h = granuleHandle() else { return false }
            for (i, id) in ids.enumerated() {
                let slot: Int
                if let s = granuleSlot[id] { slot = s } else { slot = granuleNextSlot; granuleSlot[id] = slot; granuleNextSlot += 1 }
                let from = body.startIndex + i * Self.granuleSize
                do {
                    try h.seek(toOffset: UInt64(slot) * UInt64(Self.granuleSize))
                    try h.write(contentsOf: body.subdata(in: from..<(from + Self.granuleSize)))
                } catch { return false }
            }
            granuleHigh = max(granuleHigh, granuleNextSlot * Self.granuleSize)
            return true
        }
    }

    func granuleGet(id: Int) -> Data? {
        granuleQueue.sync { () -> Data? in
            guard let slot = granuleSlot[id], let h = granuleFile else { return nil }
            do {
                try h.seek(toOffset: UInt64(slot) * UInt64(Self.granuleSize))
                let d = try h.read(upToCount: Self.granuleSize)
                return d?.count == Self.granuleSize ? d : nil
            } catch { return nil }
        }
    }

    private func granuleHandle() -> FileHandle? {
        if let h = granuleFile { return h }
        let fm = FileManager.default
        let dir = fm.urls(for: .cachesDirectory, in: .userDomainMask)[0]
        // Files a crash left behind.
        for n in (try? fm.contentsOfDirectory(atPath: dir.path)) ?? [] where n.hasPrefix("gn32-granules-") {
            try? fm.removeItem(at: dir.appendingPathComponent(n))
        }
        let url = dir.appendingPathComponent("gn32-granules-\(getpid()).bin")
        fm.createFile(atPath: url.path, contents: nil)
        guard let h = try? FileHandle(forUpdating: url) else { return nil }
        granuleFile = h
        granuleFileURL = url
        return h
    }

    private func granuleStoreClose() {
        granuleQueue.sync {
            try? granuleFile?.close()
            granuleFile = nil
            if let u = granuleFileURL { try? FileManager.default.removeItem(at: u) }
            granuleFileURL = nil
            granuleSlot.removeAll()
            granuleNextSlot = 0
        }
    }

    // MARK: - HTTP

    private func receive(on c: NWConnection) {
        c.receive(minimumIncompleteLength: 1, maximumLength: 1 << 20) { [weak self] data, _, done, error in
            guard let self else { return }
            let key = ObjectIdentifier(c)
            if let data, !data.isEmpty {
                var buf = self.pending[key] ?? Data()
                buf.append(data)
                if Self.complete(buf) {
                    self.pending.removeValue(forKey: key)
                    self.handle(buf, on: c)
                } else {
                    self.pending[key] = buf
                }
            }
            if done || error != nil {
                c.cancel()
                self.connections.removeValue(forKey: key)
                self.pending.removeValue(forKey: key)
            } else {
                self.receive(on: c)
            }
        }
    }

    /// Headers, plus the body their Content-Length promises.
    private static func complete(_ buf: Data) -> Bool {
        guard let end = buf.range(of: Data("\r\n\r\n".utf8)) else { return false }
        let head = String(decoding: buf[..<end.lowerBound], as: UTF8.self)
        var length = 0
        for line in head.split(separator: "\r\n") where line.lowercased().hasPrefix("content-length:") {
            length = Int(line.dropFirst("content-length:".count).trimmingCharacters(in: .whitespaces)) ?? 0
        }
        return buf.count - buf.distance(from: buf.startIndex, to: end.upperBound) >= length
    }

    private func handle(_ data: Data, on c: NWConnection) {
        let end = data.range(of: Data("\r\n\r\n".utf8))
        let head = String(decoding: end.map { data[..<$0.lowerBound] } ?? data[...], as: UTF8.self)
        let first = head.split(separator: "\r\n").first.map(String.init) ?? ""
        let parts = first.split(separator: " ")
        guard parts.count >= 2 else { return reply(c, 400) }
        let method = String(parts[0])
        let raw = String(parts[1])
        let body = end.map { data.subdata(in: $0.upperBound..<data.endIndex) } ?? Data()
        let comps = URLComponents(string: "http://127.0.0.1" + raw)
        let path = comps?.path ?? raw
        func q(_ k: String) -> String? { comps?.queryItems?.first { $0.name == k }?.value }
        let head_ = method == "HEAD"

        if method == "OPTIONS" { return reply(c, 204) }
        if path.hasPrefix("/gstore/") {
            let tail = String(path.dropFirst("/gstore/".count))
            if method == "POST" {
                let ids: [Int] = tail == "batch" ? (q("g") ?? "").split(separator: ",").compactMap { Int($0) }
                                                 : Int(tail).map { [$0] } ?? []
                return reply(c, granulePut(ids: ids, body: body) ? 204 : 507)
            }
            guard let id = Int(tail), let d = granuleGet(id: id) else { return reply(c, 404) }
            return reply(c, 200, head_ ? Data() : d)
        }
        if method == "POST" {
            switch path {
            case "/fs32/write":
                guard let rel = q("path"), let target = writableURL(rel) else { return reply(c, 400) }
                do {
                    try FileManager.default.createDirectory(at: target.deletingLastPathComponent(), withIntermediateDirectories: true)
                    try body.write(to: target, options: .atomic)
                    return reply(c, 204)
                } catch {
                    print("[gn32-web] write \(rel) failed: \(error)")
                    return reply(c, 500)
                }
            case "/fs32/delete":
                guard let rel = q("path"), let target = writableURL(rel) else { return reply(c, 400) }
                let fm = FileManager.default
                var isDir: ObjCBool = false
                if fm.fileExists(atPath: target.path, isDirectory: &isDir) {
                    // A directory only when empty, as the guest's RemoveDirectory.
                    if isDir.boolValue, ((try? fm.contentsOfDirectory(atPath: target.path).count) ?? 0) > 0 { return reply(c, 409) }
                    guard (try? fm.removeItem(at: target)) != nil else { return reply(c, 500) }
                }
                return reply(c, 204)
            case "/fs32/rename":
                guard let from = q("from"), let to = q("to"), let src = writableURL(from), let dst = writableURL(to) else {
                    return reply(c, 400)
                }
                let fm = FileManager.default
                // The worker writes the destination itself when the source never got here.
                guard fm.fileExists(atPath: src.path) else { return reply(c, 404) }
                do {
                    try fm.createDirectory(at: dst.deletingLastPathComponent(), withIntermediateDirectories: true)
                    if fm.fileExists(atPath: dst.path) { _ = try fm.replaceItemAt(dst, withItemAt: src) }
                    else { try fm.moveItem(at: src, to: dst) }
                    return reply(c, 204)
                } catch { return reply(c, 500) }
            case "/shot":
                if let name = q("name")?.replacingOccurrences(of: "/", with: "_"), !name.isEmpty,
                   let target = writableURL("probe/" + name) {
                    try? FileManager.default.createDirectory(at: target.deletingLastPathComponent(), withIntermediateDirectories: true)
                    try? body.write(to: target)
                }
                return reply(c, 204)
            default:
                return reply(c, path == "/log" ? 204 : 404)
            }
        }
        guard method == "GET" || head_ else { return reply(c, 405) }
        if path == "/manifest32" { return reply(c, 200, head_ ? Data() : manifest(), type: "application/json") }
        if path.hasPrefix("/g32/") {
            let rel = String(path.dropFirst("/g32/".count))
            if let f = q("from").flatMap(UInt64.init), let t = q("to").flatMap(UInt64.init) {
                guard let d = g32Range(rel: rel, from: f, to: t) else { return reply(c, 404) }
                return reply(c, 200, head_ ? Data() : d)
            }
            guard let d = g32Whole(rel: rel) else { return reply(c, 404) }
            return reply(c, 200, head_ ? Data() : d)
        }
        var name = path.trimmingCharacters(in: CharacterSet(charactersIn: "/"))
        if name.isEmpty { name = "index32.html" }
        guard !name.contains(".."), let web, let d = try? Data(contentsOf: web.appendingPathComponent(name)) else {
            return reply(c, 404)
        }
        return reply(c, 200, head_ ? Data() : d, type: Self.mimeType(name))
    }

    private func reply(_ c: NWConnection, _ status: Int, _ body: Data = Data(), type: String = "application/octet-stream") {
        var head = "HTTP/1.1 \(status) \(status < 300 ? "OK" : "Error")\r\n"
        head += "Content-Type: \(type)\r\nContent-Length: \(body.count)\r\nCache-Control: no-store\r\n"
        head += "Cross-Origin-Opener-Policy: same-origin\r\nCross-Origin-Embedder-Policy: require-corp\r\n"
        head += "Cross-Origin-Resource-Policy: same-origin\r\nConnection: close\r\n\r\n"
        var out = Data(head.utf8)
        out.append(body)
        c.send(content: out, completion: .contentProcessed { [weak self] _ in
            c.cancel()
            self?.connections.removeValue(forKey: ObjectIdentifier(c))
        })
    }

    private static func mimeType(_ name: String) -> String {
        switch (name as NSString).pathExtension.lowercased() {
        case "html": return "text/html; charset=utf-8"
        case "js": return "application/javascript"
        case "css": return "text/css"
        case "wasm": return "application/wasm"
        case "json": return "application/json"
        default: return "application/octet-stream"
        }
    }
}
