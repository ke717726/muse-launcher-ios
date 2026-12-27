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
            // System-stack SOCKS5 directly: no loopback forwarder.
            // On-device probes show domain and IP CONNECT both
            // succeed (rep-0) on the current path, and the system
            // stack relays with its own optimized connection pool
            // -- no per-launch loopback port for WebKit to miss,
            // no proxy-auth prompt, no relay concurrency ceiling.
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

/// Proxy passwords in the Keychain, keyed by account UUID. Kept in a
/// separate service from pending credential cookies.
enum ProxyCredentialStore {
    private static let service = "com.misskey24.muselauncher.proxy-passwords"

    static func password(for accountID: UUID) -> String {
        guard let data = KeychainHelper.load(
            account: accountID.uuidString,
            service: service
        ) else {
            return ""
        }
        return String(data: data, encoding: .utf8) ?? ""
    }

    @discardableResult
    static func setPassword(_ password: String, for accountID: UUID) -> Bool {
        if password.isEmpty {
            return KeychainHelper.delete(account: accountID.uuidString, service: service)
        }
        return KeychainHelper.save(
            Data(password.utf8),
            account: accountID.uuidString,
            service: service
        )
    }

    static func clearPassword(for accountID: UUID) {
        KeychainHelper.delete(account: accountID.uuidString, service: service)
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
    /// Three-stage check: TCP reachability, exit IP, Muse reachability.
    /// `language` defaults to `.system` so existing call sites keep
    /// compiling; UI callers pass the user's selected language.
    static func testStages(
        settings: ProxySettings?,
        password: String,
        language: LanguageMode = .system
    ) async -> String {
        func t(_ key: String) -> String { L10n.text(key, language: language) }
        var lines: [String] = []
        if let settings {
            let tcp = await tcpReachable(host: settings.host, port: settings.port)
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
            if settings.scheme == .socks5 {
                lines += await socksHandshakeDiagnostic(
                    settings: settings, password: password
                )
            }
        } else {
            lines.append(t("proxy_stage_direct"))
        }
        let ipResult = await test(settings: settings, password: password)
        if ipResult.succeeded, let ip = ipResult.exitIP {
            lines.append(String(
                format: t("proxy_stage_exit_ip"),
                ip, "\(ipResult.milliseconds ?? 0)"
            ))
            let museOK = await httpsReachable(settings: settings, password: password, url: "https://muse.ai/")
            lines.append(t(museOK ? "proxy_stage_muse_ok" : "proxy_stage_muse_failed"))
        } else {
            lines.append(String(format: t("proxy_stage_exit_ip_failed"), ipResult.message))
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
        return lines.joined(separator: "\n")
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
// Main-thread only by construction: run() is @MainActor and
// the continuation body executes synchronously there;
// navigation/evaluateJavaScript callbacks and the timeout
// all arrive on the main queue.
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
        return await probe.run(settings: settings, password: password)
    }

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
                self?.finish(ProxyTester.Result(
                    succeeded: false, exitIP: nil,
                    milliseconds: nil, message: "timeout-15s"
                ))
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
        let nsError = error as NSError
        finish(ProxyTester.Result(
            succeeded: false, exitIP: nil, milliseconds: nil,
            message: "\(nsError.domain)/\(nsError.code)"
        ))
    }
}
