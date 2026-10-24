import Foundation

/// Just enough protobuf to talk to Steam.
///
/// Steam's client protocol is protobuf over its own framing, and there is no
/// Swift port of SteamKit to lean on (STEAM_LIBRARY_PLAN.md §2C). Pulling in a
/// full protobuf runtime and a code generator for the handful of messages the
/// download path needs would be more moving parts than the wire format itself:
/// it is four wire types and a varint.
///
/// Only what is used is implemented. Anything unrecognised is skipped rather
/// than rejected — Steam adds fields, and a message with an unknown field in it
/// is still a message we can read.
nonisolated enum ProtoWire {

    /// Little-endian assembly by hand: `loadUnaligned` is iOS 16, the app
    /// targets 15, and these buffers are never guaranteed to be aligned anyway.
    static func littleEndian(_ data: Data, count: Int) -> UInt64 {
        var value: UInt64 = 0
        for offset in 0 ..< min(count, data.count) {
            value |= UInt64(data[data.startIndex + offset]) << (8 * UInt64(offset))
        }
        return value
    }

    static func littleEndian64(_ data: Data) -> UInt64 { littleEndian(data, count: 8) }
    static func littleEndian32(_ data: Data) -> UInt32 { UInt32(truncatingIfNeeded: littleEndian(data, count: 4)) }

    enum WireType: UInt8 {
        case varint = 0
        case fixed64 = 1
        case lengthDelimited = 2
        case fixed32 = 5
    }

    // MARK: - Writing

    struct Writer {
        private(set) var data = Data()

        mutating func varint(_ field: Int, _ value: UInt64) {
            guard value != 0 else { return }   // proto3-style: skip defaults
            tag(field, .varint)
            appendVarint(value)
        }

        mutating func bool(_ field: Int, _ value: Bool) {
            guard value else { return }
            tag(field, .varint)
            appendVarint(1)
        }

        mutating func fixed32(_ field: Int, _ value: UInt32) {
            guard value != 0 else { return }
            tag(field, .fixed32)
            withUnsafeBytes(of: value.littleEndian) { data.append(contentsOf: $0) }
        }

        mutating func fixed64(_ field: Int, _ value: UInt64) {
            guard value != 0 else { return }
            tag(field, .fixed64)
            withUnsafeBytes(of: value.littleEndian) { data.append(contentsOf: $0) }
        }

        mutating func string(_ field: Int, _ value: String?) {
            guard let value, !value.isEmpty else { return }
            bytes(field, Data(value.utf8))
        }

        mutating func bytes(_ field: Int, _ value: Data?) {
            guard let value, !value.isEmpty else { return }
            tag(field, .lengthDelimited)
            appendVarint(UInt64(value.count))
            data.append(value)
        }

        /// A field whose value is another message.
        mutating func message(_ field: Int, _ value: Data) {
            bytes(field, value)
        }

        /// Writes a field even when its value is the type's default. Needed
        /// where Steam distinguishes "absent" from "zero".
        mutating func varintAlways(_ field: Int, _ value: UInt64) {
            tag(field, .varint)
            appendVarint(value)
        }

        private mutating func tag(_ field: Int, _ type: WireType) {
            appendVarint(UInt64(field) << 3 | UInt64(type.rawValue))
        }

        private mutating func appendVarint(_ value: UInt64) {
            var v = value
            repeat {
                var byte = UInt8(v & 0x7F)
                v >>= 7
                if v != 0 { byte |= 0x80 }
                data.append(byte)
            } while v != 0
        }
    }

    // MARK: - Reading

    enum Value {
        case varint(UInt64)
        case fixed64(UInt64)
        case fixed32(UInt32)
        case bytes(Data)

        var uint: UInt64 {
            switch self {
            case .varint(let v), .fixed64(let v): return v
            case .fixed32(let v): return UInt64(v)
            case .bytes: return 0
            }
        }

        /// Protobuf `int32` is a varint, and a negative one is sign-extended to
        /// 64 bits — reading it as unsigned turns -1 into 18446744073709551615.
        var int: Int64 {
            switch self {
            case .varint(let v), .fixed64(let v): return Int64(bitPattern: v)
            case .fixed32(let v): return Int64(Int32(bitPattern: v))
            case .bytes: return 0
            }
        }

        var data: Data {
            if case .bytes(let d) = self { return d }
            return Data()
        }

        var string: String {
            String(data: data, encoding: .utf8) ?? ""
        }
    }

    struct Reader {
        private let data: Data
        private var index: Int

        init(_ data: Data) {
            self.data = data
            self.index = data.startIndex
        }

        var isAtEnd: Bool { index >= data.endIndex }

        /// The next field, or nil at the end — or on anything malformed, which
        /// is treated as the end rather than as a thrown error: a truncated
        /// message is worth what was read out of it.
        mutating func next() -> (field: Int, value: Value)? {
            guard let key = readVarint() else { return nil }
            let field = Int(key >> 3)
            guard field > 0, let type = WireType(rawValue: UInt8(key & 0x7)) else { return nil }

            switch type {
            case .varint:
                guard let v = readVarint() else { return nil }
                return (field, .varint(v))
            case .fixed64:
                guard let v = read(8) else { return nil }
                return (field, .fixed64(ProtoWire.littleEndian64(v)))
            case .fixed32:
                guard let v = read(4) else { return nil }
                return (field, .fixed32(UInt32(truncatingIfNeeded: ProtoWire.littleEndian(v, count: 4))))
            case .lengthDelimited:
                guard let length = readVarint(), let v = read(Int(length)) else { return nil }
                return (field, .bytes(v))
            }
        }

        private mutating func readVarint() -> UInt64? {
            var result: UInt64 = 0
            var shift: UInt64 = 0
            while index < data.endIndex {
                let byte = data[index]
                index += 1
                result |= UInt64(byte & 0x7F) << shift
                if byte & 0x80 == 0 { return result }
                shift += 7
                if shift > 63 { return nil }
            }
            return nil
        }

        private mutating func read(_ count: Int) -> Data? {
            guard count >= 0, data.endIndex - index >= count else { return nil }
            let slice = data[index ..< index + count]
            index += count
            return Data(slice)
        }
    }
}
