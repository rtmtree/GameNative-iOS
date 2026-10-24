import Foundation

/// How fast a download is going, and how much longer it has.
///
/// `nonisolated` for the same reason as the rest of the download path: it is
/// read and written on `SteamDownloader`'s executor, not the main actor, and
/// inheriting the target's `@MainActor` default would drag the whole chunk loop
/// back onto the main thread.
///
/// The naive estimate — total bytes over elapsed time — is wrong in the way
/// that matters most, because it averages in the beginning of the download
/// forever. A transfer that starts slowly and then speeds up reads as slow for
/// minutes after it stopped being slow, and one that stalls at the end keeps
/// quoting the speed it managed an hour ago.
///
/// An instantaneous rate is no better: chunks arrive in bursts of up to
/// `SteamDownloader.chunksInFlight`, so a number taken between two arrivals
/// reads as zero and one taken across an arrival reads as a megabyte in no time
/// at all.
///
/// So this keeps the last `window` seconds of readings and divides the bytes
/// across them by the time across them. Steady enough to put on screen, and it
/// still follows the link down within a few seconds when the link drops.
nonisolated struct DownloadSpeedometer {

    /// How far back the average reaches.
    ///
    /// Ten seconds is long enough to swallow a burst of thirty-two chunks and
    /// short enough that the estimate answers to what is happening now.
    static let window: TimeInterval = 10

    /// How much has to be in hand before the estimate is worth showing.
    ///
    /// An estimate from the first quarter-second of a download is a number made
    /// up out of one burst, and showing "4 seconds left" on a 13 GB game and
    /// then replacing it with "2 hours" is worse than showing nothing.
    static let settling: TimeInterval = 2

    /// Readings, oldest first: a total-bytes-done and when it was taken.
    private var readings: [(at: Date, done: Int64)] = []

    init() {}

    /// Records how much of the download is finished, now.
    ///
    /// `done` is cumulative rather than a delta, so a caller that skips a
    /// reading — which the progress throttle does constantly — loses nothing.
    mutating func record(_ done: Int64, at now: Date = Date()) {
        readings.append((now, done))
        // Drop a reading only when the one after it is still older than the
        // window, so the span stays as wide as the window rather than
        // collapsing to whatever arrived most recently.
        let cutoff = now.addingTimeInterval(-Self.window)
        while readings.count > 2, readings[1].at < cutoff {
            readings.removeFirst()
        }
    }

    /// Bytes a second across the window, or `nil` while it is still settling.
    ///
    /// Zero is a real answer, not a missing one: it means the download has
    /// moved nothing for the length of the window, which is worth being able
    /// to tell apart from having nothing to say yet.
    var bytesPerSecond: Double? {
        guard let first = readings.first, let last = readings.last else { return nil }
        let span = last.at.timeIntervalSince(first.at)
        guard span >= Self.settling else { return nil }
        let moved = last.done - first.done
        guard moved > 0 else { return 0 }
        return Double(moved) / span
    }

    /// How long the rest should take at the rate of the last `window` seconds.
    ///
    /// `nil` when there is nothing to say — too early, or stalled, in which
    /// case any number would be a lie rather than an estimate.
    func secondsRemaining(toGo remaining: Int64) -> TimeInterval? {
        guard remaining > 0 else { return 0 }
        guard let rate = bytesPerSecond, rate > 0 else { return nil }
        return Double(remaining) / rate
    }
}
