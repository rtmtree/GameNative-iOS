import Foundation
import Observation

/// A connected Steam account. The refresh token Steam issues for a client is
/// the whole credential: it logs on to a CM to read the library, and it
/// authorises a download.
struct SteamAccount: Codable, Equatable {
    var steamID: String
    var refreshToken: String
    var accountName: String?
}

/// `ConnectionState`: whether Steam can be reached at all, which is what the
/// sign-in card shows before it lets anyone type.
enum ConnectionState {
    case connecting, connected, disconnected
}

/// `LoginScreen` and `LoginResult` from GameNative's `UserLoginState`.
enum LoginScreen {
    case credential, qr, twoFactor
}

enum LoginResult: Equatable {
    case none, deviceAuth, deviceConfirm, emailAuth, failed, success
}

/// The signed-in Steam account, its sign-in flow, and its library.
///
/// GameNative splits this across `SteamService`, `UserLoginViewModel` and
/// `LibraryViewModel`; here there is one place, because on iOS there is no
/// long-running service for the pieces to share. Each read opens its own CM
/// connection and closes it, the same way the download does.
@Observable
final class SteamSession {
    static let shared = SteamSession()

    /// Keychain names the earlier Steam sign-in used, so an account signed in
    /// before this app replaced that one is still signed in afterwards.
    private static let keychainService = "com.gamepiisii.steam"
    private static let keychainAccount = "account"

    private(set) var account: SteamAccount?
    private(set) var personaName: String?
    private(set) var avatarURL: URL?
    /// "Go offline": the library and downloads stay, nothing talks to Steam.
    var isOffline = false

    var isLoggedIn: Bool { account != nil }
    var steamID: UInt64? { account.flatMap { UInt64($0.steamID) } }
    var refreshToken: String? { account?.refreshToken }

    // MARK: Sign-in state (UserLoginState)

    var connectionState: ConnectionState = .connecting
    var loginScreen: LoginScreen = .qr
    var loginResult: LoginResult = .none
    var isLoggingIn = false
    var username = ""
    var password = ""
    var twoFactorCode = ""
    var previousCodeIncorrect = false
    /// Steam's note about where an email code went — a masked address.
    var guardEmail: String?
    var qrCode: String?
    var isQrFailed = false
    /// One-line messages for the sign-in screen's snackbar.
    var snackMessage: String?

    private var qrTask: Task<Void, Never>?
    private var pollTask: Task<Void, Never>?
    private var pendingAuth: SteamAuthService.AuthSession?

    // MARK: Library state

    private(set) var games: [SteamGame] = []
    private(set) var isLoading = false
    private(set) var isRefreshing = false
    private(set) var lastSync: Date?
    var libraryError: String?

    private init() {
        account = Self.loadAccount()
        games = Self.loadCachedLibrary()
        #if DEBUG
        // `-demoLibrary`: a handful of well-known apps, for looking at the
        // library without signing in. The art is Steam's public store art.
        if games.isEmpty, ProcessInfo.processInfo.arguments.contains("-demoLibrary") {
            let demo: [(Int, String)] = [
                (220, "Half-Life 2"), (400, "Portal"), (620, "Portal 2"), (105600, "Terraria"),
                (413150, "Stardew Valley"), (367520, "Hollow Knight"), (504230, "Celeste"),
                (391540, "Undertale"), (22380, "Fallout: New Vegas"), (632470, "Disco Elysium"),
                (1145360, "Hades"), (698780, "Doki Doki Literature Club!"),
            ]
            games = demo.map { id, name in
                SteamGame(appID: id, name: name, installBytes: Int64(id % 7 + 1) << 30)
            }
        }
        #endif
        if account != nil {
            loginResult = .success
            Task { await loadPersona() }
        }
    }

    // MARK: - Connection

    /// Reaches Steam's directory, which is the first thing a sign-in or a
    /// library read needs and the cheapest way to know the network works.
    func connect() async {
        connectionState = .connecting
        do {
            let servers = try await SteamCMClient.fetchServers()
            connectionState = servers.isEmpty ? .disconnected : .connected
        } catch {
            connectionState = .disconnected
        }
    }

    // MARK: - QR sign-in

    func onShowLoginScreen(_ screen: LoginScreen) {
        loginScreen = screen
        if screen == .qr { startQR() }
    }

    func onQrRetry() {
        isQrFailed = false
        startQR()
    }

    func startQR() {
        qrTask?.cancel()
        qrCode = nil
        isQrFailed = false
        qrTask = Task { [weak self] in
            var restarts = 0
            while !Task.isCancelled {
                do {
                    var qr = try await SteamAuthService.beginQRSession()
                    self?.qrCode = qr.challengeURL
                    while !Task.isCancelled {
                        try await Task.sleep(for: .seconds(qr.interval))
                        switch try await SteamAuthService.poll(qr) {
                        case .pending(let next):
                            qr = next
                            if self?.qrCode != next.challengeURL { self?.qrCode = next.challengeURL }
                        case .signedIn(let credentials):
                            await self?.finishSignIn(credentials)
                            return
                        }
                    }
                } catch is CancellationError {
                    return
                } catch {
                    // A QR session expires after a few minutes and its poll
                    // starts failing. Start a fresh one, but not forever: a
                    // session that cannot even begin is a real failure.
                    restarts += 1
                    if restarts > 3 {
                        self?.isQrFailed = true
                        return
                    }
                }
            }
        }
    }

    func stopQR() {
        qrTask?.cancel()
        qrTask = nil
    }

    // MARK: - Credential sign-in

    func onCredentialLogin() {
        let name = username.trimmingCharacters(in: .whitespaces)
        guard !name.isEmpty, !password.isEmpty else { return }
        isLoggingIn = true
        previousCodeIncorrect = false
        Task {
            do {
                let auth = try await SteamAuthService.beginSession(accountName: name, password: password)
                pendingAuth = auth
                password = ""
                isLoggingIn = false
                let kinds = Set(auth.confirmations)
                if kinds.isEmpty || kinds.contains(.none) {
                    isLoggingIn = true
                    startPolling(auth)
                } else {
                    stopQR()
                    loginScreen = .twoFactor
                    if kinds.contains(.deviceConfirmation) {
                        loginResult = .deviceConfirm
                        startPolling(auth)
                    } else if kinds.contains(.deviceCode) {
                        loginResult = .deviceAuth
                    } else if kinds.contains(.emailCode) {
                        guardEmail = auth.message.isEmpty ? nil : auth.message
                        loginResult = .emailAuth
                    } else {
                        // Email confirmation: a link to click, then the same poll.
                        loginResult = .deviceConfirm
                        startPolling(auth)
                    }
                }
            } catch {
                isLoggingIn = false
                loginResult = .failed
                snackMessage = error.localizedDescription
            }
        }
    }

    /// "Or use 2-factor auth code": from waiting on a tap in the Steam app to
    /// typing the authenticator's code.
    func useGuardTotp() {
        twoFactorCode = ""
        loginResult = .deviceAuth
    }

    func submitTwoFactor() {
        guard let auth = pendingAuth else { return }
        let code = twoFactorCode
        let type: SteamAuthService.GuardType = loginResult == .emailAuth ? .emailCode : .deviceCode
        isLoggingIn = true
        Task {
            do {
                try await SteamAuthService.submit(code: code, type: type, to: auth)
                if let credentials = try await SteamAuthService.poll(auth) {
                    await finishSignIn(credentials)
                } else {
                    startPolling(auth)
                }
            } catch {
                isLoggingIn = false
                twoFactorCode = ""
                previousCodeIncorrect = true
            }
        }
    }

    /// Back from the Steam Guard step to the start, as the back gesture does.
    func cancelTwoFactor() {
        pollTask?.cancel()
        pendingAuth = nil
        twoFactorCode = ""
        previousCodeIncorrect = false
        loginResult = .none
        isLoggingIn = false
        onShowLoginScreen(.qr)
    }

    private func startPolling(_ auth: SteamAuthService.AuthSession) {
        pollTask?.cancel()
        pollTask = Task { [weak self] in
            // A sign-in waits on a person, so it is given a few minutes, polled
            // at the interval Steam asked for.
            let deadline = Date().addingTimeInterval(300)
            while !Task.isCancelled, Date() < deadline {
                do {
                    try await Task.sleep(for: .seconds(auth.interval))
                    if let credentials = try await SteamAuthService.poll(auth) {
                        await self?.finishSignIn(credentials)
                        return
                    }
                } catch is CancellationError {
                    return
                } catch {
                    self?.isLoggingIn = false
                    self?.loginResult = .failed
                    self?.snackMessage = error.localizedDescription
                    return
                }
            }
        }
    }

    private func finishSignIn(_ credentials: SteamAuthService.Credentials) async {
        stopQR()
        pollTask?.cancel()
        pendingAuth = nil
        let account = SteamAccount(steamID: String(credentials.steamID),
                                   refreshToken: credentials.refreshToken,
                                   accountName: credentials.accountName.isEmpty ? nil : credentials.accountName)
        self.account = account
        if let data = try? JSONEncoder().encode(account) {
            try? Keychain.save(data, account: Self.keychainAccount, service: Self.keychainService)
        }
        isOffline = false
        isLoggingIn = false
        loginResult = .success
        Prefs.shared.skippedLogin = false
        await loadPersona()
        await refreshLibrary(force: true)
    }

    func signOut() {
        stopQR()
        pollTask?.cancel()
        account = nil
        personaName = nil
        avatarURL = nil
        games = []
        lastSync = nil
        loginResult = .none
        loginScreen = .qr
        username = ""
        password = ""
        twoFactorCode = ""
        Keychain.delete(account: Self.keychainAccount, service: Self.keychainService)
        Self.clearCachedLibrary()
    }

    // MARK: - Profile

    /// The public profile's name and avatar. Read from the community profile's
    /// XML rather than a Web API, which would need a key.
    private func loadPersona() async {
        guard let steamID else { return }
        personaName = account?.accountName
        guard let url = URL(string: "https://steamcommunity.com/profiles/\(steamID)/?xml=1"),
              let (data, _) = try? await URLSession.shared.data(from: url),
              let xml = String(data: data, encoding: .utf8) else { return }
        func field(_ name: String) -> String? {
            guard let open = xml.range(of: "<\(name)>"),
                  let close = xml.range(of: "</\(name)>", range: open.upperBound..<xml.endIndex) else { return nil }
            var value = String(xml[open.upperBound..<close.lowerBound])
            if value.hasPrefix("<![CDATA["), value.hasSuffix("]]>") {
                value = String(value.dropFirst(9).dropLast(3))
            }
            return value.isEmpty ? nil : value
        }
        if let name = field("steamID") { personaName = name }
        if let avatar = field("avatarFull") ?? field("avatarMedium") { avatarURL = URL(string: avatar) }
    }

    // MARK: - Library

    /// Reads the library over the client protocol: log on, take the licence
    /// list Steam pushes, then ask PICS what those packages contain.
    func refreshLibrary(force: Bool = false) async {
        guard let token = refreshToken, let steamID, !isOffline else { return }
        if !force, let lastSync, Date().timeIntervalSince(lastSync) < 300, !games.isEmpty { return }
        guard !isLoading, !isRefreshing else { return }

        if games.isEmpty { isLoading = true } else { isRefreshing = true }
        libraryError = nil
        defer {
            isLoading = false
            isRefreshing = false
        }

        do {
            let client = SteamCMClient()
            defer { client.disconnect() }
            try await Self.logOn(client, steamID: steamID, token: token)
            let licences = try await client.awaitLicenses()
            let owned = try await client.ownedApps(licences: licences)
            let loaded = owned.names.map { id, name in
                SteamGame(appID: Int(id), name: name, details: owned.details[id],
                          installBytes: owned.sizes[id],
                          is64BitOnly: owned.sixtyFourBitOnly.contains(id))
            }
            games = loaded
            lastSync = Date()
            Self.cacheLibrary(loaded)
        } catch is CancellationError {
        } catch let error as URLError where error.code == .cancelled {
        } catch {
            SteamLog.log("library refresh failed: \(error.localizedDescription)")
            libraryError = error.localizedDescription
        }
    }

    func game(_ appID: Int) -> SteamGame? {
        games.first { $0.appID == appID }
    }

    /// Reaches a CM and logs on, trying the least-loaded servers in turn.
    static func logOn(_ client: SteamCMClient, steamID: UInt64, token: String) async throws {
        var lastError: Error?
        for endpoint in try await SteamCMClient.fetchServers().prefix(3) {
            do {
                try client.connect(to: endpoint)
                _ = try await client.logOn(steamID: steamID, accessToken: token)
                return
            } catch {
                lastError = error
                client.disconnect()
            }
        }
        throw lastError ?? SteamCMClient.CMError.noServers
    }

    /// A Valve-signed proof that this account owns `appID`, for whatever starts
    /// the game to hand to a wrapper that asks the Steam client for one.
    func appOwnershipTicket(appID: UInt32) async throws -> Data {
        guard let token = refreshToken, let steamID else { throw SteamCMClient.CMError.notConnected }
        let client = SteamCMClient()
        defer { client.disconnect() }
        try await Self.logOn(client, steamID: steamID, token: token)
        return try await client.appOwnershipTicket(appID: appID)
    }

    // MARK: - Persistence

    private static func loadAccount() -> SteamAccount? {
        guard let data = Keychain.load(account: keychainAccount, service: keychainService) else { return nil }
        return try? JSONDecoder().decode(SteamAccount.self, from: data)
    }

    private static var cacheURL: URL? {
        try? FileManager.default.url(for: .applicationSupportDirectory, in: .userDomainMask,
                                     appropriateFor: nil, create: true)
            .appendingPathComponent("steam_library_v2.json")
    }

    private static func cacheLibrary(_ games: [SteamGame]) {
        guard let cacheURL, let data = try? JSONEncoder().encode(games) else { return }
        try? data.write(to: cacheURL, options: .atomic)
    }

    private static func loadCachedLibrary() -> [SteamGame] {
        guard let cacheURL, let data = try? Data(contentsOf: cacheURL) else { return [] }
        return (try? JSONDecoder().decode([SteamGame].self, from: data)) ?? []
    }

    private static func clearCachedLibrary() {
        guard let cacheURL else { return }
        try? FileManager.default.removeItem(at: cacheURL)
    }
}

/// One place Steam progress is printed from, debug builds only.
nonisolated enum SteamLog {
    private static let start = Date()

    static func log(_ message: @autoclosure () -> String) {
        #if DEBUG
        print(String(format: "[steam %7.3f] %@", Date().timeIntervalSince(start), message()))
        #endif
    }
}
