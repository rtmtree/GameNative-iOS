import Compression
import Foundation

/// `GOGManifestParser.decompressManifest`: GOG serves manifests as zlib or gzip, or plain.
/// Apple's `COMPRESSION_ZLIB` is raw DEFLATE, so the zlib and gzip wrappers are stripped first.
nonisolated enum Inflate {
    static func manifest(_ data: Data) -> Data {
        guard data.count >= 2 else { return data }
        let b0 = data[data.startIndex], b1 = data[data.startIndex + 1]
        if b0 == 0x1F && b1 == 0x8B, let body = gzipBody(data), let out = raw(body) { return out }
        if b0 == 0x78 && [0x01, 0x5E, 0x9C, 0xDA].contains(b1), let out = raw(data.dropFirst(2)) { return out }
        return data
    }

    /// Inflates raw DEFLATE, growing the buffer until the stream ends.
    static func raw(_ data: Data) -> Data? {
        guard !data.isEmpty else { return nil }
        let input = Data(data)
        var stream = compression_stream(dst_ptr: UnsafeMutablePointer<UInt8>(bitPattern: 1)!, dst_size: 0,
                                        src_ptr: UnsafePointer<UInt8>(bitPattern: 1)!, src_size: 0, state: nil)
        guard compression_stream_init(&stream, COMPRESSION_STREAM_DECODE, COMPRESSION_ZLIB) == COMPRESSION_STATUS_OK
        else { return nil }
        defer { compression_stream_destroy(&stream) }

        var output = Data()
        let chunk = 1 << 20
        let buffer = UnsafeMutablePointer<UInt8>.allocate(capacity: chunk)
        defer { buffer.deallocate() }
        return input.withUnsafeBytes { (source: UnsafeRawBufferPointer) -> Data? in
            stream.src_ptr = source.bindMemory(to: UInt8.self).baseAddress!
            stream.src_size = source.count
            while true {
                stream.dst_ptr = buffer
                stream.dst_size = chunk
                let status = compression_stream_process(&stream, Int32(COMPRESSION_STREAM_FINALIZE.rawValue))
                output.append(buffer, count: chunk - stream.dst_size)
                switch status {
                case COMPRESSION_STATUS_END: return output
                case COMPRESSION_STATUS_OK: continue
                default: return output.isEmpty ? nil : output
                }
            }
        }
    }

    /// The DEFLATE body of a gzip member (RFC 1952 header fields skipped).
    private static func gzipBody(_ data: Data) -> Data? {
        let bytes = [UInt8](data)
        guard bytes.count > 18 else { return nil }
        let flags = bytes[3]
        var index = 10
        if flags & 0x04 != 0, index + 2 <= bytes.count {
            index += 2 + Int(bytes[index]) + Int(bytes[index + 1]) << 8
        }
        if flags & 0x08 != 0 { while index < bytes.count, bytes[index] != 0 { index += 1 }; index += 1 }
        if flags & 0x10 != 0 { while index < bytes.count, bytes[index] != 0 { index += 1 }; index += 1 }
        if flags & 0x02 != 0 { index += 2 }
        guard index < bytes.count - 8 else { return nil }
        return Data(bytes[index..<(bytes.count - 8)])
    }
}
