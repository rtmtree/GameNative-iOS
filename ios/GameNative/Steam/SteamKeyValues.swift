import Foundation

/// Valve's KeyValues, in both the forms PICS answers with.
///
/// The protobuf reply to a product-info request carries the interesting part —
/// an app's depots, their manifests, which OS each is for — as an opaque
/// `buffer`. **App info is text** (`"appinfo" { "depots" { … } }`); package info
/// is the binary form, a tagged tree of type byte, null-terminated name, value,
/// with a sentinel closing each node. Which one arrives is decided by looking at
/// the first byte, because assuming either is how this went wrong first time.
///
/// Unknown types end the parse rather than being guessed at. A tree read up to
/// the point of confusion is worth having; a tree with invented contents is not.
indirect enum SteamKeyValue: Equatable {
    case string(String)
    case int(Int64)
    case node([String: SteamKeyValue])

    /// Child lookup, case-insensitive because Valve's own keys are not
    /// consistent about it (`depots` vs `Depots` across app types).
    subscript(key: String) -> SteamKeyValue? {
        guard case .node(let children) = self else { return nil }
        if let exact = children[key] { return exact }
        return children.first { $0.key.caseInsensitiveCompare(key) == .orderedSame }?.value
    }

    var stringValue: String? {
        switch self {
        case .string(let s): return s
        case .int(let i): return String(i)
        case .node: return nil
        }
    }

    /// Numbers arrive as either an int type or a string of digits depending on
    /// how the app was published, so both are accepted.
    var intValue: Int64? {
        switch self {
        case .int(let i): return i
        case .string(let s): return Int64(s)
        case .node: return nil
        }
    }

    var children: [String: SteamKeyValue] {
        if case .node(let children) = self { return children }
        return [:]
    }

    // MARK: - Parsing

    enum ValueType: UInt8 {
        case node = 0
        case string = 1
        case int32 = 2
        case float32 = 3
        case pointer = 4
        case wideString = 5
        case color = 6
        case uint64 = 7
        case end = 8
        case int64 = 10
        /// Some payloads close with 11 instead of 8.
        case altEnd = 11
    }

    /// Parses either form. Text starts with a quote or a comment once leading
    /// whitespace is stepped over; the binary form starts with a type byte.
    static func parse(_ data: Data) -> SteamKeyValue? {
        guard let first = data.first(where: { $0 != 0x20 && $0 != 0x09 && $0 != 0x0A && $0 != 0x0D }) else {
            return nil
        }
        return (first == 0x22 || first == 0x2F) ? parseText(data) : parseBinary(data)
    }

    /// Parses a PICS **package** buffer.
    ///
    /// These begin with the package id repeated as a `u32` in front of the
    /// KeyValues document; app buffers do not. Parsing a package from byte zero
    /// reads that prefix as a type byte and a name, and produces a tree that is
    /// not empty and contains nothing — which is how 49 packages yielded zero
    /// app ids while looking like they had parsed.
    ///
    /// Rather than trust either framing, both offsets are tried and the one that
    /// actually produces an `appids` node wins. If neither does, whatever parsed
    /// is returned so the caller can still see what it got.
    static func parsePackage(_ data: Data) -> SteamKeyValue? {
        var fallback: SteamKeyValue?
        for candidate in [data.count > 4 ? Data(data.dropFirst(4)) : nil, data].compactMap({ $0 }) {
            guard let tree = parse(candidate) else { continue }
            if tree["appids"] != nil { return tree }
            fallback = fallback ?? tree
        }
        return fallback
    }

    // MARK: - Text

    static func parseText(_ data: Data) -> SteamKeyValue? {
        var cursor = TextCursor(Array(data))
        var roots: [String: SteamKeyValue] = [:]
        while let key = cursor.token() {
            guard key != "}" else { break }
            guard let value = readTextValue(&cursor) else { break }
            roots[key] = value
        }
        guard !roots.isEmpty else { return nil }
        if roots.count == 1, let only = roots.values.first, case .node = only { return only }
        return .node(roots)
    }

    private static func readTextValue(_ cursor: inout TextCursor) -> SteamKeyValue? {
        guard let token = cursor.token() else { return nil }
        guard token == "{" else {
            // A value can be followed by a platform conditional — `"1" [$WIN32]`
            // — which qualifies the line and is not a key.
            cursor.skipConditional()
            return .string(token)
        }
        var children: [String: SteamKeyValue] = [:]
        while let key = cursor.token() {
            if key == "}" { break }
            guard let value = readTextValue(&cursor) else { break }
            children[key] = value
        }
        return .node(children)
    }

    private struct TextCursor {
        let bytes: [UInt8]
        var index = 0

        init(_ bytes: [UInt8]) { self.bytes = bytes }

        /// The next quoted string, bare word, or brace.
        mutating func token() -> String? {
            skipTrivia()
            guard index < bytes.count else { return nil }

            let byte = bytes[index]
            if byte == UInt8(ascii: "{") || byte == UInt8(ascii: "}") {
                index += 1
                return String(UnicodeScalar(byte))
            }
            if byte == UInt8(ascii: "\"") {
                index += 1
                var out: [UInt8] = []
                while index < bytes.count, bytes[index] != UInt8(ascii: "\"") {
                    if bytes[index] == UInt8(ascii: "\\"), index + 1 < bytes.count {
                        index += 1
                        switch bytes[index] {
                        case UInt8(ascii: "n"): out.append(0x0A)
                        case UInt8(ascii: "t"): out.append(0x09)
                        default: out.append(bytes[index])
                        }
                    } else {
                        out.append(bytes[index])
                    }
                    index += 1
                }
                index += 1   // closing quote
                return String(decoding: out, as: UTF8.self)
            }

            // Bare word, which Valve's own files use for some keys.
            var out: [UInt8] = []
            while index < bytes.count, !" \t\r\n{}\"".utf8.contains(bytes[index]) {
                out.append(bytes[index])
                index += 1
            }
            return out.isEmpty ? nil : String(decoding: out, as: UTF8.self)
        }

        /// `[$WIN32]` and friends qualify the line before it; they are never keys.
        mutating func skipConditional() {
            let saved = index
            skipTrivia()
            guard index < bytes.count, bytes[index] == UInt8(ascii: "[") else {
                index = saved
                return
            }
            while index < bytes.count, bytes[index] != UInt8(ascii: "]") { index += 1 }
            index += 1
        }

        private mutating func skipTrivia() {
            while index < bytes.count {
                let byte = bytes[index]
                if byte == 0x20 || byte == 0x09 || byte == 0x0A || byte == 0x0D {
                    index += 1
                } else if byte == UInt8(ascii: "/"), index + 1 < bytes.count,
                          bytes[index + 1] == UInt8(ascii: "/") {
                    while index < bytes.count, bytes[index] != 0x0A { index += 1 }
                } else {
                    return
                }
            }
        }
    }

    // MARK: - Binary

    /// Parses one binary KeyValues document. Returns nil if it is not one.
    static func parseBinary(_ data: Data) -> SteamKeyValue? {
        var cursor = Cursor(data)
        var roots: [String: SteamKeyValue] = [:]
        while let (name, value) = readPair(&cursor) {
            roots[name] = value
        }
        guard !roots.isEmpty else { return nil }
        // PICS wraps everything in a single root named after the app id; hand
        // back that root's contents so callers index by "depots", not "570".
        if roots.count == 1, let only = roots.values.first, case .node = only { return only }
        return .node(roots)
    }

    private static func readPair(_ cursor: inout Cursor) -> (String, SteamKeyValue)? {
        guard let raw = cursor.byte(), let type = ValueType(rawValue: raw) else { return nil }
        if type == .end || type == .altEnd { return nil }
        guard let name = cursor.cString() else { return nil }

        switch type {
        case .node:
            var children: [String: SteamKeyValue] = [:]
            while let (childName, childValue) = readPair(&cursor) {
                children[childName] = childValue
            }
            return (name, .node(children))
        case .string:
            guard let value = cursor.cString() else { return nil }
            return (name, .string(value))
        case .int32, .pointer, .color:
            guard let value = cursor.uint32() else { return nil }
            return (name, .int(Int64(Int32(bitPattern: value))))
        case .float32:
            guard let value = cursor.uint32() else { return nil }
            return (name, .string(String(Float(bitPattern: value))))
        case .uint64, .int64:
            guard let value = cursor.uint64() else { return nil }
            return (name, .int(Int64(bitPattern: value)))
        case .wideString:
            // Never seen from PICS; refusing beats returning something wrong.
            return nil
        case .end, .altEnd:
            return nil
        }
    }

    private struct Cursor {
        let data: Data
        var index: Int

        init(_ data: Data) {
            self.data = data
            self.index = data.startIndex
        }

        mutating func byte() -> UInt8? {
            guard index < data.endIndex else { return nil }
            defer { index += 1 }
            return data[index]
        }

        mutating func cString() -> String? {
            var bytes: [UInt8] = []
            while index < data.endIndex {
                let byte = data[index]
                index += 1
                if byte == 0 { return String(decoding: bytes, as: UTF8.self) }
                bytes.append(byte)
            }
            return nil   // unterminated: the document is truncated
        }

        mutating func uint32() -> UInt32? {
            guard data.endIndex - index >= 4 else { return nil }
            defer { index += 4 }
            return ProtoWire.littleEndian32(Data(data[index ..< index + 4]))
        }

        mutating func uint64() -> UInt64? {
            guard data.endIndex - index >= 8 else { return nil }
            defer { index += 8 }
            return ProtoWire.littleEndian64(Data(data[index ..< index + 8]))
        }
    }
}

/// One depot of an app: a bag of files with its own encryption key, which is
/// the unit a download is actually made of.
struct SteamDepot: Equatable {
    let id: UInt32
    /// The manifest for the branch being installed — the file list to fetch.
    let manifestID: UInt64
    let sizeOnDisk: Int64?
    /// `oslist` from the depot's config, when it has one. A depot with no list
    /// is for every platform.
    let os: String?
    /// `config/osarch`: "32" or "64" when the depot is one bitness of a game
    /// that ships both, nil when it does not say.
    var osarch: String? = nil
    /// `config/language`. A game with per-language depots lists one for every
    /// language it ships, and installing all of them is how 3 GB becomes 33.
    let language: String?
    /// Content that belongs to a DLC, which needs its own licence.
    let dlcAppID: UInt32?
    /// A runtime installed once for every game that needs it, not part of this
    /// game's folder.
    let sharedInstall: Bool
    /// Content Steam does not install unless asked — soundtracks, art books.
    let optional: Bool
    /// Depots that only exist to pull in another app's (shared runtimes and
    /// redistributables); their files live under that app, not this one.
    let fromApp: UInt32?

    var isWindows: Bool { os == nil || os!.contains("windows") }
    /// Content for the 64-bit build only. This build runs 32-bit games, so a
    /// game that ships both builds as separate depots gets the 32-bit one.
    var is64BitOnly: Bool { osarch == "64" }

    /// Whether Steam itself would install this depot for a plain English
    /// Windows install of the base game.
    func isInstalled(language wanted: String) -> Bool {
        guard isWindows, !is64BitOnly, !sharedInstall, !optional, dlcAppID == nil else { return false }
        guard let language else { return true }
        return language.caseInsensitiveCompare(wanted) == .orderedSame
    }
}

extension SteamKeyValue {

    /// The depots of an app, for one branch.
    ///
    /// Everything under `depots` that is not a depot — `branches`, `baselanguages`
    /// and friends — is skipped by requiring a numeric key, which is what
    /// actually distinguishes them.
    func depots(branch: String = "public") -> [SteamDepot] {
        guard let depots = self["depots"] else { return [] }

        var found: [SteamDepot] = []
        for (key, value) in depots.children {
            guard let id = UInt32(key) else { continue }

            let manifest = value["manifests"]?[branch]
            // Newer app info nests the id under `gid`; older writes it directly.
            let gid = manifest?["gid"]?.stringValue ?? manifest?.stringValue
            let fromApp = value["depotfromapp"]?.intValue.map { UInt32(truncatingIfNeeded: $0) }

            // A depot with no manifest on this branch has nothing to download,
            // but one that only redirects to another app is still worth naming.
            guard let manifestID = gid.flatMap(UInt64.init) ?? (fromApp != nil ? 0 : nil) else { continue }

            let config = value["config"]
            found.append(SteamDepot(
                id: id,
                manifestID: manifestID,
                sizeOnDisk: manifest?["size"]?.intValue,
                os: config?["oslist"]?.stringValue?.lowercased(),
                osarch: config?["osarch"]?.stringValue?.trimmingCharacters(in: .whitespaces),
                language: config?["language"]?.stringValue,
                dlcAppID: value["dlcappid"]?.intValue.map { UInt32(truncatingIfNeeded: $0) },
                sharedInstall: (value["sharedinstall"]?.intValue ?? 0) != 0,
                optional: (value["optional"]?.intValue ?? 0) != 0,
                fromApp: fromApp
            ))
        }
        return found.sorted { $0.id < $1.id }
    }

    /// The programs Steam itself would launch, in the order it lists them.
    ///
    /// Which executable to run is a question a depot does not answer: it ships
    /// several, and choosing between them by shape — biggest, shallowest, not
    /// obviously a launcher — is guesswork. Steam does not guess, because
    /// appinfo names them, and it is already downloaded here to find the depots.
    ///
    /// STEINS;GATE is the case that made this worth reading. It ships
    /// `Game.exe` and `Launcher.exe`, `pickExecutable` prefers the former on the
    /// reasoning that a launcher is a thin thing to skip past, and on a real PC
    /// that is simply wrong: the launcher writes the config the game reads and
    /// then starts it, and the publisher ships no other way in.
    ///
    /// Entries for other operating systems are dropped, and so are ones gated
    /// behind a beta key, which is not a build an ordinary install would run.
    /// Paths are returned with Windows separators flipped.
    func windowsLaunchExecutables() -> [String] {
        // Modern appinfo nests this under `config`; older writes it at the root.
        guard let launch = self["config"]?["launch"] ?? self["launch"] else { return [] }

        var entries: [(order: Int, exe: String)] = []
        for (key, value) in launch.children {
            guard let order = Int(key) else { continue }
            guard let exe = value["executable"]?.stringValue, !exe.isEmpty else { continue }
            if value["betakey"]?.stringValue?.isEmpty == false { continue }
            // No oslist means "every OS", which is common for single-platform
            // apps and must not be read as "not Windows".
            if let os = value["config"]?["oslist"]?.stringValue?.lowercased(),
               !os.isEmpty, !os.contains("windows") { continue }
            entries.append((order, exe.replacingOccurrences(of: "\\", with: "/")))
        }
        return entries.sorted { $0.order < $1.order }.map(\.exe)
    }

    /// Whether Steam's catalogue says this app's Windows build is 64-bit only.
    ///
    /// Three places can say so, all optional: `common/osarch`, the `osarch`
    /// of every Windows launch entry, or the `osarch` of every Windows depot.
    /// Any one of them saying "64" everywhere it speaks is enough. Saying
    /// nothing is not: plenty of older games carry no `osarch` at all, and
    /// those are exactly the 32-bit ones, so silence reads as "probably 32-bit"
    /// and the executable itself is checked once it is on the device.
    var isKnown64BitOnly: Bool {
        if self["common"]?["osarch"]?.stringValue == "64" { return true }

        if let launch = self["config"]?["launch"] ?? self["launch"] {
            var windowsEntries = 0
            var sixtyFour = 0
            for (_, entry) in launch.children {
                let os = entry["config"]?["oslist"]?.stringValue?.lowercased() ?? ""
                guard os.isEmpty || os.contains("windows") else { continue }
                windowsEntries += 1
                if entry["config"]?["osarch"]?.stringValue == "64" { sixtyFour += 1 }
            }
            if windowsEntries > 0, sixtyFour == windowsEntries { return true }
        }

        let windowsDepots = depots().filter {
            $0.os?.contains("windows") == true && $0.fromApp == nil
                && !$0.sharedInstall && $0.dlcAppID == nil
        }
        if !windowsDepots.isEmpty, windowsDepots.allSatisfy(\.is64BitOnly) { return true }
        return false
    }

    /// The app's name, for showing what is being downloaded.
    var appName: String? { self["common"]?["name"]?.stringValue }

    /// Steam's own store tags, as ids.
    ///
    /// `common.store_tags` is a map of position → tag id, in the order Steam
    /// ranks them, so the first few are what the game is mostly known for.
    /// Order is dropped here; only membership is asked about.
    var storeTags: Set<Int> {
        guard let tags = self["common"]?["store_tags"] else { return [] }
        return Set(tags.children.values.compactMap { $0.intValue.map(Int.init) })
    }
}
