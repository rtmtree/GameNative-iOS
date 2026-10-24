import CommonCrypto
import Compression
import Foundation

/// The content half of a Steam download: where the bytes live and how to turn
/// them back into files.
///
/// Phases A–C established *what* to fetch — an app's depots, the manifest for
/// each, and the key its contents are encrypted with. This is the fetching. It
/// is deliberately separate from `SteamCMClient` because none of it speaks the
/// CM protocol: the CDN is ordinary HTTPS, and everything below is a pure
/// transformation of bytes that can be tested without a network at all.
///
/// **Verified where it could be.** Server discovery runs against the live
/// directory; the AES, deflate and LZMA paths are checked against known values,
/// the last of those by `LZMADecoderTests` against streams from a real encoder.
/// What remains unproven is only the `VZ` framing around the LZMA — the offsets
/// of its properties and footer — which needs a genuine depot chunk.
/// `nonisolated` for the same reason as `LZMADecoder`: the AES and the three
/// decompressors are the download's hot path, they run once per chunk with
/// thirty-two in flight, and inheriting the target's `@MainActor` default would
/// funnel all of it through the main thread. Every member is a pure function of
/// its arguments.
nonisolated enum SteamCDN {

    enum CDNError: LocalizedError {
        case noServers
        case badResponse(Int)
        case shortChunk
        case decryptionFailed
        case unknownCompression(String)
        case decompressionFailed

        var errorDescription: String? {
            switch self {
            case .noServers:
                return "Steam listed no content servers."
            case .badResponse(let code):
                return "A content server returned HTTP \(code)."
            case .shortChunk:
                return "A downloaded chunk was too small to be valid."
            case .decryptionFailed:
                return "A chunk could not be decrypted with this depot's key."
            case .unknownCompression(let magic):
                return "A chunk arrived in an unrecognised format (\(magic))."
            case .decompressionFailed:
                return "A chunk could not be decompressed."
            }
        }
    }

    // MARK: - Where the bytes live

    /// Steam's directory of content servers for a cell. Public and
    /// unauthenticated, like the CM list.
    static func fetchServers(cellID: Int = 0, max: Int = 20,
                             session: URLSession = .shared) async throws -> [String] {
        var components = URLComponents(string:
            "https://api.steampowered.com/IContentServerDirectoryService/GetServersForSteamPipe/v1/")!
        components.queryItems = [
            URLQueryItem(name: "cell_id", value: String(cellID)),
            URLQueryItem(name: "max_servers", value: String(max))
        ]

        struct Payload: Decodable {
            struct Response: Decodable {
                struct Server: Decodable {
                    let host: String
                    let type: String?
                    let load: Int?
                }
                let servers: [Server]
            }
            let response: Response
        }

        let (data, _) = try await session.data(from: components.url!)
        let payload = try JSONDecoder().decode(Payload.self, from: data)
        let hosts = payload.response.servers
            // SteamCache and SteamPipe hosts serve depot content; the rest of
            // the directory is other services.
            .filter { ($0.type ?? "").hasPrefix("Steam") }
            .sorted { ($0.load ?? Int.max) < ($1.load ?? Int.max) }
            .map(\.host)
        guard !hosts.isEmpty else { throw CDNError.noServers }
        return hosts
    }

    static func manifestURL(host: String, depotID: UInt32, manifestID: UInt64,
                            requestCode: UInt64) -> URL? {
        // The trailing code is Steam's per-request authorisation; a depot that
        // needs one and does not get it answers 401.
        URL(string: "https://\(host)/depot/\(depotID)/manifest/\(manifestID)/5/\(requestCode)")
    }

    static func chunkURL(host: String, depotID: UInt32, sha: String) -> URL? {
        URL(string: "https://\(host)/depot/\(depotID)/chunk/\(sha)")
    }

    // MARK: - Turning a chunk back into bytes

    /// Decrypts one chunk with its depot key.
    ///
    /// Steam's scheme: the first 16 bytes are the IV, itself encrypted with the
    /// depot key in ECB; the remainder is the payload in CBC under that IV. Both
    /// halves use the same 32-byte key, and both are PKCS#7 padded.
    static func decrypt(chunk: Data, key: Data) throws -> Data {
        guard chunk.count > kCCBlockSizeAES128, key.count == kCCKeySizeAES256 else {
            throw CDNError.shortChunk
        }
        let encryptedIV = Data(chunk.prefix(kCCBlockSizeAES128))
        let body = Data(chunk.dropFirst(kCCBlockSizeAES128))

        // The IV block is not padded; ECB with no padding returns it exactly.
        guard let iv = crypt(data: encryptedIV, key: key, iv: nil,
                             operation: CCOperation(kCCDecrypt),
                             options: CCOptions(kCCOptionECBMode)),
              iv.count == kCCBlockSizeAES128 else {
            throw CDNError.decryptionFailed
        }
        guard let plain = crypt(data: body, key: key, iv: iv,
                                operation: CCOperation(kCCDecrypt),
                                options: CCOptions(kCCOptionPKCS7Padding)) else {
            throw CDNError.decryptionFailed
        }
        return plain
    }

    /// Encrypts the same way, so a round-trip can be tested without a real
    /// chunk to hand.
    static func encrypt(chunk: Data, key: Data, iv: Data) throws -> Data {
        guard key.count == kCCKeySizeAES256, iv.count == kCCBlockSizeAES128 else {
            throw CDNError.decryptionFailed
        }
        guard let encryptedIV = crypt(data: iv, key: key, iv: nil,
                                      operation: CCOperation(kCCEncrypt),
                                      options: CCOptions(kCCOptionECBMode)),
              let body = crypt(data: chunk, key: key, iv: iv,
                               operation: CCOperation(kCCEncrypt),
                               options: CCOptions(kCCOptionPKCS7Padding)) else {
            throw CDNError.decryptionFailed
        }
        // ECB with padding emits a second block; only the first is the IV.
        return encryptedIV.prefix(kCCBlockSizeAES128) + body
    }

    private static func crypt(data: Data, key: Data, iv: Data?,
                              operation: CCOperation, options: CCOptions) -> Data? {
        // `output.count` inside its own `withUnsafeMutableBytes` would be a
        // second access to a buffer already exclusively borrowed; capacity is
        // read once, up front.
        let capacity = data.count + kCCBlockSizeAES128
        var output = Data(count: capacity)
        var moved = 0
        let status = output.withUnsafeMutableBytes { out in
            data.withUnsafeBytes { input in
                key.withUnsafeBytes { keyBytes in
                    if let iv {
                        return iv.withUnsafeBytes { ivBytes in
                            CCCrypt(operation, CCAlgorithm(kCCAlgorithmAES), options,
                                    keyBytes.baseAddress, key.count,
                                    ivBytes.baseAddress,
                                    input.baseAddress, data.count,
                                    out.baseAddress, capacity,
                                    &moved)
                        }
                    }
                    return CCCrypt(operation, CCAlgorithm(kCCAlgorithmAES), options,
                                   keyBytes.baseAddress, key.count,
                                   nil,
                                   input.baseAddress, data.count,
                                   out.baseAddress, capacity,
                                   &moved)
                }
            }
        }
        guard status == kCCSuccess else { return nil }
        return output.prefix(moved)
    }

    /// Unwraps a decrypted chunk.
    ///
    /// Three containers appear, and which one a chunk arrives in is a property
    /// of the depot rather than of anything asked for here:
    ///
    ///  - `VZ` — Steam's own, raw LZMA1 with the uncompressed size in a footer;
    ///  - `PK` — ordinary zip;
    ///  - `VSZa` — a plain Zstandard frame in the same shape of wrapper as
    ///    `VZ`. Steam has been rebuilding depots into this one.
    ///
    /// `VSZa` is checked before the two-character magics because "VS" and "VZ"
    /// are told apart by their second byte, and reading two characters is not
    /// enough to be sure which container is in hand.
    static func decompress(_ data: Data, expecting size: Int? = nil) throws -> Data {
        guard data.count > 4 else { throw CDNError.decompressionFailed }
        if data.starts(with: Self.zstdMagic) { return try decompressVSZa(data) }

        switch String(decoding: data.prefix(2), as: UTF8.self) {
        case "VZ":
            return try decompressVZ(data)
        case "PK":
            return try decompressZip(data, expecting: size)
        default:
            throw CDNError.unknownCompression(Self.describe(data.prefix(4)))
        }
    }

    /// "VSZa", the header of Steam's Zstandard chunk container.
    static let zstdMagic = Data("VSZa".utf8)

    /// `VSZa` layout, read off a real chunk (app 4028670):
    ///
    ///     "VSZa"                4 bytes
    ///     crc32                 4 bytes, little-endian
    ///     <a plain zstd frame>  starts with 28 b5 2f fd
    ///     crc32                 4 bytes, the same value again
    ///     uncompressed size     8 bytes, little-endian
    ///     "zsv"                 3 bytes
    ///
    /// The same shape as `VZ`, whose footer is `crc + size + "zv"` — and the
    /// footer magic is the header's spelled backwards in both.
    ///
    /// The CRC is not checked. Steam's manifest gives a SHA-1 for every chunk
    /// and `SteamDownloader` verifies against that, which is the stronger of the
    /// two and already covers a corrupt decode.
    static let vszaHeaderLength = 8
    static let vszaFooterLength = 15

    static func decompressVSZa(_ data: Data) throws -> Data {
        guard data.count > vszaHeaderLength + vszaFooterLength else {
            throw CDNError.decompressionFailed
        }
        let footer = data.suffix(vszaFooterLength)
        guard footer.suffix(3).elementsEqual(Data("zsv".utf8)) else {
            throw CDNError.decompressionFailed
        }

        // The frame carries its own uncompressed size, so the footer's copy is
        // only a cross-check — and the frame's is the one the decoder will
        // actually produce.
        let declared = Int(ProtoWire.littleEndian(Data(footer.dropFirst(4)), count: 8))
        let frame = Data(data.dropFirst(vszaHeaderLength).dropLast(vszaFooterLength))
        let decoded = try zstdDecompress(frame, expecting: declared)
        guard decoded.count == declared else { throw CDNError.decompressionFailed }
        return decoded
    }

    /// One zstd frame, through the vendored reference decoder.
    ///
    /// See `Steam/zstd/README.md` for why the library is in the tree at all.
    static func zstdDecompress(_ frame: Data, expecting declared: Int) throws -> Data {
        // What the frame header itself says, which is what gets allocated. The
        // two sentinels mean "the frame does not say" and "this is not zstd";
        // neither can be trusted as a length.
        let announced = frame.withUnsafeBytes { raw -> UInt64 in
            guard let base = raw.baseAddress else { return ZSTD_CONTENTSIZE_ERROR }
            return ZSTD_getFrameContentSize(base, frame.count)
        }
        guard announced != ZSTD_CONTENTSIZE_ERROR else { throw CDNError.decompressionFailed }

        let capacity = announced == ZSTD_CONTENTSIZE_UNKNOWN ? UInt64(declared) : announced
        // A chunk is a megabyte before compression; anything claiming wildly
        // more is a malformed header rather than a big chunk, and allocating on
        // its say-so is how a bad frame turns into a memory panic.
        guard capacity > 0, capacity <= UInt64(Self.maxChunkBytes) else {
            throw CDNError.decompressionFailed
        }

        var output = Data(count: Int(capacity))
        let written = output.withUnsafeMutableBytes { out -> Int in
            frame.withUnsafeBytes { input -> Int in
                guard let outBase = out.baseAddress, let inBase = input.baseAddress else { return -1 }
                let result = ZSTD_decompress(outBase, Int(capacity), inBase, frame.count)
                return ZSTD_isError(result) != 0 ? -1 : result
            }
        }
        guard written >= 0 else { throw CDNError.decompressionFailed }
        return output.prefix(written)
    }

    /// The ceiling on one decompressed chunk. Steam's are a megabyte; the
    /// margin is for a container that ever carries more than one.
    static let maxChunkBytes = 64 * 1024 * 1024

    /// Names the container in the terms the next person will search for.
    ///
    /// Two printable characters is not enough to identify one — "VS" is the
    /// front of `VSZa` and says nothing on its own — so the whole four-byte
    /// magic goes in, with the bytes beside it for anything unprintable.
    static func describe(_ magic: Data) -> String {
        let text = String(decoding: magic, as: UTF8.self)
            .map { $0.isLetter || $0.isNumber ? $0 : "." }
        let hex = magic.map { String(format: "%02x", $0) }.joined(separator: " ")
        return "\(String(text)) — \(hex)"
    }


    /// `VZ` layout: "VZ", version byte, u32 crc, 5 bytes of LZMA properties,
    /// the stream, then a footer of u32 crc, u32 size, "zv".
    ///
    /// Decoded by `LZMADecoder` rather than `Compression`. That framework's
    /// `COMPRESSION_LZMA` reads xz, whose payload is LZMA2; this is bare LZMA1,
    /// and handing one to the other is what the download probe caught. The
    /// properties bytes matter — they carry lc/lp/pb — and the old call threw
    /// them away along with the answer.
    static func decompressVZ(_ data: Data) throws -> Data {
        guard data.count > 22 else { throw CDNError.decompressionFailed }
        let footer = data.suffix(10)
        let size = Int(ProtoWire.littleEndian32(Data(footer.dropFirst(4).prefix(4))))
        guard size > 0, size < 200 * 1024 * 1024 else { throw CDNError.decompressionFailed }

        let properties = Data(data.dropFirst(7).prefix(5))
        let stream = Data(data.dropFirst(12).dropLast(10))
        do {
            return try LZMADecoder.decode(properties: properties, stream: stream, outputSize: size)
        } catch {
            throw CDNError.decompressionFailed
        }
    }

    static func decompressZip(_ data: Data, expecting size: Int?) throws -> Data {
        // A single stored-or-deflated entry, which is all Steam puts in one.
        guard data.count > 30 else { throw CDNError.decompressionFailed }
        let method = ProtoWire.littleEndian(Data(data.dropFirst(8).prefix(2)), count: 2)
        let compressedSize = Int(ProtoWire.littleEndian32(Data(data.dropFirst(18).prefix(4))))
        let uncompressed = Int(ProtoWire.littleEndian32(Data(data.dropFirst(22).prefix(4))))
        let nameLength = Int(ProtoWire.littleEndian(Data(data.dropFirst(26).prefix(2)), count: 2))
        let extraLength = Int(ProtoWire.littleEndian(Data(data.dropFirst(28).prefix(2)), count: 2))

        let start = 30 + nameLength + extraLength
        guard data.count >= start + compressedSize else { throw CDNError.decompressionFailed }
        let body = Data(data.dropFirst(start).prefix(compressedSize))

        if method == 0 { return body }        // stored
        guard let out = inflate(body, algorithm: COMPRESSION_ZLIB,
                                expecting: size ?? uncompressed) else {
            throw CDNError.decompressionFailed
        }
        return out
    }

    private static func inflate(_ data: Data, algorithm: compression_algorithm,
                                expecting size: Int) -> Data? {
        guard size > 0, !data.isEmpty else { return nil }
        var output = Data(count: size)
        let written = output.withUnsafeMutableBytes { out -> Int in
            data.withUnsafeBytes { input -> Int in
                guard let outBase = out.bindMemory(to: UInt8.self).baseAddress,
                      let inBase = input.bindMemory(to: UInt8.self).baseAddress else { return 0 }
                return compression_decode_buffer(outBase, size, inBase, data.count, nil, algorithm)
            }
        }
        guard written > 0 else { return nil }
        return output.prefix(written)
    }

    // MARK: - Manifests

    /// One file in a depot, and where its bytes come from.
    struct ManifestFile: Equatable {
        let path: String
        let size: UInt64
        let flags: UInt32
        let chunks: [Chunk]

        /// Steam marks directories as files with no content.
        var isDirectory: Bool { flags & 0x40 != 0 }

        struct Chunk: Equatable {
            /// The chunk's id, and its name on the CDN.
            let sha: String
            /// Where this chunk sits in the finished file.
            let offset: UInt64
            let compressedSize: UInt32
            let originalSize: UInt32
        }
    }

    /// A manifest, once unzipped: several magic-prefixed protobuf sections one
    /// after another, not a single message.
    struct Manifest {
        var files: [ManifestFile]
        /// When set, every `path` is base64 of AES ciphertext under the depot
        /// key rather than a name.
        var filenamesEncrypted: Bool
    }

    /// Section magics, from the order Steam writes them in.
    private enum Magic {
        static let payload: UInt32   = 0x71F6_17D0
        static let metadata: UInt32  = 0x1F48_12BE
        static let signature: UInt32 = 0x1B81_B817
        static let end: UInt32       = 0x32C4_15AB
    }

    /// Splits a decompressed manifest into its sections.
    ///
    /// Each is a u32 magic, a u32 length, then that many protobuf bytes. Handing
    /// the whole blob to a protobuf reader instead — which is what this did at
    /// first — makes it read the magic as a field key and walk off into
    /// nonsense, producing no files and no error.
    static func manifestSections(_ data: Data) -> [UInt32: Data] {
        var sections: [UInt32: Data] = [:]
        var index = data.startIndex
        while data.endIndex - index >= 8 {
            let magic = ProtoWire.littleEndian32(Data(data[index...]))
            guard magic == Magic.payload || magic == Magic.metadata || magic == Magic.signature else {
                break   // the end marker, or something not a section
            }
            let length = Int(ProtoWire.littleEndian32(Data(data[(index + 4)...])))
            let start = index + 8
            guard length > 0, data.endIndex - start >= length else { break }
            sections[magic] = Data(data[start ..< start + length])
            index = start + length
        }
        return sections
    }

    static func parseManifest(_ data: Data) -> Manifest? {
        let sections = manifestSections(data)
        guard let payload = sections[Magic.payload] else { return nil }
        let files = parseManifestPayload(payload)
        guard !files.isEmpty else { return nil }
        let encrypted = sections[Magic.metadata].map { filenamesEncrypted(inMetadata: $0) } ?? false
        return Manifest(files: files, filenamesEncrypted: encrypted)
    }

    /// Whether a manifest path reads as a filename rather than as ciphertext.
    ///
    /// Not a guess about punctuation: an encrypted name is base64 of the same
    /// AES layout a chunk uses, so once the line wrapping is taken out it is a
    /// whole number of base64 quads decoding to at least 32 bytes — one
    /// encrypted IV plus at least one CBC block — and to a multiple of 16.
    /// Real paths do not land on that shape.
    ///
    /// Base64's alphabet includes `/`, which is why getting this wrong is not
    /// cosmetic: an undecrypted name is written as a *tree*, splitting one file
    /// across directories named after fragments of its own ciphertext.
    static func looksLikeAPath(_ path: String) -> Bool {
        !looksEncrypted(path)
    }

    static func looksEncrypted(_ path: String) -> Bool {
        let packed = path.filter { !$0.isWhitespace }
        guard !packed.isEmpty, packed.count % 4 == 0 else { return false }
        guard packed.allSatisfy({ $0.isLetter || $0.isNumber || $0 == "+" || $0 == "/" || $0 == "=" })
        else { return false }
        guard let raw = Data(base64Encoded: packed) else { return false }
        return raw.count >= 32 && raw.count % 16 == 0
    }

    /// Turns an encrypted `path` back into a name.
    ///
    /// Steam base64s the ciphertext and encrypts it with the depot key under the
    /// same scheme as a chunk, so this is the chunk decryptor with a base64 step
    /// in front and the padding nulls trimmed off the back.
    static func decryptFilename(_ path: String, key: Data) -> String? {
        // `.ignoreUnknownCharacters` is what makes this work at all: Steam
        // wraps the base64 at 64 columns, and a strict decode of a name with a
        // newline in it returns nil — which is precisely how a folder of
        // ciphertext names came to be written instead of a game.
        guard let ciphertext = Data(base64Encoded: path, options: .ignoreUnknownCharacters),
              let plain = try? decrypt(chunk: ciphertext, key: key) else { return nil }
        let trimmed = plain.prefix { $0 != 0 }
        return String(decoding: trimmed, as: UTF8.self)
            .replacingOccurrences(of: "\\", with: "/")
    }

    /// Parses one decompressed `ContentManifestPayload`.
    static func parseManifestPayload(_ data: Data) -> [ManifestFile] {
        var files: [ManifestFile] = []
        var reader = ProtoWire.Reader(data)
        while let field = reader.next() {
            guard field.field == 1 else { continue }        // repeated mappings
            files.append(parseMapping(field.value.data))
        }
        return files
    }

    private static func parseMapping(_ data: Data) -> ManifestFile {
        var path = ""
        var size: UInt64 = 0
        var flags: UInt32 = 0
        var chunks: [ManifestFile.Chunk] = []

        var reader = ProtoWire.Reader(data)
        while let field = reader.next() {
            switch field.field {
            case 1: path = field.value.string
            case 2: size = field.value.uint
            case 3: flags = UInt32(truncatingIfNeeded: field.value.uint)
            case 6: chunks.append(parseChunk(field.value.data))
            default: break
            }
        }
        // Steam writes Windows separators; the install folder wants ours.
        return ManifestFile(path: path.replacingOccurrences(of: "\\", with: "/"),
                            size: size, flags: flags,
                            chunks: chunks.sorted { $0.offset < $1.offset })
    }

    private static func parseChunk(_ data: Data) -> ManifestFile.Chunk {
        var sha = Data()
        var offset: UInt64 = 0
        var compressed: UInt32 = 0
        var original: UInt32 = 0

        var reader = ProtoWire.Reader(data)
        while let field = reader.next() {
            switch field.field {
            case 1: sha = field.value.data
            case 3: offset = field.value.uint
            case 4: original = UInt32(truncatingIfNeeded: field.value.uint)
            case 5: compressed = UInt32(truncatingIfNeeded: field.value.uint)
            default: break
            }
        }
        return ManifestFile.Chunk(sha: sha.map { String(format: "%02x", $0) }.joined(),
                                  offset: offset,
                                  compressedSize: compressed,
                                  originalSize: original)
    }

    /// `filenames_encrypted` from `ContentManifestMetadata`.
    static func filenamesEncrypted(inMetadata data: Data) -> Bool {
        var reader = ProtoWire.Reader(data)
        while let field = reader.next() {
            if field.field == 4 { return field.value.uint != 0 }
        }
        return false
    }
}
