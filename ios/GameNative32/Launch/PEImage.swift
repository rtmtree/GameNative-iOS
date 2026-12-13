import Foundation

/// Just enough of a Windows executable's header to know what CPU it is for.
nonisolated enum PEImage {
    enum Machine { case i386, amd64, other }

    /// The image's machine, or nil when the file is not a PE image.
    static func machine(of url: URL) -> Machine? {
        guard let h = try? FileHandle(forReadingFrom: url) else { return nil }
        defer { try? h.close() }
        guard let dos = try? h.read(upToCount: 0x40), dos.count == 0x40, dos[0] == 0x4D, dos[1] == 0x5A else { return nil }
        let lfanew = UInt64(dos[0x3C]) | UInt64(dos[0x3D]) << 8 | UInt64(dos[0x3E]) << 16 | UInt64(dos[0x3F]) << 24
        guard lfanew < 64 << 20, (try? h.seek(toOffset: lfanew)) != nil,
              let nt = try? h.read(upToCount: 6), nt.count == 6,
              nt[0] == 0x50, nt[1] == 0x45, nt[2] == 0, nt[3] == 0 else { return nil }
        switch UInt16(nt[4]) | UInt16(nt[5]) << 8 {
        case 0x014C: return .i386
        case 0x8664: return .amd64
        default: return .other
        }
    }

    /// `relative` under `folder`, matching each component without regard to case, as Windows
    /// does: a store's launch entry and the files on disk do not always agree on case.
    static func resolve(_ relative: String, in folder: URL) -> URL? {
        let fm = FileManager.default
        var url = folder
        for comp in relative.split(whereSeparator: { $0 == "/" || $0 == "\\" }).map(String.init) where comp != "." {
            let direct = url.appendingPathComponent(comp)
            if fm.fileExists(atPath: direct.path) { url = direct; continue }
            guard let match = (try? fm.contentsOfDirectory(atPath: url.path))?
                .first(where: { $0.caseInsensitiveCompare(comp) == .orderedSame }) else { return nil }
            url = url.appendingPathComponent(match)
        }
        return url
    }
}
