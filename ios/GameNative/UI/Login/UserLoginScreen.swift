import CoreImage.CIFilterBuiltins
import SwiftUI

/// `UserLoginScreen`: the app name and Privacy Policy, a card holding the QR
/// code and the credential form (side by side in landscape, stacked in
/// portrait), and "Skip login" underneath.
struct UserLoginScreen: View {
    @Bindable var session = SteamSession.shared
    var onContinueOffline: () -> Void

    @Environment(\.windowSize) private var window
    @Environment(\.openURL) private var openURL

    private var isLandscape: Bool { window.width > window.height }

    var body: some View {
        ZStack {
            Scheme.background.ignoresSafeArea()
            VStack(spacing: 0) {
                header
                ZStack(alignment: .bottom) {
                    if !session.isLoggingIn && session.loginResult != .success {
                        loginCard
                            .padding(.horizontal, 16)
                            .frame(maxHeight: .infinity)
                    } else {
                        LoadingScreen()
                    }
                    if let message = session.snackMessage {
                        Snackbar(text: message) { session.snackMessage = nil }
                            .padding(.bottom, 8)
                    }
                }
                .frame(maxHeight: .infinity)

                if !session.isLoggingIn && session.loginResult != .success {
                    VStack(spacing: 0) {
                        Text("login_or_sign_in_with")
                            .textStyle(.bodyMedium)
                            .foregroundStyle(Scheme.onSurfaceVariant)
                        FlowLayout(spacing: 0, lineSpacing: 0, alignment: .center) {
                            if !AppFlags.hideEpic { otherSignIn("Epic") { StoreSignIn.shared.present(.epic) } }
                            if !AppFlags.hideGOG { otherSignIn("GOG") { StoreSignIn.shared.present(.gog) } }
                            if !AppFlags.hideAmazon { otherSignIn("Amazon") { StoreSignIn.shared.present(.amazon) } }
                            otherSignIn(String(localized: "login_skip_login"), action: onContinueOffline)
                        }
                    }
                    .padding(.horizontal, 16)
                    .padding(.top, 16)
                    .padding(.bottom, 8)
                }
            }
        }
        .task {
            await session.connect()
            if session.loginScreen != .twoFactor { session.onShowLoginScreen(.qr) }
        }
        .onDisappear { session.stopQR() }
    }

    private func otherSignIn(_ title: String, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Text(title)
                .textStyle(.bodyMedium)
                .foregroundStyle(Scheme.primary)
                .padding(.horizontal, 12)
                .padding(.vertical, 10)
        }
    }

    private var header: some View {
        HStack {
            Text(Bundle.main.displayName)
                .textStyle(.headlineSmall, weight: .bold)
                .foregroundStyle(LinearGradient(colors: [Scheme.primary, Scheme.tertiary],
                                                startPoint: .leading, endPoint: .trailing))
            Spacer()
            Button {
                if let url = URL(string: AppLinks.privacyPolicy) { openURL(url) }
            } label: {
                Text("login_privacy_policy")
                    .textStyle(.labelLarge)
                    .foregroundStyle(Scheme.onSurfaceVariant)
                    .padding(.horizontal, 12)
                    .padding(.vertical, 8)
                    .overlay(RoundedRectangle(cornerRadius: 8).stroke(Scheme.surfaceVariant, lineWidth: 1))
            }
        }
        .padding(16)
    }

    private var loginCard: some View {
        VStack(spacing: 0) {
            LinearGradient(colors: [Scheme.primary, Scheme.tertiary, Scheme.primary],
                           startPoint: .leading, endPoint: .trailing)
                .frame(height: 2)
            ScrollView {
                Group {
                    if session.loginScreen == .twoFactor {
                        TwoFactorAuthScreenContent(session: session)
                    } else if isLandscape {
                        HStack(alignment: .center, spacing: 16) {
                            QRCodeLogin(qrCode: session.qrCode, isQrFailed: session.isQrFailed,
                                        onRetry: session.onQrRetry)
                                .frame(maxWidth: .infinity)
                            CredentialsForm(session: session, onContinueOffline: onContinueOffline)
                                .frame(maxWidth: .infinity)
                        }
                    } else {
                        VStack(spacing: 16) {
                            QRCodeLogin(qrCode: session.qrCode, isQrFailed: session.isQrFailed,
                                        onRetry: session.onQrRetry)
                            CredentialsForm(session: session, onContinueOffline: onContinueOffline)
                        }
                    }
                }
                .padding(.horizontal, 24)
                .padding(.vertical, 12)
            }
            .scrollBounceBehavior(.basedOnSize)
        }
        .background(Scheme.surfaceVariant.opacity(0.95))
        .clipShape(RoundedRectangle(cornerRadius: 16))
        .overlay(RoundedRectangle(cornerRadius: 16).stroke(Scheme.primary.opacity(0.2), lineWidth: 1))
        .fixedSize(horizontal: false, vertical: true)
    }
}

/// `CredentialsForm`: the connecting / disconnected notice, the two fields and
/// "Sign in with Steam".
private struct CredentialsForm: View {
    @Bindable var session: SteamSession
    var onContinueOffline: () -> Void

    @State private var passwordVisible = false
    @State private var showDisconnected = false
    @FocusState private var focus: Field?

    private enum Field { case username, password }

    var body: some View {
        VStack(spacing: 0) {
            if session.connectionState == .connecting {
                notice {
                    ProgressView().tint(.white).controlSize(.large)
                    Spacer().frame(height: 12)
                    Text("connecting_to_steam").foregroundStyle(.white.opacity(0.9)).textStyle(.bodyLarge)
                }
            } else if showDisconnected {
                notice {
                    Text("no_connection_to_steam").foregroundStyle(.white).textStyle(.bodyLarge)
                    Button { Task { await session.connect() } } label: {
                        Text("retry_steam_connection")
                            .textStyle(.labelLarge)
                            .foregroundStyle(Scheme.onPrimaryContainer)
                            .padding(.horizontal, 24).padding(.vertical, 10)
                            .overlay(Capsule().stroke(Scheme.outline, lineWidth: 1))
                    }
                    .padding(.top, 8)
                    Button(action: onContinueOffline) {
                        Text("continue_offline")
                            .textStyle(.labelLarge)
                            .foregroundStyle(Scheme.onPrimary)
                            .padding(.horizontal, 24).padding(.vertical, 10)
                            .background(Scheme.primary, in: Capsule())
                    }
                    .padding(.top, 8)
                }
            }

            OutlinedField(label: "login_username_hint", text: $session.username, isFocused: focus == .username) {
                TextField("", text: $session.username, prompt: prompt("login_username_hint"))
                    .textContentType(.username)
                    .textInputAutocapitalization(.never)
                    .autocorrectionDisabled()
                    .submitLabel(.next)
                    .focused($focus, equals: .username)
                    .onSubmit { focus = .password }
            }

            OutlinedField(label: "login_password_hint", text: $session.password, isFocused: focus == .password) {
                HStack {
                    Group {
                        if passwordVisible {
                            TextField("", text: $session.password, prompt: prompt("login_password_hint"))
                        } else {
                            SecureField("", text: $session.password, prompt: prompt("login_password_hint"))
                        }
                    }
                    .textContentType(.password)
                    .textInputAutocapitalization(.never)
                    .autocorrectionDisabled()
                    .submitLabel(.done)
                    .focused($focus, equals: .password)
                    .onSubmit(signIn)
                    Button { passwordVisible.toggle() } label: {
                        Image(systemName: passwordVisible ? "eye.fill" : "eye.slash.fill")
                            .foregroundStyle(Scheme.onSurfaceVariant)
                    }
                    .accessibilityLabel(Text(passwordVisible ? "login_password_hide" : "login_password_show"))
                }
            }
            .padding(.top, 8)

            FilledButton(title: "login_sign_in", enabled: canSignIn, action: signIn)
                .padding(.top, 16)
                .padding(.bottom, 8)
        }
        .task(id: session.connectionState) {
            switch session.connectionState {
            case .connected, .connecting:
                showDisconnected = false
            case .disconnected:
                try? await Task.sleep(for: .seconds(3))
                showDisconnected = session.connectionState == .disconnected
            }
        }
    }

    private var canSignIn: Bool {
        session.connectionState == .connected && !session.username.isEmpty && !session.password.isEmpty
    }

    private func signIn() {
        guard canSignIn else { return }
        focus = nil
        session.onCredentialLogin()
    }

    private func prompt(_ key: LocalizedStringKey) -> Text {
        Text(key).foregroundColor(Scheme.onSurfaceVariant.opacity(0.7))
    }

    private func notice<Content: View>(@ViewBuilder _ content: () -> Content) -> some View {
        VStack(spacing: 0, content: content)
            .padding(24)
            .overlay(RoundedRectangle(cornerRadius: 16).stroke(.white.opacity(0.3), lineWidth: 1))
            .frame(maxWidth: .infinity)
            .padding(.vertical, 16)
            .padding(.bottom, 8)
    }
}

/// An `OutlinedTextField`: an 8pt-corner outline that turns primary when
/// focused, with the label sitting in the border once there is text.
struct OutlinedField<Field: View>: View {
    let label: LocalizedStringKey
    @Binding var text: String
    var isFocused: Bool
    @ViewBuilder var field: () -> Field

    var body: some View {
        field()
            .textStyle(.bodyLarge)
            .foregroundStyle(Scheme.onSurface)
            .tint(Scheme.primary)
            .padding(.horizontal, 16)
            .frame(height: 56)
            .background(Scheme.surface, in: RoundedRectangle(cornerRadius: 8))
            .overlay(
                RoundedRectangle(cornerRadius: 8)
                    .stroke(isFocused ? Scheme.primary : Scheme.outline, lineWidth: isFocused ? 2 : 1)
            )
            .overlay(alignment: .topLeading) {
                if isFocused || !text.isEmpty {
                    Text(label)
                        .textStyle(.bodySmall)
                        .foregroundStyle(isFocused ? Scheme.primary : Scheme.onSurfaceVariant)
                        .padding(.horizontal, 4)
                        .background(Scheme.surfaceVariant)
                        .offset(x: 12, y: -8)
                }
            }
            .animation(.easeOut(duration: 0.15), value: isFocused)
    }
}

/// `QRCodeLogin`: the QR code in a gradient-bordered white tile, or a spinner
/// while Steam issues one, with the instruction underneath.
private struct QRCodeLogin: View {
    let qrCode: String?
    let isQrFailed: Bool
    let onRetry: () -> Void

    @State private var showQrFailed = false
    private let qrSize: CGFloat = 200

    var body: some View {
        VStack(spacing: 0) {
            if showQrFailed {
                Text("login_qr_failed")
                    .textStyle(.bodyLarge)
                    .foregroundStyle(Pluvia.accentDanger)
                    .padding(.bottom, 16)
                Button(action: onRetry) {
                    Text("login_retry_qr")
                        .textStyle(.labelLarge)
                        .foregroundStyle(Scheme.tertiary)
                        .padding(.horizontal, 24).padding(.vertical, 10)
                        .overlay(RoundedRectangle(cornerRadius: 8).stroke(Scheme.tertiary, lineWidth: 1))
                }
                .padding(.top, 16)
            } else if let qrCode, !qrCode.isEmpty {
                ZStack {
                    RoundedRectangle(cornerRadius: 16)
                        .fill(LinearGradient(colors: [Scheme.primary, Scheme.tertiary, Scheme.primary],
                                             startPoint: .topLeading, endPoint: .bottomTrailing))
                    RoundedRectangle(cornerRadius: 14)
                        .fill(.white)
                        .padding(2)
                    QRImage(content: qrCode)
                        .padding(qrSize * 0.025 + 2)
                }
                .frame(width: qrSize, height: qrSize)
                .padding(.vertical, 8)
                instructions
            } else {
                ProgressView()
                    .controlSize(.large)
                    .tint(Scheme.primary)
                    .frame(width: qrSize, height: qrSize)
                    .padding(.vertical, 8)
                instructions
            }
        }
        .frame(maxWidth: .infinity)
        .task(id: isQrFailed) {
            if isQrFailed {
                try? await Task.sleep(for: .seconds(3))
                showQrFailed = true
            } else {
                showQrFailed = false
            }
        }
    }

    private var instructions: some View {
        Text("login_qr_instructions")
            .textStyle(.bodyMedium)
            .foregroundStyle(Scheme.onSurfaceVariant)
            .multilineTextAlignment(.center)
            .padding(.horizontal, 16)
            .padding(.top, 8)
    }
}

/// `QrCodeImage`.
private struct QRImage: View {
    let content: String

    var body: some View {
        if let image = Self.render(content) {
            Image(uiImage: image)
                .interpolation(.none)
                .resizable()
                .aspectRatio(1, contentMode: .fit)
        }
    }

    private static func render(_ content: String) -> UIImage? {
        let filter = CIFilter.qrCodeGenerator()
        filter.message = Data(content.utf8)
        filter.correctionLevel = "M"
        guard let output = filter.outputImage,
              let cg = CIContext().createCGImage(output, from: output.extent) else { return nil }
        return UIImage(cgImage: cg)
    }
}

/// `TwoFactorAuthScreenContent`.
private struct TwoFactorAuthScreenContent: View {
    @Bindable var session: SteamSession
    @FocusState private var codeFocused: Bool

    private var message: LocalizedStringKey {
        if session.previousCodeIncorrect { return "steam_2fa_incorrect" }
        switch session.loginResult {
        case .deviceAuth: return "steam_2fa_device"
        case .deviceConfirm: return "steam_2fa_confirmation"
        case .emailAuth: return "steam_2fa_email \(session.guardEmail ?? "...")"
        default: return ""
        }
    }

    var body: some View {
        VStack(spacing: 0) {
            Text(message)
                .textStyle(.bodyLarge)
                .foregroundStyle(Scheme.onSurfaceVariant)
                .multilineTextAlignment(.center)
                .padding(.bottom, 24)

            switch session.loginResult {
            case .deviceConfirm:
                ProgressView().progressViewStyle(.linear).tint(Scheme.primary)
                Spacer().frame(height: 16)
                Button(action: session.useGuardTotp) {
                    Text("steam_2fa_use_guard_totp")
                        .textStyle(.labelLarge)
                        .foregroundStyle(Scheme.primary)
                        .padding(.horizontal, 12).padding(.vertical, 10)
                }
            case .emailAuth, .deviceAuth:
                VStack(alignment: .leading, spacing: 8) {
                    Text("two_factor_verification_code")
                        .textStyle(.bodyMedium, weight: .medium)
                        .foregroundStyle(Scheme.onSurface)
                    OutlinedField(label: "two_factor_enter_code", text: $session.twoFactorCode, isFocused: codeFocused) {
                        TextField("", text: $session.twoFactorCode,
                                  prompt: Text("two_factor_enter_code").foregroundColor(Scheme.onSurfaceVariant.opacity(0.7)))
                            .textInputAutocapitalization(.characters)
                            .autocorrectionDisabled()
                            .textContentType(.oneTimeCode)
                            .submitLabel(.done)
                            .focused($codeFocused)
                            .onSubmit { if session.twoFactorCode.count >= 5 { session.submitTwoFactor() } }
                            .onChange(of: session.twoFactorCode) { _, value in
                                let filtered = String(value.filter { $0.isLetter || $0.isNumber }.prefix(5))
                                if filtered != value { session.twoFactorCode = filtered }
                            }
                    }
                }
                FilledButton(title: "two_factor_login", enabled: session.twoFactorCode.count == 5) {
                    codeFocused = false
                    session.submitTwoFactor()
                }
                .padding(.top, 24)
            default:
                LoadingScreen()
            }
        }
        .frame(maxWidth: .infinity, minHeight: 350)
        .padding(32)
        .onAppear { codeFocused = session.loginResult != .deviceConfirm }
    }
}

/// `LoadingScreen`.
struct LoadingScreen: View {
    var body: some View {
        ProgressView()
            .controlSize(.large)
            .tint(Scheme.primary)
            .frame(maxWidth: .infinity, maxHeight: .infinity)
    }
}

/// A Material snackbar.
struct Snackbar: View {
    let text: String
    let onDismiss: () -> Void

    var body: some View {
        Text(text)
            .textStyle(.bodyMedium)
            .foregroundStyle(Scheme.background)
            .padding(.horizontal, 16)
            .padding(.vertical, 14)
            .frame(maxWidth: 600, alignment: .leading)
            .background(Scheme.onSurface, in: RoundedRectangle(cornerRadius: 4))
            .padding(.horizontal, 12)
            .task {
                try? await Task.sleep(for: .seconds(4))
                onDismiss()
            }
            .onTapGesture(perform: onDismiss)
            .transition(.move(edge: .bottom).combined(with: .opacity))
    }
}

extension Bundle {
    var displayName: String {
        object(forInfoDictionaryKey: "CFBundleDisplayName") as? String
            ?? object(forInfoDictionaryKey: "CFBundleName") as? String ?? "GameNative"
    }

    var version: String {
        object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? ""
    }
}

enum AppLinks {
    static let sourceCode = "https://github.com/rtmtree/GameNative-iOS"
    static let privacyPolicy = "https://github.com/rtmtree/GameNative-iOS/blob/ios/PrivacyPolicy/README.md"
    static let support = "https://discord.com/invite/s9E6aaGb44"
    static let upstream = "https://github.com/utkarshdalal/GameNative"
}
