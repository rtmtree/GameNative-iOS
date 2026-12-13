import SwiftUI
import UIKit
import QuartzCore

/// Hybrid's screen (hangover-RTM fast-core-64bit-hybrid.md F2), as VNHub has it.
///
/// In the Hybrid engine the wasm player still runs the game in WKWebView --
/// the only place iOS lets an App Store app JIT -- but it draws nothing there.
/// Its GL calls arrive as a command stream on `hgu://h/gl`, and HangoverNative's
/// replayer (hangover_glstream.h) executes them on this view's GLES 3 layer.
/// The textures and render targets therefore live in THIS process, under the
/// app's memory budget, instead of being charged to WebContent -- whose 2 GB
/// per-process limit is what killed Fate/stay night REMASTERED's heavy scenes
/// in Experimental.
///
/// The web view sits on top, transparent, and keeps the input: the page
/// reports its canvas rectangle (`hgview`) and the frame is presented exactly
/// there, so a touch the page maps lands on what is drawn under it.
nonisolated final class GLStreamSink: @unchecked Sendable {
    static let shared = GLStreamSink()
    /// Held for a whole batch and by teardown: a stream is never destroyed
    /// under a batch. Only the scheme handler's queue and a background
    /// teardown take it -- never the main thread, because a batch can need the
    /// main thread (attaching the layer's storage).
    private let execLock = NSLock()
    /// Guards the pointer alone, briefly, for the main thread's calls.
    private let ptrLock = NSLock()
    private var stream: OpaquePointer?

    private var current: OpaquePointer? { ptrLock.lock(); defer { ptrLock.unlock() }; return stream }

    func attach(_ s: OpaquePointer?) {
        ptrLock.lock(); stream = s; ptrLock.unlock()
    }

    /// One `/gl` body; the scheme handler's answer.
    private var batches = 0
    func execute(_ body: Data) -> (Int, Data) {
        execLock.lock(); defer { execLock.unlock() }
        guard let s = current else { return (503, Data()) }
        batches += 1
        let t0 = CACurrentMediaTime()
        defer {
            let ms = (CACurrentMediaTime() - t0) * 1000
            if batches <= 3 || batches % 2000 == 0 || ms > 250 {
                print(String(format: "[hybrid] batch %d: %d bytes, %.1f ms", batches, body.count, ms))
            }
        }
        var reply: UnsafeMutableRawPointer?
        var len = 0
        let rc = body.withUnsafeBytes { raw in
            hangover_glstream_execute(s, raw.baseAddress, raw.count, &reply, &len)
        }
        defer { hangover_glstream_free(reply) }
        if rc != 0 { return (400, Data()) }
        guard let reply, len > 0 else { return (204, Data()) }
        return (200, Data(bytes: reply, count: len))
    }

    func putBlob(id: UInt32, _ body: Data) -> Int {
        execLock.lock(); defer { execLock.unlock() }
        guard let s = current else { return 503 }
        body.withUnsafeBytes { raw in hangover_glstream_put_blob(s, id, raw.baseAddress, raw.count) }
        return 204
    }

    // The main thread's calls: none of them waits on a batch.
    /// The page's canvas rectangle, in the web view's points: where the
    /// frame is drawn.
    private(set) var destination: CGRect?

    func setDestination(_ r: CGRect, scale: CGFloat) {
        destination = r
        guard let s = current else { return }
        hangover_glstream_dest(s, Float(r.minX), Float(r.minY), Float(r.width), Float(r.height), Float(scale))
    }

    var lit: Bool {
        guard let s = current else { return false }
        return hangover_glstream_lit(s) != 0
    }

    /// Seconds since the replayer's last present, and since its last one that
    /// was not a flat fill: what the page's busy badge needs and cannot see.
    var activity: (present: Double, live: Double)? {
        guard let s = current else { return nil }
        var p = 0.0, l = 0.0
        hangover_glstream_activity(s, &p, &l)
        return (p, l)
    }

    var statsLine: String {
        guard let s = current else { return "" }
        var buf = [CChar](repeating: 0, count: 256)
        _ = hangover_glstream_stats(s, &buf, Int32(buf.count))
        return String(cString: buf)
    }

    /// Detach now; destroy after any batch in flight, off the main thread.
    func tearDown(_ s: OpaquePointer?) {
        ptrLock.lock(); if stream == s { stream = nil; destination = nil }; ptrLock.unlock()
        guard let s else { return }
        DispatchQueue.global(qos: .utility).async {
            self.execLock.lock(); defer { self.execLock.unlock() }
            hangover_glstream_destroy(s)
        }
    }
}

final class HybridGLLayerView: UIView {
    override class var layerClass: AnyClass { CAEAGLLayer.self }
    private(set) var stream: OpaquePointer?

    override init(frame: CGRect) {
        super.init(frame: frame)
        isOpaque = true
        backgroundColor = .black
        isUserInteractionEnabled = false          // the web view above takes input
        contentScaleFactor = UIScreen.main.scale
        if let l = layer as? CAEAGLLayer {
            l.isOpaque = true
            l.contentsScale = UIScreen.main.scale
            l.drawableProperties = [kEAGLDrawablePropertyRetainedBacking: false,
                                    kEAGLDrawablePropertyColorFormat: kEAGLColorFormatRGBA8]
        }
        stream = hangover_glstream_create(Unmanaged.passUnretained(layer).toOpaque())
        if stream == nil { print("[hybrid] no GLES 3 context for the stream") }
        GLStreamSink.shared.attach(stream)
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) is not used") }

    /// A new drawable size: the replayer re-attaches the layer's storage
    /// before its next present (layoutSubviews -> hangover_glstream_layout).
    func setScale(_ s: CGFloat) {
        guard s > 0, abs(contentScaleFactor - s) > 0.001 else { return }
        contentScaleFactor = s
        layer.contentsScale = s
        setNeedsLayout()
    }

    override func layoutSubviews() {
        super.layoutSubviews()
        if let s = stream {
            hangover_glstream_layout(s, Int32(bounds.width * contentScaleFactor), Int32(bounds.height * contentScaleFactor))
        }
    }

    func tearDown() {
        GLStreamSink.shared.tearDown(stream)
        stream = nil
    }
}

struct HybridGLView: UIViewRepresentable {
    /// Pixels per point of the layer (`Hangover32WebPlayerView.hybridScale`):
    /// the frame is presented at the size the page publishes, not at the
    /// screen's full scale.
    var scale: CGFloat = UIScreen.main.scale
    func makeUIView(context: Context) -> HybridGLLayerView { HybridGLLayerView(frame: .zero) }
    func updateUIView(_ uiView: HybridGLLayerView, context: Context) { uiView.setScale(scale) }
    static func dismantleUIView(_ uiView: HybridGLLayerView, coordinator: ()) { uiView.tearDown() }
}
