import CommonCrypto
import CryptoKit
import Foundation
import Security

/// `.musecred` encrypted credential archive, byte-compatible with the
/// Windows app (format spec: FEATURES.md section 2).
///
/// Envelope: 56-byte header + ciphertext + 16-byte GCM tag.
/// Header: magic "MUSECRED", version, KDF id, iterations, cipher id and
/// plaintext length as little-endian Int32, then 16-byte salt, 12-byte nonce.
/// Key: PBKDF2-HMAC-SHA256, 600,000 iterations, 32-byte output.
/// Cipher: AES-256-GCM with the whole 56-byte header as AAD.
enum CredentialArchive {
    static let magic = "MUSECRED"
    static let version: Int32 = 1
    static let kdfID: Int32 = 1
    static let iterations: Int32 = 600_000
    static let cipherID: Int32 = 1
    static let headerLength = 56
    static let tagLength = 16
    static let maxFileLength = 64 * 1024 * 1024

    enum ArchiveError: Error {
        /// Wrong password or corrupted/tampered file (intentionally one case).
        case authenticationFailed
        case unsupportedVersion
        /// Export payload exceeds what the importer accepts; the
        /// export is refused instead of writing an unimportable file.
        case tooLarge
    }

    // MARK: - Plaintext models (PascalCase keys, every field always present)

    struct Payload: Codable {
        var version: Int
        var createdUtc: String
        var accounts: [ArchiveAccount]

        enum CodingKeys: String, CodingKey {
            case version = "Version"
            case createdUtc = "CreatedUtc"
            case accounts = "Accounts"
        }
    }

    struct ArchiveAccount: Codable {
        var name: String
        var avatar: String
        var tags: [String]
        var avatarImage: String?
        var avatarExtension: String
        var cookiesCaptured: Bool
        var cookies: [ArchiveCookie]

        enum CodingKeys: String, CodingKey {
            case name = "Name"
            case avatar = "Avatar"
            case tags = "Tags"
            case avatarImage = "AvatarImage"
            case avatarExtension = "AvatarExtension"
            case cookiesCaptured = "CookiesCaptured"
            case cookies = "Cookies"
        }

        init(
            name: String, avatar: String,
            tags: [String], avatarImage: String?, avatarExtension: String,
            cookiesCaptured: Bool, cookies: [ArchiveCookie]
        ) {
            self.name = name
            self.avatar = avatar
            self.tags = tags
            self.avatarImage = avatarImage
            self.avatarExtension = avatarExtension
            self.cookiesCaptured = cookiesCaptured
            self.cookies = cookies
        }

        init(from decoder: Decoder) throws {
            let container = try decoder.container(keyedBy: CodingKeys.self)
            name = try container.decode(String.self, forKey: .name)
            avatar = try container.decode(String.self, forKey: .avatar)
            // Archives written by older builds carry two extra
            // keys for a removed feature; unknown keys are
            // ignored here (the strict validator below still
            // type-checks them when present).
            tags = try container.decode([String].self, forKey: .tags)
            avatarImage = try container.decodeIfPresent(String.self, forKey: .avatarImage)
            avatarExtension = try container.decode(String.self, forKey: .avatarExtension)
            cookiesCaptured = try container.decode(Bool.self, forKey: .cookiesCaptured)
            cookies = try container.decode([ArchiveCookie].self, forKey: .cookies)
        }

        func encode(to encoder: Encoder) throws {
            var container = encoder.container(keyedBy: CodingKeys.self)
            try container.encode(name, forKey: .name)
            try container.encode(avatar, forKey: .avatar)
            try container.encode(tags, forKey: .tags)
            // Must emit an explicit null; the strict importer rejects a
            // missing key.
            if let avatarImage {
                try container.encode(avatarImage, forKey: .avatarImage)
            } else {
                try container.encodeNil(forKey: .avatarImage)
            }
            try container.encode(avatarExtension, forKey: .avatarExtension)
            try container.encode(cookiesCaptured, forKey: .cookiesCaptured)
            try container.encode(cookies, forKey: .cookies)
        }
    }

    struct ArchiveCookie: Codable, Equatable {
        var name: String
        var value: String
        var domain: String
        var path: String
        var isSecure: Bool
        var isHttpOnly: Bool
        var isSession: Bool
        var sameSite: String
        var expiresUnixSeconds: Double?

        enum CodingKeys: String, CodingKey {
            case name = "Name"
            case value = "Value"
            case domain = "Domain"
            case path = "Path"
            case isSecure = "IsSecure"
            case isHttpOnly = "IsHttpOnly"
            case isSession = "IsSession"
            case sameSite = "SameSite"
            case expiresUnixSeconds = "ExpiresUnixSeconds"
        }

        init(
            name: String, value: String, domain: String, path: String,
            isSecure: Bool, isHttpOnly: Bool, isSession: Bool,
            sameSite: String, expiresUnixSeconds: Double?
        ) {
            self.name = name
            self.value = value
            self.domain = domain
            self.path = path
            self.isSecure = isSecure
            self.isHttpOnly = isHttpOnly
            self.isSession = isSession
            self.sameSite = sameSite
            self.expiresUnixSeconds = expiresUnixSeconds
        }

        init(from decoder: Decoder) throws {
            let container = try decoder.container(keyedBy: CodingKeys.self)
            name = try container.decode(String.self, forKey: .name)
            value = try container.decode(String.self, forKey: .value)
            domain = try container.decode(String.self, forKey: .domain)
            path = try container.decode(String.self, forKey: .path)
            isSecure = try container.decode(Bool.self, forKey: .isSecure)
            isHttpOnly = try container.decode(Bool.self, forKey: .isHttpOnly)
            isSession = try container.decode(Bool.self, forKey: .isSession)
            sameSite = try container.decode(String.self, forKey: .sameSite)
            expiresUnixSeconds = try container.decodeIfPresent(Double.self, forKey: .expiresUnixSeconds)
        }

        func encode(to encoder: Encoder) throws {
            var container = encoder.container(keyedBy: CodingKeys.self)
            try container.encode(name, forKey: .name)
            try container.encode(value, forKey: .value)
            try container.encode(domain, forKey: .domain)
            try container.encode(path, forKey: .path)
            try container.encode(isSecure, forKey: .isSecure)
            try container.encode(isHttpOnly, forKey: .isHttpOnly)
            try container.encode(isSession, forKey: .isSession)
            try container.encode(sameSite, forKey: .sameSite)
            if let expiresUnixSeconds {
                try container.encode(expiresUnixSeconds, forKey: .expiresUnixSeconds)
            } else {
                try container.encodeNil(forKey: .expiresUnixSeconds)
            }
        }
    }

    // MARK: - Envelope

    static func encrypt(payload: Payload, password: String) throws -> Data {
        // Floor enforced here too, not only in the UI sheet;
        // decrypt stays permissive for cross-platform files.
        guard password.count >= 12, password.count <= 1024 else {
            throw ArchiveError.authenticationFailed
        }
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        let plaintext = try encoder.encode(payload)
        // Never write a file the importer would reject for size
        // (and never let the Int32 length field trap/overflow).
        guard plaintext.count <= maxFileLength - headerLength - tagLength else {
            throw ArchiveError.tooLarge
        }

        let salt = try randomBytes(count: 16)
        let nonceData = try randomBytes(count: 12)

        var header = Data()
        header.append(Data(magic.utf8))
        header.appendLittleEndian(version)
        header.appendLittleEndian(kdfID)
        header.appendLittleEndian(iterations)
        header.appendLittleEndian(cipherID)
        header.appendLittleEndian(Int32(plaintext.count))
        header.append(salt)
        header.append(nonceData)
        precondition(header.count == headerLength)

        let key = try deriveKey(password: password, salt: salt)
        let nonce = try AES.GCM.Nonce(data: nonceData)
        let sealed = try AES.GCM.seal(plaintext, using: key, nonce: nonce, authenticating: header)

        var output = header
        output.append(sealed.ciphertext)
        output.append(sealed.tag)
        return output
    }

    static func decrypt(data: Data, password: String) throws -> Payload {
        guard !password.isEmpty, password.count <= 1024 else {
            throw ArchiveError.authenticationFailed
        }
        // Validate the envelope before running the expensive KDF.
        guard data.count > headerLength + tagLength, data.count <= maxFileLength else {
            throw ArchiveError.authenticationFailed
        }
        let header = data.prefix(headerLength)
        guard String(bytes: header.prefix(8), encoding: .ascii) == magic else {
            throw ArchiveError.authenticationFailed
        }
        func int32(at offset: Int) -> Int32 {
            let bytes = [UInt8](header.dropFirst(offset).prefix(4))
            let raw = UInt32(bytes[0])
                | (UInt32(bytes[1]) << 8)
                | (UInt32(bytes[2]) << 16)
                | (UInt32(bytes[3]) << 24)
            return Int32(bitPattern: raw)
        }
        guard int32(at: 8) == version else {
            throw ArchiveError.unsupportedVersion
        }
        // Fixed parameters only; never honour values edited into the file.
        guard int32(at: 12) == kdfID,
              int32(at: 16) == iterations,
              int32(at: 20) == cipherID else {
            throw ArchiveError.authenticationFailed
        }
        let plaintextLength = Int(int32(at: 24))
        guard plaintextLength > 0,
              plaintextLength <= maxFileLength - headerLength - tagLength,
              plaintextLength == data.count - headerLength - tagLength else {
            throw ArchiveError.authenticationFailed
        }

        let salt = Data(header.dropFirst(28).prefix(16))
        let nonceData = Data(header.dropFirst(44).prefix(12))
        let ciphertext = data.dropFirst(headerLength).prefix(plaintextLength)
        let tag = data.suffix(tagLength)

        let key = try deriveKey(password: password, salt: salt)
        let nonce = try AES.GCM.Nonce(data: nonceData)
        let box = try AES.GCM.SealedBox(nonce: nonce, ciphertext: ciphertext, tag: tag)
        let plaintext: Data
        do {
            plaintext = try AES.GCM.open(box, using: key, authenticating: Data(header))
        } catch {
            throw ArchiveError.authenticationFailed
        }

        try validatePayloadJSON(plaintext)
        do {
            return try JSONDecoder().decode(Payload.self, from: plaintext)
        } catch {
            throw ArchiveError.authenticationFailed
        }
    }

    private static func deriveKey(password: String, salt: Data) throws -> SymmetricKey {
        let passwordBytes = password.utf8.map { CChar(bitPattern: $0) }
        var derived = [UInt8](repeating: 0, count: 32)
        let status = salt.withUnsafeBytes { saltBuffer -> Int32 in
            CCKeyDerivationPBKDF(
                CCPBKDFAlgorithm(kCCPBKDF2),
                passwordBytes, passwordBytes.count,
                saltBuffer.baseAddress?.assumingMemoryBound(to: UInt8.self), salt.count,
                CCPseudoRandomAlgorithm(kCCPRFHmacAlgSHA256),
                UInt32(iterations),
                &derived, derived.count
            )
        }
        guard status == kCCSuccess else {
            throw ArchiveError.authenticationFailed
        }
        return SymmetricKey(data: Data(derived))
    }

    private static func randomBytes(count: Int) throws -> Data {
        var bytes = [UInt8](repeating: 0, count: count)
        guard SecRandomCopyBytes(kSecRandomDefault, count, &bytes) == errSecSuccess else {
            throw ArchiveError.authenticationFailed
        }
        return Data(bytes)
    }

    // MARK: - Strict payload validation

    /// Mirrors the reference importer's strictness: exact key sets at every
    /// level, size limits, cookie identity uniqueness and domain rules.
    /// (Duplicate JSON keys cannot be detected through JSONSerialization;
    /// that single check is relaxed on iOS.)
    private static func validatePayloadJSON(_ data: Data) throws {
        func fail() throws -> Never { throw ArchiveError.authenticationFailed }

        guard String(data: data, encoding: .utf8) != nil,
              let root = try? JSONSerialization.jsonObject(with: data),
              let object = root as? [String: Any],
              Set(object.keys) == ["Version", "CreatedUtc", "Accounts"],
              let version = object["Version"] as? NSNumber,
              isStrictInteger(version), version.intValue == 1,
              object["CreatedUtc"] is String,
              let accounts = object["Accounts"] as? [[String: Any]],
              accounts.count <= 200 else {
            try fail()
        }

        // Exact key set, plus the two legacy proxy keys older
        // builds wrote: accepted (and ignored, compat only)
        // so old archives still import, never written any more.
        let requiredKeys: Set<String> = [
            "Name", "Avatar", "Tags",
            "AvatarImage", "AvatarExtension", "CookiesCaptured", "Cookies"
        ]
        let legacyKeys: Set<String> = ["Proxy", "ForceProxy"]
        var totalCookies = 0
        for account in accounts {
            let keys = Set(account.keys)
            guard keys == requiredKeys
                    || keys == requiredKeys.union(legacyKeys),
            let name = account["Name"] as? String, name.count <= 1024, isClean(name),
            let avatar = account["Avatar"] as? String, avatar.count <= 128, isClean(avatar),
            let tags = account["Tags"] as? [String], tags.count <= 100,
            tags.allSatisfy({ $0.count <= 256 && isClean($0) }),
            let avatarExtension = account["AvatarExtension"] as? String,
            avatarExtension.count <= 5,
            let cookiesCaptured = account["CookiesCaptured"] as? Bool,
            let cookies = account["Cookies"] as? [[String: Any]],
            cookies.count <= 1000 else {
                try fail()
            }

            if keys.isSuperset(of: legacyKeys) {
                guard let legacyText = account["Proxy"] as? String,
                      legacyText.count <= 8192, isClean(legacyText),
                      account["ForceProxy"] is Bool else {
                    try fail()
                }
            }

            if account["AvatarImage"] is NSNull {
                guard avatarExtension.isEmpty else { try fail() }
            } else if let image = account["AvatarImage"] as? String {
                guard [".png", ".jpg", ".jpeg", ".bmp", ".gif"].contains(avatarExtension.lowercased()),
                      let decoded = Data(base64Encoded: image),
                      decoded.count <= 5 * 1024 * 1024 else {
                    try fail()
                }
            } else {
                try fail()
            }

            if !cookiesCaptured {
                guard cookies.isEmpty else { try fail() }
            }
            totalCookies += cookies.count
            guard totalCookies <= 20000 else { try fail() }

            var identities = Set<String>()
            for cookie in cookies {
                guard Set(cookie.keys) == [
                    "Name", "Value", "Domain", "Path", "IsSecure",
                    "IsHttpOnly", "IsSession", "SameSite", "ExpiresUnixSeconds"
                ],
                let cookieName = cookie["Name"] as? String,
                !cookieName.isEmpty, cookieName.count <= 256,
                cookieName.allSatisfy(isCookieNameCharacter),
                let value = cookie["Value"] as? String, value.count <= 16384, isClean(value),
                let domain = cookie["Domain"] as? String, domain.count <= 253,
                CookieService.isMuseCookieDomain(domain),
                let path = cookie["Path"] as? String, path.count <= 2048,
                path.hasPrefix("/"), !path.contains(";"), isClean(path),
                cookie["IsSecure"] is Bool,
                cookie["IsHttpOnly"] is Bool,
                let isSession = cookie["IsSession"] as? Bool,
                let sameSite = cookie["SameSite"] as? String,
                ["None", "Lax", "Strict"].contains(sameSite) else {
                    try fail()
                }

                if isSession {
                    guard cookie["ExpiresUnixSeconds"] is NSNull else { try fail() }
                } else {
                    guard let expires = cookie["ExpiresUnixSeconds"] as? NSNumber,
                          isStrictNumber(expires),
                          expires.doubleValue.isFinite,
                          expires.doubleValue >= -62135596800,
                          expires.doubleValue < 253402300800 else {
                        try fail()
                    }
                }

                let identity = domain.lowercased() + "\u{1}" + path + "\u{1}" + cookieName
                guard identities.insert(identity).inserted else { try fail() }
            }
        }
    }

    /// NSNumber strictness (68 audit P3): JSON booleans
    /// bridge to NSNumber (true == 1), so a plain cast let
    /// `"Version": true` pass as version 1. Booleans are
    /// never valid numbers in this format.
    private static func isStrictNumber(_ number: NSNumber) -> Bool {
        CFGetTypeID(number) != CFBooleanGetTypeID()
    }

    private static func isStrictInteger(_ number: NSNumber) -> Bool {
        isStrictNumber(number)
            && number.doubleValue == number.doubleValue.rounded()
            && abs(number.doubleValue) < 9_007_199_254_740_992
    }

    private static func isClean(_ string: String) -> Bool {
        !string.unicodeScalars.contains { CharacterSet.controlCharacters.contains($0) }
    }

    private static func isCookieNameCharacter(_ character: Character) -> Bool {
        guard character.isASCII else { return false }
        if character.isLetter || character.isNumber { return true }
        return "!#$%&'*+-.^_`|~".contains(character)
    }
}

private extension Data {
    mutating func appendLittleEndian(_ value: Int32) {
        var raw = UInt32(bitPattern: value).littleEndian
        Swift.withUnsafeBytes(of: &raw) { append(contentsOf: $0) }
    }
}
