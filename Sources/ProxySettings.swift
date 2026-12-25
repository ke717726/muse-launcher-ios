import CryptoKit
import Foundation
import Network
import Security

/// Why a proxy endpoint is unusable. Returned by
/// `ProxySettings.validationIssues` and `validateStored` so no
/// caller has to collapse "configured but broken" into "no proxy"
/// (which would silently go direct and leak the real IP).
enum ProxyValidationIssue: Equatable, Error {
    case missingHost
    case invalidHost
    /// Non-ASCII (IDN) host: enter the punycode form instead.
    case idnHost
    case invalidPort
    case portOutOfRange
    case usernameTooLong
    case passwordTooLong
    /// Control characters in a stored/typed credential: the
    /// import parser rejects these, so structured records and
    /// the edit form must too instead of handing them to the
    /// proxy stack as a different credential.
    case invalidUsername
    case invalidPassword
    case unsupportedScheme
    /// Legacy stored string that does not parse at all.
    case malformedStoredValue

    var localizationKey: String {
        switch self {
        case .missingHost: return "proxy_link_error_missing_host"
        case .invalidHost: return "proxy_link_error_invalid_host"
        case .idnHost: return "proxy_error_idn_host"
        case .invalidPort: return "proxy_link_error_invalid_port"
        case .portOutOfRange: return "proxy_link_error_port_range"
        case .usernameTooLong: return "proxy_error_username_too_long"
        case .passwordTooLong: return "password_too_long"
        case .invalidUsername: return "proxy_link_error_username_encoding"
        case .invalidPassword: return "proxy_link_error_password_encoding"
        case .unsupportedScheme: return "proxy_error_unsupported_scheme"
        case .malformedStoredValue: return "proxy_error_stored_invalid"
        }
    }
}

/// Why a `ProxyConfiguration` could not be built. Both cases are
/// fail-closed: the account must not load direct instead.
enum ProxyConfigurationError: Equatable, Error {
    case invalidSettings([ProxyValidationIssue])
    /// Keychain read failed or the stored value is corrupt; the
    /// password is unknown, which is not the same as "no password".
    case passwordUnavailable

    var localizationKey: String {
        switch self {
        case .invalidSettings(let issues):
            return issues.first?.localizationKey ?? "proxy_invalid"
        case .passwordUnavailable:
            return "proxy_password_unavailable"
        }
    }
}

/// Result of validating a proxy as stored on disk / in an import.
/// `.invalid` is deliberately distinct from `.notConfigured`:
/// an account whose stored proxy no longer validates must stay
/// fail-closed (blocked, prompting an edit), never degrade to a
/// direct connection. Account/AccountStore own persisting that
/// distinction; this type is the interface they consume.
enum StoredProxyValidation: Equatable {
    case notConfigured
    case valid(ProxySettings)
    case invalid(ProxyValidationIssue)
}

/// Distinguishable proxy state for status UI (account-list dot,
/// edit-form status line). Derived, never persisted as-is: the
/// persisted inputs are the settings, the Keychain password state
/// and the last `ProxyTester.Outcome` for the same fingerprint.
enum ProxyHealth: Equatable {
    case notConfigured
    /// Configured and well-formed, but no test result for the
    /// current endpoint+password fingerprint.
    case configuredUntested
    case usable
    /// Test passed but the proxy exit IP equals the direct exit
    /// IP: the proxy may not be taking effect (or legitimately
    /// egresses through the same NAT). Warn, do not claim success.
    case suspiciousDirectMatch
    case unusable
    /// Loading must stay blocked: forceProxy with no proxy,
    /// invalid stored proxy, password unreadable, or the target
    /// answered 403/407 through the proxy.
    case blocked

    var localizationKey: String {
        switch self {
        case .notConfigured: return "proxy_health_not_configured"
        case .configuredUntested: return "proxy_health_untested"
        case .usable: return "proxy_health_usable"
        case .suspiciousDirectMatch: return "proxy_health_direct_match"
        case .unusable: return "proxy_health_unusable"
        case .blocked: return "proxy_health_blocked"
        }
    }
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

    /// Credential length caps, shared by the import parser, the edit
    /// form and stored-record validation. Over-cap values are
    /// rejected with a specific error, never silently truncated
    /// (a truncated username/password would authenticate as a
    /// different credential than the user configured).
    static let maxUsernameLength = 256
    static let maxPasswordLength = 1024

    /// Host is normalized on construction so every entry point
    /// (link import, edit form, stored record) shares one spelling:
    /// surrounding whitespace trimmed, one pair of IPv6 brackets
    /// stripped (`[::1]` and `::1` are the same host), a single
    /// trailing root dot dropped (`proxy.example.com.` ->
    /// `proxy.example.com`, which also keeps TLS SNI/certificate
    /// matching on the canonical name), and lowercased (host names
    /// and IPv6 hex are case-insensitive). Anything still malformed
    /// after this is reported by `validationIssues`, not hidden.
    init(scheme: Scheme, host: String, port: Int, username: String) {
        self.scheme = scheme
        self.host = Self.normalizedHost(host)
        self.port = port
        // Username is normalized like the host: every entry
        // point (edit form, link import, stored record) trims
        // surrounding whitespace, so " user " and "user" are
        // one credential identity everywhere -- fingerprint,
        // endpoint hash and the credential actually presented
        // must not disagree about which spelling is in force.
        // A whitespace-only username is no username. Internal
        // whitespace is preserved (it can be part of a real
        // username); the password is never trimmed.
        self.username = username
            .trimmingCharacters(in: .whitespacesAndNewlines)
    }

    static func normalizedHost(_ raw: String) -> String {
        var value = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        if value.hasPrefix("["), value.hasSuffix("]"), value.count >= 2 {
            value = String(value.dropFirst().dropLast())
                .trimmingCharacters(in: .whitespacesAndNewlines)
        }
        // One trailing root dot on a DNS name / IPv4 literal. An
        // IPv6 literal never ends in "." unless it has an embedded
        // IPv4 tail ("::ffff:1.2.3.4." is not valid), so only strip
        // when there is no colon.
        if value.hasSuffix("."), !value.contains(":") {
            value = String(value.dropLast())
        }
        return asciiLowercased(value)
    }

    /// ASCII-only lowercasing. Unicode `lowercased()` maps
    /// some non-ASCII characters onto ASCII letters (e.g.
    /// U+212A KELVIN SIGN -> "k"), which would let an IDN
    /// host/scheme silently become a different ASCII value
    /// instead of being rejected as non-ASCII.
    static func asciiLowercased(_ value: String) -> String {
        String(value.unicodeScalars.map { scalar in
            if scalar.value >= 65, scalar.value <= 90,
               let lowered = UnicodeScalar(scalar.value + 32) {
                return Character(lowered)
            }
            return Character(scalar)
        })
    }

    var isValid: Bool {
        validationIssues().isEmpty
    }

    /// Why this endpoint cannot be used, in display order. Empty
    /// means usable. `password` is optional because the stored
    /// settings value deliberately does not carry it; pass it when
    /// known (edit form, configuration building) so an over-long
    /// password is caught instead of failing at the proxy.
    func validationIssues(password: String? = nil) -> [ProxyValidationIssue] {
        var issues: [ProxyValidationIssue] = []
        if host.isEmpty {
            issues.append(.missingHost)
        } else if host.unicodeScalars.contains(where: { !$0.isASCII }) {
            // IDN must be entered in punycode (xn--...): silently
            // percent-encoding or guessing an IDNA mapping here
            // could point the proxy at a different host than the
            // user typed, and the TLS certificate would not match.
            issues.append(.idnHost)
        } else if !Self.isValidHost(host) {
            issues.append(.invalidHost)
        }
        if !(1...65535).contains(port) {
            issues.append(.portOutOfRange)
        }
        // SOCKS5 username/password authentication (RFC 1929)
        // length-prefixes each credential with a single byte:
        // over 255 UTF-8 bytes it cannot be represented at
        // all, so reject here instead of letting the proxy
        // stack truncate it into a different credential.
        // The generic caps are character counts, which a
        // multi-byte username can satisfy while still
        // exceeding the wire limit.
        if username.count > Self.maxUsernameLength
            || (scheme == .socks5 && username.utf8.count > 255) {
            issues.append(.usernameTooLong)
        } else if username.unicodeScalars.contains(where: {
            CharacterSet.controlCharacters.contains($0)
        }) {
            issues.append(.invalidUsername)
        }
        if let password {
            if password.count > Self.maxPasswordLength
                || (scheme == .socks5 && password.utf8.count > 255) {
                issues.append(.passwordTooLong)
            } else if password.unicodeScalars.contains(where: {
                CharacterSet.controlCharacters.contains($0)
            }) {
                issues.append(.invalidPassword)
            }
        }
        return issues
    }

    /// Sanitized URL without any password. Safe for accounts.json.
    var sanitizedURLString: String {
        urlString(password: nil, includeUsername: !username.isEmpty)
    }

    /// Full URL for encrypted credential export. Includes credentials.
    /// An invalid endpoint/password exports as empty, never as
    /// a URL that re-imports as a different (or direct)
    /// configuration: the placeholder host ""/port 0 used to
    /// serialize as "http://:0", and an over-cap credential
    /// produced a link the importer rejects -- both are a
    /// silent downgrade on round-trip. Callers already guard
    /// with `isValid` and warn by name; this keeps every
    /// other caller fail-closed too.
    func exportURLString(password: String) -> String {
        guard validationIssues(password: password).isEmpty else {
            return ""
        }
        return urlString(password: password, includeUsername: !username.isEmpty || !password.isEmpty)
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
        guard validationIssues(password: password).isEmpty,
              let nwPort = NWEndpoint.Port(rawValue: UInt16(port)) else {
            return nil
        }
        let endpoint = NWEndpoint.hostPort(host: NWEndpoint.Host(host), port: nwPort)
        var configuration: ProxyConfiguration
        switch scheme {
        case .http:
            configuration = ProxyConfiguration(httpCONNECTProxy: endpoint, tlsOptions: nil)
        case .https:
            // TLS to the proxy itself; the target TLS runs inside CONNECT.
            configuration = ProxyConfiguration(
                httpCONNECTProxy: endpoint,
                tlsOptions: NWProtocolTLS.Options()
            )
        case .socks5:
            configuration = ProxyConfiguration(socksv5Proxy: endpoint)
        }
        configuration.allowFailover = false
        // Apply the credential whenever either half is present: a
        // password with an empty username (accepted by the import
        // parser and by legacy records) must not be silently
        // dropped, which would send the request unauthenticated
        // while the UI still shows a password as configured.
        if !username.isEmpty || !password.isEmpty {
            configuration.applyCredential(username: username, password: password)
        }
        return configuration
    }

    /// Fail-closed variant: an unreadable Keychain password is an
    /// error, not an empty password. Building a configuration from
    /// `password(for:)`'s "" fallback would send the request
    /// unauthenticated -- and if the proxy happens to accept
    /// no-auth, it would silently work with the wrong identity.
    /// Callers that load pages (WebViewStore) should use this and
    /// keep the account blocked on `.failure`.
    func makeConfiguration(
        passwordState: ProxyCredentialStore.PasswordState
    ) -> Result<ProxyConfiguration, ProxyConfigurationError> {
        switch passwordState {
        case .unavailable, .corrupt:
            return .failure(.passwordUnavailable)
        case .noPassword:
            guard let configuration = makeConfiguration(password: "") else {
                return .failure(.invalidSettings(validationIssues()))
            }
            return .success(configuration)
        case .password(let password):
            guard let configuration = makeConfiguration(password: password) else {
                return .failure(.invalidSettings(validationIssues(password: password)))
            }
            return .success(configuration)
        }
    }

    /// Stable fingerprint for detecting proxy changes (including password
    /// changes) without keeping the password around. Callers hash this.
    /// Every field is length-prefixed (UTF-8 byte count) under
    /// a versioned domain tag: the old "|"-joined form let
    /// distinct credentials collide (username "a|b" +
    /// password "c" vs username "a" + password "b|c"), so a
    /// credential edit could keep the old fingerprint and
    /// the live page/outcome was never rebuilt/re-tested.
    /// Length prefixes make the encoding injective for any
    /// field contents, including separators, digits and
    /// colons. Changing the format invalidates persisted
    /// outcome hashes once (they fall back to "untested",
    /// never to a stale green).
    func fingerprintMaterial(password: String) -> String {
        let fields = [scheme.rawValue, host, String(port), username, password]
        return "proxy-fingerprint-v2|"
            + fields.map { "\($0.utf8.count):\($0)" }
                .joined(separator: "|")
    }

    /// SHA-256 of `fingerprintMaterial`, safe to persist/compare
    /// (the material itself contains the password).
    func fingerprintHash(password: String) -> String {
        Self.sha256Hex(fingerprintMaterial(password: password))
    }

    static func sha256Hex(_ material: String) -> String {
        SHA256.hash(data: Data(material.utf8))
            .map { String(format: "%02x", $0) }
            .joined()
    }

    /// Current health for status UI. `lastOutcome` only counts when
    /// its fingerprint matches the current endpoint+password, so
    /// editing the proxy (or its password) drops the state back to
    /// `.configuredUntested` instead of showing a stale green dot.
    /// How long a test outcome may drive the status dot
    /// before it decays back to `.configuredUntested`.
    static let outcomeFreshness: TimeInterval = 24 * 60 * 60

    static func health(
        settings: ProxySettings?,
        forceProxy: Bool,
        passwordState: ProxyCredentialStore.PasswordState,
        lastOutcome: ProxyTester.Outcome?
    ) -> ProxyHealth {
        guard let settings else {
            return forceProxy ? .blocked : .notConfigured
        }
        guard settings.validationIssues().isEmpty else {
            return .blocked
        }
        let password: String
        switch passwordState {
        case .unavailable, .corrupt:
            return .blocked
        case .noPassword:
            password = ""
        case .password(let value):
            password = value
        }
        // The password is part of validity: an over-cap or
        // control-character password (or one over the SOCKS5
        // 255-byte wire limit) can never authenticate as
        // configured, so it is blocked even if a persisted
        // outcome happens to match its fingerprint.
        guard settings.validationIssues(password: password).isEmpty else {
            return .blocked
        }
        guard let lastOutcome,
              lastOutcome.fingerprintHash
                == settings.fingerprintHash(password: password),
              // A persisted outcome is evidence about the day
              // it was tested, not forever: past the freshness
              // window (or implausibly future-dated) the dot
              // falls back to untested instead of showing a
              // stale green/red for a proxy that may have
              // changed hands since.
              lastOutcome.testedAt
                >= Date().addingTimeInterval(-outcomeFreshness),
              lastOutcome.testedAt
                <= Date().addingTimeInterval(300) else {
            return .configuredUntested
        }
        if lastOutcome.blocked {
            return .blocked
        }
        guard lastOutcome.succeeded else {
            return .unusable
        }
        if lastOutcome.matchesDirectExitIP {
            return .suspiciousDirectMatch
        }
        // Green requires a known exit IP. muse.ai answering
        // proves the tunnel carries traffic, but with every
        // echo endpoint failing the egress is unknown -- and
        // outcomes persisted before `exitIPVerified` existed
        // (nil) never recorded whether it was known. Both
        // stay at "untested" (blue) instead of claiming a
        // verified proxy exit.
        guard lastOutcome.exitIPVerified == true else {
            return .configuredUntested
        }
        return .usable
    }

    /// Health from a persisted outcome history: the newest
    /// outcome whose fingerprint matches the current
    /// endpoint+password counts, so testing a draft endpoint
    /// and cancelling the edit does not erase the stored
    /// endpoint's earlier result (and vice versa).
    static func health(
        settings: ProxySettings?,
        forceProxy: Bool,
        passwordState: ProxyCredentialStore.PasswordState,
        outcomes: [ProxyTester.Outcome]
    ) -> ProxyHealth {
        guard let settings,
              let password = passwordState.passwordValue else {
            return health(
                settings: settings, forceProxy: forceProxy,
                passwordState: passwordState, lastOutcome: nil
            )
        }
        let fingerprint = settings.fingerprintHash(password: password)
        return health(
            settings: settings, forceProxy: forceProxy,
            passwordState: passwordState,
            // Newest matching outcome by test time, not by
            // list position: a persisted history whose order
            // is not newest-first (older build, hand-edited
            // record) must not let a stale verdict shadow a
            // newer one for the same fingerprint.
            lastOutcome: outcomes
                .filter { $0.fingerprintHash == fingerprint }
                .max { $0.testedAt < $1.testedAt }
        )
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
        case usernameTooLong
        case passwordTooLong
        case idnHost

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
            case .usernameTooLong: return "proxy_error_username_too_long"
            case .passwordTooLong: return "password_too_long"
            case .idnHost: return "proxy_error_idn_host"
            }
        }

        /// The same rejection as a stored-record validation issue,
        /// for callers that persist/report invalid proxies.
        var validationIssue: ProxyValidationIssue {
            switch self {
            case .empty, .missingHost: return .missingHost
            case .invalidHost: return .invalidHost
            case .idnHost: return .idnHost
            case .invalidPort: return .invalidPort
            case .portOutOfRange: return .portOutOfRange
            case .usernameTooLong: return .usernameTooLong
            case .passwordTooLong: return .passwordTooLong
            case .unsupportedScheme: return .unsupportedScheme
            case .tooLong, .whitespaceOrControl,
                 .invalidUsernameEncoding, .invalidPasswordEncoding,
                 .unexpectedPath:
                return .malformedStoredValue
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
            let schemeText = asciiLowercased(String(rest[..<range.lowerBound]))
            guard let parsedScheme = Scheme(rawValue: schemeText) else {
                // Only echo the prefix back when it actually looks
                // like a scheme token. A pasted "user:pass://host"
                // or a password containing "://" would otherwise
                // leak credentials into the error message (and any
                // screenshot/log of it).
                let looksLikeScheme = schemeText.count <= 16
                    && schemeText.first?.isLetter == true
                    && schemeText.allSatisfy {
                        $0.isASCII
                            && ($0.isLetter || $0.isNumber
                                || $0 == "+" || $0 == "-" || $0 == ".")
                    }
                return .failure(.unsupportedScheme(
                    looksLikeScheme ? schemeText : ""
                ))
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
        // Over-cap credentials are rejected, never truncated: a
        // silently shortened username/password would authenticate
        // as a different credential than the link carries. Decoded
        // control characters (e.g. %00) are likewise rejected
        // instead of being handed to the proxy stack.
        guard username.count <= maxUsernameLength else {
            return .failure(.usernameTooLong)
        }
        guard password.count <= maxPasswordLength else {
            return .failure(.passwordTooLong)
        }
        guard !username.unicodeScalars.contains(where: {
                  CharacterSet.controlCharacters.contains($0)
              }),
              !password.unicodeScalars.contains(where: {
                  CharacterSet.controlCharacters.contains($0)
              }) else {
            return .failure(.invalidPasswordEncoding)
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
        } else if hostPort.filter({ $0 == ":" }).count >= 2 {
            // Bare IPv6 literal without brackets, e.g.
            // "socks5://::1" or "socks5://user:pass@2001:db8::1".
            // The whole remainder is the host and the port is the
            // scheme default: "::1:8080" is a valid address in its
            // own right, so guessing that the last group is a port
            // would silently retarget the proxy. A non-default
            // port requires the bracketed form "[::1]:8080".
            guard isValidIPv6(hostPort) else {
                return .failure(.invalidHost)
            }
            host = hostPort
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
        guard host.unicodeScalars.allSatisfy({ $0.isASCII }) else {
            return .failure(.idnHost)
        }
        guard (1...65535).contains(port) else { return .failure(.portOutOfRange) }
        let settings = ProxySettings(
            scheme: scheme,
            host: host,
            port: port,
            username: username
        )
        // Validate with the password so scheme-specific
        // credential limits (SOCKS5 255-byte fields) reject
        // the link here, with the specific reason instead of
        // a generic invalid-host for a credential problem.
        if let issue = settings.validationIssues(password: password).first {
            switch issue {
            case .missingHost: return .failure(.missingHost)
            case .invalidHost, .malformedStoredValue:
                return .failure(.invalidHost)
            case .idnHost: return .failure(.idnHost)
            case .invalidPort: return .failure(.invalidPort)
            case .portOutOfRange: return .failure(.portOutOfRange)
            case .usernameTooLong: return .failure(.usernameTooLong)
            case .passwordTooLong: return .failure(.passwordTooLong)
            case .invalidUsername:
                return .failure(.invalidUsernameEncoding)
            case .invalidPassword:
                return .failure(.invalidPasswordEncoding)
            case .unsupportedScheme:
                return .failure(.unsupportedScheme(scheme.rawValue))
            }
        }
        return .success(Parsed(settings: settings, password: password))
    }

    /// Validates a proxy as persisted (structured fields, with the
    /// legacy full-URL string as fallback) without ever collapsing
    /// "present but invalid" into "not configured". Callers loading
    /// accounts must treat `.invalid` as fail-closed -- keep the
    /// account blocked and surface `issue.localizationKey` --
    /// instead of dropping the proxy and loading direct. The
    /// username is checked against the cap here too, so a stored
    /// over-long username reports `.usernameTooLong` rather than
    /// being truncated into a different credential.
    /// NOTE: a password embedded in `legacy` is not returned
    /// by this API. A caller that passes a legacy string
    /// must parse and migrate that password itself (or fail
    /// closed like Account's decoder); treating `.valid`
    /// here as the whole story silently drops it. When
    /// structured fields are present the legacy string is
    /// not consulted at all, password included.
    static func validateStored(
        schemeText: String?,
        host: String?,
        port: Int?,
        username: String?,
        legacy: String?
    ) -> StoredProxyValidation {
        let trimmedScheme = schemeText?
            .trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        let trimmedHost = host?
            .trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        // A record carrying only a port or only a username is
        // still a configured-but-broken proxy, not "no proxy":
        // it must stay fail-closed instead of loading direct.
        // Only a record with every structured field empty falls
        // through to the legacy string / notConfigured.
        let hasUsername = !(username ?? "")
            .trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        if !trimmedScheme.isEmpty || !trimmedHost.isEmpty
            || hasUsername || port != nil {
            guard let scheme = Scheme(rawValue: asciiLowercased(trimmedScheme)) else {
                return .invalid(.unsupportedScheme)
            }
            guard !trimmedHost.isEmpty else {
                return .invalid(.missingHost)
            }
            let settings = ProxySettings(
                scheme: scheme,
                host: trimmedHost,
                port: port ?? scheme.defaultPort,
                username: username ?? ""
            )
            if let issue = settings.validationIssues().first {
                return .invalid(issue)
            }
            return .valid(settings)
        }
        if let legacy,
           !legacy.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            switch parseDetailed(legacy) {
            case .success(let parsed):
                guard let settings = parsed.settings else {
                    return .invalid(.malformedStoredValue)
                }
                return .valid(settings)
            case .failure(let error):
                return .invalid(error.validationIssue)
            }
        }
        return .notConfigured
    }

    /// Builds the retained endpoint for a structured record
    /// `validateStored` rejected. Safe fields are preserved so
    /// the edit form shows what was recorded; unsafe ones are
    /// blanked, never truncated into a different value. When
    /// blanking alone would make the record look valid again
    /// (bad/missing scheme, dropped username), port 0 is the
    /// retained-invalid marker that round-trips as still
    /// invalid until the user fixes the endpoint.
    static func retainedInvalidStored(
        schemeText: String?,
        hostText: String?,
        portValue: Int?,
        usernameText: String?
    ) -> ProxySettings {
        let scheme = Scheme(
            rawValue: asciiLowercased(
                (schemeText ?? "")
                    .trimmingCharacters(in: .whitespacesAndNewlines)
            )
        ) ?? .http
        // Judge host/username after the same trimming
        // construction applies: padding alone must not get
        // a recoverable value blanked as over-long/unsafe
        // (a 250-char username padded with spaces is the
        // 250-char credential everywhere else).
        let trimmedHost = (hostText ?? "")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        let host = trimmedHost.count > 253
            || trimmedHost.contains("@")
            || trimmedHost.unicodeScalars.contains(where: {
                CharacterSet.whitespacesAndNewlines.contains($0)
                    || CharacterSet.controlCharacters.contains($0)
            }) ? "" : trimmedHost
        let trimmedUsername = (usernameText ?? "")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        let username = trimmedUsername.count > maxUsernameLength
            || trimmedUsername.unicodeScalars.contains(where: {
                CharacterSet.controlCharacters.contains($0)
            }) ? "" : trimmedUsername
        var settings = ProxySettings(
            scheme: scheme, host: host,
            port: portValue ?? scheme.defaultPort,
            username: username
        )
        if settings.isValid {
            settings = ProxySettings(
                scheme: scheme, host: host, port: 0,
                username: username
            )
        }
        return settings
    }

    static func isValidHost(_ host: String) -> Bool {
        // Same normalization as construction, so "[::1]",
        // "::1" and "proxy.example.com." validate identically
        // whether they arrive via import or the edit form.
        let value = normalizedHost(host)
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
        let labels = value.split(separator: ".", omittingEmptySubsequences: false)
        for label in labels {
            guard (1...63).contains(label.count),
                  !label.hasPrefix("-"), !label.hasSuffix("-"),
                  label.allSatisfy({ $0.isASCII && ($0.isLetter || $0.isNumber || $0 == "-") })
            else {
                return false
            }
        }
        // A host ending in a number is an IP literal in every
        // resolver's reading, never a DNS name: "999.1.1.1",
        // "1.2.3", "010.0.0.1" (octal in inet_aton readings)
        // and "0x7f000001" must not pass as hostnames that
        // different stacks resolve to different addresses.
        // Only a canonical dotted-quad is accepted.
        if let last = labels.last {
            let endsInNumber = last.allSatisfy({
                    $0.isASCII && $0.isNumber
                })
                || (last.hasPrefix("0x") && last.count > 2
                    && last.dropFirst(2).allSatisfy(\.isHexDigit))
            if endsInNumber {
                return isValidIPAddress(value)
            }
        }
        return true
    }

    /// Structural IPv6 check: hex groups of 1-4 digits, at most one "::"
    /// compression, no lone leading/trailing ":", an embedded IPv4 tail
    /// counts as two groups. (A bare ":" or ":::1" is not an address,
    /// even though every character is hex/colon.)
    /// IPv4 or IPv6 literal check, for validating IP-echo service
    /// responses before displaying/comparing them.
    static func isValidIPAddress(_ value: String) -> Bool {
        if value.contains(":") {
            return isValidIPv6(value)
        }
        let octets = value.split(separator: ".", omittingEmptySubsequences: false)
        return octets.count == 4 && octets.allSatisfy {
            !$0.isEmpty && $0.count <= 3
                && $0.allSatisfy(\.isNumber)
                && (Int($0) ?? 256) <= 255
                && ($0.count == 1 || !$0.hasPrefix("0"))
        }
    }

    static func isValidIPv6(_ value: String) -> Bool {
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
        // Byte-wise UTF-8 encoding of everything outside the
        // RFC 3986 unreserved set. The previous
        // `addingPercentEncoding(...) ?? value` fallback
        // returned the raw credential on failure, which
        // could inject "@"/":"/"/" into the authority and
        // re-import as a different endpoint/credential.
        var result = ""
        result.reserveCapacity(value.utf8.count)
        for byte in value.utf8 {
            switch byte {
            case 65...90, 97...122, 48...57, 45, 46, 95, 126:
                result.append(Character(UnicodeScalar(byte)))
            default:
                result += String(format: "%%%02X", byte)
            }
        }
        return result
    }
}

/// Proxy passwords in the Keychain, keyed by account UUID. Kept in a
/// separate service from pending credential cookies.
enum ProxyCredentialStore {
    private static let service = "com.misskey24.muselauncher.proxy-passwords"

    /// Password lookup with failure kept distinct from absence.
    /// `.unavailable`/`.corrupt` must fail closed (block loading,
    /// prompt to re-enter); treating them as `.noPassword` would
    /// silently send requests unauthenticated.
    enum PasswordState: Equatable {
        case noPassword
        case password(String)
        /// Keychain read failed (locked device, auth failure...).
        case unavailable(OSStatus)
        /// Stored bytes are not valid UTF-8.
        case corrupt

        var passwordValue: String? {
            switch self {
            case .noPassword: return ""
            case .password(let value): return value
            case .unavailable, .corrupt: return nil
            }
        }

        var isUnavailable: Bool {
            passwordValue == nil
        }
    }

    // In-memory cache so fingerprint traversals over every account
    // (WebViewStore re-checks all accounts on each proxy revision)
    // do not hit the Keychain per account per pass. Only stable
    // outcomes are cached -- a failed read is retried next time --
    // and every write through this store updates/invalidates the
    // entry, so the cache cannot go stale within the process.
    private static let cacheLock = NSLock()
    private static var cache: [UUID: PasswordState] = [:]
    /// Per-account cache generation, bumped by every write,
    /// block/unblock and invalidation. A Keychain read that
    /// started before a concurrent write (the edit form loads
    /// detached while a save/reconcile lands on the main
    /// actor; import rollback clears detached) must neither
    /// refill the cache with the pre-write value nor return
    /// it as current: the fingerprint/page rebuild would
    /// then keep the rolled-back password's configuration.
    private static var cacheGenerations: [UUID: Int] = [:]
    /// Serializes Keychain writes against each other so the
    /// cache update order always matches the Keychain write
    /// order (two racing writes could otherwise leave cache
    /// and Keychain holding different passwords). Reads do
    /// not take it -- a stalled detached read must not block
    /// the main actor's fingerprint pass; the generation
    /// guard covers read/write races instead.
    private static let writeLock = NSLock()

    private static func bumpGenerationLocked(for accountID: UUID) {
        cacheGenerations[accountID] =
            (cacheGenerations[accountID] ?? 0) + 1
    }

    /// Accounts whose stored password must not be used at all
    /// until reconciliation or an explicit re-entry proves the
    /// pairing again: a transaction marker exists but could not
    /// be reconciled (marker/password unreadable, restore write
    /// failed, old password unknown), so the Keychain value may
    /// belong to a different endpoint than the adopted config.
    /// Serving it would send one endpoint's password to another;
    /// serving "" would silently go unauthenticated. Blocked
    /// accounts report `.unavailable`, which every loading path
    /// already treats as fail-closed. Cleared by a successful
    /// password write through this store (explicit re-entry /
    /// reconcile restore) or by `markPasswordUsable` after a
    /// clean reconciliation.
    private static var blockedAccountIDs: Set<UUID> = []

    /// A credential change/block invalidates every native
    /// request still running under the old pairing: an
    /// update check or proxy test snapshotted the old
    /// endpoint+password, and letting it finish would keep
    /// connecting through the old proxy (or, for a test's
    /// direct-exit comparison, directly) after the account
    /// moved. Called without holding cache/write locks so
    /// cancellation callbacks never contend with them.
    private static func cancelNativeRequests(for accountID: UUID) {
        UpdateChecker.cancelInFlight(for: accountID)
        ProxyTester.cancelInFlight(for: accountID)
    }

    static func markPasswordUnusable(for accountID: UUID) {
        cacheLock.lock()
        blockedAccountIDs.insert(accountID)
        cache.removeValue(forKey: accountID)
        bumpGenerationLocked(for: accountID)
        cacheLock.unlock()
        cancelNativeRequests(for: accountID)
    }

    static func markPasswordUsable(for accountID: UUID) {
        cacheLock.lock()
        blockedAccountIDs.remove(accountID)
        cache.removeValue(forKey: accountID)
        bumpGenerationLocked(for: accountID)
        cacheLock.unlock()
    }

    static func isPasswordBlocked(for accountID: UUID) -> Bool {
        cacheLock.lock()
        defer { cacheLock.unlock() }
        return blockedAccountIDs.contains(accountID)
    }

    /// Recovery probe for a blocked account whose transaction
    /// marker is already gone: if the Keychain is readable
    /// again, the block was the only thing left and may lift.
    /// Callers must check the marker first -- readability alone
    /// never proves the password pairs with the endpoint.
    @discardableResult
    static func liftBlockIfReadable(for accountID: UUID) -> Bool {
        guard isPasswordBlocked(for: accountID) else { return true }
        switch passwordState(
            for: accountID, useCache: false, ignoreBlock: true
        ) {
        case .noPassword, .password:
            markPasswordUsable(for: accountID)
            return true
        case .unavailable, .corrupt:
            return false
        }
    }

    static func passwordState(
        for accountID: UUID, useCache: Bool = true,
        ignoreBlock: Bool = false
    ) -> PasswordState {
        // Bounded re-read: if a write/block landed while the
        // Keychain read was in flight, the value just read may
        // already be superseded, so read again rather than
        // returning (or caching) the stale pairing. Three
        // rounds bound a pathological write stream; the last
        // read is returned uncached either way.
        for attempt in 0..<3 {
            cacheLock.lock()
            let blocked = blockedAccountIDs.contains(accountID)
            let cached = useCache ? cache[accountID] : nil
            let generation = cacheGenerations[accountID] ?? 0
            cacheLock.unlock()
            if !ignoreBlock, blocked {
                return .unavailable(errSecInteractionNotAllowed)
            }
            if let cached { return cached }
            let state: PasswordState
            switch KeychainHelper.loadResult(
                account: accountID.uuidString, service: service
            ) {
            case .notFound:
                state = .noPassword
            case .found(let data):
                if let value = String(data: data, encoding: .utf8) {
                    state = value.isEmpty ? .noPassword : .password(value)
                } else {
                    state = .corrupt
                }
            case .failed(let status):
                state = .unavailable(status)
            }
            cacheLock.lock()
            let superseded =
                (cacheGenerations[accountID] ?? 0) != generation
            let nowBlocked = blockedAccountIDs.contains(accountID)
            // Fill even on a fresh (useCache: false) read: it
            // is the authoritative value, and the page-rebuild
            // decision that follows (webView(for:) comparing
            // cached fingerprints) must see the post-rollback
            // password, not the pre-rollback cache entry.
            if !superseded, !state.isUnavailable, !nowBlocked {
                cache[accountID] = state
            }
            cacheLock.unlock()
            if superseded, attempt < 2 { continue }
            if !ignoreBlock, nowBlocked {
                return .unavailable(errSecInteractionNotAllowed)
            }
            return state
        }
        return .unavailable(errSecInteractionNotAllowed)
    }

    static func invalidateCache(for accountID: UUID) {
        cacheLock.lock()
        cache.removeValue(forKey: accountID)
        bumpGenerationLocked(for: accountID)
        cacheLock.unlock()
    }

    /// Legacy convenience: "" covers both "no password" and "read
    /// failed". Kept for callers that only display/export; page
    /// loading and configuration building must use
    /// `passwordState` + `makeConfiguration(passwordState:)`.
    static func password(for accountID: UUID) -> String {
        passwordState(for: accountID).passwordValue ?? ""
    }

    @discardableResult
    static func setPassword(_ password: String, for accountID: UUID) -> Bool {
        cancelNativeRequests(for: accountID)
        writeLock.lock()
        defer { writeLock.unlock() }
        // Bump before the Keychain write: a read already in
        // flight observes the generation change and re-reads
        // instead of caching/returning the pre-write value.
        invalidateCache(for: accountID)
        let saved: Bool
        if password.isEmpty {
            saved = KeychainHelper.delete(
                account: accountID.uuidString, service: service
            )
        } else {
            saved = KeychainHelper.save(
                Data(password.utf8),
                account: accountID.uuidString,
                service: service
            )
        }
        if saved {
            // A proven write establishes the new pairing, so a
            // reconciliation block on this account may lift.
            cacheLock.lock()
            blockedAccountIDs.remove(accountID)
            cache[accountID] = password.isEmpty
                ? .noPassword
                : .password(password)
            bumpGenerationLocked(for: accountID)
            cacheLock.unlock()
        } else {
            // Write outcome unknown; do not serve the old value
            // as if it were still authoritative.
            invalidateCache(for: accountID)
        }
        return saved
    }

    /// Returns whether the password is provably gone. Callers
    /// cleaning up after a failed/rolled-back save must keep
    /// the transaction marker when this is false: deleting the
    /// marker while the password remains destroys the only
    /// record that the orphan value exists.
    @discardableResult
    static func clearPassword(for accountID: UUID) -> Bool {
        cancelNativeRequests(for: accountID)
        writeLock.lock()
        defer { writeLock.unlock() }
        invalidateCache(for: accountID)
        if KeychainHelper.delete(account: accountID.uuidString, service: service) {
            cacheLock.lock()
            blockedAccountIDs.remove(accountID)
            cache[accountID] = .noPassword
            bumpGenerationLocked(for: accountID)
            cacheLock.unlock()
            return true
        }
        invalidateCache(for: accountID)
        return false
    }
}


/// Persisted proxy-test outcomes, keyed by account UUID in
/// the Keychain (the fingerprint hash is a password verifier,
/// so it gets the same protection as the password itself,
/// never UserDefaults/accounts.json). Exit IPs are stripped
/// before persisting: the status dot needs only the verdict
/// (usable / suspicious / unusable / blocked), the
/// fingerprint it belongs to and when it was tested. At most
/// four fingerprints per account are kept, newest first, so
/// testing a draft endpoint does not erase the stored
/// endpoint's result; entries past the freshness window are
/// pruned on load/save and health() ignores them regardless.
enum ProxyOutcomeStore {
    private static let service =
        "com.misskey24.muselauncher.proxy-test-outcomes"
    private static let maxOutcomesPerAccount = 4
    private static let lock = NSLock()
    private static var cache: [UUID: [ProxyTester.Outcome]] = [:]
    private static var loadedAccountIDs: Set<UUID> = []
    /// Next retry time after a failed first read. A Keychain
    /// read failure (locked device) or corrupt record must
    /// not be cached as "no outcomes" for the whole launch
    /// -- the status dot then showed untested forever even
    /// after the Keychain recovered. Retry after 30s
    /// instead of hitting the Keychain on every redraw.
    private static var loadRetryAt: [UUID: Date] = [:]
    /// Bumped on every record/remove so status-dot views can
    /// include it in their equality inputs: recording an
    /// outcome changes no Account value and no proxyRevision,
    /// so an Equatable account-bar button otherwise kept
    /// showing the pre-test dot until the next proxy edit.
    private static var revisionValue = 0
    static var revision: Int {
        lock.lock(); defer { lock.unlock() }
        return revisionValue
    }

    private static func pruned(
        _ outcomes: [ProxyTester.Outcome]
    ) -> [ProxyTester.Outcome] {
        let cutoff = Date().addingTimeInterval(
            -ProxySettings.outcomeFreshness
        )
        var seen = Set<String>()
        // Newest first before dedupe/cap, regardless of the
        // order a persisted record arrived in: deduping an
        // oldest-first list kept the stale verdict for a
        // fingerprint and dropped the newer one.
        return outcomes
            .sorted { $0.testedAt > $1.testedAt }
            .filter {
                $0.testedAt >= cutoff
                    && seen.insert($0.fingerprintHash).inserted
            }
            .prefix(maxOutcomesPerAccount).map { $0 }
    }

    static func outcomes(for accountID: UUID) -> [ProxyTester.Outcome] {
        lock.lock()
        if loadedAccountIDs.contains(accountID) {
            let cached = cache[accountID] ?? []
            lock.unlock()
            return cached
        }
        if let retryAt = loadRetryAt[accountID],
           Date() < retryAt {
            lock.unlock()
            return []
        }
        lock.unlock()
        var loaded: [ProxyTester.Outcome]?
        switch KeychainHelper.loadResult(
            account: accountID.uuidString, service: service
        ) {
        case .notFound:
            loaded = []
        case .found(let data):
            if let decoded = try? JSONDecoder().decode(
                [ProxyTester.Outcome].self, from: data
            ) {
                loaded = pruned(decoded)
            }
        case .failed:
            break
        }
        lock.lock()
        // A record() that landed during the Keychain read is
        // newer than what was just loaded; keep it.
        if loadedAccountIDs.contains(accountID) {
            let cached = cache[accountID] ?? []
            lock.unlock()
            return cached
        }
        guard let loaded else {
            // Read failed / corrupt: stay unloaded so a later
            // call retries, bounded by the retry timestamp.
            loadRetryAt[accountID] = Date()
                .addingTimeInterval(30)
            lock.unlock()
            return []
        }
        loadRetryAt.removeValue(forKey: accountID)
        loadedAccountIDs.insert(accountID)
        cache[accountID] = loaded
        lock.unlock()
        return loaded
    }

    static func record(
        _ outcome: ProxyTester.Outcome, for accountID: UUID
    ) {
        var stored = outcome
        stored.exitIP = nil
        stored.directExitIP = nil
        let merged = pruned([stored] + outcomes(for: accountID))
        lock.lock()
        revisionValue += 1
        loadRetryAt.removeValue(forKey: accountID)
        loadedAccountIDs.insert(accountID)
        cache[accountID] = merged
        lock.unlock()
        if let data = try? JSONEncoder().encode(merged) {
            // Best-effort persistence: a failed Keychain write
            // keeps the in-memory verdict for this launch
            // instead of failing the test the user just ran.
            KeychainHelper.save(
                data, account: accountID.uuidString, service: service
            )
        }
    }

    static func remove(for accountID: UUID) {
        lock.lock()
        revisionValue += 1
        cache.removeValue(forKey: accountID)
        loadedAccountIDs.remove(accountID)
        loadRetryAt.removeValue(forKey: accountID)
        lock.unlock()
        KeychainHelper.delete(
            account: accountID.uuidString, service: service
        )
    }
}

enum ProxyTester {
    struct Result {
        var succeeded: Bool
        var exitIP: String?
        var milliseconds: Int?
        var message: String
        var cancelled: Bool = false
        var directExitIP: String?
        var matchesDirectExitIP: Bool = false
    }

    /// Persistable outcome of one staged test. `fingerprintHash`
    /// ties it to the exact endpoint+password tested, so status UI
    /// can drop back to "untested" after any proxy edit. Contains
    /// no password.
    struct Outcome: Equatable, Codable {
        var succeeded: Bool
        /// Target answered 403/407 through the proxy, or the
        /// settings themselves are invalid: loading stays blocked
        /// rather than merely "proxy down".
        var blocked: Bool
        var exitIP: String?
        var directExitIP: String?
        var matchesDirectExitIP: Bool
        /// Whether an exit IP was actually observed. The IPs
        /// themselves are stripped before persisting, so
        /// without this flag a persisted "succeeded, exit
        /// unknown" outcome was indistinguishable from a
        /// verified exit and drove a green dot. Optional so
        /// outcomes persisted by older builds still decode;
        /// nil (unknown) never counts as verified.
        var exitIPVerified: Bool?
        var fingerprintHash: String
        var testedAt: Date
    }

    struct DetailedResult {
        var message: String
        var outcome: Outcome
        var health: ProxyHealth
        var cancelled: Bool
    }

    /// Hard ceiling for a staged test. Stage caps (TCP 3s, exit
    /// IP 6s with the direct comparison in parallel, muse.ai
    /// HEAD+ranged GET sharing 4s) sum inside this budget, and each
    /// stage also clamps to the time remaining, so the worst case
    /// is ~15s instead of the previous ~41s sequential sum.
    static let overallBudget: TimeInterval = 15

    // In-flight test registry, keyed by account (unscoped
    // tests under a fixed key). A proxy/credential change
    // must abort a test still running against the old
    // endpoint snapshot -- otherwise it keeps connecting
    // through the old proxy (and, with the direct-exit
    // comparison opted in, directly) after the user has
    // moved the account. ProxyCredentialStore cancels on
    // every password write/block; the edit form cancels on
    // save and on any proxy-field change; other proxy-change
    // paths (import/delete/rollback in AccountStore) must
    // call `cancelInFlight(for:)` alongside their
    // proxyRevision bump.
    private static let inFlightLock = NSLock()
    private static var inFlight: [String: [UUID: @Sendable () -> Void]] = [:]

    static func cancelInFlight(for accountID: UUID) {
        inFlightLock.lock()
        let closures = inFlight.removeValue(
            forKey: accountID.uuidString
        )?.values.map { $0 } ?? []
        inFlightLock.unlock()
        closures.forEach { $0() }
    }

    static func cancelAllInFlight() {
        inFlightLock.lock()
        let closures = inFlight.values.flatMap { $0.values }
        inFlight.removeAll()
        inFlightLock.unlock()
        closures.forEach { $0() }
    }

    /// Cancellation latch bridging the registry (which is
    /// populated before the work task exists) and the task:
    /// a cancel that lands first is remembered and applied
    /// the moment the task registers its cancel closure.
    private final class CancellationBox: @unchecked Sendable {
        private let lock = NSLock()
        private var cancelClosure: (@Sendable () -> Void)?
        private var cancelled = false

        func setCancel(_ closure: @escaping @Sendable () -> Void) {
            lock.lock()
            if cancelled {
                lock.unlock()
                closure()
                return
            }
            cancelClosure = closure
            lock.unlock()
        }

        func cancel() {
            lock.lock()
            cancelled = true
            let closure = cancelClosure
            cancelClosure = nil
            lock.unlock()
            closure?()
        }

        var isCancelled: Bool {
            lock.lock(); defer { lock.unlock() }
            return cancelled
        }
    }

    private final class TestResultBox: @unchecked Sendable {
        private let lock = NSLock()
        private var value: Result?
        func store(_ result: Result) {
            lock.lock(); value = result; lock.unlock()
        }
        func poll() -> Result? {
            lock.lock(); defer { lock.unlock() }
            return value
        }
    }

    private final class DetailedResultBox: @unchecked Sendable {
        private let lock = NSLock()
        private var value: DetailedResult?
        func store(_ result: DetailedResult) {
            lock.lock(); value = result; lock.unlock()
        }
        func poll() -> DetailedResult? {
            lock.lock(); defer { lock.unlock() }
            return value
        }
    }

    /// P2-4: deliberately concrete overloads, no generic
    /// async function and no cancellation-handler wrapper
    /// (same hazard class as the 1.5.5(22) crash). The
    /// caller polls every 10ms and cancels the work task
    /// once when either the enclosing task is cancelled or
    /// the in-flight registry fires (proxy/credential change
    /// via `cancelInFlight`), then keeps polling until the
    /// work lands its result -- the same outcome awaiting
    /// the task value gave, including for work that ignores
    /// cancellation and runs to its own stage timeouts.
    private static func runCancellable(
        accountID: UUID?,
        operation: @escaping @Sendable () async -> Result
    ) async -> Result {
        let box = CancellationBox()
        let token = UUID()
        let key = accountID?.uuidString ?? "unscoped"
        inFlightLock.lock()
        inFlight[key, default: [:]][token] = { box.cancel() }
        inFlightLock.unlock()
        defer {
            inFlightLock.lock()
            inFlight[key]?.removeValue(forKey: token)
            if inFlight[key]?.isEmpty == true {
                inFlight.removeValue(forKey: key)
            }
            inFlightLock.unlock()
        }
        let resultBox = TestResultBox()
        let task = Task { resultBox.store(await operation()) }
        box.setCancel { task.cancel() }
        var cancelSent = false
        while true {
            if let value = resultBox.poll() { return value }
            if (Task.isCancelled || box.isCancelled), !cancelSent {
                cancelSent = true
                task.cancel()
            }
            try? await Task.sleep(nanoseconds: 200_000_000)
        }
    }

    private static func runCancellable(
        accountID: UUID?,
        operation: @escaping @Sendable () async -> DetailedResult
    ) async -> DetailedResult {
        let box = CancellationBox()
        let token = UUID()
        let key = accountID?.uuidString ?? "unscoped"
        inFlightLock.lock()
        inFlight[key, default: [:]][token] = { box.cancel() }
        inFlightLock.unlock()
        defer {
            inFlightLock.lock()
            inFlight[key]?.removeValue(forKey: token)
            if inFlight[key]?.isEmpty == true {
                inFlight.removeValue(forKey: key)
            }
            inFlightLock.unlock()
        }
        let resultBox = DetailedResultBox()
        let task = Task { resultBox.store(await operation()) }
        box.setCancel { task.cancel() }
        var cancelSent = false
        while true {
            if let value = resultBox.poll() { return value }
            if (Task.isCancelled || box.isCancelled), !cancelSent {
                cancelSent = true
                task.cancel()
            }
            try? await Task.sleep(nanoseconds: 200_000_000)
        }
    }

    /// Exit-IP check through the same ProxyConfiguration shape the
    /// web view uses. A nil settings value tests direct egress.
    /// Several echo endpoints race; the first valid answer wins,
    /// so one dead/blocked echo service cannot fail the test.
    /// `includeDirectComparison` defaults to false: the
    /// direct-exit lookup connects WITHOUT the proxy, so the
    /// echo endpoints learn the user's real IP. That must be
    /// an explicit, disclosed opt-in, never a silent side
    /// effect of testing a proxy meant to hide it.
    static func test(
        settings: ProxySettings?, password: String,
        includeDirectComparison: Bool = false,
        accountID: UUID? = nil,
        forceProxy: Bool = false
    ) async -> Result {
        await runCancellable(accountID: accountID) {
            await testImpl(
                settings: settings, password: password,
                includeDirectComparison: includeDirectComparison,
                forceProxy: forceProxy
            )
        }
    }

    private static func testImpl(
        settings: ProxySettings?, password: String,
        includeDirectComparison: Bool,
        forceProxy: Bool
    ) async -> Result {
        // Fail closed: forced proxy with none configured
        // must never test (or reveal) direct egress, and
        // forceProxy suppresses the direct-exit comparison
        // even when it was opted into.
        if settings == nil, forceProxy {
            return Result(succeeded: false, exitIP: nil,
                          milliseconds: nil, message: "blocked")
        }
        let includeDirectComparison =
            includeDirectComparison && !forceProxy
        if let settings, !settings.validationIssues(password: password).isEmpty {
            return Result(succeeded: false, exitIP: nil,
                          milliseconds: nil, message: "invalid")
        }
        let (proxyResult, directResult) = await fetchExitIPPair(
            settings: settings, password: password, timeout: 6,
            includeDirectComparison: includeDirectComparison
        )
        if Task.isCancelled {
            return Result(succeeded: false, exitIP: nil, milliseconds: nil,
                          message: "cancelled", cancelled: true)
        }
        guard let proxyResult else {
            return Result(succeeded: false, exitIP: nil, milliseconds: nil,
                          message: "network",
                          directExitIP: directResult?.ip)
        }
        let matches = directResult.map {
            Self.sameIPAddress($0.ip, proxyResult.ip)
        } ?? false
        return Result(
            succeeded: true,
            exitIP: proxyResult.ip,
            milliseconds: proxyResult.milliseconds,
            message: matches ? "direct-match" : "ok",
            directExitIP: directResult?.ip,
            matchesDirectExitIP: matches
        )
    }

    /// Staged check: TCP reachability, exit IP (proxy vs direct),
    /// muse.ai reachability. The exit-IP echo services are
    /// diagnostic only -- if every echo endpoint fails but
    /// muse.ai answers through the proxy, the proxy is usable.
    /// Conversely an exit IP alone does not prove muse.ai works.
    /// Cancellable: cancelling the enclosing task aborts the
    /// in-flight stage and reports `cancelled` instead of a
    /// failure outcome.
    static func testDetailed(
        settings: ProxySettings?,
        password: String,
        language: LanguageMode = .system,
        includeDirectComparison: Bool = false,
        accountID: UUID? = nil,
        forceProxy: Bool = false
    ) async -> DetailedResult {
        await runCancellable(accountID: accountID) {
            await testDetailedImpl(
                settings: settings, password: password,
                language: language,
                includeDirectComparison: includeDirectComparison,
                forceProxy: forceProxy
            )
        }
    }

    private static func testDetailedImpl(
        settings: ProxySettings?,
        password: String,
        language: LanguageMode,
        includeDirectComparison: Bool,
        forceProxy: Bool
    ) async -> DetailedResult {
        // forceProxy suppresses the direct-exit comparison:
        // the opt-in toggle must not override the account's
        // fail-closed lock and expose the real IP.
        let includeDirectComparison =
            includeDirectComparison && !forceProxy
        func t(_ key: String) -> String { L10n.text(key, language: language) }
        let fingerprint = settings?.fingerprintHash(password: password)
            ?? ProxySettings.sha256Hex("direct")
        func finish(
            lines: [String], succeeded: Bool, blocked: Bool,
            exitIP: String?, directIP: String?, matches: Bool,
            cancelled: Bool = false
        ) -> DetailedResult {
            let outcome = Outcome(
                succeeded: succeeded, blocked: blocked,
                exitIP: exitIP, directExitIP: directIP,
                matchesDirectExitIP: matches,
                exitIPVerified: exitIP != nil,
                fingerprintHash: fingerprint, testedAt: Date()
            )
            let health = ProxySettings.health(
                settings: settings, forceProxy: forceProxy,
                passwordState: password.isEmpty
                    ? .noPassword : .password(password),
                // A cancelled test proves nothing either way.
                lastOutcome: cancelled ? nil : outcome
            )
            return DetailedResult(
                message: lines.joined(separator: "\n"),
                outcome: outcome, health: health, cancelled: cancelled
            )
        }

        if let settings,
           let issue = settings.validationIssues(password: password).first {
            return finish(
                lines: [t(issue.localizationKey)],
                succeeded: false, blocked: true,
                exitIP: nil, directIP: nil, matches: false
            )
        }
        // Fail closed: forced proxy with none configured
        // must never fall through to the direct stages.
        if settings == nil, forceProxy {
            return finish(
                lines: [t("proxy_health_blocked")],
                succeeded: false, blocked: true,
                exitIP: nil, directIP: nil, matches: false
            )
        }

        let started = Date()
        func remaining() -> TimeInterval {
            max(0, overallBudget - Date().timeIntervalSince(started))
        }
        var lines: [String] = []

        if let settings {
            let tcpOK = await tcpReachable(
                host: settings.host, port: settings.port,
                timeout: min(3, max(0.5, remaining()))
            )
            if Task.isCancelled {
                lines.append(t("proxy_stage_cancelled"))
                return finish(lines: lines, succeeded: false,
                              blocked: false, exitIP: nil,
                              directIP: nil, matches: false,
                              cancelled: true)
            }
            // A failed TCP probe is not the last word (DNS may
            // resolve differently for the real request): report it
            // and let the exit-IP/muse stages decide.
            lines.append(t(tcpOK
                ? "proxy_stage_tcp_ok"
                : "proxy_stage_tcp_failed_continue"))
        } else {
            lines.append(t("proxy_stage_direct"))
        }

        // Reserve time for the muse.ai stage; the direct-exit
        // comparison runs in parallel inside the same window.
        let ipTimeout = remaining() > 5
            ? min(6, remaining() - 4)
            : max(0.5, remaining() / 2)
        let (proxyResult, directResult) = await fetchExitIPPair(
            settings: settings, password: password, timeout: ipTimeout,
            includeDirectComparison: includeDirectComparison
        )
        if Task.isCancelled {
            lines.append(t("proxy_stage_cancelled"))
            return finish(lines: lines, succeeded: false,
                          blocked: false, exitIP: proxyResult?.ip,
                          directIP: directResult?.ip, matches: false,
                          cancelled: true)
        }
        let matchesDirect = proxyResult != nil && directResult != nil
            && Self.sameIPAddress(proxyResult!.ip, directResult!.ip)
        if let proxyResult {
            lines.append(String(
                format: t("proxy_stage_exit_ip"),
                proxyResult.ip, "\(proxyResult.milliseconds)"
            ))
            if matchesDirect {
                // Same egress as direct: the proxy may not be
                // taking effect at all. Warn loudly instead of
                // reporting a clean success.
                lines.append(String(
                    format: t("proxy_stage_direct_match"), proxyResult.ip
                ))
            } else if let directResult {
                lines.append(String(
                    format: t("proxy_stage_direct_ip"), directResult.ip
                ))
            }
        } else {
            // Echo services unreachable is not a hard failure;
            // muse.ai below is the deciding stage.
            lines.append(t("proxy_stage_exit_ip_unknown"))
        }
        if settings != nil, !includeDirectComparison {
            // Say what was NOT checked, so a green result is
            // never read as "exit IP differs from direct".
            lines.append(L10n.resolvedLanguage(language) == .zh
                ? "未做直连出口对比（默认不暴露真实 IP）；如需确认代理出口与直连不同，请开启对比后重测。"
                : "Direct-exit comparison skipped (your real IP is not exposed by default); enable it and retest to confirm the proxy exit differs from direct.")
        }

        let museStatus = await httpsStatus(
            settings: settings, password: password,
            url: "https://muse.ai/",
            timeout: min(4, max(0.5, remaining()))
        )
        if Task.isCancelled {
            lines.append(t("proxy_stage_cancelled"))
            return finish(lines: lines, succeeded: false,
                          blocked: false, exitIP: proxyResult?.ip,
                          directIP: directResult?.ip,
                          matches: matchesDirect, cancelled: true)
        }
        // Any HTTP answer through the proxy proves the tunnel
        // works: 401/404/405/429 from muse.ai used to fail
        // the whole test (false "unusable" dot) even though
        // the proxy had just carried a full TLS+HTTP round
        // trip. Only 403/407 are "blocked", and only no
        // answer at all is unreachable.
        let museBlocked = museStatus == 403 || museStatus == 407
        let museReachable = museStatus != nil && !museBlocked
        if museReachable, let museStatus,
           !(200...399).contains(museStatus) {
            lines.append(L10n.resolvedLanguage(language) == .zh
                ? "muse.ai 已通过代理响应（HTTP \(museStatus)），代理通道可用。"
                : "muse.ai answered through the proxy (HTTP \(museStatus)); the proxy path works.")
        } else if museReachable {
            lines.append(t("proxy_stage_muse_ok"))
        } else if museBlocked, let museStatus {
            lines.append(String(
                format: t("proxy_stage_muse_blocked"), "\(museStatus)"
            ))
        } else {
            lines.append(t("proxy_stage_muse_failed"))
        }
        return finish(
            lines: lines,
            succeeded: museReachable,
            blocked: museBlocked,
            exitIP: proxyResult?.ip,
            directIP: directResult?.ip,
            matches: matchesDirect
        )
    }

    /// Message-only wrapper kept for existing call sites.
    static func testStages(
        settings: ProxySettings?,
        password: String,
        language: LanguageMode = .system
    ) async -> String {
        await testDetailed(
            settings: settings, password: password, language: language
        ).message
    }

    // MARK: - Exit IP

    private struct ExitIPFetch {
        var ip: String
        var milliseconds: Int
    }

    /// Echo endpoints raced against each other. Mixed operators
    /// and both JSON/plain-text shapes, so a single service being
    /// down, rate-limiting, or blocked by the proxy's egress
    /// region does not fail the stage.
    private static let exitIPEndpoints = [
        "https://api.ipify.org?format=json",
        "https://api64.ipify.org?format=json",
        "https://icanhazip.com/",
        "https://ifconfig.me/ip"
    ]

    /// P2-5: proxy/direct exit-IP pair without async-let bindings.
    /// Both fetches still run concurrently (the direct
    /// comparison must not extend the stage window) and are
    /// joined by counting completions into a box the caller
    /// polls every 10ms; caller cancellation cancels both.
    private final class ExitIPPairBox: @unchecked Sendable {
        private let lock = NSLock()
        private var proxy: ExitIPFetch?
        private var direct: ExitIPFetch?
        private var finished = 0
        func storeProxy(_ value: ExitIPFetch?) {
            lock.lock(); proxy = value; finished += 1; lock.unlock()
        }
        func storeDirect(_ value: ExitIPFetch?) {
            lock.lock(); direct = value; finished += 1; lock.unlock()
        }
        func poll() -> (proxy: ExitIPFetch?, direct: ExitIPFetch?)? {
            lock.lock(); defer { lock.unlock() }
            guard finished == 2 else { return nil }
            return (proxy, direct)
        }
    }

    private static func fetchExitIPPair(
        settings: ProxySettings?, password: String,
        timeout: TimeInterval, includeDirectComparison: Bool
    ) async -> (proxy: ExitIPFetch?, direct: ExitIPFetch?) {
        let box = ExitIPPairBox()
        let proxyTask = Task {
            box.storeProxy(await fetchExitIP(
                settings: settings, password: password,
                timeout: timeout
            ))
        }
        let directTask = Task {
            box.storeDirect(await fetchDirectExitIP(
                settings: settings, timeout: timeout,
                includeDirectComparison: includeDirectComparison
            ))
        }
        var cancelSent = false
        while true {
            if let pair = box.poll() { return pair }
            if Task.isCancelled, !cancelSent {
                cancelSent = true
                proxyTask.cancel()
                directTask.cancel()
            }
            try? await Task.sleep(nanoseconds: 200_000_000)
        }
    }

    private static func fetchDirectExitIP(
        settings: ProxySettings?, timeout: TimeInterval,
        includeDirectComparison: Bool
    ) async -> ExitIPFetch? {
        // Only meaningful as a comparison when a proxy is
        // set, and only with explicit opt-in: this request
        // bypasses the proxy and exposes the real exit IP
        // to the echo endpoints.
        guard settings != nil, includeDirectComparison else {
            return nil
        }
        return await fetchExitIP(settings: nil, password: "", timeout: timeout)
    }

    /// P2-6: sequential fallback over the echo endpoints
    /// instead of a task-group race. First valid answer
    /// wins, as before; `timeout` stays the total stage
    /// budget (the race bounded the stage at roughly
    /// `timeout` too): each attempt gets at least an equal
    /// share of the time remaining and at least half the
    /// total budget while that much remains, so the first
    /// endpoint keeps a realistic window yet a hung attempt
    /// cannot eat the whole stage and starve the fallbacks.
    /// Fast failures leave more for the later attempts.
    private static func fetchExitIP(
        settings: ProxySettings?, password: String, timeout: TimeInterval
    ) async -> ExitIPFetch? {
        let deadline = Date().addingTimeInterval(timeout)
        for (index, endpoint) in exitIPEndpoints.enumerated() {
            if Task.isCancelled { return nil }
            let remaining = deadline.timeIntervalSinceNow
            guard remaining > 0 else { return nil }
            let attemptsLeft = exitIPEndpoints.count - index
            let attemptTimeout = min(
                remaining,
                max(remaining / Double(attemptsLeft), timeout / 2)
            )
            if let result = await fetchExitIPOnce(
                endpoint: endpoint, settings: settings,
                password: password, timeout: attemptTimeout
            ) {
                return result
            }
        }
        return nil
    }

    private static func fetchExitIPOnce(
        endpoint: String,
        settings: ProxySettings?,
        password: String,
        timeout: TimeInterval
    ) async -> ExitIPFetch? {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.timeoutIntervalForRequest = timeout
        configuration.timeoutIntervalForResource = timeout
        configuration.waitsForConnectivity = false
        configuration.requestCachePolicy = .reloadIgnoringLocalCacheData
        if let settings {
            guard let proxy = settings.makeConfiguration(password: password)
            else {
                return nil
            }
            configuration.proxyConfigurations = [proxy]
        }
        guard let url = URL(string: endpoint) else { return nil }
        var request = URLRequest(url: url)
        request.setValue(
            "application/json, text/plain", forHTTPHeaderField: "Accept"
        )
        // One-shot session: invalidate on every exit path so it
        // does not linger holding its proxy credentials.
        // Redirects are guarded: an echo endpoint (or a
        // hostile proxy error page) must not bounce the
        // test to another host/scheme through the proxy.
        let session = URLSession(
            configuration: configuration,
            delegate: RedirectGuardDelegate(allowedHost: url.host),
            delegateQueue: nil
        )
        defer { session.finishTasksAndInvalidate() }
        let started = Date()
        do {
            // Stream with a hard 1 KiB cap: session.data
            // buffered the whole body before the size check,
            // so a hostile/broken echo endpoint (or a proxy
            // error page) could stream unbounded bytes into
            // memory for an answer that is at most an IP.
            let (bytes, response) = try await session.bytes(
                for: request
            )
            guard let http = response as? HTTPURLResponse,
                  (200...299).contains(http.statusCode),
                  response.expectedContentLength <= 1024
            else {
                bytes.task.cancel()
                return nil
            }
            var data = Data()
            for try await byte in bytes {
                data.append(byte)
                if data.count > 1024 {
                    bytes.task.cancel()
                    return nil
                }
            }
            guard let text = String(data: data, encoding: .utf8)
            else {
                return nil
            }
            let candidate: String
            if let object = try? JSONSerialization.jsonObject(with: data)
                as? [String: Any],
               let ip = object["ip"] as? String {
                candidate = ip
            } else {
                candidate = text
            }
            let ip = candidate
                .trimmingCharacters(in: .whitespacesAndNewlines)
            guard ProxySettings.isValidIPAddress(ip) else { return nil }
            return ExitIPFetch(
                ip: ip,
                milliseconds: Int(Date().timeIntervalSince(started) * 1000)
            )
        } catch {
            return nil
        }
    }

    /// Canonical comparison so "2001:0db8::1" and "2001:db8::1"
    /// count as the same egress.
    static func sameIPAddress(_ lhs: String, _ rhs: String) -> Bool {
        func canonical(_ value: String) -> [UInt8]? {
            let family: Int32 = value.contains(":") ? AF_INET6 : AF_INET
            var buffer = [UInt8](
                repeating: 0, count: value.contains(":") ? 16 : 4
            )
            let ok = value.withCString { cString in
                inet_pton(family, cString, &buffer)
            }
            return ok == 1 ? buffer : nil
        }
        guard let left = canonical(lhs), let right = canonical(rhs) else {
            return lhs.lowercased() == rhs.lowercased()
        }
        // An IPv4-mapped IPv6 egress equals the plain IPv4 form.
        func unmapped(_ bytes: [UInt8]) -> [UInt8] {
            guard bytes.count == 16,
                  bytes[..<10].allSatisfy({ $0 == 0 }),
                  bytes[10] == 0xff, bytes[11] == 0xff else {
                return bytes
            }
            return Array(bytes[12...])
        }
        return unmapped(left) == unmapped(right)
    }

    /// Redirect policy for tester requests: https, same
    /// host, no embedded credentials, default port only,
    /// at most 3 hops. Anything else returns the redirect
    /// response itself as final (the echo stage then
    /// rejects its non-2xx status; the muse stage reads it
    /// as a 3xx answer through the proxy). Without this,
    /// URLSession followed redirects anywhere -- including
    /// an http downgrade or a bounce to an attacker-chosen
    /// host reached through the user's proxy.
    // @unchecked Sendable: `hops` is touched only on the
    // session's serial delegate queue.
    private final class RedirectGuardDelegate: NSObject,
        URLSessionTaskDelegate, @unchecked Sendable {
        private let allowedHost: String?
        private var hops = 0

        init(allowedHost: String?) {
            self.allowedHost = allowedHost?.lowercased()
        }

        func urlSession(
            _ session: URLSession, task: URLSessionTask,
            willPerformHTTPRedirection response: HTTPURLResponse,
            newRequest request: URLRequest,
            completionHandler: @escaping (URLRequest?) -> Void
        ) {
            hops += 1
            guard hops <= 3, let url = request.url,
                  url.scheme == "https",
                  url.host?.lowercased() == allowedHost,
                  url.user == nil, url.password == nil,
                  url.port == nil || url.port == 443 else {
                completionHandler(nil)
                return
            }
            completionHandler(request)
        }
    }

    // MARK: - TCP probe

    /// P2-7: callback probe, no cancellation-handler wrapper
    /// and no continuation. The async shell polls every
    /// 10ms and calls `probe.finish(false)` explicitly when
    /// the enclosing task is cancelled, exactly what the
    /// old onCancel did.
    private final class TCPResultBox: @unchecked Sendable {
        private let lock = NSLock()
        private var value: Bool?
        func store(_ result: Bool) {
            lock.lock(); value = result; lock.unlock()
        }
        func poll() -> Bool? {
            lock.lock(); defer { lock.unlock() }
            return value
        }
    }

    private static func tcpReachable(
        host: String, port: Int, timeout: TimeInterval
    ) async -> Bool {
        guard let nwPort = NWEndpoint.Port(rawValue: UInt16(port)) else {
            return false
        }
        let probe = TCPProbe()
        let box = TCPResultBox()
        probe.run(host: host, port: nwPort, timeout: timeout) { ok in
            box.store(ok)
        }
        var cancelSent = false
        while true {
            if let ok = box.poll() { return ok }
            if Task.isCancelled, !cancelSent {
                cancelSent = true
                probe.finish(false)
            }
            try? await Task.sleep(nanoseconds: 200_000_000)
        }
    }

    /// Single-shot NWConnection probe with timeout and
    /// external cancellation, invoking its completion
    /// exactly once. A finish that lands before `run`
    /// (external cancel racing setup) is remembered and
    /// delivered to the completion as soon as it registers.
    private final class TCPProbe: @unchecked Sendable {
        private let lock = NSLock()
        private var completion: (@Sendable (Bool) -> Void)?
        private var connection: NWConnection?
        private var finished = false
        private var pendingResult: Bool?

        func run(
            host: String, port: NWEndpoint.Port, timeout: TimeInterval,
            completion: @escaping @Sendable (Bool) -> Void
        ) {
            lock.lock()
            if finished, let pendingResult {
                lock.unlock()
                completion(pendingResult)
                return
            }
            self.completion = completion
            let connection = NWConnection(
                host: NWEndpoint.Host(host), port: port, using: .tcp
            )
            self.connection = connection
            lock.unlock()
            connection.stateUpdateHandler = { [weak self] state in
                switch state {
                case .ready:
                    self?.finish(true)
                case .failed, .cancelled:
                    self?.finish(false)
                default:
                    break
                }
            }
            connection.start(queue: .global(qos: .utility))
            DispatchQueue.global().asyncAfter(
                deadline: .now() + timeout
            ) { [weak self] in
                self?.finish(false)
            }
        }

        func finish(_ ok: Bool) {
            lock.lock()
            guard !finished else {
                lock.unlock()
                return
            }
            finished = true
            pendingResult = ok
            let completion = completion
            self.completion = nil
            let conn = connection
            connection = nil
            lock.unlock()
            conn?.cancel()
            completion?(ok)
        }
    }

    // MARK: - muse.ai reachability

    /// Final HTTP status for muse.ai through the proxy (HEAD,
    /// falling back to a ranged GET only on 405), or nil when no
    /// response arrived. 403 (WAF/bot block) and 407 (proxy auth
    /// required) are returned as-is so the caller can report
    /// "blocked" instead of a generic failure. `timeout` covers
    /// HEAD+GET together, not each request separately.
    private static func httpsStatus(
        settings: ProxySettings?,
        password: String,
        url: String,
        timeout: TimeInterval
    ) async -> Int? {
        guard let url = URL(string: url) else { return nil }
        let started = Date()
        func remaining() -> TimeInterval {
            max(0.5, timeout - Date().timeIntervalSince(started))
        }
        func statusCode(method: String) async -> Int? {
            let configuration = URLSessionConfiguration.ephemeral
            configuration.timeoutIntervalForRequest = remaining()
            configuration.timeoutIntervalForResource = remaining()
            configuration.waitsForConnectivity = false
            configuration.requestCachePolicy = .reloadIgnoringLocalCacheData
            if let settings {
                guard let proxy = settings.makeConfiguration(
                    password: password
                ) else {
                    return nil
                }
                configuration.proxyConfigurations = [proxy]
            }
            var request = URLRequest(url: url)
            request.httpMethod = method
            if method == "GET" {
                // Ask for a single byte; servers that ignore
                // Range are still capped by the session timeout.
                request.setValue("bytes=0-0", forHTTPHeaderField: "Range")
            }
            // Same redirect guard as the echo stage: the
            // muse.ai probe must not be bounced to another
            // host/scheme through the proxy; a same-host
            // https redirect still proves the tunnel, and a
            // blocked redirect surfaces as its 3xx status.
            let session = URLSession(
                configuration: configuration,
                delegate: RedirectGuardDelegate(allowedHost: url.host),
                delegateQueue: nil
            )
            defer { session.finishTasksAndInvalidate() }
            do {
                // Status only: cancel as soon as headers land
                // instead of buffering the body (a ranged GET
                // whose Range is ignored otherwise downloads
                // the whole page into memory).
                let (bytes, response) = try await session.bytes(
                    for: request
                )
                bytes.task.cancel()
                return (response as? HTTPURLResponse)?.statusCode
            } catch {
                return nil
            }
        }

        guard var code = await statusCode(method: "HEAD") else {
            return nil
        }
        if code == 405, !Task.isCancelled,
           Date().timeIntervalSince(started) < timeout,
           let getCode = await statusCode(method: "GET") {
            code = getCode
        }
        return code
    }
}
