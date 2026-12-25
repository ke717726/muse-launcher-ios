import CommonCrypto
import CryptoKit
import Foundation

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

        enum CodingKeys: String, CodingKey, CaseIterable {
            case version = "Version"
            case createdUtc = "CreatedUtc"
            case accounts = "Accounts"
        }

        init(version: Int, createdUtc: String, accounts: [ArchiveAccount]) {
            self.version = version
            self.createdUtc = createdUtc
            self.accounts = accounts
        }

        init(from decoder: Decoder) throws {
            let container = try decoder.container(keyedBy: CodingKeys.self)
            guard Set(container.allKeys) == Set(CodingKeys.allCases) else {
                throw ArchiveError.authenticationFailed
            }
            version = try container.decode(Int.self, forKey: .version)
            createdUtc = try container.decode(String.self, forKey: .createdUtc)
            accounts = try container.decode(
                [ArchiveAccount].self, forKey: .accounts
            )
        }

        func encode(to encoder: Encoder) throws {
            var container = encoder.container(keyedBy: CodingKeys.self)
            try container.encode(version, forKey: .version)
            try container.encode(createdUtc, forKey: .createdUtc)
            try container.encode(accounts, forKey: .accounts)
        }
    }

    struct ArchiveAccount: Codable {
        var name: String
        var avatar: String
        var proxy: String
        var forceProxy: Bool
        var tags: [String]
        var avatarImage: String?
        var avatarExtension: String
        var cookiesCaptured: Bool
        var cookies: [ArchiveCookie]

        enum CodingKeys: String, CodingKey, CaseIterable {
            case name = "Name"
            case avatar = "Avatar"
            case proxy = "Proxy"
            case forceProxy = "ForceProxy"
            case tags = "Tags"
            case avatarImage = "AvatarImage"
            case avatarExtension = "AvatarExtension"
            case cookiesCaptured = "CookiesCaptured"
            case cookies = "Cookies"
        }

        init(
            name: String, avatar: String, proxy: String, forceProxy: Bool,
            tags: [String], avatarImage: String?, avatarExtension: String,
            cookiesCaptured: Bool, cookies: [ArchiveCookie]
        ) {
            self.name = name
            self.avatar = avatar
            self.proxy = proxy
            self.forceProxy = forceProxy
            self.tags = tags
            self.avatarImage = avatarImage
            self.avatarExtension = avatarExtension
            self.cookiesCaptured = cookiesCaptured
            self.cookies = cookies
        }

        init(from decoder: Decoder) throws {
            let container = try decoder.container(keyedBy: CodingKeys.self)
            guard Set(container.allKeys) == Set(CodingKeys.allCases) else {
                throw ArchiveError.authenticationFailed
            }
            name = try container.decode(String.self, forKey: .name)
            avatar = try container.decode(String.self, forKey: .avatar)
            proxy = try container.decode(String.self, forKey: .proxy)
            forceProxy = try container.decode(Bool.self, forKey: .forceProxy)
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
            try container.encode(proxy, forKey: .proxy)
            try container.encode(forceProxy, forKey: .forceProxy)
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

        enum CodingKeys: String, CodingKey, CaseIterable {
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
            guard Set(container.allKeys) == Set(CodingKeys.allCases) else {
                throw ArchiveError.authenticationFailed
            }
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
        guard !password.isEmpty, password.count <= 1024 else {
            throw ArchiveError.authenticationFailed
        }
        // Refuse to write a file our own importer would reject
        // (over-count accounts/cookies, oversized fields):
        // failing here is explicit, failing on the receiving
        // device after transfer is not.
        do {
            try validatePayload(payload)
        } catch {
            throw ArchiveError.tooLarge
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

        var output = Data()
        output.reserveCapacity(
            headerLength + sealed.ciphertext.count + tagLength
        )
        output.append(header)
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

        // Decode once into the typed payload and validate that:
        // the old JSONSerialization pass built a second whole
        // object graph (tens of MB at the cap) beside the
        // plaintext and the decoded payload.
        guard hasNoDuplicateKeys(plaintext) else {
            throw ArchiveError.authenticationFailed
        }
        let payload: Payload
        do {
            payload = try JSONDecoder().decode(Payload.self, from: plaintext)
        } catch {
            throw ArchiveError.authenticationFailed
        }
        try validatePayload(payload)
        return payload
    }

    private static func deriveKey(password: String, salt: Data) throws -> SymmetricKey {
        var passwordBytes = password.utf8.map { CChar(bitPattern: $0) }
        defer {
            for index in passwordBytes.indices { passwordBytes[index] = 0 }
        }
        var derived = [UInt8](repeating: 0, count: 32)
        defer {
            for index in derived.indices { derived[index] = 0 }
        }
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
    /// Duplicate JSON keys are rejected by `hasNoDuplicateKeys`
    /// before decoding (JSONDecoder silently keeps the last).
    private static func validatePayload(_ payload: Payload) throws {
        func fail() throws -> Never { throw ArchiveError.authenticationFailed }
        guard payload.version == 1,
              payload.createdUtc.count <= 64,
              isClean(payload.createdUtc),
              payload.accounts.count <= 200 else {
            try fail()
        }
        var totalCookies = 0
        for account in payload.accounts {
            guard account.name.count <= 1024, isClean(account.name),
                  account.avatar.count <= 128, isClean(account.avatar),
                  account.proxy.count <= 8192, isClean(account.proxy),
                  account.tags.count <= 100,
                  account.tags.allSatisfy({
                      $0.count <= 256 && isClean($0)
                  }),
                  account.avatarExtension.count <= 5,
                  account.cookies.count <= 1000 else {
                try fail()
            }
            if let image = account.avatarImage {
                guard [".png", ".jpg", ".jpeg", ".bmp", ".gif"]
                        .contains(account.avatarExtension.lowercased()),
                      image.count <= 6_990_512,
                      let decodedSize = base64DecodedSize(image),
                      decodedSize <= 5 * 1024 * 1024 else {
                    try fail()
                }
            } else {
                guard account.avatarExtension.isEmpty else { try fail() }
            }
            if !account.cookiesCaptured {
                guard account.cookies.isEmpty else { try fail() }
            }
            totalCookies += account.cookies.count
            guard totalCookies <= 20000 else { try fail() }
            var identities = Set<String>()
            for cookie in account.cookies {
                guard !cookie.name.isEmpty, cookie.name.count <= 256,
                      cookie.name.allSatisfy(isCookieNameCharacter),
                      cookie.value.count <= 16384, isClean(cookie.value),
                      cookie.domain.count <= 253,
                      CookieService.isMuseCookieDomain(cookie.domain),
                      cookie.path.count <= 2048,
                      cookie.path.hasPrefix("/"),
                      !cookie.path.contains(";"), isClean(cookie.path),
                      ["None", "Lax", "Strict"].contains(cookie.sameSite)
                else {
                    try fail()
                }
                if cookie.isSession {
                    guard cookie.expiresUnixSeconds == nil else {
                        try fail()
                    }
                } else {
                    guard let expires = cookie.expiresUnixSeconds,
                          expires.isFinite,
                          expires >= -62135596800,
                          expires < 253402300800 else {
                        try fail()
                    }
                }
                // Same folding export/pending use (see
                // CookieService.cookieIdentity): ".muse.ai",
                // "muse.ai" and "MUSE.AI." are one domain.
                let identity = CookieService.cookieIdentity(
                    domain: cookie.domain, path: cookie.path,
                    name: cookie.name
                )
                guard identities.insert(identity).inserted else {
                    try fail()
                }
            }
        }
    }

    /// Duplicate-object-key scan over the plaintext JSON.
    /// JSONDecoder keeps the last value for a repeated key, so
    /// a crafted archive could smuggle two different values
    /// for e.g. "Cookies" past a reader that checks the first.
    /// Single pass over the bytes, depth-capped; keys are
    /// compared after JSON string unescaping (including
    /// \uXXXX and surrogate pairs), so "Cook\u0069es" collides
    /// with "Cookies". Any malformed structure fails closed;
    /// the real decode afterwards remains the authority on
    /// types and values.
    /// Internal (not private) so AccountStore can apply the
    /// same duplicate-key rejection to accounts.json.
    static func hasNoDuplicateKeys(_ data: Data) -> Bool {
        let bytes = [UInt8](data)
        var index = 0

        func skipWhitespace() {
            while index < bytes.count,
                  bytes[index] == 0x20 || bytes[index] == 0x09
                      || bytes[index] == 0x0A || bytes[index] == 0x0D {
                index += 1
            }
        }

        // Parses a JSON string starting at the opening quote;
        // returns the unescaped value, or nil when malformed.
        func parseString(collect: Bool = true) -> String? {
            guard index < bytes.count, bytes[index] == 0x22 else {
                return nil
            }
            index += 1
            if !collect {
                // Value strings (multi-MB base64 avatars) only
                // need their extent: scan escapes without
                // building the unescaped scalar array. UTF-8
                // and escape validity remain JSONDecoder's job.
                while index < bytes.count {
                    let byte = bytes[index]
                    if byte == 0x22 {
                        index += 1
                        return ""
                    }
                    if byte == 0x5C {
                        index += 2
                        continue
                    }
                    guard byte >= 0x20 else { return nil }
                    index += 1
                }
                return nil
            }
            var scalars: [Unicode.Scalar] = []
            while index < bytes.count {
                let byte = bytes[index]
                if byte == 0x22 {
                    index += 1
                    var result = ""
                    result.unicodeScalars.append(contentsOf: scalars)
                    return result
                }
                if byte == 0x5C { // backslash
                    index += 1
                    guard index < bytes.count else { return nil }
                    let escape = bytes[index]
                    index += 1
                    switch escape {
                    case 0x22: scalars.append("\"")
                    case 0x5C: scalars.append("\\")
                    case 0x2F: scalars.append("/")
                    case 0x62: scalars.append("\u{08}")
                    case 0x66: scalars.append("\u{0C}")
                    case 0x6E: scalars.append("\n")
                    case 0x72: scalars.append("\r")
                    case 0x74: scalars.append("\t")
                    case 0x75: // \uXXXX
                        func hex4() -> UInt32? {
                            guard index + 4 <= bytes.count else {
                                return nil
                            }
                            var value: UInt32 = 0
                            for offset in 0..<4 {
                                let digit = bytes[index + offset]
                                value <<= 4
                                switch digit {
                                case 48...57:
                                    value |= UInt32(digit - 48)
                                case 65...70:
                                    value |= UInt32(digit - 55)
                                case 97...102:
                                    value |= UInt32(digit - 87)
                                default:
                                    return nil
                                }
                            }
                            index += 4
                            return value
                        }
                        guard let first = hex4() else { return nil }
                        if (0xD800...0xDBFF).contains(first) {
                            // High surrogate: a low one must follow.
                            guard index + 2 <= bytes.count,
                                  bytes[index] == 0x5C,
                                  bytes[index + 1] == 0x75 else {
                                return nil
                            }
                            index += 2
                            guard let second = hex4(),
                                  (0xDC00...0xDFFF).contains(second),
                                  let scalar = Unicode.Scalar(
                                      0x10000
                                          + ((first - 0xD800) << 10)
                                          + (second - 0xDC00)
                                  ) else { return nil }
                            scalars.append(scalar)
                        } else if let scalar = Unicode.Scalar(first),
                                  !(0xDC00...0xDFFF).contains(first) {
                            scalars.append(scalar)
                        } else {
                            return nil
                        }
                    default:
                        return nil
                    }
                    continue
                }
                guard byte >= 0x20 else { return nil }
                if byte < 0x80 {
                    // ASCII fast path (base64 avatars are MBs).
                    scalars.append(Unicode.Scalar(byte))
                    index += 1
                    continue
                }
                // Copy one UTF-8 sequence verbatim via decoding
                // the maximal valid prefix; invalid UTF-8 fails.
                let remaining = bytes[index...]
                let decoded = String(
                    decoding: remaining.prefix(4), as: UTF8.self
                )
                guard let scalar = decoded.unicodeScalars.first,
                      scalar != "\u{FFFD}" || byte == 0xEF else {
                    return nil
                }
                let length = String(scalar).utf8.count
                guard index + length <= bytes.count,
                      Array(bytes[index..<(index + length)])
                          == Array(String(scalar).utf8) else {
                    return nil
                }
                scalars.append(scalar)
                index += length
            }
            return nil
        }

        func parseValue(depth: Int) -> Bool {
            guard depth <= 64 else { return false }
            skipWhitespace()
            guard index < bytes.count else { return false }
            switch bytes[index] {
            case 0x7B: // {
                index += 1
                var keys: Set<String> = []
                skipWhitespace()
                if index < bytes.count, bytes[index] == 0x7D {
                    index += 1
                    return true
                }
                while true {
                    skipWhitespace()
                    guard let key = parseString(),
                          keys.insert(key).inserted else {
                        return false
                    }
                    skipWhitespace()
                    guard index < bytes.count, bytes[index] == 0x3A
                    else { return false }
                    index += 1
                    guard parseValue(depth: depth + 1) else {
                        return false
                    }
                    skipWhitespace()
                    guard index < bytes.count else { return false }
                    if bytes[index] == 0x2C {
                        index += 1
                        continue
                    }
                    if bytes[index] == 0x7D {
                        index += 1
                        return true
                    }
                    return false
                }
            case 0x5B: // [
                index += 1
                skipWhitespace()
                if index < bytes.count, bytes[index] == 0x5D {
                    index += 1
                    return true
                }
                while true {
                    guard parseValue(depth: depth + 1) else {
                        return false
                    }
                    skipWhitespace()
                    guard index < bytes.count else { return false }
                    if bytes[index] == 0x2C {
                        index += 1
                        continue
                    }
                    if bytes[index] == 0x5D {
                        index += 1
                        return true
                    }
                    return false
                }
            case 0x22: // string
                return parseString(collect: false) != nil
            default:
                // Number / true / false / null: consume up to a
                // structural delimiter; JSONDecoder validates
                // the literal itself afterwards.
                let start = index
                while index < bytes.count,
                      ![0x2C, 0x5D, 0x7D, 0x20, 0x09, 0x0A, 0x0D]
                          .contains(bytes[index]) {
                    index += 1
                }
                return index > start
            }
        }

        guard parseValue(depth: 0) else { return false }
        skipWhitespace()
        return index == bytes.count
    }

    /// Decoded size of a strict base64 string, or nil when the
    /// alphabet/padding is invalid. Validating without decoding
    /// avoids a 5MB allocation per avatar during import checks.
    private static func base64DecodedSize(_ string: String) -> Int? {
        let bytes = [UInt8](string.utf8)
        guard !bytes.isEmpty, bytes.count % 4 == 0 else { return nil }
        var padding = 0
        for (index, byte) in bytes.enumerated() {
            switch byte {
            case 65...90, 97...122, 48...57, 43, 47:
                guard padding == 0 else { return nil }
            case 61:
                padding += 1
                guard padding <= 2,
                      index >= bytes.count - 2 else { return nil }
            default:
                return nil
            }
        }
        return bytes.count / 4 * 3 - padding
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
