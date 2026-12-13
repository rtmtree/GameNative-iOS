import Foundation

/// Downloading a game from Steam, into an install folder.
///
/// The pieces below it are all proven: the CM protocol (Phase A), a client token
/// (Phase B), an app's depots and their keys (Phase C), and the CDN plus the
/// crypto and manifest parsing (Phase D groundwork). This is the part that puts
/// them in order and writes files.
///
/// One thing here is deliberately unusual: it **probes a single chunk before
/// committing**. Steam's `VZ` container is raw LZMA1, and whether Apple's
/// decoder reads it was the last thing that could not be settled without a real
/// depot. Finding that out after forty gigabytes would be the worst possible
/// moment, so one chunk is fetched, decrypted and decompressed first, and the
/// whole download is abandoned if it does not come back intact.
actor SteamDownloader {

    enum DownloadError: LocalizedError {
        case notAuthorised
        case noWindowsDepot
        case manifestUnreadable
        case chunkProbeFailed(String)
        case fileIncomplete(String)
        /// The game's programs are 64-bit and this build runs 32-bit games only: the one read.
        case only64Bit(String)

        var errorDescription: String? {
            switch self {
            case .notAuthorised:
                return "Connect for downloads first — Steam only issues depot keys to a signed-in client."
            case .noWindowsDepot:
                return "This game has no Windows depot to install."
            case .manifestUnreadable:
                return "The file list for this game could not be read."
            case .chunkProbeFailed(let why):
                return "A test piece of this game could not be unpacked, so the download was not started: \(why)"
            case .fileIncomplete(let path):
                return "\(path) did not download completely."
            case .only64Bit(let program):
                return WindowsArch.refusal(program)
            }
        }
    }

    struct Progress: Equatable {
        var stage: String
        var bytesDone: Int64 = 0
        var bytesTotal: Int64 = 0
        /// Measured across the last few seconds rather than since the start —
        /// see `DownloadSpeedometer`. Nil until there is enough to say.
        var bytesPerSecond: Double?
        /// How much longer, at that rate. Nil while the rate is still settling
        /// and whenever the download has stalled, because the honest answer
        /// there is unbounded rather than large.
        var secondsRemaining: TimeInterval?
        var fraction: Double {
            bytesTotal > 0 ? min(1, Double(bytesDone) / Double(bytesTotal)) : 0
        }
    }

    private let client: SteamCMClient
    private let session: URLSession

    /// Chunks come down this session rather than the shared one.
    ///
    /// `URLSession.shared` allows six connections to a host, so eight chunks in
    /// flight was never eight — it was six and a queue. On a link with far more
    /// capacity than that, the download sits at a fraction of what is there:
    /// measured on this device, 29 MB/s available and 0.58 MB/s used, which is
    /// two per cent of the link.
    static let contentSession: URLSession = {
        let configuration = URLSessionConfiguration.default
        configuration.httpMaximumConnectionsPerHost = chunksInFlight
        // A chunk is read once, decrypted and written. Caching it would double
        // what a download costs on disk in exchange for a second read that
        // never happens.
        configuration.urlCache = nil
        configuration.requestCachePolicy = .reloadIgnoringLocalCacheData
        // The default is 60 seconds, and with `chunksInFlight` requests
        // competing for one link a single chunk can exceed it on a contended
        // connection. That timeout used to end the whole download.
        configuration.timeoutIntervalForRequest = 180
        return URLSession(configuration: configuration)
    }()

    init(client: SteamCMClient, session: URLSession = SteamDownloader.contentSession) {
        self.client = client
        self.session = session
    }

    /// Downloads an app's Windows depots into `destination`.
    ///
    /// `onProgress` is called on the main actor so a view can bind to it.
    /// `matching` takes only the files whose depot-relative path it accepts.
    ///
    /// A whole app is the normal case and stays the default (nil). It is not
    /// the only case: Steamworks Common Redistributables (228980) is 151 MB of
    /// cabinets for every DirectX version ever shipped, and what a D3D9 title
    /// needs out of it is two of them, four megabytes. Downloading the app to
    /// get two files is the kind of cost that decides whether a feature is
    /// done on first launch or never.
    func download(appID: UInt32,
                  into destination: URL,
                  language: String = "english",
                  thirtyTwoBitOnly: Bool = false,
                  matching: (@Sendable (String) -> Bool)? = nil,
                  onProgress: @escaping @Sendable (Progress) -> Void) async throws -> [String] {
        func report(_ progress: Progress) {
            Task { @MainActor in onProgress(progress) }
        }

        var (hosts, plan, totalBytes, launchOrder) = try await survey(appID: appID,
                                                                      language: language,
                                                                      report: report)
        // Filtered HERE, before the probe and before totalBytes is reported, so
        // the byte total a view binds to is the total of what will actually be
        // fetched. Filtering later would leave a progress bar that stops at 3%.
        if let matching {
            plan = plan.map { ($0.depot, $0.key, $0.files.filter { f in f.isDirectory || matching(f.path) }) }
                       .filter { !$0.files.isEmpty }
            guard !plan.isEmpty else { throw DownloadError.noWindowsDepot }
        }

        // One path once. Depots overlap — a language depot commonly carries the
        // same movie or script as the base one — and the first depot to name a
        // file keeps it. When files were fetched one after another the second
        // copy was skipped because the first was already on disk; with every
        // file in one window both copies land at once, write the same `.part`,
        // and whichever finishes second finds it already moved away.
        // Case-folded because Windows paths are, and so is the Simulator's disk.
        var seen: Set<String> = []
        for i in plan.indices {
            plan[i].files = plan[i].files.filter { (f: SteamCDN.ManifestFile) -> Bool in
                f.isDirectory || seen.insert(f.path.lowercased()).inserted
            }
        }
        totalBytes = plan.reduce(0) { $0 + $1.files.reduce(Int64(0)) { $0 + Int64($1.size) } }

        // A build that runs 32-bit games only reads the programs' first
        // pieces and stops here when they are 64-bit, before a byte of the
        // game is fetched. A partial download (`matching`) is a runtime's
        // files, not a game.
        if thirtyTwoBitOnly && matching == nil {
            report(Progress(stage: "Checking that this is a 32-bit game", bytesTotal: totalBytes))
            try await requireThirtyTwoBit(plan: plan, launchOrder: launchOrder, hosts: hosts)
        }

        // The probe: one real chunk, all the way through, before anything is
        // committed to disk.
        report(Progress(stage: "Checking one piece before starting", bytesTotal: totalBytes))
        try await probe(plan: plan, hosts: hosts)

        // The shape of the tree is settled here, before a byte is asked for, so
        // that `fetch` sees one flat queue rather than a nest of loops. Only
        // directories are made now.
        var wanted: [Download] = []
        var done: Int64 = 0
        for entry in plan {
            for file in entry.files {
                try Task.checkCancellation()
                let target = destination.appendingPathComponent(file.path)
                if file.isDirectory {
                    try FileManager.default.createDirectory(at: target, withIntermediateDirectories: true)
                    continue
                }
                // Already finished on an earlier run. A file only reaches this
                // name once every one of its chunks is in it, so its presence
                // is proof rather than a guess — see `fetch`.
                if FileManager.default.fileExists(atPath: target.path) {
                    done += Int64(file.size)
                    continue
                }
                wanted.append(Download(file: file, target: target,
                                       depot: entry.depot, key: entry.key))
            }
        }
        report(Progress(stage: "Starting", bytesDone: done, bytesTotal: totalBytes))

        try await fetch(wanted, hosts: hosts, done: done, total: totalBytes, report: report)
        report(Progress(stage: "Finished", bytesDone: totalBytes, bytesTotal: totalBytes))
        // Which program Steam runs, for the importer to prefer over its own
        // guess. Empty when appinfo does not say, which is the case this had to
        // guess for before.
        return launchOrder
    }

    // MARK: - What a game is made of

    /// One entry per depot: its key, and every file the manifest lists.
    typealias Plan = [(depot: SteamDepot, key: Data, files: [SteamCDN.ManifestFile])]

    /// Reads the depots and their file lists, downloading none of them.
    ///
    /// Split out of `download` because the file list is worth having on its own:
    /// it is a few megabytes, it names every executable, and it is the only way
    /// to answer "will this game even start here" without fetching the game
    /// first. See `inspectExecutables`.
    private func survey(appID: UInt32, language: String,
                        report: (Progress) -> Void) async throws
                        -> (hosts: [String], plan: Plan, totalBytes: Int64,
                            launchOrder: [String]) {
        report(Progress(stage: "Asking Steam what this game is made of"))
        let tokens = try await client.accessTokens(appIDs: [appID])
        let info = try await client.productInfo(appID: appID, accessToken: tokens[appID] ?? 0)

        // What Steam itself would install: this game's Windows content in one
        // language. Taking every depot instead pulls in a copy per language,
        // the DLC, the soundtrack and the shared runtimes — which is how a 3 GB
        // game asks for 33.
        let depots = info.depots().filter {
            $0.manifestID != 0 && $0.fromApp == nil && $0.isInstalled(language: language)
        }
        guard !depots.isEmpty else { throw DownloadError.noWindowsDepot }

        // Several, not one. The directory lists twenty and this used to take
        // `first` and drop the rest, which put every connection of the download
        // on a single node with nowhere to go when it slowed down or failed.
        let directory = try await SteamCDN.fetchServers()
        let hosts = Array(directory.prefix(Self.hostsInUse))
        guard let host = hosts.first else { throw SteamCDN.CDNError.noServers }

        var plan: Plan = []
        var totalBytes: Int64 = 0

        for depot in depots {
            report(Progress(stage: "Reading the file list for depot \(depot.id)"))
            let key = try await client.depotKey(depotID: depot.id, appID: appID)
            let code = try await client.manifestRequestCode(appID: appID,
                                                            depotID: depot.id,
                                                            manifestID: depot.manifestID)
            let files = try await manifest(host: host, depot: depot, requestCode: code, key: key)
            guard !files.isEmpty else { throw DownloadError.manifestUnreadable }

            plan.append((depot, key, files))
            totalBytes += files.reduce(0) { $0 + Int64($1.size) }
        }
        // Logged because it decides which program the game launches, and a
        // silent empty list looks exactly like the old guessing behaviour.
        let launchOrder = info.windowsLaunchExecutables()
        SteamLog.log("Steam launches: "
                     + (launchOrder.isEmpty ? "(appinfo names nothing)"
                                            : launchOrder.joined(separator: ", ")))
        return (hosts, plan, totalBytes, launchOrder)
    }

    // MARK: - 32-bit only

    /// Throws `only64Bit` when the programs Steam would launch -- or, when none of those can be
    /// read, the game's other programs -- are all 64-bit (`WindowsArch.verdict`). Each program
    /// is judged by its first chunk, which holds its header: a megabyte, not the game.
    private func requireThirtyTwoBit(plan: Plan, launchOrder: [String], hosts: [String]) async throws {
        func key(_ path: String) -> String { path.replacingOccurrences(of: "\\", with: "/").lowercased() }
        var programs: [String: (depot: SteamDepot, key: Data, file: SteamCDN.ManifestFile)] = [:]
        for entry in plan {
            for file in entry.files where !file.isDirectory && key(file.path).hasSuffix(".exe") {
                if programs[key(file.path)] == nil { programs[key(file.path)] = (entry.depot, entry.key, file) }
            }
        }
        let launch = launchOrder.map(key).filter { programs[$0] != nil }
        // The rest: shallowest first, then largest, eight at most.
        let others = programs.keys.filter { !launch.contains($0) }
            .sorted { a, b in
                let da = a.filter { $0 == "/" }.count, db = b.filter { $0 == "/" }.count
                return da != db ? da < db : (programs[a]!.file.size, a) > (programs[b]!.file.size, b)
            }
            .prefix(8)
        let verdict = await WindowsArch.verdict(launch: launch, others: Array(others)) { path in
            guard let p = programs[path], let first = p.file.chunks.min(by: { $0.offset < $1.offset }),
                  first.offset == 0,
                  let bytes = try? await self.chunk(first, depot: p.depot, key: p.key, hosts: hosts, startingAt: 0)
            else { return nil }
            return WindowsArch.of(header: bytes)
        }
        SteamLog.log("32-bit check: \(verdict)")
        if case .only64Bit(let program) = verdict { throw DownloadError.only64Bit(program) }
    }

    // MARK: - Manifests

    private func manifest(host: String, depot: SteamDepot,
                          requestCode: UInt64, key: Data) async throws -> [SteamCDN.ManifestFile] {
        guard let url = SteamCDN.manifestURL(host: host, depotID: depot.id,
                                             manifestID: depot.manifestID,
                                             requestCode: requestCode) else {
            throw DownloadError.manifestUnreadable
        }
        let (data, response) = try await session.data(from: url)
        if let http = response as? HTTPURLResponse, !(200...299).contains(http.statusCode) {
            throw SteamCDN.CDNError.badResponse(http.statusCode)
        }
        // A manifest arrives zipped, and inside is a run of magic-prefixed
        // sections rather than one message.
        let unzipped = try SteamCDN.decompress(data)
        guard let manifest = SteamCDN.parseManifest(unzipped) else {
            throw DownloadError.manifestUnreadable
        }
        // The metadata flag says whether names are encrypted, but a name that is
        // plainly ciphertext is decrypted whatever the flag claims — reading it
        // wrong once already wrote a folder full of base64. And when a name
        // needs decrypting, failing to decrypt it is fatal: keeping the
        // ciphertext writes a tree of garbage that looks like a finished
        // download until something tries to run it.
        return try manifest.files.map { file in
            guard manifest.filenamesEncrypted || SteamCDN.looksEncrypted(file.path) else { return file }
            guard let name = SteamCDN.decryptFilename(file.path, key: key) else {
                throw DownloadError.manifestUnreadable
            }
            return SteamCDN.ManifestFile(path: name, size: file.size,
                                         flags: file.flags, chunks: file.chunks)
        }
    }

    // MARK: - Chunks

    /// Fetches the smallest chunk in the plan and runs it through the whole
    /// pipeline. Cheap, and it answers the one question the offline tests could
    /// not: whether a real `VZ` chunk decompresses here.
    private func probe(plan: [(depot: SteamDepot, key: Data, files: [SteamCDN.ManifestFile])],
                       hosts: [String]) async throws {
        let candidates = plan.flatMap { entry in
            entry.files.flatMap { file in
                file.chunks.map { (entry.depot, entry.key, $0) }
            }
        }
        guard let smallest = candidates.min(by: { $0.2.compressedSize < $1.2.compressedSize }) else {
            throw DownloadError.manifestUnreadable
        }
        do {
            let bytes = try await chunk(smallest.2, depot: smallest.0, key: smallest.1,
                                        hosts: hosts, startingAt: 0)
            guard bytes.count == Int(smallest.2.originalSize) else {
                throw DownloadError.chunkProbeFailed(
                    "it unpacked to \(bytes.count) bytes where the manifest says \(smallest.2.originalSize)")
            }
        } catch let error as DownloadError {
            throw error
        } catch {
            throw DownloadError.chunkProbeFailed(error.localizedDescription)
        }
    }

    /// `nonisolated`, which is the whole point of it.
    ///
    /// Decrypting and decompressing a chunk is the only expensive CPU work in a
    /// download, and as an isolated member this ran on the actor's executor:
    /// the `await` on the network released the actor, so the fetches did
    /// overlap, but every `decrypt` and `decompress` resumed back onto it and
    /// queued behind the last one. Thirty-two chunks in flight were decoded one
    /// at a time, on one core.
    ///
    /// Nothing here needs the actor. `SteamCDN.decrypt` and
    /// `SteamCDN.decompress` are pure statics, `LZMADecoder` builds a fresh
    /// decoder per call and shares nothing, and `session` is a `let`. Off the
    /// actor, the task group's children decode in parallel across cores instead
    /// of taking turns.
    private nonisolated func chunk(_ chunk: SteamCDN.ManifestFile.Chunk, depot: SteamDepot,
                                   key: Data, hosts: [String],
                                   startingAt offset: Int) async throws -> Data {
        guard !hosts.isEmpty else { throw SteamCDN.CDNError.noServers }
        // Retried, because one chunk must not cost the whole download.
        //
        // A chunk is about a megabyte and is content-addressed by its SHA, so
        // asking for it again is always safe. Without this, a single request
        // that timed out failed the entire transfer -- and since nothing
        // half-downloaded is kept, STEINS;GATE reached 1.1 GB of 12.91 GB and
        // threw all of it away because one request out of thousands took
        // longer than a minute. Over a download this size, "rare" is not rare.
        //
        // Only transient failures are retried. A decrypt or decompress failure
        // is deterministic and will fail identically forever, and a 4xx means
        // the CDN does not have it; those are raised at once.
        //
        // Each attempt moves to the next content server. Asking the same host
        // four times is four ways of asking the node that is already failing,
        // and `offset` staggers where each chunk starts so the load spreads
        // rather than everything queueing at the front of the list.
        var lastError: Error?
        for attempt in 0 ..< 4 {
            let host = hosts[(offset + attempt) % hosts.count]
            guard let url = SteamCDN.chunkURL(host: host, depotID: depot.id, sha: chunk.sha) else {
                throw SteamCDN.CDNError.noServers
            }
            if attempt > 0 {
                try Task.checkCancellation()
                try? await Task.sleep(nanoseconds: UInt64(attempt) * 400_000_000)
            }
            do {
                let (data, response) = try await session.data(from: url)
                if let http = response as? HTTPURLResponse,
                   !(200...299).contains(http.statusCode) {
                    if http.statusCode >= 500 {
                        lastError = SteamCDN.CDNError.badResponse(http.statusCode)
                        continue
                    }
                    throw SteamCDN.CDNError.badResponse(http.statusCode)
                }
                let decrypted = try SteamCDN.decrypt(chunk: data, key: key)
                return try SteamCDN.decompress(decrypted,
                                               expecting: Int(chunk.originalSize))
            } catch is CancellationError {
                throw CancellationError()
            } catch let error as URLError {
                lastError = error
            }
        }
        throw lastError ?? SteamCDN.CDNError.noServers
    }

    /// One file to write, and where its bytes come from.
    ///
    /// Internal rather than private so `SteamDownloaderTests` can drive `fetch`
    /// directly against a stubbed session; nothing outside the tests builds one.
    struct Download {
        let file: SteamCDN.ManifestFile
        let target: URL
        let depot: SteamDepot
        let key: Data
    }

    /// A file part-way written: its handle, and how many chunks it is still owed.
    private struct Landing {
        let target: URL
        let part: URL
        let handle: FileHandle
        var owed: Int
        var written: UInt64
    }

    /// Fetches every chunk of every file, `chunksInFlight` outstanding at all
    /// times, and writes each one where the manifest says it goes.
    ///
    /// The window is over the **whole download** rather than over one file, and
    /// that is the difference between a link that stays full and one that keeps
    /// emptying. Two things were wrong with a window per file. A file of one
    /// chunk — which is most of what a game is made of — fetched that chunk
    /// alone and waited a full round trip for it, so the long tail of small
    /// files ran at one request at a time no matter how wide the window was.
    /// And a batch of thirty-two could not begin until the slowest of the
    /// previous thirty-two had landed, so every batch paid for its worst chunk
    /// and the link idled through the tail of it. Here a chunk that lands
    /// dispatches the next one immediately; nothing waits for its neighbours.
    ///
    /// Files are still written sparsely through a handle and moved into place
    /// only once every chunk has landed. That is what makes resuming safe: a
    /// file at its real name is a file that is complete, and a run that stops
    /// halfway leaves behind a `.part` that will not be mistaken for finished.
    /// Several are open at once now, which is bounded — only a file with a
    /// chunk outstanding is open, and there are at most `chunksInFlight` of
    /// those.
    func fetch(_ downloads: [Download], hosts: [String],
               done: Int64, total: Int64,
               report: (Progress) -> Void) async throws {
        /// One chunk, and the file it belongs to.
        struct Piece {
            let index: Int
            let chunk: SteamCDN.ManifestFile.Chunk
            let depot: SteamDepot
            let key: Data
        }

        var queue: [Piece] = []
        for (index, download) in downloads.enumerated() {
            // A file with no chunks is an empty file. Nothing in the window
            // will ever reach it, so it is made here or not at all.
            guard !download.file.chunks.isEmpty else {
                try FileManager.default.createDirectory(
                    at: download.target.deletingLastPathComponent(),
                    withIntermediateDirectories: true)
                FileManager.default.createFile(atPath: download.target.path, contents: nil)
                continue
            }
            for chunk in download.file.chunks {
                queue.append(Piece(index: index, chunk: chunk,
                                   depot: download.depot, key: download.key))
            }
        }
        guard !queue.isEmpty else { return }

        var landing: [Int: Landing] = [:]
        // A cancelled or failed download must not leave descriptors behind, and
        // there can be one per file in the window.
        defer { for open in landing.values { try? open.handle.close() } }

        // Chunks land tens of times a second and every report is a hop to the
        // main actor with a SwiftUI invalidation behind it. A progress bar
        // cannot show more than the screen draws, so the rest was pure churn:
        // a 13 GB download raised about thirteen thousand of them.
        var lastReported = Date.distantPast
        var speedometer = DownloadSpeedometer()
        var done = done

        var next = 0
        try await withThrowingTaskGroup(of: (Piece, Data).self) { group in
            func dispatch() -> Bool {
                guard next < queue.count else { return false }
                let piece = queue[next]
                // Where in the host list this chunk starts. Staggering it
                // spreads the download across the content servers instead of
                // everyone queueing at the front of the list.
                let offset = next
                next += 1
                group.addTask {
                    (piece, try await self.chunk(piece.chunk, depot: piece.depot,
                                                 key: piece.key, hosts: hosts,
                                                 startingAt: offset))
                }
                return true
            }

            for _ in 0 ..< Self.chunksInFlight {
                if !dispatch() { break }
            }

            while let (piece, bytes) = try await group.next() {
                // Stopping is the caller cancelling the task. Every chunk is a
                // chance to notice, so a cancel feels immediate even on a file
                // of thousands.
                try Task.checkCancellation()
                let download = downloads[piece.index]

                if landing[piece.index] == nil {
                    try FileManager.default.createDirectory(
                        at: download.target.deletingLastPathComponent(),
                        withIntermediateDirectories: true)
                    let part = download.target.appendingPathExtension("part")
                    try? FileManager.default.removeItem(at: part)
                    FileManager.default.createFile(atPath: part.path, contents: nil)
                    landing[piece.index] = Landing(target: download.target, part: part,
                                                   handle: try FileHandle(forWritingTo: part),
                                                   owed: download.file.chunks.count,
                                                   written: 0)
                }

                var open = landing[piece.index]!
                try open.handle.seek(toOffset: piece.chunk.offset)
                open.handle.write(bytes)
                open.owed -= 1
                open.written += UInt64(bytes.count)

                if open.owed == 0 {
                    try open.handle.close()
                    landing[piece.index] = nil
                    guard open.written >= download.file.size else {
                        throw DownloadError.fileIncomplete(download.file.path)
                    }
                    try? FileManager.default.removeItem(at: open.target)
                    try FileManager.default.moveItem(at: open.part, to: open.target)
                } else {
                    landing[piece.index] = open
                }

                done += Int64(bytes.count)
                let now = Date()
                if now.timeIntervalSince(lastReported) >= Self.progressInterval {
                    lastReported = now
                    // Sampled on the same tick as the report, so the window is
                    // read at a steady rate rather than at whatever rate chunks
                    // happen to be landing.
                    speedometer.record(done, at: now)
                    report(Progress(stage: download.file.path,
                                    bytesDone: done, bytesTotal: total,
                                    bytesPerSecond: speedometer.bytesPerSecond,
                                    secondsRemaining: speedometer.secondsRemaining(
                                        toGo: total - done)))
                }

                _ = dispatch()
            }
        }
    }

    /// How many content servers the download spreads itself over.
    ///
    /// The directory returns twenty or so for a cell, all of them near. Six is
    /// enough that no single node carries the whole transfer and that a chunk
    /// which fails somewhere has three other places to ask, without opening so
    /// many connections that the device is the thing being rate-limited.
    static let hostsInUse = 6

    /// How often progress reaches the view, at most.
    static let progressInterval: TimeInterval = 0.1

    /// How many chunks are outstanding at once, across the whole download.
    ///
    /// Steam's chunks are a megabyte at most, so a serial download spends most
    /// of its time waiting for round trips. Thirty-two megabytes in flight is
    /// the memory cost, and the ceiling it buys is far above what a phone's
    /// link will actually deliver — the point is to stop being the thing that
    /// limits it.
    ///
    /// Spread over `hostsInUse` servers this is five or six connections each,
    /// comfortably inside `contentSession`'s per-host cap. That cap is left at
    /// this number rather than a sixth of it so a download which ends up with
    /// only one host to talk to is not throttled to five.
    static let chunksInFlight = 32
}
