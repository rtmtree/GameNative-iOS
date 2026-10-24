import SwiftUI
import WebKit

/// `AuthWebViewDialog`: a store's own sign-in page, full screen, with the page title in a
/// centred top bar and a close button. Credentials are typed into the store's page and never
/// pass through app code; the web view keeps no cookies once it closes.
///
/// `capture` is asked about every URL the page navigates to and every page that finishes; it
/// returns the authorization code once it sees one. `pageScript` runs on each finished page
/// for stores (Epic) that hand the code back in the page body rather than the URL.
struct AuthWebView: View {
    let url: URL
    let capture: (URL) -> String?
    var pageScript: String?
    /// Which finished pages `pageScript` runs on.
    var runScriptOn: (URL) -> Bool = { _ in false }
    let onCode: (String) -> Void
    let onDismiss: () -> Void

    @State private var title = String(localized: "auth_webview_title")
    @State private var isLoading = true

    var body: some View {
        VStack(spacing: 0) {
            ZStack {
                Text(title)
                    .textStyle(.titleLarge)
                    .foregroundStyle(Scheme.onSurface)
                    .lineLimit(1)
                    .padding(.horizontal, 56)
                HStack {
                    Button(action: onDismiss) {
                        Image(systemName: "xmark")
                            .font(.system(size: 18, weight: .medium))
                            .foregroundStyle(Scheme.onSurface)
                            .frame(width: 48, height: 48)
                    }
                    .accessibilityLabel(Text("close"))
                    Spacer()
                }
            }
            .frame(height: 64)
            .background(Scheme.surface)
            ZStack {
                AuthWebViewRepresentable(url: url, capture: capture, pageScript: pageScript,
                                         runScriptOn: runScriptOn, onCode: onCode, onTitle: { title = $0 },
                                         onLoading: { isLoading = $0 })
                if isLoading {
                    ProgressView().tint(Scheme.primary)
                }
            }
        }
        .background(Scheme.surface.ignoresSafeArea())
    }
}

private struct AuthWebViewRepresentable: UIViewRepresentable {
    let url: URL
    let capture: (URL) -> String?
    let pageScript: String?
    let runScriptOn: (URL) -> Bool
    let onCode: (String) -> Void
    let onTitle: (String) -> Void
    let onLoading: (Bool) -> Void

    func makeCoordinator() -> Coordinator { Coordinator(self) }

    func makeUIView(context: Context) -> WKWebView {
        let configuration = WKWebViewConfiguration()
        configuration.websiteDataStore = .nonPersistent()
        configuration.preferences.javaScriptCanOpenWindowsAutomatically = true
        let webView = WKWebView(frame: .zero, configuration: configuration)
        webView.navigationDelegate = context.coordinator
        webView.uiDelegate = context.coordinator
        webView.allowsBackForwardNavigationGestures = true
        context.coordinator.titleObservation = webView.observe(\.title) { view, _ in
            if let title = view.title, !title.isEmpty {
                Task { @MainActor in onTitle(title) }
            }
        }
        webView.load(URLRequest(url: url))
        return webView
    }

    func updateUIView(_ uiView: WKWebView, context: Context) {}

    final class Coordinator: NSObject, WKNavigationDelegate, WKUIDelegate {
        private let parent: AuthWebViewRepresentable
        private var delivered = false
        private var popup: WKWebView?
        var titleObservation: NSKeyValueObservation?

        init(_ parent: AuthWebViewRepresentable) {
            self.parent = parent
        }

        @discardableResult
        private func deliver(from url: URL?) -> Bool {
            guard let url, let code = parent.capture(url) else { return false }
            guard !delivered else { return true }
            delivered = true
            parent.onCode(code)
            return true
        }

        func webView(_ webView: WKWebView, decidePolicyFor navigationAction: WKNavigationAction,
                     decisionHandler: @escaping @MainActor (WKNavigationActionPolicy) -> Void) {
            decisionHandler(deliver(from: navigationAction.request.url) ? .cancel : .allow)
        }

        /// Social sign-in buttons open popups; returning a real web view keeps `window.opener`
        /// alive so the popup can hand the result back to the page that opened it.
        func webView(_ webView: WKWebView, createWebViewWith configuration: WKWebViewConfiguration,
                     for navigationAction: WKNavigationAction, windowFeatures: WKWindowFeatures) -> WKWebView? {
            let view = WKWebView(frame: webView.bounds, configuration: configuration)
            view.autoresizingMask = [.flexibleWidth, .flexibleHeight]
            view.navigationDelegate = self
            view.uiDelegate = self
            webView.addSubview(view)
            popup = view
            return view
        }

        func webViewDidClose(_ webView: WKWebView) {
            guard webView === popup else { return }
            webView.removeFromSuperview()
            popup = nil
        }

        func webView(_ webView: WKWebView, didStartProvisionalNavigation navigation: WKNavigation!) {
            parent.onLoading(true)
        }

        func webView(_ webView: WKWebView, didCommit navigation: WKNavigation!) {
            deliver(from: webView.url)
        }

        func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) {
            parent.onLoading(false)
            if deliver(from: webView.url) { return }
            guard let script = parent.pageScript, let url = webView.url, parent.runScriptOn(url) else { return }
            webView.evaluateJavaScript(script) { [weak self] result, _ in
                guard let self, !self.delivered, let code = result as? String, !code.isEmpty else { return }
                self.delivered = true
                self.parent.onCode(code)
            }
        }

        func webView(_ webView: WKWebView, didFail navigation: WKNavigation!, withError error: Error) {
            parent.onLoading(false)
        }

        func webView(_ webView: WKWebView, didFailProvisionalNavigation navigation: WKNavigation!, withError error: Error) {
            parent.onLoading(false)
        }
    }
}
