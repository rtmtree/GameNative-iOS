import SwiftUI
import WebKit

/// The WKWebView the Hybrid player's wasm engine runs in, and what this OS can be trusted
/// to do inside it -- VNHub's (RTMHub-iOS HangoverWebView.swift), as it is there.

/// Whether this system can be trusted with the engine's runtime wasm JIT.
///
/// Measured 2026-09-21 on an iPad mini 6 (iPad14,2, iPadOS 27.0): STEINS;GATE
/// Linear Bounded Phenogram boots to a black screen, and four seconds in the
/// web content process is gone. It is NOT the memory budget -- the process
/// peaked at 497 MB against the 2,867 MB jetsam limit RunningBoard grants
/// WebContent on that device, no JetsamEvent names it, and the engine's
/// backstore is still empty. The kernel says what it is:
///
///   [com.apple.WebKit.WebContent] FATAL exception: type=0x1 reason=0x1c
///   code=0x105 subcode=0xdac114be
///
/// EXC_BAD_ACCESS with EXC_ARM_PAC_FAIL (0x105): a pointer-authentication
/// failure inside JavaScriptCore, killed through os_reason 28, which is why no
/// crash report is ever written for it. The engine's runtime wasm JIT arms it
/// and nothing else: with `HG_WASMJIT64_HOT` set high enough that no region is
/// ever translated, the same build on the same device boots the same game to
/// its title screen at 20 fps. It is also not anything the translator emits --
/// the crash survives HG_WASMJIT64_NOCHAIN (no wasm tail calls at all),
/// HG_WASMJIT32_NOSIMD, HG_WASMJIT64_BATCH=1, pre-growing the indirect
/// function table before the engine runs, and handing the eighteen helper
/// imports over as JS functions rather than the main instance's exports.
/// Three or four generated modules go live and the process dies. The same app,
/// the same game, the same settings on an iPhone Air (iOS 26.6.2) translate
/// 128 regions and play.
///
/// So it is JavaScriptCore's and not ours, and all the app can do is notice
/// and stop asking. The verdict is keyed by OS VERSION, so a system update
/// re-tests it instead of condemning the device forever. It lives here rather
/// than inside the 32-bit player because it is a fact about the system, not
/// about one engine -- the 64-bit page reaches JavaScriptCore the same way and
/// can read the same verdict whenever it is measured there too.
enum WasmJITVerdict {
    // ".2": verdicts written before the 32-bit translator could run without
    // tail calls on iOS 27 (HG_WASMJIT32_NOCHAIN, 2026-10-05) were about a
    // crash that is gone; the new key lets that OS re-test the JIT once.
    // ".4": verdicts written before the 32-bit player waited for the jit=0
    // reload to run a minute (2026-10-28) could come from one game's
    // out-of-memory death rather than JavaScriptCore.
    private static let key = "HGWasmJitUnsafeOSVersion.4"

    static var knownUnsafe: Bool {
        UserDefaults.standard.string(forKey: key) == UIDevice.current.systemVersion
    }

    static func blameThisOS() {
        UserDefaults.standard.set(UIDevice.current.systemVersion, forKey: key)
    }
}

struct HangoverWebView: UIViewRepresentable {
    let url: URL
    /// Every line the page logs, as the page wrote it. The player uses it to
    /// follow the boot -- `[alive] first frame` in particular, which decides
    /// whether a dead web process is a boot failure or a mid-game one.
    var onConsole: ((String) -> Void)? = nil
    /// The web content process died. The player decides what to do about it;
    /// this view only reports it.
    var onContentProcessDied: (() -> Void)? = nil
    /// Hybrid: the page is a transparent sheet over HybridGLView, which draws
    /// the frame; the page reports its canvas rectangle (`hgview`, points)
    /// so the frame lands where its touches are mapped.
    var transparent = false
    var onViewRect: ((CGRect) -> Void)? = nil
    let onWebViewCreated: (WKWebView) -> Void

    func makeCoordinator() -> WebLog { WebLog(onConsole: onConsole, onDied: onContentProcessDied, onViewRect: onViewRect) }

    /// The page's console and its uncaught errors, forwarded to the app log.
    /// A WKWebView keeps them to itself, so a failure inside the engine's
    /// worker on a device -- where no Web Inspector is attached -- is
    /// otherwise invisible: the page just sits at "booting...".
    final class WebLog: NSObject, WKScriptMessageHandler, WKNavigationDelegate {
        let onConsole: ((String) -> Void)?
        let onDied: (() -> Void)?
        let onViewRect: ((CGRect) -> Void)?
        init(onConsole: ((String) -> Void)? = nil, onDied: (() -> Void)? = nil, onViewRect: ((CGRect) -> Void)? = nil) {
            self.onConsole = onConsole
            self.onDied = onDied
            self.onViewRect = onViewRect
        }
        func userContentController(_ c: WKUserContentController, didReceive m: WKScriptMessage) {
            if m.name == "hgview" {
                guard let s = m.body as? String, let d = s.data(using: .utf8),
                      let o = (try? JSONSerialization.jsonObject(with: d)) as? [String: Double],
                      let x = o["x"], let y = o["y"], let w = o["w"], let h = o["h"] else { return }
                onViewRect?(CGRect(x: x, y: y, width: w, height: h))
                return
            }
            print("[web] \(m.body)")
            if let s = m.body as? String { onConsole?(s) }
        }
        /// The web content process dying is the one failure that leaves no
        /// trace in the page: everything simply stops. On a phone that is
        /// usually the memory limit, and without this it looks like a hang.
        func webViewWebContentProcessDidTerminate(_ webView: WKWebView) {
            // Say how much the engine had parked OUTSIDE this process when it
            // died: a kill with a big backstore means the web process was
            // still over the limit with the cold pages already gone (lower
            // HG64_BACKSTORE), while a kill with an empty one means eviction
            // never ran (the switch is off, or the store refused).
            //
            // Not "out of memory" any more, and that wording cost an
            // afternoon: on an iPad mini 6 (iPadOS 27.0) this line appears
            // four seconds into STEINS;GATE with the web process at 497 MB
            // against a 2,867 MB jetsam limit, no highwater kill in any
            // JetsamEvent, and the kernel logging
            //   [com.apple.WebKit.WebContent] FATAL exception: type=0x1
            //   reason=0x1c code=0x105 subcode=0xdac114be
            // -- EXC_BAD_ACCESS / EXC_ARM_PAC_FAIL, a pointer-authentication
            // failure inside JavaScriptCore, which is a crash and not a
            // budget. The process dies either way, so the numbers still go in
            // the log; they just are not the verdict.
            let g = EngineWebServer.shared.granuleStoreStatus
            print("[web] CONTENT PROCESS TERMINATED (memory, or a JavaScriptCore crash); "
                  + "backstore held \(g.live / (1024 * 1024)) MB, high-water \(g.high / (1024 * 1024)) MB")
            onDied?()
        }
        func webView(_ webView: WKWebView, didFailProvisionalNavigation nav: WKNavigation!, withError error: Error) {
            print("[web] navigation failed: \(error.localizedDescription)")
        }
    }

    func makeUIView(context: Context) -> WKWebView {
        let cfg = WKWebViewConfiguration()
        // hgu:// -- the split-unit transport (HangoverSchemeHandler). The page
        // uses it only when told to (?xport=hgu); registering it costs nothing.
        cfg.setURLSchemeHandler(HangoverSchemeHandler(), forURLScheme: HangoverSchemeHandler.scheme)
        cfg.allowsInlineMediaPlayback = true
        cfg.mediaTypesRequiringUserActionForPlayback = []
        let hook = """
        (function () {
          const send = (tag, args) => {
            try {
              window.webkit.messageHandlers.hglog.postMessage(
                tag + ' ' + Array.from(args).map(a => {
                  try { return typeof a === 'string' ? a : JSON.stringify(a); } catch (e) { return String(a); }
                }).join(' '));
            } catch (e) {}
          };
          for (const level of ['log', 'warn', 'error']) {
            const orig = console[level].bind(console);
            console[level] = function () { send(level, arguments); orig.apply(console, arguments); };
          }
          window.addEventListener('error', (e) =>
            send('uncaught', [e.message + ' @ ' + (e.filename || '?') + ':' + (e.lineno || 0)]));
          window.addEventListener('unhandledrejection', (e) => send('rejected', [String(e.reason)]));
        })();
        """
        cfg.userContentController.add(context.coordinator, name: "hglog")
        if transparent { cfg.userContentController.add(context.coordinator, name: "hgview") }
        // The engine's AudioContext lives in the page's own scope, so the only
        // moment Swift can get hold of it is the moment it is constructed --
        // which is what lets `tearDownGameSession()` silence a game the player
        // has walked away from.
        cfg.userContentController.addUserScript(WKWebView.audioTrackerUserScript)
        cfg.userContentController.addUserScript(
            WKUserScript(source: hook, injectionTime: .atDocumentStart, forMainFrameOnly: false))
        let wk = WKWebView(frame: .zero, configuration: cfg)
        wk.navigationDelegate = context.coordinator
        if #available(iOS 16.4, *) {
            wk.isInspectable = true // Safari Web Inspector while developing
        }
        wk.scrollView.isScrollEnabled = false
        wk.scrollView.bounces = false
        // The page must not behave like a document. CSS alone cannot do this:
        // user-scalable=no is advisory in WKWebView, and the long-press
        // callout/magnifier and the link-preview gesture are UIKit's, not the
        // page's. Without these a player who pinches gets a zoomed, off-centre
        // game, and one who holds a finger down gets iOS's text loupe over it.
        wk.scrollView.minimumZoomScale = 1
        wk.scrollView.maximumZoomScale = 1
        wk.scrollView.bouncesZoom = false
        wk.scrollView.pinchGestureRecognizer?.isEnabled = false
        wk.scrollView.contentInsetAdjustmentBehavior = .never
        wk.allowsLinkPreview = false
        wk.isOpaque = false
        wk.backgroundColor = transparent ? .clear : .black
        if transparent { wk.scrollView.backgroundColor = .clear }
        wk.load(URLRequest(url: url))
        onWebViewCreated(wk)
        return wk
    }

    func updateUIView(_ uiView: WKWebView, context: Context) {}
}
