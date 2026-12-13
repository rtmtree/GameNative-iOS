import GameController
import SwiftUI
import UIKit
import WebKit

/// A game for the Hybrid player: what the page runs, and what the loopback server publishes.
struct WebEngineRun {
    let title: String
    /// The program, relative to the game root.
    let exe: String
    let args: String?
    /// The engine's environment, with guest paths (the page's /drive_c, /windows/...).
    let environment: [String: String]
    let session: EngineWebServer.Session
}

/// GameNative32's default player, VNHub's "Hybrid": the same Hangover 32-bit engine compiled
/// to wasm runs the game's CPU side in a WKWebView -- the one place iOS lets an App Store app
/// JIT -- and streams its GL calls to HybridGLView in this process, which draws them. The page
/// is a transparent sheet on top that takes the touches (a tap clicks there, two fingers
/// right-click), with Android GameNative's on-screen controller over that, as the native
/// player has it. Saves go back through the loopback server into the same container.
struct Hangover32WebPlayerView: View {
    let run: WebEngineRun
    let onClose: () -> Void

    @StateObject private var input = PlayerInput()
    @State private var pageURL: URL?
    @State private var webView: WKWebView?
    @State private var hybridScale: CGFloat = UIScreen.main.scale
    @State private var failure: String?
    /// The page drew (`[alive] first frame`).
    @State private var sawFrame = false
    /// This launch already fell back to the interpreter after the web process died.
    @State private var retriedWithoutJIT = false
    @State private var jitBlameTimer: Timer?
    /// Hybrid: polls the replayer for the game's first lit frame (`watchHybridLit`).
    @State private var litTimer: Timer?
    @State private var closing = false
    @State private var showControls = GCController.controllers().isEmpty
    @State private var showKeyboard = false
    private let profile = ControlsProfile.load(0)

    /// The size the page's canvas presents at, and Hybrid's layer over it (VNHub's 960x540;
    /// `-HGRes WxH` overrides it).
    static var publishSize: String { UserDefaults.standard.string(forKey: "HGRes") ?? "960x540" }

    /// Hybrid streams the GL calls to HybridGLView. `-gn32Gpu 1` (or that user default) draws
    /// them with WebGL in the page instead, as VNHub's default player does.
    static var streamsGL: Bool { UserDefaults.standard.string(forKey: "gn32Gpu") != "1" }

    /// Enough layer pixels for `publishSize` inside the page's canvas rectangle and no more.
    static func hybridScale(for r: CGRect) -> CGFloat {
        let screen = UIScreen.main.scale
        let p = publishSize.split(separator: "x").compactMap { Double($0) }
        guard p.count == 2, r.width > 0, r.height > 0 else { return screen }
        return min(screen, CGFloat(p[0]) / r.width, CGFloat(p[1]) / r.height)
    }

    var body: some View {
        ZStack {
            Color.black.ignoresSafeArea()
            if let pageURL {
                if Self.streamsGL {
                    HybridGLView(scale: hybridScale)
                        .ignoresSafeArea()
                }
                HangoverWebView(url: pageURL,
                                onConsole: consoleLine,
                                onContentProcessDied: { retryWithoutJITIfThatWasIt() },
                                transparent: Self.streamsGL,
                                onViewRect: { r in
                                    let k = Self.hybridScale(for: r)
                                    if k != hybridScale { hybridScale = k }
                                    GLStreamSink.shared.setDestination(r, scale: k)
                                }) { wk in
                    DispatchQueue.main.async {
                        webView = wk
                        EngineInput.useWeb(wk)
                    }
                }
                .ignoresSafeArea()
            }

            if let failure {
                VStack(spacing: 14) {
                    Image(systemName: "exclamationmark.triangle.fill").font(.largeTitle).foregroundStyle(.orange)
                    Text(run.title).font(.headline).foregroundStyle(.white)
                    Text(failure)
                        .font(.caption.monospaced())
                        .foregroundStyle(.white.opacity(0.7))
                        .multilineTextAlignment(.center)
                        .textSelection(.enabled)
                }
                .padding(32)
                .frame(maxWidth: 480)
            }
            // While it boots the page shows its own loader: the title, the stage, the progress.

            if showControls, failure == nil, let profile {
                InputControlsRep(profile: profile)
                    .ignoresSafeArea()
            }
            SoftKeyboardRep(shown: showKeyboard).frame(width: 0, height: 0)

            PlayerTopBar(showControls: $showControls, showKeyboard: $showKeyboard) { close() }

            PlayerToastOverlay()
        }
        .statusBarHidden(true)
        .persistentSystemOverlays(.hidden)
        .onAppear {
            input.attach()
            start()
            watchHybridLit()
        }
        .onDisappear {
            jitBlameTimer?.invalidate()
            jitBlameTimer = nil
            litTimer?.invalidate()
            litTimer = nil
            input.detach()
            PadOutput.shared.reset()
            webView?.tearDownGameSession()
            webView = nil
            EngineWebServer.shared.stop()
            EngineInput.useNative()
        }
        // iOS suspends the app on lock or a switch and may reclaim the web process while it is
        // suspended: the saves of the last few seconds are written first.
        .onReceive(NotificationCenter.default.publisher(for: UIApplication.didEnterBackgroundNotification)) { _ in
            flushSavesInBackground()
        }
    }

    // MARK: - The page

    private func start() {
        do {
            let base = try EngineWebServer.shared.start(run.session)
            let jit = !WasmJITVerdict.knownUnsafe
            if !jit { print("[gn32-web] wasm JIT off: iOS \(UIDevice.current.systemVersion) has killed the web process with it") }
            pageURL = pageURL(base: base, jit: jit)
        } catch {
            failure = error.localizedDescription
        }
    }

    private func pageURL(base: URL, jit: Bool) -> URL? {
        var comps = URLComponents(url: base, resolvingAgainstBaseURL: false)
        var items = [URLQueryItem(name: "exe", value: run.exe)]
        if let args = run.args, !args.isEmpty { items.append(URLQueryItem(name: "args", value: args)) }
        items.append(URLQueryItem(name: "jit", value: jit ? "1" : "0"))
        items.append(URLQueryItem(name: "title", value: run.title))
        items.append(URLQueryItem(name: "gpu", value: Self.streamsGL ? "stream" : "1"))
        items.append(URLQueryItem(name: "direct", value: "1"))
        items.append(URLQueryItem(name: "res", value: Self.publishSize))
        // The backstore and game-file ranges over the scheme handler rather than loopback HTTP.
        items.append(URLQueryItem(name: "xport", value: "hgu"))
        // Wine's core, as the native player runs it, when the bundle has it.
        if let rt = Bundle.main.url(forResource: "Runtime32", withExtension: nil),
           FileManager.default.fileExists(atPath: rt.appendingPathComponent("ntdll.dll").path) {
            items.append(URLQueryItem(name: "core", value: "wine"))
        }
        // One `env` item (the page reads the first): later pairs win, so the overrides go last.
        // VNHub's: cap the guest's resident pages in WebContent (the rest is parked in this
        // process), and no wasm tail calls on iOS 27, whose JavaScriptCore dies compiling them.
        // HG32_PAD: the controller plugged in before the game looks for one, as the native
        // player does.
        var env = ["HG32_BACKSTORE=\(UserDefaults.standard.object(forKey: "HGBackstore32MB") as? Int ?? 96)",
                   "HG32_GRANULE_AGE=4", "HG32_PAD=1"]
        if ProcessInfo.processInfo.isOperatingSystemAtLeast(OperatingSystemVersion(majorVersion: 27, minorVersion: 0, patchVersion: 0)) {
            env.append("HG_WASMJIT32_NOCHAIN=1")
        }
        for (k, v) in run.environment.sorted(by: { $0.key < $1.key }) {
            env.append("\(k)=\(v.replacingOccurrences(of: ",", with: " "))")
        }
        if let extra = UserDefaults.standard.string(forKey: "HGWebEnv"), !extra.isEmpty { env.append(extra) }
        items.append(URLQueryItem(name: "env", value: env.joined(separator: ",")))
        // -gn32WebDebug 1: the page's log panel, and its log on the console.
        if UserDefaults.standard.bool(forKey: "gn32WebDebug") { items.append(URLQueryItem(name: "debug", value: "1")) }
        #if DEBUG
        // Scripted input for a run on a device (`-HGKeyAt "wN:vk;..."`, `-HGClickAt "wN:x,y;..."`:
        // wall seconds, guest pixels), as VNHub's player passes them.
        for (key, item) in [("HGKeyAt", "keyat"), ("HGClickAt", "clickat")] {
            if let v = UserDefaults.standard.string(forKey: key), !v.isEmpty { items.append(URLQueryItem(name: item, value: v)) }
        }
        #endif
        comps?.queryItems = items
        return comps?.url
    }

    private func consoleLine(_ line: String) {
        if line.contains("[alive] first frame") {
            noteFirstFrame()
            // The pad, now that the page can take it: sent earlier, it found no page.
            PadOutput.shared.plugIn()
        }
        if line.contains("[pad] the game polls XInput") { EngineInput.notePadPolled() }
        if let r = line.range(of: "[boot failed] ") {
            var why = String(line[r.upperBound...]).trimmingCharacters(in: .whitespacesAndNewlines)
            if why.isEmpty { why = "The game stopped before showing anything." }
            print("[gn32-web] boot failed: \(why)")
            webView?.tearDownGameSession()
            webView = nil
            failure = why
        } else if line.contains("[exited] rc="), sawFrame {
            // The game quit, its last saves already written: close, as the native player does.
            close(flush: false)
        }
    }

    // MARK: - The first lit frame (Hybrid)

    /// Hybrid: the page never sees a GL frame, so its loader cannot tell when the game draws
    /// (it samples its own canvas, which only a CPU-drawn window reaches). The replayer can
    /// (a 32x18 sample of each frame, `GLStreamSink.lit`): at the first lit one, hide the
    /// loader, as VNHub's 64-bit player does. Without it a game whose first picture is GL
    /// played under "Compiling…" until the page's 3-minute fallback.
    private func watchHybridLit() {
        guard Self.streamsGL else { return }
        litTimer?.invalidate()
        litTimer = Timer.scheduledTimer(withTimeInterval: 0.25, repeats: true) { timer in
            guard GLStreamSink.shared.lit else { return }
            timer.invalidate()
            webView?.evaluateJavaScript("window.hgLaunch && window.hgLaunch.lit(); window.hgHideLoader && window.hgHideLoader()")
            print("[hybrid] first lit frame; \(GLStreamSink.shared.statsLine)")
        }
    }

    // MARK: - The JIT verdict (VNHub's rule)

    /// The `jit=0` reload drew; if it is still up a minute later, the JIT killed the first try.
    private func noteFirstFrame() {
        if !sawFrame && retriedWithoutJIT {
            jitBlameTimer = Timer.scheduledTimer(withTimeInterval: 60, repeats: false) { _ in
                WasmJITVerdict.blameThisOS()
            }
        }
        sawFrame = true
    }

    /// The web process died. Before the first frame, once: reload without the JIT.
    private func retryWithoutJITIfThatWasIt() {
        jitBlameTimer?.invalidate()
        jitBlameTimer = nil
        guard !sawFrame, !retriedWithoutJIT, !WasmJITVerdict.knownUnsafe else {
            failure = sawFrame ? "The game's process stopped (it may have run out of memory)."
                               : "The game's process stopped before it showed anything."
            return
        }
        retriedWithoutJIT = true
        print("[gn32-web] web process died before the first frame with the JIT armed; reloading without it")
        guard let base = pageURL.flatMap({ URL(string: $0.absoluteString.components(separatedBy: "?")[0]) }),
              let url = pageURL(base: base, jit: false) else { return }
        pageURL = url
        webView?.load(URLRequest(url: url))
    }

    // MARK: - Closing

    private static let askFlush = """
    (function(){try{
      window.__hgFlushWant=(window.__hgFlushWant||0)+1;
      var want=window.__hgFlushWant;
      if(window.__hg32&&__hg32.flush){__hg32.flush().then(function(){window.__hgFlushed=want;},function(){window.__hgFlushed=want;});}
      else{window.__hgFlushed=want;}
    }catch(e){window.__hgFlushed=-1}})();
    """
    private static let flushed = "(window.__hgFlushed||0)>=(window.__hgFlushWant||0)||(window.__hgFlushed||0)<0"

    /// Close once the page has written its last saves back (at most 2.5 s: a page that cannot
    /// answer must not keep the player here).
    private func close(flush: Bool = true) {
        guard !closing else { return }
        closing = true
        PadOutput.shared.reset()
        guard flush, let webView, failure == nil else { return onClose() }
        let deadline = Date().addingTimeInterval(2.5)
        func poll() {
            webView.evaluateJavaScript(Self.flushed) { v, _ in
                if (v as? Bool) == true || Date() > deadline { onClose() }
                else { DispatchQueue.main.asyncAfter(deadline: .now() + 0.1) { poll() } }
            }
        }
        webView.evaluateJavaScript(Self.askFlush) { _, _ in poll() }
    }

    private func flushSavesInBackground() {
        guard let webView else { return }
        var task = UIBackgroundTaskIdentifier.invalid
        task = UIApplication.shared.beginBackgroundTask(withName: "gn32-flush") {
            UIApplication.shared.endBackgroundTask(task); task = .invalid
        }
        let deadline = Date().addingTimeInterval(2.5)
        func poll() {
            webView.evaluateJavaScript(Self.flushed) { v, _ in
                if (v as? Bool) == true || Date() > deadline {
                    if task != .invalid { UIApplication.shared.endBackgroundTask(task); task = .invalid }
                } else {
                    DispatchQueue.main.asyncAfter(deadline: .now() + 0.1) { poll() }
                }
            }
        }
        webView.evaluateJavaScript(Self.askFlush) { _, _ in poll() }
    }
}
