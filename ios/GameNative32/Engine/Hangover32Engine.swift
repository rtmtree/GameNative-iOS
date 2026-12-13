import AVFoundation
import Combine
import UIKit

/// One run of a game on the engine, everything decided before it starts.
struct EngineRun {
    let title: String
    /// The program to start, inside `root`.
    let exe: URL
    /// The guest's C:\game: the game's install folder.
    let root: URL
    /// The guest's Documents for the engine's own bookkeeping. With `HG32_DRIVE_C` the
    /// game's saves go to drive_c, not here.
    let docs: URL
    let commandLine: String
    /// Set in this process right before the run; every key in `Hangover32Engine.ownedKeys`
    /// that is not here is cleared, so nothing carries over from the last game.
    let environment: [String: String]
}

/// The Hangover 32-bit engine, run in this process (Vendor/HangoverNative.xcframework).
///
/// Ported from VNHub's native player (RTMHub-iOS GameReady/Hangover32Player.swift). The
/// engine rasterises into an RGBA8 frame it publishes at every Present, so showing it is a
/// bitmap per display-link tick; audio is the XAudio2 shim's mixed timeline, drained into an
/// AVAudioSourceNode.
///
/// Threading: the engine owns a worker thread and runs to completion there. The display link
/// runs on the main thread and reads the frame the engine published at Present, so it never
/// sees a half-drawn image.
final class Hangover32Engine: ObservableObject {
    static let shared = Hangover32Engine()

    /// Every environment variable a run may set. The engine is process-global and reads
    /// `getenv`, so a key one game set and the next does not would otherwise leak into it.
    static let ownedKeys = [
        "HG32_DRIVE_C", "HG32_USER", "HG32_SYSDIR", "HG32_RUNTIME_SYSDIR", "HGW_NLSDIR", "HG32_PREFIX",
        "HG32_NTDLL", "HG32_KERNELBASE", "HG32_WINE_GDI", "HG32_WINE_USER",
        "HG_STEAM_APPID", "HG_STEAM_ID", "HG_STEAM_OWNED", "HG_STEAM_LANG", "HG_STEAM_PERSONA",
        "HG_STEAM_TICKET", "STEAM_OWNERSHIP_TICKET", "HG_STEAM_DIR",
    ]

    @Published var statusLine = "starting…"
    @Published var failure: String?
    @Published var frameCount: UInt32 = 0
    @Published var renderer = ""
    @Published var progress = ""
    @Published var busy = false
    /// The guest's own resolution: a click has to be posted in ITS coordinates.
    @Published var frameW: UInt32 = 0
    @Published var frameH: UInt32 = 0
    @Published private(set) var running = false

    /// Called on the main thread once a run has returned from the engine: its files are
    /// closed and on disk, so whatever reads them afterwards (achievements, cloud saves)
    /// sees the finished state.
    var onRunEnded: (() -> Void)?

    private var progT0: CFAbsoluteTime = 0
    private var progI0: UInt64 = 0
    private var lastLiveAt: CFAbsoluteTime = 0
    private var lastFrameAt: CFAbsoluteTime = 0
    private var lastSampleAt: CFAbsoluteTime = 0
    private var lastBusyCheck: CFAbsoluteTime = 0
    private var audioEngine: AVAudioEngine?
    private var thread: Thread?
    private var displayLink: CADisplayLink?
    private weak var imageView: UIImageView?
    private var lastSerial: UInt64 = 0
    private var started = false
    /// One run at a time: the engine is process-global, so the next game waits for the last
    /// to hand it back rather than being dropped.
    private let engineGate = DispatchSemaphore(value: 1)
    private var runGeneration = 0
    /// The serial of the frame the previous run left in the engine, which must not be shown
    /// as this run's first picture.
    private var staleSerial: UInt64 = 0

    func start(_ run: EngineRun, into view: UIImageView) {
        imageView = view
        view.image = nil
        runGeneration &+= 1
        let generation = runGeneration
        if started { hangover32_stop() }
        var w: UInt32 = 0, h: UInt32 = 0, s0: UInt64 = 0
        staleSerial = hangover32_frame(&w, &h, &s0) != nil ? s0 : 0

        lastSerial = 0
        frameCount = 0
        progress = ""; progT0 = 0; progI0 = 0
        busy = false
        lastLiveAt = 0; lastFrameAt = 0; lastSampleAt = 0; lastBusyCheck = 0
        renderer = ""
        failure = nil
        statusLine = "starting…"
        running = true

        let link = CADisplayLink(target: self, selector: #selector(tick))
        link.add(to: .main, forMode: .common)
        displayLink = link

        let t = Thread { [weak self] in
            guard let self else { return }
            if self.engineGate.wait(timeout: .now() + 15) == .timedOut {
                DispatchQueue.main.async {
                    self.failure = "The last game has not stopped yet. Reopen the app and try again."
                    self.running = false
                }
                return
            }
            defer { self.engineGate.signal() }
            guard self.runGeneration == generation else {
                DispatchQueue.main.async { self.running = false }
                return
            }
            self.started = true
            self.engineMain(run)
        }
        // The guest has its own stacks, but the engine's own recursion (the PE loader walks
        // DLL dependency trees) runs on this one.
        t.stackSize = 8 << 20
        t.name = "hangover32"
        thread = t
        t.start()
    }

    /// Ends the game and hands the engine back. The run returns through its ordinary exit
    /// path shortly after, and `onRunEnded` fires then.
    func stop() {
        displayLink?.invalidate()
        displayLink = nil
        audioEngine?.stop()
        audioEngine = nil
        runGeneration &+= 1
        guard started else { return }
        hangover32_stop()
    }

    private func engineMain(_ run: EngineRun) {
        hangover_aot_set_enabled(1)
        for key in Self.ownedKeys where run.environment[key] == nil { unsetenv(key) }
        for (key, value) in run.environment { setenv(key, value, 1) }
        DispatchQueue.main.async { self.statusLine = "booting \(run.exe.lastPathComponent)…" }
        print("[gamenative32] run \(run.exe.path) in \(run.root.path): \(run.commandLine)")

        let rc = hangover32_run(run.exe.path, run.root.path, run.docs.path, run.commandLine, 0)
        started = false

        let status = String(cString: hangover32_status())
        let console = String(cString: hangover32_console())
        let frames = hangover32_frames()
        DispatchQueue.main.async {
            self.statusLine = status
            self.running = false
            if rc != 0 || frames == 0 {
                let said = HangoverLaunch.diagnosis(inConsole: console)
                self.failure = said.isEmpty ? status : "\(said.joined(separator: "\n"))\n\n\(status)"
            }
            self.onRunEnded?()
        }
    }

    /// Start pulling mixed audio out of the engine, once the engine has a rate to report.
    private func maybeStartAudio() {
        guard audioEngine == nil, hangover32_audio_rate() != 0 else { return }
        let rate = Double(hangover32_audio_rate())
        let engine = AVAudioEngine()
        guard let format = AVAudioFormat(standardFormatWithSampleRate: rate, channels: 2) else { return }
        let src = AVAudioSourceNode { _, _, frameCount, audioBufferList -> OSStatus in
            let abl = UnsafeMutableAudioBufferListPointer(audioBufferList)
            let n = Int(frameCount)
            // hangover32_audio_read zeroes what it could not fill, so an underrun is silence
            // rather than the previous buffer repeating.
            var pcm = [Int16](repeating: 0, count: n * 2)
            pcm.withUnsafeMutableBufferPointer { buf in
                _ = hangover32_audio_read(buf.baseAddress, UInt32(n))
            }
            let left = abl[0].mData!.assumingMemoryBound(to: Float.self)
            let right = abl.count > 1 ? abl[1].mData!.assumingMemoryBound(to: Float.self) : left
            for i in 0..<n {
                left[i] = Float(pcm[i * 2]) / 32768.0
                right[i] = Float(pcm[i * 2 + 1]) / 32768.0
            }
            return noErr
        }
        engine.attach(src)
        engine.connect(src, to: engine.mainMixerNode, format: format)
        do {
            try AVAudioSession.sharedInstance().setCategory(.playback, mode: .default)
            try AVAudioSession.sharedInstance().setActive(true)
            try engine.start()
            audioEngine = engine
        } catch {
            // Best-effort: the game plays silent rather than not at all.
        }
    }

    /// "12.3 G executed · 58 MIPS" while the guest boots, before its first frame.
    private func updateProgress() {
        guard frameCount == 0 else { return }
        let now = CFAbsoluteTimeGetCurrent()
        if progT0 != 0 && now - progT0 < 1.0 { return }
        let ins = UInt64(hangover32_instructions_live())
        var parts: [String] = []
        if ins >= 1_000_000_000 {
            parts.append(String(format: "%.1f G executed", Double(ins) / 1e9))
        } else if ins >= 1_000_000 {
            parts.append("\(ins / 1_000_000) M executed")
        }
        if progT0 != 0 && ins >= progI0 {
            parts.append(String(format: "%.0f MIPS", Double(ins - progI0) / (now - progT0) / 1e6))
        }
        progress = parts.joined(separator: "  ·  ")
        progT0 = now
        progI0 = ins
    }

    /// The "working" badge over a still picture: no frame, or no change in the picture,
    /// for a second and a half.
    private func updateBusy() {
        guard frameCount > 0 else { return }
        let now = CFAbsoluteTimeGetCurrent()
        if now - lastBusyCheck < 0.25 { return }
        lastBusyCheck = now
        if lastLiveAt == 0 { lastLiveAt = now }
        if lastFrameAt == 0 { lastFrameAt = now }
        let on = now - lastLiveAt > 1.5 || now - lastFrameAt > 1.5
        if on != busy { busy = on }
    }

    private func sampleFrame(_ bits: UnsafeRawPointer, w: UInt32, h: UInt32) {
        let now = CFAbsoluteTimeGetCurrent()
        lastFrameAt = now
        if now - lastSampleAt < 0.2 { return }
        lastSampleAt = now
        let p = bits.assumingMemoryBound(to: UInt8.self)
        var lo = 255, hi = 0
        for gy in 0..<18 {
            let y = (Int(h) * (2 * gy + 1)) / 36
            for gx in 0..<32 {
                let x = (Int(w) * (2 * gx + 1)) / 64
                let o = (y * Int(w) + x) * 4
                let luma = (Int(p[o]) * 299 + Int(p[o + 1]) * 587 + Int(p[o + 2]) * 114) / 1000
                lo = min(lo, luma)
                hi = max(hi, luma)
            }
        }
        if hi - lo > 24 { lastLiveAt = now }
    }

    #if DEBUG
    /// `-HGTapAt "sec:x,y;sec:x,y"`: taps at guest pixels that many seconds after the first
    /// frame, as a finger's tap does; and every 5 s the frame on screen is saved to
    /// Documents/gamenative32-frame.png, so a test run can be looked at from a Mac.
    private var dbgFirstFrameAt: CFAbsoluteTime = 0
    private var dbgLastDump: CFAbsoluteTime = 0
    private var dbgTaps: [(Double, Int32, Int32)]?
    private func debugAfterFrame(_ cg: CGImage) {
        let now = CFAbsoluteTimeGetCurrent()
        if dbgFirstFrameAt == 0 { dbgFirstFrameAt = now }
        if now - dbgLastDump >= 5 {
            dbgLastDump = now
            let docs = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0]
            if let png = UIImage(cgImage: cg).pngData() {
                try? png.write(to: docs.appendingPathComponent("gamenative32-frame.png"))
            }
        }
        if dbgTaps == nil {
            dbgTaps = (UserDefaults.standard.string(forKey: "HGTapAt") ?? "")
                .split(separator: ";").compactMap { item in
                    let p = item.split(separator: ":")
                    guard p.count == 2, let t = Double(p[0]) else { return nil }
                    let xy = p[1].split(separator: ",").compactMap { Int32($0) }
                    return xy.count == 2 ? (t, xy[0], xy[1]) : nil
                }
        }
        while let first = dbgTaps?.first, now - dbgFirstFrameAt >= first.0 {
            dbgTaps?.removeFirst()
            let (_, x, y) = first
            print("[gamenative32] HGTapAt: tap at \(x),\(y)")
            hangover32_click(x, y, 1)
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.08) { hangover32_click(x, y, 0) }
        }
    }
    #endif

    @objc private func tick() {
        maybeStartAudio()
        updateProgress()
        updateBusy()
        var w: UInt32 = 0, h: UInt32 = 0, serial: UInt64 = 0
        guard let bits = hangover32_frame(&w, &h, &serial),
              w > 0, h > 0, serial != lastSerial, serial != staleSerial else { return }
        staleSerial = 0
        lastSerial = serial
        frameCount = hangover32_frames()
        let reported = String(cString: hangover32_renderer())
        if renderer != reported { renderer = reported }
        if frameW != w { frameW = w }
        if frameH != h { frameH = h }
        sampleFrame(UnsafeRawPointer(bits), w: w, h: h)

        let bytes = Int(w) * Int(h) * 4
        guard let provider = CGDataProvider(dataInfo: nil, data: bits, size: bytes,
                                            releaseData: { _, _, _ in }) else { return }
        // The engine's framebuffer is RGBA8, top-left origin: what CGImage wants, so this is
        // a wrap rather than a conversion.
        let info = CGBitmapInfo(rawValue: CGImageAlphaInfo.noneSkipLast.rawValue)
        guard let cg = CGImage(width: Int(w), height: Int(h), bitsPerComponent: 8, bitsPerPixel: 32,
                               bytesPerRow: Int(w) * 4, space: CGColorSpaceCreateDeviceRGB(),
                               bitmapInfo: info, provider: provider, decode: nil,
                               shouldInterpolate: false, intent: .defaultIntent) else { return }
        imageView?.image = UIImage(cgImage: cg)
        #if DEBUG
        debugAfterFrame(cg)
        #endif
    }
}
