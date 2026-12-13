import Foundation
import WebKit
import QuartzCore
import AVFoundation

/// `hgu://` -- VNHub's (RTMHub-iOS), serving GameNative32's EngineWebServer.
///
/// The page <-> app transport of the split-unit build
/// (hangover-RTM `split-unit-build.md`, S1). The engine's worker reaches the
/// app through synchronous XHR; over loopback HTTP each call cost ~2-4 ms on
/// the phone (pcsx2's measurement: 1.9 ms round trip, 0.6 GB/s), over a
/// `WKURLSchemeHandler` ~0.16 ms and 2.6-3.7 GB/s. The routes are the hot
/// ones, served by the same code as the loopback server's:
///
///   POST hgu://h/gstore/<id>             one 64 KB granule      -> 204
///   POST hgu://h/gstore/batch?g=a,b,...  granules back to back  -> 204
///   GET  hgu://h/gstore/<id>             a stored granule       -> 200 | 404
///   GET  hgu://h/g32/<rel>?from=&to=     a game file's bytes    -> 200 | 404
///
/// The page is cross-origin isolated (COOP/COEP), so every answer carries
/// CORS and CORP headers. Work runs off the main thread; WebKit's task
/// callbacks are answered on it.
final class HangoverSchemeHandler: NSObject, WKURLSchemeHandler {
    static let scheme = "hgu"

    private let work = DispatchQueue(label: "hangover.hgu", qos: .userInitiated, attributes: .concurrent)
    private let lock = NSLock()
    private var stopped = Set<ObjectIdentifier>()

    func webView(_ webView: WKWebView, start task: WKURLSchemeTask) {
        let req = task.request
        let method = req.httpMethod ?? "GET"
        let body = req.httpBody ?? req.httpBodyStream.map(Self.readAll)
        let id = ObjectIdentifier(task)
        let t0 = CACurrentMediaTime()
        work.async {
            let t1 = CACurrentMediaTime()
            let (status, data) = Self.answer(method: method, url: req.url, body: body)
            let t2 = CACurrentMediaTime()
            DispatchQueue.main.async {
                // Where a slow round trip spent its time in the app (the
                // worker logs it beside a fault-back over 200 ms): waiting
                // for the work queue, the answer itself, waiting for main.
                let t3 = CACurrentMediaTime()
                let timing = String(format: "queue=%.1f,work=%.1f,main=%.1f",
                                    (t1 - t0) * 1000, (t2 - t1) * 1000, (t3 - t2) * 1000)
                self.lock.lock()
                let gone = self.stopped.remove(id) != nil
                self.lock.unlock()
                if gone { return }
                let headers = ["Access-Control-Allow-Origin": "*",
                               "Access-Control-Allow-Methods": "GET, POST, OPTIONS",
                               "Access-Control-Allow-Headers": "*",
                               "Cross-Origin-Resource-Policy": "cross-origin",
                               "Content-Type": "application/octet-stream",
                               "Content-Length": String(data.count),
                               "Cache-Control": "no-store",
                               "X-Hg-Ms": timing,
                               "Access-Control-Expose-Headers": "X-Hg-Ms"]
                let resp = HTTPURLResponse(url: req.url ?? URL(string: "hgu://h/")!, statusCode: status,
                                           httpVersion: "HTTP/1.1", headerFields: headers)!
                task.didReceive(resp)
                if !data.isEmpty { task.didReceive(data) }
                task.didFinish()
            }
        }
    }

    func webView(_ webView: WKWebView, stop task: WKURLSchemeTask) {
        lock.lock(); stopped.insert(ObjectIdentifier(task)); lock.unlock()
    }

    nonisolated private static func answer(method: String, url: URL?, body: Data?) -> (Int, Data) {
        guard let url else { return (400, Data()) }
        if method == "OPTIONS" { return (204, Data()) }
        let server = EngineWebServer.shared
        let path = url.path                          // percent-decoded
        let query = URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems ?? []
        func q(_ k: String) -> String? { query.first { $0.name == k }?.value }
        // Hybrid: the engine's GL command stream, to the replayer under the
        // page (HybridGLView.swift; hangover-RTM fast-core-64bit-hybrid.md F2).
        if path == "/gl" { return GLStreamSink.shared.execute(body ?? Data()) }
        if path == "/glblob" {
            let id = q("id").flatMap(UInt32.init) ?? 0
            return (GLStreamSink.shared.putBlob(id: id, body ?? Data()), Data())
        }
        if path.hasPrefix("/gstore/") {
            let tail = String(path.dropFirst("/gstore/".count))
            if method == "POST" {
                let ids: [Int] = tail == "batch"
                    ? (q("g") ?? "").split(separator: ",").compactMap { Int($0) }
                    : Int(tail).map { [$0] } ?? []
                return server.granulePut(ids: ids, body: body ?? Data()) ? (204, Data()) : (507, Data())
            }
            guard let id = Int(tail), let d = server.granuleGet(id: id) else { return (404, Data()) }
            return (200, d)
        }
        if path == "/vframe" {
            // The media unit (hangover-RTM split-unit-build.md S6): frame n of
            // a game movie, decoded here, as NV12 at w x h.
            guard let rel = q("p"), !rel.contains(".."),
                  let n = q("n").flatMap(Int.init), let w = q("w").flatMap(Int.init), let h = q("h").flatMap(Int.init),
                  let url = server.fileURL(rel: rel),
                  let d = VideoFrameServer.shared.frameNV12(url: url, index: n, width: w, height: h)
            else { return (404, Data()) }
            return (200, d)
        }
        if path == "/aframe" {
            // ... and its sound: 1024-frame block n as interleaved float32.
            guard let rel = q("p"), !rel.contains(".."),
                  let n = q("n").flatMap(Int.init), let rate = q("rate").flatMap(Int.init), let ch = q("ch").flatMap(Int.init),
                  let url = server.fileURL(rel: rel),
                  let d = AudioBlockServer.shared.blockF32(url: url, index: n, rate: rate, channels: ch)
            else { return (404, Data()) }
            return (200, d)
        }
        if path.hasPrefix("/g32/") {
            let rel = String(path.dropFirst("/g32/".count))
            guard !rel.contains("..") else { return (404, Data()) }
            // A range (the lazy FS, 1 MB at a time) or the whole file (the
            // worker preloads Documents/ that way).
            if let f = q("from").flatMap(UInt64.init), let t = q("to").flatMap(UInt64.init) {
                guard let d = server.g32Range(rel: rel, from: f, to: t) else { return (404, Data()) }
                return (200, d)
            }
            guard let d = server.g32Whole(rel: rel) else { return (404, Data()) }
            return (200, d)
        }
        return (404, Data())
    }

    nonisolated private static func readAll(_ stream: InputStream) -> Data {
        var out = Data()
        stream.open(); defer { stream.close() }
        var buf = [UInt8](repeating: 0, count: 1 << 16)
        while stream.hasBytesAvailable {
            let n = stream.read(&buf, maxLength: buf.count)
            if n <= 0 { break }
            out.append(buf, count: n)
        }
        return out
    }
}

/// Decodes a game's movie for the wasm player (AVFoundation: hardware H.264),
/// one reader per file, read in order; an earlier frame -- or a jump of more
/// than two seconds -- restarts the reader at that time. The scheme
/// handler's queue is concurrent, so one lock guards it all.
nonisolated final class VideoFrameServer: @unchecked Sendable {
    static let shared = VideoFrameServer()
    private let lock = NSLock()
    private struct Movie {
        let asset: AVURLAsset
        let track: AVAssetTrack
        var reader: AVAssetReader?
        var output: AVAssetReaderTrackOutput?
        var next = 0
        let fps: Double
    }
    private var movies: [URL: Movie] = [:]

    func frameNV12(url: URL, index: Int, width: Int, height: Int) -> Data? {
        lock.lock(); defer { lock.unlock() }
        if movies[url] == nil {
            var opts: [String: Any] = [:]
            // Unity names its movies .resource: say what the bytes are.
            if #available(iOS 17.0, *) { opts[AVURLAssetOverrideMIMETypeKey] = "video/mp4" }
            let asset = AVURLAsset(url: url, options: opts)
            guard let track = asset.tracks(withMediaType: .video).first else { return nil }
            let fps = track.nominalFrameRate > 0 ? Double(track.nominalFrameRate) : 30
            movies[url] = Movie(asset: asset, track: track, fps: fps)
        }
        guard var m = movies[url] else { return nil }
        defer { movies[url] = m }
        if m.reader == nil || index < m.next || Double(index - m.next) > 2 * m.fps {
            m.reader?.cancelReading()
            guard let r = try? AVAssetReader(asset: m.asset) else { return nil }
            let o = AVAssetReaderTrackOutput(track: m.track, outputSettings: [
                kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange])
            o.alwaysCopiesSampleData = false
            guard r.canAdd(o) else { return nil }
            r.add(o)
            if index > 0 {
                r.timeRange = CMTimeRange(start: CMTime(seconds: Double(index) / m.fps, preferredTimescale: 600000),
                                          duration: .positiveInfinity)
            }
            guard r.startReading() else { return nil }
            m.reader = r; m.output = o; m.next = index
        }
        var sample: CMSampleBuffer?
        while m.next <= index {
            guard let s = m.output?.copyNextSampleBuffer() else { return nil }
            sample = s
            m.next += 1
        }
        guard let sb = sample, let px = CMSampleBufferGetImageBuffer(sb),
              CVPixelBufferGetPlaneCount(px) == 2,
              CVPixelBufferLockBaseAddress(px, .readOnly) == kCVReturnSuccess else { return nil }
        defer { CVPixelBufferUnlockBaseAddress(px, .readOnly) }
        var out = Data(count: width * height * 3 / 2)
        out.withUnsafeMutableBytes { (dst: UnsafeMutableRawBufferPointer) in
            guard let base = dst.baseAddress else { return }
            let cw = min(width, CVPixelBufferGetWidthOfPlane(px, 0))
            if let y = CVPixelBufferGetBaseAddressOfPlane(px, 0) {
                let yp = CVPixelBufferGetBytesPerRowOfPlane(px, 0)
                for r in 0..<min(height, CVPixelBufferGetHeightOfPlane(px, 0)) {
                    memcpy(base + r * width, y + r * yp, cw)
                }
            }
            if let uv = CVPixelBufferGetBaseAddressOfPlane(px, 1) {
                let uvp = CVPixelBufferGetBytesPerRowOfPlane(px, 1)
                for r in 0..<min(height / 2, CVPixelBufferGetHeightOfPlane(px, 1)) {
                    memcpy(base + width * height + r * width, uv + r * uvp, cw)
                }
            }
        }
        return out
    }
}

/// A game movie's sound for the wasm player: AVAssetReader to interleaved
/// float32 at the rate and channel count the guest's reader announced, cut
/// into 1024-frame blocks. Read in order; behind the queue or more than two
/// seconds ahead of it restarts the reader there.
nonisolated final class AudioBlockServer: @unchecked Sendable {
    static let shared = AudioBlockServer()
    private let lock = NSLock()
    private final class Track {
        let asset: AVURLAsset
        let track: AVAssetTrack
        let rate: Int, channels: Int
        var reader: AVAssetReader?
        var output: AVAssetReaderTrackOutput?
        var fifo: [Float] = []
        var fifoStart = 0               // frame index of fifo[0]
        init(asset: AVURLAsset, track: AVAssetTrack, rate: Int, channels: Int) {
            self.asset = asset; self.track = track; self.rate = rate; self.channels = channels
        }
        func start(at frame: Int) -> Bool {
            reader?.cancelReading()
            guard let r = try? AVAssetReader(asset: asset) else { return false }
            let o = AVAssetReaderTrackOutput(track: track, outputSettings: [
                AVFormatIDKey: kAudioFormatLinearPCM, AVLinearPCMBitDepthKey: 32, AVLinearPCMIsFloatKey: true,
                AVLinearPCMIsBigEndianKey: false, AVLinearPCMIsNonInterleaved: false,
                AVSampleRateKey: rate, AVNumberOfChannelsKey: channels])
            guard r.canAdd(o) else { return false }
            r.add(o)
            if frame > 0 {
                r.timeRange = CMTimeRange(start: CMTime(value: CMTimeValue(frame), timescale: CMTimeScale(rate)), duration: .positiveInfinity)
            }
            guard r.startReading() else { return false }
            reader = r; output = o; fifo.removeAll(keepingCapacity: true); fifoStart = frame
            return true
        }
        func pull() -> Bool {
            guard let sb = output?.copyNextSampleBuffer() else { return false }
            if let bb = CMSampleBufferGetDataBuffer(sb) {
                let len = CMBlockBufferGetDataLength(bb) / 4
                if len > 0 {
                    let old = fifo.count
                    fifo.append(contentsOf: repeatElement(0, count: len))
                    fifo.withUnsafeMutableBufferPointer { p in
                        _ = CMBlockBufferCopyDataBytes(bb, atOffset: 0, dataLength: len * 4, destination: p.baseAddress! + old)
                    }
                }
            }
            return true
        }
    }
    private var tracks: [String: Track] = [:]

    func blockF32(url: URL, index: Int, rate: Int, channels: Int) -> Data? {
        lock.lock(); defer { lock.unlock() }
        let key = "\(url.path)|\(rate)|\(channels)"
        if tracks[key] == nil {
            var opts: [String: Any] = [:]
            if #available(iOS 17.0, *) { opts[AVURLAssetOverrideMIMETypeKey] = "video/mp4" }
            let asset = AVURLAsset(url: url, options: opts)
            guard let t = asset.tracks(withMediaType: .audio).first else { return nil }
            let tr = Track(asset: asset, track: t, rate: rate, channels: channels)
            guard tr.start(at: 0) else { return nil }
            tracks[key] = tr
        }
        guard let t = tracks[key] else { return nil }
        let ch = channels, first = index * 1024
        let have = t.fifoStart + t.fifo.count / ch
        if first < t.fifoStart || first > have + 2 * rate {
            guard t.start(at: first) else { return nil }
        }
        if first > t.fifoStart {
            let drop = min((first - t.fifoStart) * ch, t.fifo.count)
            t.fifo.removeFirst(drop)
            t.fifoStart += drop / ch
        }
        while t.fifo.count < 1024 * ch && t.pull() {}
        if t.fifo.isEmpty { return nil }
        var block = [Float](repeating: 0, count: 1024 * ch)
        let n = min(t.fifo.count, block.count)
        block.replaceSubrange(0..<n, with: t.fifo[0..<n])
        return block.withUnsafeBufferPointer { Data(buffer: $0) }
    }
}
