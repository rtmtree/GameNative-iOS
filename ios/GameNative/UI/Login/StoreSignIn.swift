import Observation
import SwiftUI

/// Opens a store's sign-in page from anywhere — the login screen's "Or sign in with", a
/// store tab's splash, the System menu or Settings — as GameNative's OAuth activities do.
@Observable
final class StoreSignIn {
    static let shared = StoreSignIn()

    /// The store whose sign-in page is showing.
    var presenting: GameSource?
    /// One-line results for a snackbar ("Signed in to GOG", or the error).
    var message: String?

    func present(_ source: GameSource) {
        presenting = source
    }

    func signOut(_ source: GameSource) {
        Stores.store(source).signOut()
    }
}

extension GameSource: Identifiable {
    public var id: String { rawValue }
}

/// The sign-in page for one store, and what to do with the code it hands back.
struct StoreSignInSheet: View {
    let source: GameSource
    @State private var epicState = UUID().uuidString.replacingOccurrences(of: "-", with: "")
    @State private var amazonURL: URL?
    @State private var working = false

    var body: some View {
        ZStack {
            switch source {
            case .gog:
                AuthWebView(url: GOGStore.loginURL, capture: GOGStore.authorizationCode(from:),
                            onCode: { code in complete { try await GOGStore.shared.signIn(code: code) } },
                            onDismiss: dismiss)
            case .epic:
                AuthWebView(url: EpicStore.loginURL(state: epicState),
                            capture: { url in
                                // The code arrives in the redirect's query or, more often, in the
                                // JSON body of the redirect page.
                                guard EpicStore.isRedirect(url) else { return nil }
                                let items = URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems
                                return items?.first { $0.name == "code" }?.value
                            },
                            pageScript: EpicStore.codeScript,
                            runScriptOn: EpicStore.isRedirect,
                            onCode: { code in complete { try await EpicStore.shared.signIn(code: code) } },
                            onDismiss: dismiss)
            case .amazon:
                if let amazonURL {
                    AuthWebView(url: amazonURL, capture: AmazonStore.authorizationCode(from:),
                                onCode: { code in complete { try await AmazonStore.shared.signIn(code: code) } },
                                onDismiss: dismiss)
                }
            default:
                EmptyView()
            }
            if working {
                Color.black.opacity(0.5).ignoresSafeArea()
                LoadingScreen()
            }
        }
        .onAppear {
            if source == .amazon, amazonURL == nil { amazonURL = AmazonStore.shared.startLogin() }
        }
    }

    private func dismiss() {
        StoreSignIn.shared.presenting = nil
    }

    private func complete(_ signIn: @escaping () async throws -> Void) {
        working = true
        Task {
            do {
                try await signIn()
                StoreSignIn.shared.message = String(localized: "store_signed_in \(source.displayName)")
            } catch {
                StoreSignIn.shared.message = error.localizedDescription
            }
            working = false
            dismiss()
        }
    }
}
