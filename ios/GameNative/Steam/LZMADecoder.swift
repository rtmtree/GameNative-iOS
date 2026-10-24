import Foundation

/// A decoder for raw LZMA1 streams.
///
/// This exists because Apple's `Compression` cannot read one. `COMPRESSION_LZMA`
/// decodes the **xz** container, whose payload is LZMA2; Steam's `VZ` chunks are
/// bare LZMA1 with a five-byte properties header and the output size in a
/// footer. Feeding one to the other fails, which is what the download probe
/// caught: "a chunk could not be decompressed", on a chunk that had downloaded
/// and decrypted perfectly.
///
/// Wrapping the stream in an xz container is not a way out — that would mean
/// re-encoding LZMA1 as LZMA2 — so the decoder is here. It is the reference
/// algorithm: a binary range coder over adaptive probabilities, driving a
/// literal/match state machine against a sliding window.
///
/// Verified against streams produced by a real LZMA encoder, not by a matching
/// encoder written here, which would only prove this agrees with itself.
/// `nonisolated` because the target defaults to `@MainActor`
/// (`SWIFT_DEFAULT_ACTOR_ISOLATION`), and a decoder that inherited that default
/// would put every depot chunk on the main thread. Nothing here touches UI or
/// shared state: `decode` builds a fresh `Decoder` per call and returns bytes.
nonisolated enum LZMADecoder {

    enum LZMAError: LocalizedError {
        case badProperties
        case truncated
        case corrupt

        var errorDescription: String? {
            switch self {
            case .badProperties: return "The compressed data had an unreadable header."
            case .truncated: return "The compressed data ended early."
            case .corrupt: return "The compressed data did not decode."
            }
        }
    }

    /// Decodes `stream` given LZMA's five properties bytes and the known output
    /// size. Steam always knows the size, so there is no end marker to find.
    static func decode(properties: Data, stream: Data, outputSize: Int) throws -> Data {
        guard properties.count >= 5 else { throw LZMAError.badProperties }

        // Byte 0 packs three parameters: lc + 9 * (lp + 5 * pb).
        var packed = Int(properties[properties.startIndex])
        guard packed < 9 * 5 * 5 else { throw LZMAError.badProperties }
        let lc = packed % 9
        packed /= 9
        let lp = packed % 5
        let pb = packed / 5

        var decoder = Decoder(lc: lc, lp: lp, pb: pb, outputSize: outputSize)
        return try decoder.run(stream)
    }

    // MARK: - The decoder

    private struct Decoder {
        private static let numBitModelTotalBits: UInt32 = 11
        private static let numMoveBits: UInt32 = 5
        private static let probInit: UInt16 = UInt16(1 << 11) / 2

        /// Every probability lives in one array.
        ///
        /// Not only for speed: with the models as separate properties, passing
        /// one as `inout` to a mutating method borrows `self` twice over, which
        /// Swift refuses. One array indexed by a named offset sidesteps that and
        /// mirrors how the format numbers its contexts anyway.
        private enum Offset {
            static let isMatch = 0                       // 12 << 4
            static let isRep = isMatch + 192             // 12
            static let isRepG0 = isRep + 12
            static let isRepG1 = isRepG0 + 12
            static let isRepG2 = isRepG1 + 12
            static let isRep0Long = isRepG2 + 12         // 12 << 4
            static let posSlot = isRep0Long + 192        // 4 << 6
            static let specPos = posSlot + 256           // 115
            static let align = specPos + 115             // 16
            static let matchLen = align + 16             // 514
            static let repLen = matchLen + 514           // 514
            static let literal = repLen + 514
        }
        /// Within a length coder: choice, choice2, low, mid, high.
        private enum Len {
            static let choice = 0
            static let choice2 = 1
            static let low = 2                           // 16 << 3
            static let mid = low + 128                   // 16 << 3
            static let high = mid + 128                  // 256
        }

        private let lc: Int, lp: Int, pb: Int
        private let outputSize: Int

        private var probs: [UInt16]
        private var range: UInt32 = 0xFFFF_FFFF
        private var code: UInt32 = 0
        private var input: [UInt8] = []
        private var position = 0
        private var out: [UInt8] = []

        private var state = 0
        private var rep0 = 0, rep1 = 0, rep2 = 0, rep3 = 0

        init(lc: Int, lp: Int, pb: Int, outputSize: Int) {
            self.lc = lc
            self.lp = lp
            self.pb = pb
            self.outputSize = outputSize
            probs = [UInt16](repeating: Self.probInit,
                             count: Offset.literal + (0x300 << (lc + lp)))
            out.reserveCapacity(outputSize)
        }

        mutating func run(_ stream: Data) throws -> Data {
            input = [UInt8](stream)
            // The range coder opens with an ignored byte, then four that seed
            // the code word.
            guard input.count >= 5 else { throw LZMAError.truncated }
            position = 1
            for _ in 0 ..< 4 { code = (code << 8) | UInt32(try byte()) }

            while out.count < outputSize {
                let posState = out.count & ((1 << pb) - 1)

                if try bit(Offset.isMatch + (state << 4) + posState) == 0 {
                    try literal()
                    continue
                }

                var matchLength: Int
                if try bit(Offset.isRep + state) == 1 {
                    guard !out.isEmpty else { throw LZMAError.corrupt }
                    if try bit(Offset.isRepG0 + state) == 0 {
                        if try bit(Offset.isRep0Long + (state << 4) + posState) == 0 {
                            state = state < 7 ? 9 : 11
                            guard rep0 < out.count else { throw LZMAError.corrupt }
                            out.append(out[out.count - rep0 - 1])
                            continue
                        }
                    } else {
                        let previous: Int
                        if try bit(Offset.isRepG1 + state) == 0 {
                            previous = rep1
                        } else if try bit(Offset.isRepG2 + state) == 0 {
                            previous = rep2
                            rep2 = rep1
                        } else {
                            previous = rep3
                            rep3 = rep2
                            rep2 = rep1
                        }
                        rep1 = rep0
                        rep0 = previous
                    }
                    matchLength = try length(at: Offset.repLen, posState: posState) + 2
                    state = state < 7 ? 8 : 11
                } else {
                    rep3 = rep2; rep2 = rep1; rep1 = rep0
                    matchLength = try length(at: Offset.matchLen, posState: posState) + 2
                    state = state < 7 ? 7 : 10
                    let decoded = try distance(length: matchLength)
                    if decoded == -1 { break }           // end-of-stream marker
                    rep0 = decoded
                }

                guard rep0 < out.count else { throw LZMAError.corrupt }
                for _ in 0 ..< matchLength {
                    guard out.count < outputSize else { break }
                    out.append(out[out.count - rep0 - 1])
                }
            }
            return Data(out)
        }

        // MARK: Range coder

        private mutating func byte() throws -> UInt8 {
            guard position < input.count else { throw LZMAError.truncated }
            defer { position += 1 }
            return input[position]
        }

        private mutating func normalise() throws {
            if range < (1 << 24) {
                range <<= 8
                code = (code << 8) | UInt32(try byte())
            }
        }

        private mutating func bit(_ index: Int) throws -> Int {
            let bound = (range >> Self.numBitModelTotalBits) * UInt32(probs[index])
            if code < bound {
                probs[index] += UInt16(((1 << Self.numBitModelTotalBits) - UInt32(probs[index]))
                                       >> Self.numMoveBits)
                range = bound
                try normalise()
                return 0
            }
            probs[index] -= UInt16(UInt32(probs[index]) >> Self.numMoveBits)
            code &-= bound
            range &-= bound
            try normalise()
            return 1
        }

        private mutating func directBits(_ count: Int) throws -> Int {
            var result = 0
            for _ in 0 ..< count {
                range >>= 1
                code &-= range
                let t = 0 &- (code >> 31)
                code &+= range & t
                result = (result << 1) &+ Int(bitPattern: UInt(t &+ 1))
                try normalise()
            }
            return result
        }

        private mutating func bitTree(_ offset: Int, bits: Int) throws -> Int {
            var m = 1
            for _ in 0 ..< bits { m = (m << 1) + (try bit(offset + m)) }
            return m - (1 << bits)
        }

        private mutating func bitTreeReversed(_ offset: Int, bits: Int) throws -> Int {
            var m = 1
            var symbol = 0
            for i in 0 ..< bits {
                let b = try bit(offset + m)
                m = (m << 1) + b
                symbol |= b << i
            }
            return symbol
        }

        // MARK: Symbols

        private mutating func literal() throws {
            let previous = out.isEmpty ? 0 : Int(out[out.count - 1])
            let positionMask = (out.count & ((1 << lp) - 1)) << lc
            let offset = Offset.literal + 0x300 * (positionMask + (previous >> (8 - lc)))

            var symbol = 1
            if state >= 7 {
                // After a match, a literal is coded against the byte that would
                // have been copied, for as long as the two agree.
                guard rep0 < out.count else { throw LZMAError.corrupt }
                var matched = Int(out[out.count - rep0 - 1])
                repeat {
                    let matchBit = (matched >> 7) & 1
                    matched = (matched << 1) & 0xFF
                    let b = try bit(offset + ((1 + matchBit) << 8) + symbol)
                    symbol = (symbol << 1) | b
                    if matchBit != b { break }
                } while symbol < 0x100
            }
            while symbol < 0x100 {
                symbol = (symbol << 1) | (try bit(offset + symbol))
            }

            out.append(UInt8(symbol & 0xFF))
            state = state < 4 ? 0 : (state < 10 ? state - 3 : state - 6)
        }

        /// Returns -1 for the end-of-stream marker.
        private mutating func distance(length: Int) throws -> Int {
            let lengthState = min(length - 2, 3)
            let slot = try bitTree(Offset.posSlot + (lengthState << 6), bits: 6)
            if slot < 4 { return slot }

            let direct = (slot >> 1) - 1
            var value = (2 | (slot & 1)) << direct
            if slot < 14 {
                value += try bitTreeReversed(Offset.specPos + value - slot - 1, bits: direct)
            } else {
                value += (try directBits(direct - 4)) << 4
                value += try bitTreeReversed(Offset.align, bits: 4)
                if value == 0xFFFF_FFFF { return -1 }
            }
            return value
        }

        private mutating func length(at base: Int, posState: Int) throws -> Int {
            if try bit(base + Len.choice) == 0 {
                return try bitTree(base + Len.low + (posState << 3), bits: 3)
            }
            if try bit(base + Len.choice2) == 0 {
                return 8 + (try bitTree(base + Len.mid + (posState << 3), bits: 3))
            }
            return 16 + (try bitTree(base + Len.high, bits: 8))
        }
    }
}
