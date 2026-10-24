import Foundation
import Security

/// Encrypting a password the way Steam's own client does.
///
/// Steam hands out a fresh 2048-bit RSA public key per account name, and the
/// password is encrypted under it — PKCS#1 v1.5, base64 — before it is sent.
/// The plaintext never leaves the device and is never stored; what travels is
/// ciphertext only Steam can open.
///
/// The fiddly part is that Steam gives the key as two hex numbers rather than
/// anything a system API accepts, so the DER for a PKCS#1 `RSAPublicKey` is
/// assembled here by hand and handed to `SecKeyCreateWithData`.
enum SteamRSA {

    enum RSAError: LocalizedError {
        case malformedKey
        case encryptionFailed(String)

        var errorDescription: String? {
            switch self {
            case .malformedKey:
                return "Steam sent a sign-in key this app could not read."
            case .encryptionFailed(let why):
                return "The password could not be encrypted for Steam: \(why)"
            }
        }
    }

    /// Encrypts `text` under Steam's key, base64 as Steam expects it.
    static func encrypt(_ text: String, modulusHex: String, exponentHex: String) throws -> String {
        guard let modulus = data(fromHex: modulusHex),
              let exponent = data(fromHex: exponentHex),
              !modulus.isEmpty, !exponent.isEmpty else {
            throw RSAError.malformedKey
        }

        let attributes: [String: Any] = [
            kSecAttrKeyType as String: kSecAttrKeyTypeRSA,
            kSecAttrKeyClass as String: kSecAttrKeyClassPublic,
            kSecAttrKeySizeInBits as String: modulus.count * 8,
        ]
        var error: Unmanaged<CFError>?
        guard let key = SecKeyCreateWithData(publicKeyDER(modulus: modulus, exponent: exponent) as CFData,
                                             attributes as CFDictionary, &error) else {
            throw RSAError.encryptionFailed(message(from: error))
        }
        guard let encrypted = SecKeyCreateEncryptedData(key, .rsaEncryptionPKCS1,
                                                        Data(text.utf8) as CFData, &error) else {
            throw RSAError.encryptionFailed(message(from: error))
        }
        return (encrypted as Data).base64EncodedString()
    }

    // MARK: - DER

    /// A PKCS#1 `RSAPublicKey`: `SEQUENCE { INTEGER modulus, INTEGER exponent }`.
    static func publicKeyDER(modulus: Data, exponent: Data) -> Data {
        let body = derInteger(modulus) + derInteger(exponent)
        return Data([0x30]) + derLength(body.count) + body
    }

    /// DER integers are signed, so a number whose top bit is set needs a zero
    /// byte in front or it reads as negative.
    private static func derInteger(_ value: Data) -> Data {
        var body = Data(value.drop { $0 == 0 })
        if body.isEmpty { body = Data([0]) }
        if body[body.startIndex] & 0x80 != 0 { body.insert(0, at: body.startIndex) }
        return Data([0x02]) + derLength(body.count) + body
    }

    private static func derLength(_ count: Int) -> Data {
        if count < 0x80 { return Data([UInt8(count)]) }
        var bytes: [UInt8] = []
        var remaining = count
        while remaining > 0 {
            bytes.insert(UInt8(remaining & 0xFF), at: 0)
            remaining >>= 8
        }
        return Data([0x80 | UInt8(bytes.count)] + bytes)
    }

    // MARK: - Helpers

    static func data(fromHex hex: String) -> Data? {
        let characters = Array(hex)
        guard characters.count % 2 == 0 else { return nil }
        var bytes = Data(capacity: characters.count / 2)
        for index in stride(from: 0, to: characters.count, by: 2) {
            guard let byte = UInt8(String(characters[index ... index + 1]), radix: 16) else { return nil }
            bytes.append(byte)
        }
        return bytes
    }

    private static func message(from error: Unmanaged<CFError>?) -> String {
        guard let error = error?.takeRetainedValue() else { return "unknown error" }
        return CFErrorCopyDescription(error) as String? ?? "unknown error"
    }
}
