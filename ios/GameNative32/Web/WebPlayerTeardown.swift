import WebKit

/// Shutting a game page down for good.
///
/// Every player used to leave with the same three lines -- stop the server,
/// `webView?.stopLoading()`, `webView = nil` -- and none of them stops a game.
/// `stopLoading()` cancels a *load*; a page that finished loading an hour ago
/// is untouched by it, and dropping the Swift reference only asks for a
/// deallocation that WebKit performs whenever the last strong reference goes.
/// There are several: the closures the controls overlay captured, an
/// in-flight `DispatchQueue.main.async`, the dismissal animation still holding
/// the view. So the page kept running after the player left the screen, and
/// its AudioContext kept feeding the speaker -- "most of the time I can still
/// hear the game" is exactly what an undead page sounds like.
///
/// What actually stops it is taking the page away from the engine: close the
/// audio graph, then navigate to a blank document, which tears down the JS
/// heap, the workers and the audio nodes whatever else is still holding the
/// web view.
extension WKWebView {

    /// Remembers every `AudioContext` the page opens, so teardown can close
    /// them by hand.
    ///
    /// The runtimes keep theirs in a module-scoped `actx` that never reaches
    /// `window`, so there is no way to find one from the outside -- the only
    /// moment it is reachable is the moment it is constructed. Injected at
    /// document start, into every frame, before any page script runs.
    static let audioTrackerUserScript = WKUserScript(
        source: """
        (function () {
          if (window.__rtmAudioTracked) return;
          window.__rtmAudioTracked = true;
          window.__rtmAudioContexts = [];
          var AC = window.AudioContext || window.webkitAudioContext;
          if (!AC) return;
          var Tracked = function () {
            var args = Array.prototype.slice.call(arguments);
            var ctx = new (Function.prototype.bind.apply(AC, [null].concat(args)))();
            try { window.__rtmAudioContexts.push(ctx); } catch (e) {}
            return ctx;
          };
          Tracked.prototype = AC.prototype;
          if (window.AudioContext) window.AudioContext = Tracked;
          if (window.webkitAudioContext) window.webkitAudioContext = Tracked;
        })();
        """,
        injectionTime: .atDocumentStart,
        forMainFrameOnly: false)

    /// Silences the page from the inside: every tracked context closed, every
    /// context a page happened to publish on `window` closed too, every media
    /// element paused and emptied.
    ///
    /// `close()` and not just `suspend()`: a suspended context resumes itself
    /// on the next `pointerdown` the runtimes registered for it, and the
    /// player's next tap anywhere is a pointerdown.
    private static let silenceScript = """
    (function () {
      function kill(c) {
        if (!c) return;
        try { if (c.suspend) c.suspend(); } catch (e) {}
        try { if (c.close) c.close(); } catch (e) {}
      }
      try { (window.__rtmAudioContexts || []).forEach(kill); window.__rtmAudioContexts = []; } catch (e) {}
      try {
        ['actx', 'audioContext', 'audioCtx', 'webAudioContext', 'AudioCtx'].forEach(function (n) {
          try { kill(window[n]); window[n] = null; } catch (e) {}
        });
      } catch (e) {}
      try {
        document.querySelectorAll('audio, video').forEach(function (m) {
          try { m.pause(); m.muted = true; m.removeAttribute('src'); m.load(); } catch (e) {}
        });
      } catch (e) {}
    })();
    """

    /// Stop the game running in this web view and leave nothing behind that
    /// can make a sound. Safe to call more than once, and safe to call on a
    /// web view that never finished loading.
    ///
    /// Call it from the player's `onDisappear`, then drop the reference. The
    /// order matters: the JS goes over the same IPC channel as the navigation
    /// that follows it, so WebKit runs the silencing first and the blank page
    /// then takes the whole engine with it.
    func tearDownGameSession() {
        evaluateJavaScript(Self.silenceScript, completionHandler: nil)

        // The HTMLMediaElement side, for the pages that use one. `pause` alone
        // is not enough for a page that restarts playback on its own; suspend
        // keeps it stopped for the moments before the blank page lands.
        pauseAllMediaPlayback { }
        setAllMediaPlaybackSuspended(true) { }

        stopLoading()

        // Nothing should reach the app from a page that is being destroyed --
        // and the blank document has no use for the game's user scripts.
        configuration.userContentController.removeAllUserScripts()
        configuration.userContentController.removeAllScriptMessageHandlers()
        navigationDelegate = nil
        uiDelegate = nil

        // The one line that actually ends the engine: a new document discards
        // the old one's heap, its workers and its audio graph, no matter who
        // is still holding this WKWebView.
        loadHTMLString("<html><body style=\"background:#000\"></body></html>", baseURL: nil)

        // And off the screen, so a dismissal animation that still references
        // it is not showing a page that is being torn down.
        removeFromSuperview()
    }
}
