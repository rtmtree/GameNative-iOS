import Foundation

/// Getting a token Steam will accept from a *client*.
///
/// The web sign-in in `SteamLoginView` produces a session that reads the
/// library, and that is all it can do: its token is issued for the website, and
/// the CM refuses it. Downloading needs a client token, and the way to get one
/// without ever handling a password is Steam's QR flow — the same one the login
/// page offers under "Show me a QR code". The user approves in the Steam Mobile
/// app; nothing secret passes through here.
///
/// The QR flow is here too, and it works — but only with a second device to
/// scan from. Steam's app refuses a challenge that arrives as a link rather
/// than through its own camera ("For security purposes, please scan the Steam
/// QR code again"), which is deliberate anti-phishing and leaves one phone with
/// no way to approve itself. So the client's own sign-in is here as well:
/// account name and a password encrypted under Steam's key, then Steam Guard —
/// usually a tap in the Steam app, no camera involved.
///
/// These are ordinary HTTPS calls to `IAuthenticationService`, protobuf in and
/// protobuf out, so none of the CM machinery is needed to get the token.
enum SteamAuthService {

    static let base = "https://api.steampowered.com/IAuthenticationService"

    enum AuthError: LocalizedError {
        case badResponse(Int)
        case malformed
        case noChallenge
        case expired
        case rejected(UInt32)

        var errorDescription: String? {
            switch self {
            case .badResponse(let code): return "Steam returned HTTP \(code)."
            case .malformed: return "Unexpected response from Steam's sign-in service."
            case .noChallenge: return "Steam did not return a sign-in code."
            case .expired: return "The sign-in code expired. Start again."
            case .rejected(let result): return Self.explain(result)
            }
        }

        /// Steam reports failures as an `EResult` in a header, with HTTP 200.
        /// The few that a person signing in can actually act on are named.
        private static func explain(_ result: UInt32) -> String {
            switch result {
            case 5: return "That account name or password was not accepted."
            case 15: return "Steam refused this sign-in for this account."
            case 20: return "Steam is not answering right now. Try again shortly."
            case 65, 88: return "That Steam Guard code was not accepted."
            case 84: return "Too many attempts. Steam is asking you to wait a while."
            default: return "Steam refused the sign-in (error \(result))."
            }
        }
    }

    /// `EAuthSessionGuardType` — how Steam wants this sign-in confirmed.
    enum GuardType: UInt64 {
        case none = 1
        case emailCode = 2
        case deviceCode = 3
        case deviceConfirmation = 4
        case emailConfirmation = 5
    }

    /// A sign-in begun with credentials, waiting on Steam Guard.
    struct AuthSession: Equatable {
        var clientID: UInt64
        var requestID: Data
        var interval: TimeInterval
        var steamID: UInt64
        /// What Steam will accept as confirmation, in the order it listed them.
        var confirmations: [GuardType]
        /// Steam's own note about the confirmation — a masked email, usually.
        var message: String

        /// A tap in the Steam app beats typing a code, when Steam allows it.
        var preferred: GuardType? {
            confirmations.first { $0 == .deviceConfirmation } ?? confirmations.first
        }
    }

    /// The key Steam issues to encrypt one account's password with.
    struct PublicKey: Equatable {
        var modulus: String
        var exponent: String
        var timestamp: UInt64
    }

    /// `EAuthTokenPlatformType`. `SteamClient` is what makes the resulting token
    /// usable for a client logon — a `WebBrowser` token is what we already have
    /// and cannot use.
    enum PlatformType: UInt64 {
        case steamClient = 1
        case webBrowser = 2
        case mobileApp = 3
    }

    struct QRSession: Equatable {
        var clientID: UInt64
        var requestID: Data
        /// The URL encoded into the QR image. Steam rotates it; polling hands
        /// back a replacement to display.
        var challengeURL: String
        /// Seconds Steam asks us to wait between polls.
        var interval: TimeInterval
    }

    struct Credentials: Equatable {
        let refreshToken: String
        let accessToken: String
        let accountName: String
        let steamID: UInt64
    }

    enum PollResult: Equatable {
        /// Still waiting for the user to approve, with the code to show now.
        case pending(QRSession)
        case signedIn(Credentials)
    }

    // MARK: - Beginning

    static func beginQRSession(deviceName: String = "GameNative",
                               session: URLSession = .shared) async throws -> QRSession {
        var request = ProtoWire.Writer()
        request.string(1, deviceName)                               // device_friendly_name
        request.varint(2, PlatformType.steamClient.rawValue)        // platform_type

        let data = try await post("BeginAuthSessionViaQR", body: request.data, session: session)

        var clientID: UInt64 = 0
        var challengeURL = ""
        var requestID = Data()
        var interval: TimeInterval = 5
        var reader = ProtoWire.Reader(data)
        while let field = reader.next() {
            switch field.field {
            case 1: clientID = field.value.uint
            case 2: challengeURL = field.value.string
            case 3: requestID = field.value.data
            case 4: interval = TimeInterval(Float(bitPattern: UInt32(truncatingIfNeeded: field.value.uint)))
            default: break
            }
        }
        guard clientID != 0, !challengeURL.isEmpty, !requestID.isEmpty else {
            throw AuthError.noChallenge
        }
        return QRSession(clientID: clientID, requestID: requestID,
                         challengeURL: challengeURL,
                         interval: interval > 0 ? interval : 5)
    }

    // MARK: - Signing in with credentials

    /// Steam issues a fresh RSA key per account name, with a timestamp that has
    /// to come back alongside the ciphertext.
    static func publicKey(for accountName: String,
                          session: URLSession = .shared) async throws -> PublicKey {
        var request = ProtoWire.Writer()
        request.string(1, accountName)

        let data = try await get("GetPasswordRSAPublicKey", body: request.data, session: session)

        var key = PublicKey(modulus: "", exponent: "", timestamp: 0)
        var reader = ProtoWire.Reader(data)
        while let field = reader.next() {
            switch field.field {
            case 1: key.modulus = field.value.string
            case 2: key.exponent = field.value.string
            case 3: key.timestamp = field.value.uint
            default: break
            }
        }
        guard !key.modulus.isEmpty, !key.exponent.isEmpty else { throw AuthError.malformed }
        return key
    }

    /// Begins a sign-in. The password is encrypted here and never sent as text.
    static func beginSession(accountName: String, password: String,
                             deviceName: String = "GameNative",
                             session: URLSession = .shared) async throws -> AuthSession {
        let key = try await publicKey(for: accountName, session: session)
        let encrypted = try SteamRSA.encrypt(password,
                                             modulusHex: key.modulus,
                                             exponentHex: key.exponent)

        var details = ProtoWire.Writer()
        details.string(1, deviceName)
        details.varint(2, PlatformType.steamClient.rawValue)

        var request = ProtoWire.Writer()
        request.string(1, deviceName)                               // device_friendly_name
        request.string(2, accountName)
        request.string(3, encrypted)
        request.varint(4, key.timestamp)
        request.bool(5, true)                                       // remember_login
        request.varint(6, PlatformType.steamClient.rawValue)
        request.varint(7, 1)                                        // persistence: persistent
        request.bytes(9, details.data)                              // device_details

        let data = try await post("BeginAuthSessionViaCredentials", body: request.data, session: session)

        var built = AuthSession(clientID: 0, requestID: Data(), interval: 5,
                                steamID: 0, confirmations: [], message: "")
        var reader = ProtoWire.Reader(data)
        while let field = reader.next() {
            switch field.field {
            case 1: built.clientID = field.value.uint
            case 2: built.requestID = field.value.data
            case 3: built.interval = TimeInterval(Float(bitPattern: UInt32(truncatingIfNeeded: field.value.uint)))
            case 4: appendConfirmation(field.value.data, to: &built)
            case 5: built.steamID = field.value.uint
            default: break
            }
        }
        guard built.clientID != 0, !built.requestID.isEmpty else { throw AuthError.malformed }
        if built.interval <= 0 { built.interval = 5 }
        return built
    }

    private static func appendConfirmation(_ data: Data, to session: inout AuthSession) {
        var reader = ProtoWire.Reader(data)
        while let field = reader.next() {
            switch field.field {
            case 1:
                if let type = GuardType(rawValue: field.value.uint) { session.confirmations.append(type) }
            case 2:
                if session.message.isEmpty { session.message = field.value.string }
            default: break
            }
        }
    }

    /// Hands Steam a code the user read out of the Steam app or their email.
    static func submit(code: String, type: GuardType, to auth: AuthSession,
                       session: URLSession = .shared) async throws {
        var request = ProtoWire.Writer()
        request.varint(1, auth.clientID)
        request.varint(2, auth.steamID)
        request.string(3, code)
        request.varint(4, type.rawValue)

        _ = try await post("UpdateAuthSessionWithSteamGuardCode", body: request.data, session: session)
    }

    /// One poll of a credentials sign-in. Nothing to redisplay, so unlike the QR
    /// version this is only "not yet" or "here is the token".
    static func poll(_ auth: AuthSession, session: URLSession = .shared) async throws -> Credentials? {
        var request = ProtoWire.Writer()
        request.varint(1, auth.clientID)
        request.bytes(2, auth.requestID)

        let data = try await post("PollAuthSessionStatus", body: request.data, session: session)

        var refreshToken = ""
        var accessToken = ""
        var accountName = ""
        var reader = ProtoWire.Reader(data)
        while let field = reader.next() {
            switch field.field {
            case 3: refreshToken = field.value.string
            case 4: accessToken = field.value.string
            case 6: accountName = field.value.string
            default: break
            }
        }
        guard !refreshToken.isEmpty else { return nil }
        // The account's own id is in the token, but Steam already named it when
        // the session began, so prefer that and fall back to the token.
        let steamID = auth.steamID != 0 ? auth.steamID : steamID(fromJWT: refreshToken)
        guard let steamID else { throw AuthError.malformed }
        return Credentials(refreshToken: refreshToken, accessToken: accessToken,
                           accountName: accountName, steamID: steamID)
    }

    // MARK: - Polling

    /// One poll. Steam answers immediately either way, so the waiting is the
    /// caller's to do at `session.interval`.
    static func poll(_ qr: QRSession, session: URLSession = .shared) async throws -> PollResult {
        var request = ProtoWire.Writer()
        request.varint(1, qr.clientID)
        request.bytes(2, qr.requestID)

        let data = try await post("PollAuthSessionStatus", body: request.data, session: session)

        var updated = qr
        var refreshToken = ""
        var accessToken = ""
        var accountName = ""
        var reader = ProtoWire.Reader(data)
        while let field = reader.next() {
            switch field.field {
            case 1: if field.value.uint != 0 { updated.clientID = field.value.uint }
            case 2: if !field.value.string.isEmpty { updated.challengeURL = field.value.string }
            case 3: refreshToken = field.value.string
            case 4: accessToken = field.value.string
            case 6: accountName = field.value.string
            default: break
            }
        }

        guard !refreshToken.isEmpty else { return .pending(updated) }
        guard let steamID = steamID(fromJWT: refreshToken) else { throw AuthError.malformed }
        return .signedIn(Credentials(refreshToken: refreshToken,
                                     accessToken: accessToken,
                                     accountName: accountName,
                                     steamID: steamID))
    }

    /// The account the token belongs to.
    ///
    /// Steam's refresh token is a JWT whose `sub` claim is the SteamID, so no
    /// extra request is needed to learn who just signed in. Only the claims are
    /// read — the signature is Steam's to check, and we are not the party it
    /// protects.
    static func steamID(fromJWT token: String) -> UInt64? {
        let parts = token.split(separator: ".")
        guard parts.count >= 2 else { return nil }

        var payload = String(parts[1])
            .replacingOccurrences(of: "-", with: "+")
            .replacingOccurrences(of: "_", with: "/")
        // base64url drops the padding that Foundation's decoder requires.
        while payload.count % 4 != 0 { payload += "=" }

        guard let data = Data(base64Encoded: payload),
              let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let sub = json["sub"] as? String else { return nil }
        return UInt64(sub)
    }

    // MARK: - Transport

    /// `IAuthenticationService` takes its protobuf base64'd in a form field and
    /// answers with raw protobuf bytes.
    private static func post(_ method: String, body: Data,
                             session: URLSession) async throws -> Data {
        guard let url = URL(string: "\(base)/\(method)/v1/") else { throw AuthError.malformed }

        var request = URLRequest(url: url)
        request.httpMethod = "POST"
        request.setValue("application/x-www-form-urlencoded", forHTTPHeaderField: "Content-Type")

        let encoded = body.base64EncodedString()
            .addingPercentEncoding(withAllowedCharacters: formSafe) ?? ""
        request.httpBody = Data("input_protobuf_encoded=\(encoded)".utf8)

        return try await send(request, session: session)
    }

    /// `GetPasswordRSAPublicKey` is read-only and answers only to GET.
    private static func get(_ method: String, body: Data,
                            session: URLSession) async throws -> Data {
        let encoded = body.base64EncodedString()
            .addingPercentEncoding(withAllowedCharacters: formSafe) ?? ""
        guard let url = URL(string: "\(base)/\(method)/v1/?input_protobuf_encoded=\(encoded)") else {
            throw AuthError.malformed
        }
        return try await send(URLRequest(url: url), session: session)
    }

    private static let formSafe: CharacterSet = {
        var allowed = CharacterSet.alphanumerics
        allowed.insert(charactersIn: "-._~")
        return allowed
    }()

    /// Steam answers a refused sign-in with HTTP 200 and an `EResult` header, so
    /// the status code alone would report every rejection as success.
    private static func send(_ request: URLRequest, session: URLSession) async throws -> Data {
        let (data, response) = try await session.data(for: request)
        guard let http = response as? HTTPURLResponse else { throw AuthError.malformed }
        guard (200...299).contains(http.statusCode) else {
            throw AuthError.badResponse(http.statusCode)
        }
        if let header = http.value(forHTTPHeaderField: "x-eresult"),
           let result = UInt32(header), result != 1 {
            throw AuthError.rejected(result)
        }
        return data
    }
}
