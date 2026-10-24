import Foundation

/// Sizes for display.
///
/// The point of it is the zero. `ByteCountFormatter` renders 0 as "Zero KB",
/// which reads as a measurement, and in this app it never is one: a folder
/// that is still filling, or a volume that declines to say how much room is
/// left, both come back as 0. Nothing is a better answer than a wrong number,
/// and "Estimating…" is a better answer than nothing when the row would
/// otherwise change height under the reader.
enum ByteText {

    /// A formatted size, or nil when there is nothing worth showing.
    static func size(_ bytes: Int64?) -> String? {
        guard let bytes, bytes > 0 else { return nil }
        let formatter = ByteCountFormatter()
        formatter.countStyle = .file
        return formatter.string(fromByteCount: bytes)
    }

    /// The same, shortened for places a long string will not fit.
    static func compact(_ bytes: Int64?) -> String? {
        guard let bytes, bytes > 0 else { return nil }
        let formatter = ByteCountFormatter()
        formatter.countStyle = .file
        formatter.allowedUnits = [.useGB, .useMB]
        return formatter.string(fromByteCount: bytes)
    }
}
