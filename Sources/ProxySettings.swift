import CryptoKit
import Foundation
import Network
import WebKit

/// TCP parameters that never consult the system proxy settings:
/// every direct connection this file makes (reachability check,
/// handshake probe) must reach the
/// proxy endpoint itself, not be re-proxied by a Wi-Fi proxy.
func noProxyTCPParameters() -> NWParameters {
    let tcp = NWProtocolTCP.Options()
    // Handshake packets are tiny; Nagle + delayed ACK can add
    // 40-200ms per SOCKS round trip under load.
    tcp.noDelay = true
    tcp.enableKeepalive = true
    tcp.keepaliveIdle = 30
    tcp.keepaliveInterval = 10
    tcp.keepaliveCount = 3
    let parameters = NWParameters(tls: nil, tcp: tcp)
    parameters.preferNoProxies = true
    return parameters
}

/// Per-account proxy endpoint. The password is deliberately not part of
/// this value: it lives in the Keychain (see ProxyCredentialStore) and is
/// only recombined into a full URL for `.musecred` export.
struct ProxySettings: Equatable {
    enum Scheme: String, CaseIterable, Codable {
        case http
        case https
        case socks5

        var defaultPort: Int {
            switch self {
            case .http: return 80
            case .https: return 443
            case .socks5: return 1080
            }
        }
    }

    var scheme: Scheme
    var host: String
    var port: Int
    var username: String

    var isValid: Bool {
        Self.isValidHost(host) && (1...65535).contains(port)
    }

    /// Sanitized URL without any password. Safe for accounts.json.
    var sanitizedURLString: String {
        urlString(password: nil, includeUsername: !username.isEmpty)
    }

    /// Full URL for encrypted credential export. Includes credentials.
    func exportURLString(password: String) -> String {
        urlString(password: password, includeUsername: !username.isEmpty || !password.isEmpty)
    }

    private func urlString(password: String?, includeUsername: Bool) -> String {
        let hostPart = host.contains(":") && !host.hasPrefix("[") ? "[\(host)]" : host
        var authority = ""
        if includeUsername {
            authority += Self.percentEncode(username)
            if let password {
                authority += ":" + Self.percentEncode(password)
            }
            authority += "@"
        }
        authority += hostPart + ":\(port)"
        return "\(scheme.rawValue)://\(authority)"
    }

    /// Builds the Network-framework configuration used by both
    /// WKWebsiteDataStore and URLSession. `allowFailover` stays false:
    /// a configured proxy must fail closed, never silently go direct.
    func makeConfiguration(password: String) -> ProxyConfiguration? {
        guard isValid, let nwPort = NWEndpoint.Port(rawValue: UInt16(port)) else {
            return nil
        }
        let endpoint = NWEndpoint.hostPort(host: NWEndpoint.Host(host), port: nwPort)
        var configuration: ProxyConfiguration
        switch scheme {
        case .http:
            configuration = ProxyConfiguration(httpCONNECTProxy: endpoint, tlsOptions: nil)
            configuration.allowFailover = false
            // Apply the credential whenever either half is present:
            // a password with an empty username must not be silently
            // dropped, which would send the request unauthenticated
            // while the UI still shows a password as configured.
            if !username.isEmpty || !password.isEmpty {
                configuration.applyCredential(username: username, password: password)
            }
        case .https:
            // TLS to the proxy itself; the target TLS runs inside CONNECT.
            configuration = ProxyConfiguration(
                httpCONNECTProxy: endpoint,
                tlsOptions: NWProtocolTLS.Options()
            )
            configuration.allowFailover = false
            if !username.isEmpty || !password.isEmpty {
                configuration.applyCredential(username: username, password: password)
            }
        case .socks5:
            // System-stack SOCKS5 directly: no loopback
            // forwarder. The system stack relays with its own
            // connection pool -- no loopback port for WebKit to
            // miss, no proxy-auth prompt, no relay concurrency
            // ceiling. (The target hostname travels in the
            // SOCKS CONNECT; a path that drops that form fails
            // closed here rather than falling back to direct.)
            // SOCKS5 username/password fields are one length byte
            // each; an over-long credential can never authenticate.
            // A password with an empty username is likewise
            // unusable. Fail closed instead of handing the system
            // a configuration that can only fail every tunnel.
            guard username.utf8.count <= 255, password.utf8.count <= 255,
                  !(username.isEmpty && !password.isEmpty) else {
                return nil
            }
            configuration = ProxyConfiguration(socksv5Proxy: endpoint)
            configuration.allowFailover = false
            if !username.isEmpty || !password.isEmpty {
                configuration.applyCredential(username: username, password: password)
            }
        }
        return configuration
    }

    /// Why a SOCKS5 credential can never authenticate, so the
    /// edit form can say exactly what to fix at save time
    /// instead of persisting a configuration that fails every
    /// tunnel. SOCKS5 username/password are one length byte
    /// each (RFC 1929); a password with an empty username is
    /// likewise unusable.
    enum SocksCredentialIssue: Equatable {
        case usernameTooLong
        case passwordTooLong
        case usernameRequired

        var localizationKey: String {
            switch self {
            case .usernameTooLong, .passwordTooLong:
                return "proxy_socks_credential_too_long"
            case .usernameRequired:
                return "proxy_socks_username_required"
            }
        }
    }

    static func socksCredentialIssue(
        username: String, password: String
    ) -> SocksCredentialIssue? {
        if username.utf8.count > 255 { return .usernameTooLong }
        if password.utf8.count > 255 { return .passwordTooLong }
        if username.isEmpty, !password.isEmpty {
            return .usernameRequired
        }
        return nil
    }

    /// Stable fingerprint for detecting proxy changes (including password
    /// changes) without keeping the password around. Callers hash this.
    func fingerprintMaterial(password: String) -> String {
        // Length-prefixed fields: a "|" inside username/password
        // must not collide with a different credential split.
        [scheme.rawValue, host.lowercased(), String(port), username, password]
            .map { "\($0.utf8.count):\($0)" }.joined(separator: "|")
    }

    // MARK: - Parsing (legacy accounts.json values and .musecred import)

    struct Parsed {
        var settings: ProxySettings?
        var password: String
    }

    /// Why a proxy link was rejected, so import UI can say exactly what
    /// to fix instead of one generic "invalid link" for every failure.
    enum ParseError: Error, Equatable {
        case empty
        case tooLong
        case whitespaceOrControl
        case unsupportedScheme(String)
        case missingHost
        case invalidHost
        case invalidPort
        case portOutOfRange
        case invalidUsernameEncoding
        case invalidPasswordEncoding
        case unexpectedPath

        /// L10n key for the user-facing explanation. The unsupported
        /// scheme message takes the scheme name as its %@ argument.
        var localizationKey: String {
            switch self {
            case .empty: return "proxy_link_error_empty"
            case .tooLong: return "proxy_link_error_too_long"
            case .whitespaceOrControl: return "proxy_link_error_whitespace"
            case .unsupportedScheme: return "proxy_link_error_scheme"
            case .missingHost: return "proxy_link_error_missing_host"
            case .invalidHost: return "proxy_link_error_invalid_host"
            case .invalidPort: return "proxy_link_error_invalid_port"
            case .portOutOfRange: return "proxy_link_error_port_range"
            case .invalidUsernameEncoding: return "proxy_link_error_username_encoding"
            case .invalidPasswordEncoding: return "proxy_link_error_password_encoding"
            case .unexpectedPath: return "proxy_link_error_path"
            }
        }
    }

    /// Parses `[scheme://][user[:password]@]host[:port][/]` following the
    /// reference rules: scheme in http/https/socks5, default ports
    /// 80/443/1080, credentials percent-decoded exactly once, and any
    /// path/query/fragment/whitespace/control character rejects the value.
    /// A single trailing "/" (as copied from many proxy links) is accepted;
    /// any other "/" still rejects.
    /// Returns nil settings for an empty string; returns nil overall for
    /// an invalid non-empty value.
    static func parse(_ raw: String) -> Parsed? {
        switch parseDetailed(raw) {
        case .success(let parsed):
            return parsed
        case .failure(.empty):
            return Parsed(settings: nil, password: "")
        case .failure:
            return nil
        }
    }

    /// Same rules as `parse`, but reports the specific rejection reason.
    /// An empty value is `.failure(.empty)` here (import UI has nothing
    /// to import), unlike `parse` where empty means "no proxy".
    static func parseDetailed(_ raw: String) -> Result<Parsed, ParseError> {
        let value = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        if value.isEmpty {
            return .failure(.empty)
        }
        guard value.count <= 8192 else { return .failure(.tooLong) }
        guard !value.unicodeScalars.contains(where: {
            CharacterSet.whitespacesAndNewlines.contains($0)
                || CharacterSet.controlCharacters.contains($0)
        }) else {
            return .failure(.whitespaceOrControl)
        }

        var rest = value
        var scheme: Scheme = .http
        if let range = rest.range(of: "://") {
            let schemeText = String(rest[..<range.lowerBound]).lowercased()
            guard let parsedScheme = Scheme(rawValue: schemeText) else {
                // Cap what gets echoed back into the error message.
                return .failure(.unsupportedScheme(String(schemeText.prefix(32))))
            }
            scheme = parsedScheme
            rest = String(rest[range.upperBound...])
        }
        // Accept one trailing slash: socks5://user:pass@host:1080/
        if rest.hasSuffix("/") {
            rest = String(rest.dropLast())
        }
        guard !rest.isEmpty else { return .failure(.missingHost) }
        guard !rest.contains("/"), !rest.contains("?"), !rest.contains("#") else {
            return .failure(.unexpectedPath)
        }

        var username = ""
        var password = ""
        var hostPort = rest
        if let atIndex = rest.lastIndex(of: "@") {
            let userInfo = String(rest[..<atIndex])
            hostPort = String(rest[rest.index(after: atIndex)...])
            if let colon = userInfo.firstIndex(of: ":") {
                guard let decodedUser = percentDecodeOnce(String(userInfo[..<colon])) else {
                    return .failure(.invalidUsernameEncoding)
                }
                guard let decodedPassword = percentDecodeOnce(
                    String(userInfo[userInfo.index(after: colon)...])
                ) else {
                    return .failure(.invalidPasswordEncoding)
                }
                username = decodedUser
                password = decodedPassword
            } else {
                guard let decodedUser = percentDecodeOnce(userInfo) else {
                    return .failure(.invalidUsernameEncoding)
                }
                username = decodedUser
            }
        }
        guard !hostPort.isEmpty else { return .failure(.missingHost) }

        let host: String
        var port = scheme.defaultPort
        if hostPort.hasPrefix("[") {
            guard let close = hostPort.firstIndex(of: "]") else {
                return .failure(.invalidHost)
            }
            host = String(hostPort[hostPort.index(after: hostPort.startIndex)..<close])
            let tail = String(hostPort[hostPort.index(after: close)...])
            if !tail.isEmpty {
                guard tail.hasPrefix(":"), let parsedPort = Int(tail.dropFirst()) else {
                    return .failure(.invalidPort)
                }
                port = parsedPort
            }
        } else if let colon = hostPort.lastIndex(of: ":") {
            host = String(hostPort[..<colon])
            guard let parsedPort = Int(hostPort[hostPort.index(after: colon)...]) else {
                return .failure(.invalidPort)
            }
            port = parsedPort
        } else {
            host = hostPort
        }

        guard !host.isEmpty else { return .failure(.missingHost) }
        guard (1...65535).contains(port) else { return .failure(.portOutOfRange) }
        let settings = ProxySettings(
            scheme: scheme,
            host: host,
            port: port,
            username: username
        )
        guard settings.isValid else { return .failure(.invalidHost) }
        return .success(Parsed(settings: settings, password: password))
    }

    static func isValidHost(_ host: String) -> Bool {
        let value = host.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !value.isEmpty, value.count <= 253 else { return false }
        guard !value.unicodeScalars.contains(where: {
            CharacterSet.whitespacesAndNewlines.contains($0)
                || CharacterSet.controlCharacters.contains($0)
                || "/?#@[]".contains(Character($0))
        }) else {
            return false
        }
        // IPv6 literal (stored without brackets).
        if value.contains(":") {
            return isValidIPv6(value)
        }
        for label in value.split(separator: ".", omittingEmptySubsequences: false) {
            guard (1...63).contains(label.count),
                  !label.hasPrefix("-"), !label.hasSuffix("-"),
                  label.allSatisfy({ $0.isASCII && ($0.isLetter || $0.isNumber || $0 == "-") })
            else {
                return false
            }
        }
        return true
    }

    /// Structural IPv6 check: hex groups of 1-4 digits, at most one "::"
    /// compression, no lone leading/trailing ":", an embedded IPv4 tail
    /// counts as two groups. (A bare ":" or ":::1" is not an address,
    /// even though every character is hex/colon.)
    private static func isValidIPv6(_ value: String) -> Bool {
        let halves = value.components(separatedBy: "::")
        guard halves.count <= 2 else { return false }
        func groupCount(_ part: String, allowIPv4Tail: Bool) -> Int? {
            if part.isEmpty { return 0 }
            let groups = part.split(separator: ":", omittingEmptySubsequences: false)
            var count = 0
            for (index, group) in groups.enumerated() {
                if allowIPv4Tail, index == groups.count - 1, group.contains(".") {
                    let octets = group.split(separator: ".", omittingEmptySubsequences: false)
                    guard octets.count == 4,
                          octets.allSatisfy({
                              !$0.isEmpty && $0.count <= 3
                                  && $0.allSatisfy(\.isNumber)
                                  && (Int($0) ?? 256) <= 255
                          }) else { return nil }
                    count += 2
                } else {
                    guard (1...4).contains(group.count),
                          group.allSatisfy(\.isHexDigit) else { return nil }
                    count += 1
                }
            }
            return count
        }
        if halves.count == 2 {
            guard let head = groupCount(halves[0], allowIPv4Tail: false),
                  let tail = groupCount(halves[1], allowIPv4Tail: true) else {
                return false
            }
            // "::" must stand for at least one all-zero group.
            return head + tail < 8
        }
        return groupCount(value, allowIPv4Tail: true) == 8
    }

    private static func percentDecodeOnce(_ value: String) -> String? {
        // Reject malformed escapes instead of letting Foundation guess.
        var index = value.startIndex
        while index < value.endIndex {
            if value[index] == "%" {
                let first = value.index(after: index)
                guard first < value.endIndex, value[first].isHexDigit else { return nil }
                let second = value.index(after: first)
                guard second < value.endIndex, value[second].isHexDigit else { return nil }
                index = value.index(after: second)
            } else {
                index = value.index(after: index)
            }
        }
        return value.removingPercentEncoding
    }

    private static func percentEncode(_ value: String) -> String {
        var allowed = CharacterSet.alphanumerics
        allowed.insert(charactersIn: "-._~")
        return value.addingPercentEncoding(withAllowedCharacters: allowed) ?? value
    }
}

/// One stored proxy field as read from disk: absent, a value of
/// the expected type, or present-but-corrupt (wrong JSON type,
/// null, non-integral port, ...). Both account decoders (the
/// AccountStore file parser over [String: Any] and Account's
/// Codable init) funnel into `ProxySettings.decodeStored`, so
/// the fail-closed rule cannot drift between the two paths.
enum StoredProxyField<Value> {
    case absent
    case value(Value)
    case corrupt

    var isPresent: Bool {
        if case .absent = self { return false }
        return true
    }
    var isCorrupt: Bool {
        if case .corrupt = self { return true }
        return false
    }
    var value: Value? {
        if case .value(let value) = self { return value }
        return nil
    }
}

struct StoredProxyFields {
    var legacy: StoredProxyField<String> = .absent
    var scheme: StoredProxyField<String> = .absent
    var host: StoredProxyField<String> = .absent
    var port: StoredProxyField<Int> = .absent
    var username: StoredProxyField<String> = .absent
    var forceProxy: StoredProxyField<Bool> = .absent
}

struct StoredProxyDecoding {
    var settings: ProxySettings?
    var forceProxy: Bool
    /// Password embedded in a legacy URL, for Keychain migration
    /// by the caller. Empty when there is none, and always empty
    /// when any proxy trace is corrupt (never migrate a
    /// credential out of a record that failed validation).
    var legacyPassword: String
    var hasCorruptTrace: Bool
}

extension ProxySettings {
    /// The single stored-proxy verdict. Fail-closed rule: ANY
    /// corrupt proxy trace -- a structured field that does not
    /// parse, a lone username/port with no scheme/host, a
    /// legacy URL that does not parse, structured and legacy
    /// disagreeing, or a forceProxy/port of the wrong type --
    /// yields no settings and forceProxy = true, so the account
    /// is blocked instead of silently going direct (or silently
    /// using whichever half happened to survive, which may be
    /// the stale endpoint). Only a fully consistent record (or
    /// no proxy trace at all) produces settings / direct.
    static func decodeStored(
        _ fields: StoredProxyFields
    ) -> StoredProxyDecoding {
        var corrupt = fields.legacy.isCorrupt || fields.scheme.isCorrupt
            || fields.host.isCorrupt || fields.port.isCorrupt
            || fields.username.isCorrupt || fields.forceProxy.isCorrupt

        // Legacy full URL (empty string = the writer's "no
        // proxy" marker, not a trace).
        var legacySettings: ProxySettings?
        var legacyPassword = ""
        var legacyHasTrace = false
        if let legacy = fields.legacy.value, !legacy.isEmpty {
            legacyHasTrace = true
            if let parsed = parse(legacy), let settings = parsed.settings {
                legacySettings = settings
                legacyPassword = parsed.password
            } else {
                corrupt = true
            }
        }

        // Structured fields. Presence of ANY of them (even a
        // lone username or port) is a proxy trace that must
        // resolve to a complete valid endpoint.
        let structuredPresent = fields.scheme.isPresent
            || fields.host.isPresent || fields.port.isPresent
            || fields.username.isPresent
        var structuredSettings: ProxySettings?
        if structuredPresent {
            if let schemeText = fields.scheme.value,
               let scheme = Scheme(rawValue: schemeText),
               let host = fields.host.value,
               !fields.port.isCorrupt, !fields.username.isCorrupt {
                let username = fields.username.value ?? ""
                let settings = ProxySettings(
                    scheme: scheme,
                    host: host,
                    port: fields.port.value ?? scheme.defaultPort,
                    username: username
                )
                // The writer caps usernames at 256 characters;
                // longer is damage, and clipping it would
                // silently change the credential.
                if settings.isValid, username.count <= 256 {
                    structuredSettings = settings
                }
            }
            if structuredSettings == nil { corrupt = true }
        }

        // Both halves present must agree: the writer emits the
        // sanitized legacy URL from the same settings, so a
        // disagreement means one half is stale/corrupt.
        if let legacySettings, let structuredSettings,
           legacySettings != structuredSettings {
            corrupt = true
        }

        let storedForce = fields.forceProxy.value ?? false
        if corrupt {
            return StoredProxyDecoding(
                settings: nil, forceProxy: true,
                legacyPassword: "", hasCorruptTrace: true
            )
        }
        let settings = structuredSettings ?? legacySettings
        return StoredProxyDecoding(
            settings: settings,
            forceProxy: storedForce
                || (settings == nil && legacyHasTrace),
            legacyPassword: legacyPassword,
            hasCorruptTrace: false
        )
    }
}

/// Proxy passwords in the Keychain, keyed by account UUID. Kept in a
/// separate service from pending credential cookies.
enum ProxyCredentialStore {
    private static let service = "com.misskey24.muselauncher.proxy-passwords"

    /// In-memory cache: the fingerprint path reads the password
    /// on every account switch / web-view lookup / avatar-probe
    /// re-check, all on the MainActor, and a Keychain read can
    /// stall. This process is the only writer, and every write
    /// below updates the cache, so it cannot go stale within a
    /// launch. Lock-guarded: callers include detached tasks.
    private static let cacheLock = NSLock()
    private static var cache: [UUID: String] = [:]

    /// Whether a stored password exists, distinguishing a
    /// transient Keychain read failure from a genuinely empty
    /// slot. Migration/overwrite decisions must use this, not
    /// `password(for:).isEmpty`.
    enum PasswordState: Equatable {
        case present(String)
        case absent
        case unreadable
    }

    static func passwordState(for accountID: UUID) -> PasswordState {
        cacheLock.lock()
        let cached = cache[accountID]
        cacheLock.unlock()
        if let cached {
            return cached.isEmpty ? .absent : .present(cached)
        }
        switch KeychainHelper.loadDetailed(
            account: accountID.uuidString, service: service
        ) {
        case .found(let data):
            guard let value = String(data: data, encoding: .utf8) else {
                // Stored bytes that are not UTF-8: unreadable,
                // never cached as an empty password.
                return .unreadable
            }
            cacheLock.lock()
            if cache[accountID] == nil { cache[accountID] = value }
            let resolved = cache[accountID] ?? value
            cacheLock.unlock()
            return resolved.isEmpty ? .absent : .present(resolved)
        case .notFound:
            cacheLock.lock()
            if cache[accountID] == nil { cache[accountID] = "" }
            let resolved = cache[accountID] ?? ""
            cacheLock.unlock()
            return resolved.isEmpty ? .absent : .present(resolved)
        case .failed:
            // A read failure is NOT an empty password: do not
            // cache it, so the next read retries the Keychain
            // instead of running unauthenticated all launch.
            return .unreadable
        }
    }

    static func password(for accountID: UUID) -> String {
        if case .present(let value) = passwordState(for: accountID) {
            return value
        }
        return ""
    }

    @discardableResult
    static func setPassword(_ password: String, for accountID: UUID) -> Bool {
        let ok: Bool
        if password.isEmpty {
            ok = KeychainHelper.delete(
                account: accountID.uuidString, service: service
            )
        } else {
            ok = KeychainHelper.save(
                Data(password.utf8),
                account: accountID.uuidString,
                service: service
            )
        }
        if ok {
            cacheLock.lock()
            cache[accountID] = password
            cacheLock.unlock()
        }
        return ok
    }

    static func clearPassword(for accountID: UUID) {
        if KeychainHelper.delete(
            account: accountID.uuidString, service: service
        ) {
            cacheLock.lock()
            cache[accountID] = ""
            cacheLock.unlock()
        }
    }
}

/// Proxy fingerprint derivation. The fingerprint is persisted
/// (network-cache-cleared record) and baked into the data-store
/// identifier, so a plain SHA-256 of endpoint+username+password
/// would let anyone with the defaults/plist dictionary-attack
/// the password offline. HMAC-SHA256 under a random 32-byte
/// Keychain key (never persisted anywhere else) removes that:
/// without the key the fingerprint reveals nothing testable.
enum ProxyFingerprint {
    private static let service =
        "com.misskey24.muselauncher.fingerprint-key"
    private static let account = "v1"
    private static let lock = NSLock()
    private static var cachedKey: SymmetricKey?

    private static func key() -> SymmetricKey {
        lock.lock()
        defer { lock.unlock() }
        if let cachedKey { return cachedKey }
        let key: SymmetricKey
        switch KeychainHelper.loadDetailed(
            account: account, service: service
        ) {
        case .found(let data) where data.count == 32:
            key = SymmetricKey(data: data)
        case .notFound:
            let fresh = SymmetricKey(size: .bits256)
            let raw = fresh.withUnsafeBytes { Data($0) }
            if KeychainHelper.save(raw, account: account, service: service) {
                key = fresh
            } else {
                // Keychain write failed: an ephemeral per-launch
                // key still beats a plain hash. Fingerprints
                // rotate next launch (one cookie migration +
                // cache purge), never a password oracle.
                key = fresh
            }
        default:
            // Unreadable / wrong length: ephemeral key, same
            // reasoning as above. Not cached to disk anywhere.
            key = SymmetricKey(size: .bits256)
        }
        cachedKey = key
        return key
    }

    static func hex(material: String) -> String {
        let mac = HMAC<SHA256>.authenticationCode(
            for: Data(material.utf8), using: key()
        )
        return mac.map { String(format: "%02x", $0) }.joined()
    }
}

// MARK: - Proxy health (adaptive suggestion + prewarm ranking)

/// Why a proxy test failed, classified for the degradation
/// suggestion shown on the blocked/load-error overlay.
enum ProxyFailureKind: String, Codable, Equatable {
    case tcpUnreachable
    case socksDomainConnectTimeout
    case socksAuth
    case proxyAuth
    case timeout
    case cannotConnect
    case museUnreachable
    case webViewPath
    case other

    var suggestionLocalizationKey: String {
        switch self {
        case .socksDomainConnectTimeout:
            // The known path that drops clear-text-domain SOCKS
            // CONNECTs: an HTTPS CONNECT entry (target inside
            // TLS) or an IP-literal SOCKS host avoids it.
            return "proxy_health_suggest_https"
        case .socksAuth, .proxyAuth:
            return "proxy_health_suggest_auth"
        case .tcpUnreachable, .cannotConnect:
            return "proxy_health_suggest_tcp"
        case .webViewPath:
            return "proxy_health_suggest_webview"
        case .timeout, .museUnreachable, .other:
            return "proxy_health_suggest_generic"
        }
    }
}

/// Per-account proxy health, keyed by endpoint so a record only
/// ever describes the endpoint it was measured on (editing the
/// endpoint starts fresh; the old record is inert). Persisted
/// in UserDefaults; contains no password and no exit IP.
struct ProxyHealthRecord: Codable, Equatable {
    var endpointKey: String
    var scheme: String
    var attempts: Int = 0
    var successes: Int = 0
    var consecutiveFailures: Int = 0
    /// EWMA of exit-IP stage latency, alpha 0.3.
    var latencyEWMAms: Double?
    var lastFailureKind: ProxyFailureKind?
    var lastCheckedAt: Date?

    var successRate: Double? {
        attempts > 0 ? Double(successes) / Double(attempts) : nil
    }

    /// 0...1 ranking score for prewarm order: unknown health is
    /// neutral (0.5), repeated recent failure sinks an account,
    /// high latency discounts mildly.
    var score: Double {
        guard let successRate else { return 0.5 }
        var value = successRate
        value -= min(0.45, Double(consecutiveFailures) * 0.15)
        if let latencyEWMAms, latencyEWMAms > 1500 {
            value -= min(0.2, (latencyEWMAms - 1500) / 10000)
        }
        return min(1, max(0, value))
    }
}

enum ProxyHealthStore {
    private static let defaultsKey = "ml.proxyHealth.v1"
    private static let lock = NSLock()
    private static var cache: [UUID: ProxyHealthRecord]?

    static func endpointKey(for settings: ProxySettings) -> String {
        // Length-prefixed like fingerprintMaterial, minus the
        // password: health must survive a password-only change
        // being re-tested, and must never store a credential.
        [settings.scheme.rawValue, settings.host.lowercased(),
         String(settings.port), settings.username]
            .map { "\($0.utf8.count):\($0)" }.joined(separator: "|")
    }

    private static func loadLocked() -> [UUID: ProxyHealthRecord] {
        if let cache { return cache }
        var result: [UUID: ProxyHealthRecord] = [:]
        if let data = UserDefaults.standard.data(forKey: defaultsKey),
           let keyed = try? JSONDecoder().decode(
               [String: ProxyHealthRecord].self, from: data
           ) {
            for (key, record) in keyed {
                if let id = UUID(uuidString: key) {
                    result[id] = record
                }
            }
        }
        cache = result
        return result
    }

    private static func saveLocked(_ records: [UUID: ProxyHealthRecord]) {
        cache = records
        let keyed = Dictionary(
            records.map { ($0.key.uuidString, $0.value) },
            uniquingKeysWith: { first, _ in first }
        )
        if let data = try? JSONEncoder().encode(keyed) {
            UserDefaults.standard.set(data, forKey: defaultsKey)
        }
    }

    static func record(
        accountID: UUID, settings: ProxySettings,
        succeeded: Bool, latencyMs: Int?,
        failureKind: ProxyFailureKind?
    ) {
        lock.lock()
        defer { lock.unlock() }
        var records = loadLocked()
        let key = endpointKey(for: settings)
        var record = records[accountID]
        if record?.endpointKey != key {
            record = ProxyHealthRecord(
                endpointKey: key, scheme: settings.scheme.rawValue
            )
        }
        guard var updated = record else { return }
        updated.attempts += 1
        if succeeded {
            updated.successes += 1
            updated.consecutiveFailures = 0
            updated.lastFailureKind = nil
        } else {
            updated.consecutiveFailures += 1
            updated.lastFailureKind = failureKind ?? .other
        }
        if let latencyMs {
            let sample = Double(latencyMs)
            updated.latencyEWMAms = updated.latencyEWMAms.map {
                $0 * 0.7 + sample * 0.3
            } ?? sample
        }
        updated.lastCheckedAt = Date()
        records[accountID] = updated
        saveLocked(records)
    }

    /// Record for this account only when it was measured on the
    /// account's current endpoint.
    static func record(for account: Account) -> ProxyHealthRecord? {
        guard let settings = account.proxySettings else { return nil }
        lock.lock()
        defer { lock.unlock() }
        guard let record = loadLocked()[account.id],
              record.endpointKey == endpointKey(for: settings) else {
            return nil
        }
        return record
    }

    /// Degradation suggestion for the overlay: only after a
    /// recorded failure on the current endpoint, so a healthy
    /// or never-tested proxy shows no speculative advice.
    static func suggestionLocalizationKey(
        for account: Account
    ) -> String? {
        guard let record = record(for: account),
              record.consecutiveFailures > 0,
              let kind = record.lastFailureKind else {
            return nil
        }
        return kind.suggestionLocalizationKey
    }

    static func purge(accountID: UUID) {
        lock.lock()
        defer { lock.unlock() }
        var records = loadLocked()
        if records.removeValue(forKey: accountID) != nil {
            saveLocked(records)
        }
    }
}

enum ProxyTester {
    struct Result {
        var succeeded: Bool
        var exitIP: String?
        var milliseconds: Int?
        var message: String
    }

    /// Requests an IP echo service through the same ProxyConfiguration
    /// shape the web view uses. A nil settings value tests direct egress.
    static func test(settings: ProxySettings?, password: String) async -> Result {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.timeoutIntervalForRequest = 20
        configuration.timeoutIntervalForResource = 25
        configuration.requestCachePolicy = .reloadIgnoringLocalCacheData
        if let settings {
            guard let proxy = settings.makeConfiguration(password: password) else {
                return Result(succeeded: false, exitIP: nil, milliseconds: nil,
                              message: "invalid")
            }
            configuration.proxyConfigurations = [proxy]
        }
        guard let url = URL(string: "https://api.ipify.org?format=json") else {
            return Result(succeeded: false, exitIP: nil, milliseconds: nil, message: "invalid")
        }
        var request = URLRequest(url: url)
        request.setValue("application/json", forHTTPHeaderField: "Accept")
        // One-shot session: invalidate on every exit path so it does
        // not linger holding its configuration/proxy credentials.
        let session = URLSession(configuration: configuration)
        defer { session.finishTasksAndInvalidate() }
        let started = Date()
        // -1005 (connection lost) under a burst of page tunnels is
        // transient relay contention, not a dead proxy: retry once
        // before reporting failure.
        for attempt in 0...1 {
        do {
            let (data, response) = try await session.data(for: request)
            let elapsed = Int(Date().timeIntervalSince(started) * 1000)
            guard let http = response as? HTTPURLResponse,
                  (200...299).contains(http.statusCode) else {
                let status = (response as? HTTPURLResponse)?.statusCode ?? -1
                return Result(succeeded: false, exitIP: nil, milliseconds: elapsed,
                              message: "http/\(status)")
            }
            let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any]
            let ip = (object?["ip"] as? String)?.trimmingCharacters(
                in: .whitespacesAndNewlines
            )
            guard let ip, !ip.isEmpty, ip.count <= 64 else {
                return Result(succeeded: false, exitIP: nil, milliseconds: elapsed,
                              message: "parse")
            }
            return Result(succeeded: true, exitIP: ip, milliseconds: elapsed, message: "ok")
        } catch {
            let elapsed = Int(Date().timeIntervalSince(started) * 1000)
            // Carry the URLError code (e.g. network/-1001 timeout,
            // network/-1004 cannot connect, network/-1017 proxy auth)
            // so a screenshot of the test result is diagnosable.
            let code = (error as? URLError)?.code.rawValue
                ?? (error as NSError).code
            if code == -1005, attempt == 0 { continue }
            return Result(succeeded: false, exitIP: nil, milliseconds: elapsed,
                          message: "network/\(code)")
        }
        }
        return Result(succeeded: false, exitIP: nil, milliseconds: nil,
                      message: "network/-1005")
    }
}

extension ProxyTester {
    /// Structured outcome of a staged test, for proxy-health
    /// recording (protocol/latency/success/failure kind).
    struct StageOutcome {
        var succeeded: Bool
        var latencyMs: Int?
        var failureKind: ProxyFailureKind?
    }

    /// Three-stage check: TCP reachability, exit IP, Muse reachability.
    /// `language` defaults to `.system` so existing call sites keep
    /// compiling; UI callers pass the user's selected language.
    static func testStages(
        settings: ProxySettings?,
        password: String,
        language: LanguageMode = .system
    ) async -> String {
        await testStagesDetailed(
            settings: settings, password: password, language: language
        ).message
    }

    static func testStagesDetailed(
        settings: ProxySettings?,
        password: String,
        language: LanguageMode = .system
    ) async -> (message: String, outcome: StageOutcome) {
        func t(_ key: String) -> String { L10n.text(key, language: language) }
        var lines: [String] = []
        var tcpOK = true
        var socksLines: [String] = []
        if let settings {
            let tcp = await tcpReachable(host: settings.host, port: settings.port)
            tcpOK = tcp.ok
            var line = t(tcp.ok ? "proxy_stage_tcp_ok" : "proxy_stage_tcp_failed")
            if !tcp.detail.isEmpty {
                line += " (\(tcp.detail))"
            }
            lines.append(line)
            // Manual SOCKS5 handshake diagnostic, independent of
            // URLSession's ProxyConfiguration path: it separates
            // "server/network rejects the handshake" from "iOS
            // proxy stack fails despite a good handshake". A failed
            // handshake does not stop stage 2 from running.
            if settings.scheme == .socks5, !Task.isCancelled {
                socksLines = await socksHandshakeDiagnostic(
                    settings: settings, password: password
                )
                lines += socksLines
            }
        } else {
            lines.append(t("proxy_stage_direct"))
        }
        // Sheet dismissed mid-test: stop spending network/radio
        // on stages nobody will read. Each stage's own await
        // (URLSession / NWConnection / WebView probe) also
        // observes cancellation where it can.
        func cancelledOutcome() -> (message: String, outcome: StageOutcome) {
            // A dismissed sheet is not a proxy failure: report
            // neither success nor failure kind, and the caller
            // must not record it (it checks Task.isCancelled).
            (lines.joined(separator: "\n"),
             StageOutcome(succeeded: false, latencyMs: nil,
                          failureKind: nil))
        }
        if Task.isCancelled {
            return cancelledOutcome()
        }
        let ipResult = await test(settings: settings, password: password)
        var museOK = false
        if ipResult.succeeded, let ip = ipResult.exitIP {
            lines.append(String(
                format: t("proxy_stage_exit_ip"),
                ip, "\(ipResult.milliseconds ?? 0)"
            ))
            museOK = await httpsReachable(settings: settings, password: password, url: "https://muse.ai/")
            lines.append(t(museOK ? "proxy_stage_muse_ok" : "proxy_stage_muse_failed"))
        } else {
            lines.append(String(format: t("proxy_stage_exit_ip_failed"), ipResult.message))
        }
        if Task.isCancelled {
            return cancelledOutcome()
        }
        // Stage 4: same data-store proxy path as the account
        // page. Separates "URLSession proxied" from "WebView
        // actually proxied" in one screenshot.
        let webViewResult = await WebViewExitIPProbe.run(
            settings: settings, password: password
        )
        if let ip = webViewResult.exitIP {
            lines.append(String(format: t("proxy_stage_webview_exit_ip"), ip))
        } else {
            lines.append(String(
                format: t("proxy_stage_webview_exit_ip_failed"),
                webViewResult.message
            ))
        }
        let succeeded = ipResult.succeeded && museOK
            && webViewResult.exitIP != nil
        let failureKind: ProxyFailureKind?
        if succeeded {
            failureKind = nil
        } else if socksLines.contains(
            "socks-domain-connect-timeout"
        ) {
            failureKind = .socksDomainConnectTimeout
        } else if socksLines.contains(where: {
            $0.contains("-auth-fail-")
                || $0.hasSuffix("-greeting-noauth")
        }) {
            failureKind = .socksAuth
        } else if !tcpOK {
            failureKind = .tcpUnreachable
        } else if !ipResult.succeeded {
            switch ipResult.message {
            case "network/-1017", "http/407":
                failureKind = .proxyAuth
            case "network/-1001":
                failureKind = .timeout
            case "network/-1004":
                failureKind = .cannotConnect
            default:
                failureKind = .other
            }
        } else if !museOK {
            failureKind = .museUnreachable
        } else {
            // URLSession egress worked, the WebView path did not.
            failureKind = .webViewPath
        }
        return (
            lines.joined(separator: "\n"),
            StageOutcome(
                succeeded: succeeded,
                latencyMs: ipResult.milliseconds,
                failureKind: failureKind
            )
        )
    }

    /// TCP reachability with a human-readable failure detail: the
    /// last `.waiting` error (which may still recover, so it does not
    /// finish the check) or the terminal `.failed` error. 8 seconds
    /// because a cross-border SYN retransmit can exceed the old 5.
    private static func tcpReachable(
        host: String, port: Int
    ) async -> (ok: Bool, detail: String) {
        await withCheckedContinuation { continuation in
            guard (1...65535).contains(port), let nwPort = NWEndpoint.Port(rawValue: UInt16(port)) else {
                continuation.resume(returning: (false, "invalid-port")); return
            }
            let connection = NWConnection(host: NWEndpoint.Host(host), port: nwPort, using: noProxyTCPParameters())
            let queue = DispatchQueue(label: "muselauncher.proxy-tcp-check")
            let lock = NSLock(); var done = false; var lastWaiting = ""
            func finish(_ ok: Bool, _ detail: String) {
                lock.lock(); defer { lock.unlock() }
                guard !done else { return }; done = true
                connection.cancel()
                continuation.resume(returning: (ok, detail))
            }
            func describe(_ error: NWError) -> String {
                "\(error)".replacingOccurrences(of: "\n", with: " ")
            }
            connection.stateUpdateHandler = { state in
                switch state {
                case .ready:
                    finish(true, "")
                case .waiting(let error):
                    lock.lock(); lastWaiting = "waiting: \(describe(error))"; lock.unlock()
                case .failed(let error):
                    finish(false, "failed: \(describe(error))")
                case .cancelled:
                    finish(false, "cancelled")
                default:
                    break
                }
            }
            connection.start(queue: queue)
            queue.asyncAfter(deadline: .now() + 8) {
                lock.lock(); let waiting = lastWaiting; lock.unlock()
                finish(false, waiting.isEmpty ? "timeout-8s" : "timeout-8s \(waiting)")
            }
        }
    }

    /// Manual SOCKS5 handshake against the proxy endpoint, bypassing
    /// URLSession entirely: greeting, username/password auth (when a
    /// credential is configured), then CONNECT api.ipify.org:443.
    /// One English diagnostic line per step, e.g.
    /// `socks-greeting-ok`, `socks-auth-fail-1`, `socks-connect-rep-0`.
    private static func socksHandshakeDiagnostic(
        settings: ProxySettings, password: String
    ) async -> [String] {
        guard (1...65535).contains(settings.port),
              let nwPort = NWEndpoint.Port(rawValue: UInt16(settings.port)) else {
            return ["socks-diagnostic-invalid-port"]
        }
        let usernameBytes = Array(settings.username.utf8)
        let passwordBytes = Array(password.utf8)
        guard usernameBytes.count <= 255, passwordBytes.count <= 255 else {
            return ["socks-diagnostic-credential-too-long"]
        }
        // Two CONNECT forms: domain (ATYP=3, target name in clear
        // text) and IPv4 literal (ATYP=1, 104.26.12.205 is one of
        // api.ipify.org's addresses). If the domain form times out
        // while the literal succeeds, something on the path is
        // dropping flows that carry the target name in clear text.
        let domain = Array("api.ipify.org".utf8)
        let domainProbe = SocksHandshakeProbe(
            host: settings.host, port: nwPort,
            username: usernameBytes, password: passwordBytes,
            label: "domain",
            connectRequest: [5, 1, 0, 3, UInt8(domain.count)] + domain + [0x01, 0xBB]
        )
        var lines = await domainProbe.run()
        let ipProbe = SocksHandshakeProbe(
            host: settings.host, port: nwPort,
            username: usernameBytes, password: passwordBytes,
            label: "ip",
            connectRequest: [5, 1, 0, 1, 104, 26, 12, 205, 0x01, 0xBB]
        )
        lines += await ipProbe.run()
        return lines
    }

    /// Reachable means a final 2xx/3xx status. 403 (WAF/bot block) and
    /// 407 (proxy auth required) prove something answered, but not that
    /// the page is usable through this proxy, so they do not count.
    /// Only a 405 (HEAD not allowed) falls back to a ranged GET; other
    /// failures are reported as-is instead of being masked by a retry.
    private static func httpsReachable(settings: ProxySettings?, password: String, url: String) async -> Bool {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.timeoutIntervalForRequest = 20
        configuration.timeoutIntervalForResource = 25
        if let settings {
            guard let proxy = settings.makeConfiguration(password: password) else { return false }
            configuration.proxyConfigurations = [proxy]
        }
        guard let url = URL(string: url) else { return false }
        let session = URLSession(configuration: configuration)
        defer { session.finishTasksAndInvalidate() }

        func statusCode(method: String) async -> Int? {
            var request = URLRequest(url: url)
            request.httpMethod = method
            if method == "GET" {
                // Ask for a single byte; servers that ignore Range are
                // still capped by timeoutIntervalForResource above.
                request.setValue("bytes=0-0", forHTTPHeaderField: "Range")
            }
            do {
                let (_, response) = try await session.data(for: request)
                return (response as? HTTPURLResponse)?.statusCode
            } catch {
                return nil
            }
        }

        guard var code = await statusCode(method: "HEAD") else { return false }
        if code == 405, let getCode = await statusCode(method: "GET") {
            code = getCode
        }
        return (200...399).contains(code)
    }
}

/// State machine for the manual SOCKS5 handshake diagnostic. Every
/// callback (connection state, send/receive completions, per-step
/// timer) runs on one serial queue, so the mutable state needs no
/// lock and the continuation is resumed exactly once from `finish`.
private final class SocksHandshakeProbe: @unchecked Sendable {
    private enum Stage: String {
        case tcp, greeting, auth, connect
    }

    private let connection: NWConnection
    private let username: [UInt8]
    private let password: [UInt8]
    private let label: String
    private let connectRequest: [UInt8]
    private let queue = DispatchQueue(label: "muselauncher.socks-diagnostic")

    private var stage: Stage = .tcp
    private var buffer: [UInt8] = []
    private var lines: [String] = []
    private var done = false
    private var timer: DispatchWorkItem?
    private var continuation: CheckedContinuation<[String], Never>?

    init(
        host: String, port: NWEndpoint.Port,
        username: [UInt8], password: [UInt8],
        label: String, connectRequest: [UInt8]
    ) {
        connection = NWConnection(host: NWEndpoint.Host(host), port: port, using: noProxyTCPParameters())
        self.username = username
        self.password = password
        self.label = label
        self.connectRequest = connectRequest
    }

    func run() async -> [String] {
        await withCheckedContinuation { continuation in
            self.continuation = continuation
            connection.stateUpdateHandler = { [weak self] state in
                self?.handle(state: state)
            }
            armTimer()
            connection.start(queue: queue)
        }
    }

    private var hasCredential: Bool {
        !username.isEmpty || !password.isEmpty
    }

    private func handle(state: NWConnection.State) {
        guard !done else { return }
        switch state {
        case .ready:
            guard stage == .tcp else { return }
            stage = .greeting
            // Offer only username/password when a credential is
            // configured, so a server cannot silently downgrade
            // the diagnostic to an unauthenticated session.
            let methods: [UInt8] = hasCredential ? [2] : [0]
            send([5, UInt8(methods.count)] + methods)
            receiveMore()
        case .waiting(let error):
            // Not terminal: the per-step timer reports it as a
            // timeout if the path never becomes usable.
            _ = error
        case .failed(let error):
            lines.append("socks-\(label)-\(stage.rawValue)-failed-\(describe(error))")
            finish()
        case .cancelled:
            finish()
        default:
            break
        }
    }

    private func send(_ bytes: [UInt8]) {
        armTimer()
        connection.send(
            content: Data(bytes), completion: .contentProcessed { [weak self] error in
                guard let self, !self.done, let error else { return }
                self.lines.append("socks-\(label)-\(self.stage.rawValue)-send-failed-\(self.describe(error))")
                self.finish()
            }
        )
    }

    private func receiveMore() {
        connection.receive(minimumIncompleteLength: 1, maximumLength: 512) {
            [weak self] data, _, isComplete, error in
            guard let self, !self.done else { return }
            if let data, !data.isEmpty {
                self.buffer += Array(data)
                self.processBuffer()
                if self.done { return }
            }
            if let error {
                self.lines.append("socks-\(label)-\(self.stage.rawValue)-recv-failed-\(self.describe(error))")
                self.finish()
                return
            }
            if isComplete {
                self.lines.append("socks-\(label)-\(self.stage.rawValue)-closed")
                self.finish()
                return
            }
            self.receiveMore()
        }
    }

    private func processBuffer() {
        switch stage {
        case .tcp:
            break
        case .greeting:
            guard buffer.count >= 2 else { return }
            let version = buffer[0], method = buffer[1]
            buffer.removeFirst(2)
            guard version == 5, method != 0xFF else {
                lines.append("socks-\(label)-greeting-fail-\(method)")
                finish()
                return
            }
            if method == 2 {
                lines.append("socks-\(label)-greeting-ok")
                stage = .auth
                send(
                    [1, UInt8(username.count)] + username
                        + [UInt8(password.count)] + password
                )
            } else if method == 0 {
                lines.append(hasCredential ? "socks-\(label)-greeting-noauth" : "socks-\(label)-greeting-ok")
                sendConnect()
            } else {
                lines.append("socks-\(label)-greeting-method-\(method)")
                finish()
            }
        case .auth:
            guard buffer.count >= 2 else { return }
            let status = buffer[1]
            buffer.removeFirst(2)
            guard status == 0 else {
                lines.append("socks-\(label)-auth-fail-\(status)")
                finish()
                return
            }
            lines.append("socks-\(label)-auth-ok")
            sendConnect()
        case .connect:
            guard buffer.count >= 4 else { return }
            let reply = buffer[1]
            lines.append("socks-\(label)-connect-rep-\(reply)")
            finish()
        }
    }

    private func sendConnect() {
        stage = .connect
        send(connectRequest)
    }

    /// Five seconds per step; re-armed on every send.
    private func armTimer() {
        timer?.cancel()
        let work = DispatchWorkItem { [weak self] in
            guard let self, !self.done else { return }
            self.lines.append("socks-\(label)-\(self.stage.rawValue)-timeout")
            self.finish()
        }
        timer = work
        queue.asyncAfter(deadline: .now() + 5, execute: work)
    }

    private func describe(_ error: NWError) -> String {
        "\(error)"
            .replacingOccurrences(of: "\n", with: " ")
            .replacingOccurrences(of: " ", with: "-")
    }

    private func finish() {
        guard !done else { return }
        done = true
        timer?.cancel()
        connection.cancel()
        continuation?.resume(returning: lines)
        continuation = nil
    }
}

/// Stage-4 probe: loads an IP echo page in a hidden WKWebView
/// whose data store gets proxyConfigurations exactly the way
/// WebViewStore.makeWebView sets it (fresh identifier, proxy
/// set before the web view exists). If stage 2 passes and
/// this fails, the WebView network path -- not the proxy --
/// is the broken layer. One-shot: 15s timeout, store removed
/// on completion.
// Main-thread only: both the static entry and the instance
// run() are @MainActor, so WKWebView / WKWebsiteDataStore are
// created on the main thread; navigation callbacks, the
// evaluateJavaScript completion and the timeout all arrive on
// the main queue and hop through MainActor.assumeIsolated.
final class WebViewExitIPProbe: NSObject, WKNavigationDelegate {
    private var webView: WKWebView?
    private var storeIdentifier: UUID?
    private var continuation: CheckedContinuation<ProxyTester.Result, Never>?
    private var timeoutWork: DispatchWorkItem?
    private var finished = false

    @MainActor
    static func run(
        settings: ProxySettings?, password: String
    ) async -> ProxyTester.Result {
        let probe = WebViewExitIPProbe()
        return await withTaskCancellationHandler {
            await probe.run(settings: settings, password: password)
        } onCancel: {
            // finish() is @MainActor; hop there. The finished
            // flag makes the race with the 15s timeout and
            // navigation callbacks safe.
            DispatchQueue.main.async {
                MainActor.assumeIsolated {
                    probe.finish(ProxyTester.Result(
                        succeeded: false, exitIP: nil,
                        milliseconds: nil, message: "cancelled"
                    ))
                }
            }
        }
    }

    @MainActor
    private func run(
        settings: ProxySettings?, password: String
    ) async -> ProxyTester.Result {
        await withCheckedContinuation { continuation in
            self.continuation = continuation
            let identifier = UUID()
            storeIdentifier = identifier
            let dataStore = WKWebsiteDataStore(forIdentifier: identifier)
            if let settings {
                guard let proxy = settings.makeConfiguration(
                    password: password
                ) else {
                    finish(ProxyTester.Result(
                        succeeded: false, exitIP: nil,
                        milliseconds: nil, message: "invalid"
                    ))
                    return
                }
                dataStore.proxyConfigurations = [proxy]
            } else {
                dataStore.proxyConfigurations = []
            }
            let configuration = WKWebViewConfiguration()
            configuration.websiteDataStore = dataStore
            let webView = WKWebView(frame: .zero, configuration: configuration)
            webView.navigationDelegate = self
            self.webView = webView
            let work = DispatchWorkItem { [weak self] in
                MainActor.assumeIsolated {
                    self?.finish(ProxyTester.Result(
                        succeeded: false, exitIP: nil,
                        milliseconds: nil, message: "timeout-15s"
                    ))
                }
            }
            timeoutWork = work
            DispatchQueue.main.asyncAfter(
                deadline: .now() + 15, execute: work
            )
            if let url = URL(string: "https://api.ipify.org?format=json") {
                webView.load(URLRequest(url: url))
            } else {
                finish(ProxyTester.Result(
                    succeeded: false, exitIP: nil,
                    milliseconds: nil, message: "invalid"
                ))
            }
        }
    }

    @MainActor
    private func finish(_ result: ProxyTester.Result) {
        guard !finished else { return }
        finished = true
        timeoutWork?.cancel()
        timeoutWork = nil
        webView?.stopLoading()
        webView?.navigationDelegate = nil
        webView = nil
        if let storeIdentifier {
            WKWebsiteDataStore.remove(
                forIdentifier: storeIdentifier
            ) { _ in }
        }
        storeIdentifier = nil
        continuation?.resume(returning: result)
        continuation = nil
    }

    func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) {
        webView.evaluateJavaScript(
            "document.body ? document.body.innerText : ''"
        ) { [weak self] value, _ in
            // Completion arrives on the main queue.
            MainActor.assumeIsolated {
            guard let self else { return }
            var ip: String?
            if let text = value as? String,
               let data = text.data(using: .utf8),
               let object = try? JSONSerialization.jsonObject(with: data)
                   as? [String: Any],
               let parsed = object["ip"] as? String {
                let trimmed = parsed.trimmingCharacters(
                    in: .whitespacesAndNewlines
                )
                if !trimmed.isEmpty, trimmed.count <= 64 { ip = trimmed }
            }
            if let ip {
                self.finish(ProxyTester.Result(
                    succeeded: true, exitIP: ip,
                    milliseconds: nil, message: "ok"
                ))
            } else {
                self.finish(ProxyTester.Result(
                    succeeded: false, exitIP: nil,
                    milliseconds: nil, message: "parse"
                ))
            }
            }
        }
    }

    func webView(
        _ webView: WKWebView,
        didFail navigation: WKNavigation!,
        withError error: Error
    ) {
        fail(error)
    }

    func webView(
        _ webView: WKWebView,
        didFailProvisionalNavigation navigation: WKNavigation!,
        withError error: Error
    ) {
        fail(error)
    }

    private func fail(_ error: Error) {
        // WKNavigationDelegate callbacks arrive on the main queue.
        MainActor.assumeIsolated {
            let nsError = error as NSError
            finish(ProxyTester.Result(
                succeeded: false, exitIP: nil, milliseconds: nil,
                message: "\(nsError.domain)/\(nsError.code)"
            ))
        }
    }
}
