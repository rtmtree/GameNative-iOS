import Foundation

/// Valve's own Steam client, for games wrapped in SteamStub -- as VNHub runs them.
///
/// A SteamStub-wrapped program does not ask `steam_api.dll` whether the account owns it. It
/// loads `steamclient.dll` from the Steam folder the registry names, checks Valve's signature
/// on that file (a `VLV` header and an RSA signature nothing else carries), and only then asks
/// the client -- with the account's ownership ticket. So the genuine DLL has to be here. The
/// engine maps `C:\Program Files (x86)\Steam` to `HG_STEAM_DIR`, loads the genuine DLL
/// (`HG32_REAL_STEAMCLIENT`), brings its client engine up in-process (`HG32_STEAM_CLIENT_HOST`),
/// answers the game's own Steamworks calls itself (`HG32_STEAM_SHIM_IFACE`), and models a
/// 3000 MIPS CPU until the first frame (`HG32_INSTR_CLOCK`): the wrapper times its own
/// decryption, and at the device's real speed it took too long and gave up.
///
/// The files come from the client bootstrapper's own package on Steam's client CDN, which
/// serves it to anyone (no account): a KeyValues manifest, a `VZ` chunk (`SteamCDN`), a zip.
/// Only the 32-bit trio is kept; `steamclient.dll` imports data from `tier0_s.dll`, so the
/// three go together.
nonisolated enum SteamClientFiles {
    enum InstallError: LocalizedError {
        case manifestUnreadable, packageMissing, packageUnreadable, entryMissing(String)

        var errorDescription: String? {
            switch self {
            case .manifestUnreadable: return "Steam's client manifest could not be read."
            case .packageMissing: return "Steam's client manifest has no bins_win32 package."
            case .packageUnreadable: return "Steam's client package could not be unpacked."
            case .entryMissing(let name): return "\(name) was not in Steam's client package."
            }
        }
    }

    static let host = "https://client-update.steamstatic.com/"
    static let packageName = "bins_win32"
    static let files = ["steamclient.dll", "tier0_s.dll", "vstdlib_s.dll"]

    /// Shared by every game: `Library/Application Support/SteamClient`. The engine opens it
    /// read-only (a client given a writable folder runs its bootstrap there).
    static var directory: URL {
        FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("SteamClient", isDirectory: true)
    }

    static var isInstalled: Bool {
        files.allSatisfy { FileManager.default.fileExists(atPath: directory.appendingPathComponent($0).path) }
    }

    /// The engine's switches for a wrapped game (VNHub's `clientHostEnvironment`).
    static var environment: [String: String] {
        ["HG_STEAM_DIR": directory.path,
         "HG32_REAL_STEAMCLIENT": "1",
         "HG32_STEAM_CLIENT_HOST": "1",
         "HG32_STEAM_SHIM_IFACE": "1",
         "HG32_INSTR_CLOCK": "3000000"]
    }

    // MARK: - Wrapped programs

    /// Whether a program in the game is wrapped: SteamStub adds a `.bind` section. The launch
    /// program and the folder's others, there and one level down (as `CustomGamesStore` finds
    /// them), since a launcher that is not wrapped can start a game that is.
    static func isWrapped(folder: URL, launch: URL) -> Bool {
        if hasBindSection(launch) { return true }
        let fm = FileManager.default
        func programs(_ dir: URL) -> [URL] {
            ((try? fm.contentsOfDirectory(at: dir, includingPropertiesForKeys: nil)) ?? [])
                .filter { $0.pathExtension.lowercased() == "exe" }
        }
        var all = programs(folder)
        for child in (try? fm.contentsOfDirectory(at: folder, includingPropertiesForKeys: [.isDirectoryKey])) ?? []
        where (try? child.resourceValues(forKeys: [.isDirectoryKey]).isDirectory) == true {
            all += programs(child)
        }
        return all.contains(where: hasBindSection)
    }

    static func hasBindSection(_ url: URL) -> Bool {
        guard let h = try? FileHandle(forReadingFrom: url) else { return false }
        defer { try? h.close() }
        guard let head = try? h.read(upToCount: 64 << 10) else { return false }
        return sectionNames(header: head).contains(".bind")
    }

    /// The section names of the PE image whose first bytes are `header`.
    static func sectionNames(header: Data) -> [String] {
        let b = [UInt8](header)
        func u16(_ o: Int) -> Int { o + 2 <= b.count ? Int(b[o]) | Int(b[o + 1]) << 8 : 0 }
        func u32(_ o: Int) -> Int { u16(o) | u16(o + 2) << 16 }
        guard b.count >= 0x40, b[0] == 0x4D, b[1] == 0x5A else { return [] }
        let nt = u32(0x3C)
        guard nt + 24 <= b.count, b[nt] == 0x50, b[nt + 1] == 0x45 else { return [] }
        let count = u16(nt + 6), table = nt + 24 + u16(nt + 20)
        return (0..<min(count, 96)).compactMap { i -> String? in
            let at = table + i * 40
            guard at + 8 <= b.count else { return nil }
            return String(decoding: b[at..<at + 8].prefix { $0 != 0 }, as: UTF8.self)
        }
    }

    // MARK: - Fetching

    /// Downloads Steam's client package and leaves the three DLLs in `directory`.
    static func install(session: URLSession = .shared) async throws {
        let (manifest, _) = try await session.data(from: URL(string: host + "steam_client_win32")!)
        let path = try packagePath(inManifest: manifest)
        let (vzFile, _) = try await session.download(from: URL(string: host + path)!)
        defer { try? FileManager.default.removeItem(at: vzFile) }
        // Off the caller's actor: an LZMA decode of ~30 MB and an unzip.
        try await Task.detached(priority: .utility) {
            let zip = try SteamCDN.decompressVZ(Data(contentsOf: vzFile, options: .mappedIfSafe))
            let entries = try zipEntries(zip, named: Set(files))
            let fm = FileManager.default
            try fm.createDirectory(at: directory, withIntermediateDirectories: true)
            for name in files {
                guard let data = entries[name] else { throw InstallError.entryMissing(name) }
                try data.write(to: directory.appendingPathComponent(name), options: .atomic)
            }
        }.value
    }

    /// The package's `zipvz` path in the client manifest (Valve's text KeyValues, the
    /// packages under a root whose name varies by platform).
    static func packagePath(inManifest data: Data) throws -> String {
        guard let kv = SteamKeyValue.parseText(data) else { throw InstallError.manifestUnreadable }
        if let direct = kv[packageName]?["zipvz"]?.stringValue, !direct.isEmpty { return direct }
        for (_, child) in kv.children {
            if let found = child[packageName]?["zipvz"]?.stringValue, !found.isEmpty { return found }
        }
        throw InstallError.packageMissing
    }

    /// The entries of a zip whose file names (the last path component, without case) are in
    /// `names`: stored or deflated, from the central directory.
    static func zipEntries(_ zip: Data, named names: Set<String>) throws -> [String: Data] {
        let z = [UInt8](zip)
        func u16(_ o: Int) -> Int { Int(z[o]) | Int(z[o + 1]) << 8 }
        func u32(_ o: Int) -> Int { u16(o) | u16(o + 2) << 16 }
        var eocd = z.count - 22
        while eocd >= 0, !(z[eocd] == 0x50 && z[eocd + 1] == 0x4B && z[eocd + 2] == 0x05 && z[eocd + 3] == 0x06) {
            eocd -= 1
        }
        guard eocd >= 0 else { throw InstallError.packageUnreadable }
        let wanted = Dictionary(uniqueKeysWithValues: names.map { ($0.lowercased(), $0) })
        var out: [String: Data] = [:]
        var at = u32(eocd + 16)
        for _ in 0..<u16(eocd + 10) {
            guard at + 46 <= z.count, u32(at) == 0x0201_4B50 else { throw InstallError.packageUnreadable }
            let method = u16(at + 10), compressed = u32(at + 20)
            let nameLen = u16(at + 28), extraLen = u16(at + 30), commentLen = u16(at + 32)
            let local = u32(at + 42)
            let name = String(decoding: z[at + 46..<at + 46 + nameLen], as: UTF8.self)
            at += 46 + nameLen + extraLen + commentLen
            let leaf = String(name.split(whereSeparator: { $0 == "/" || $0 == "\\" }).last ?? "").lowercased()
            guard let key = wanted[leaf], out[key] == nil else { continue }
            guard local + 30 <= z.count, u32(local) == 0x0403_4B50 else { throw InstallError.packageUnreadable }
            let start = local + 30 + u16(local + 26) + u16(local + 28)
            guard start + compressed <= z.count else { throw InstallError.packageUnreadable }
            let body = Data(z[start..<start + compressed])
            switch method {
            case 0: out[key] = body
            case 8: out[key] = Inflate.raw(body)
            default: throw InstallError.packageUnreadable
            }
        }
        return out
    }
}
