import CryptoKit
import Foundation
import Network
import WebKit

/// TCP parameters that never consult the system proxy settings:
/// every direct connection this file makes (reachability check,
/// handshake probe, forwarder's upstream SOCKS leg) must reach the
/// proxy endpoint itself, not be re-proxied by a Wi-Fi proxy.
func noProxyTCPParameters() -> NWParameters {
    let tcp = NWProtocolTCP.Options()
    // Handshake packets are tiny; Nagle + delayed ACK can add
    // 40-200ms per SOCKS round trip under load.
    tcp.noDelay = true
    // Long-lived tunnels (streaming replies) sit idle between
    // chunks; keepalive probes surface a silently dead upstream
    // path in ~50s instead of hanging to the 600s idle timer.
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
            // Do not hand the remote SOCKS5 endpoint to the system
            // stack: it sends the target hostname in clear text in
            // the SOCKS CONNECT, which some paths drop (greeting
            // and auth succeed, CONNECT times out). Route through
            // a loopback HTTP CONNECT forwarder instead: it
            // resolves the target locally and speaks SOCKS5 to the
            // remote with an IP-literal CONNECT, so no hostname
            // crosses the wire in clear text. The forwarder holds
            // the account credential for the remote leg. The
            // loopback hop carries no credential: the system does
            // not pre-send applyCredential for a loopback proxy and
            // instead prompts the user for a password (seen on
            // device), so the listener is loopback-only instead.
            // Returning nil on forwarder failure keeps callers
            // fail-closed.
            // SOCKS5 username/password fields are one length byte
            // each; an over-long credential can never authenticate.
            // A password with an empty username is likewise
            // unusable. Fail closed instead of starting a
            // forwarder that can only fail every tunnel.
            guard username.utf8.count <= 255, password.utf8.count <= 255,
                  !(username.isEmpty && !password.isEmpty) else {
                return nil
            }
            guard let localPort = LocalSocksForwarder.localPort(
                settings: self, password: password
            ) else {
                return nil
            }
            configuration = ProxyConfiguration(
                httpCONNECTProxy: .hostPort(
                    host: NWEndpoint.Host("127.0.0.1"), port: localPort
                ),
                tlsOptions: nil
            )
            configuration.allowFailover = false
            return configuration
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
        // Recent forwarder failures, deliberately not cleared
        // before the test: page-load failures from before the
        // test are the point, and this test's own WebView probe
        // may add lines too, hence "recent", newest last.
        lines.append(t("proxy_recent_failures"))
        let failures = LocalSocksForwarder.recentFailures()
        if failures.isEmpty {
            lines.append(t("proxy_no_recent_failures"))
        } else {
            lines += failures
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

// MARK: - Local SOCKS5 forwarder
//
// Loopback HTTP CONNECT proxy that forwards through a remote
// SOCKS5 server using IP-literal CONNECT requests. Exists because
// the system SOCKS5 stack sends the target hostname in clear text
// and some network paths drop exactly that packet (greeting and
// auth pass, CONNECT times out), while IP-literal CONNECT to the
// same server succeeds. Target names are resolved on-device
// (DoH first, system resolver second); only if both fail does the
// forwarder fall back to a domain CONNECT.

/// One forwarder per proxy configuration (cached by fingerprint).
/// All mutable state is touched only on `queue`, except `readyPort`
/// which is guarded by `portLock` because `makeConfiguration`
/// reads it from arbitrary threads.
private final class LocalSocksForwarder: @unchecked Sendable {
    private static let cacheLock = NSLock()
    private static var cache: [String: LocalSocksForwarder] = [:]

    /// Ring of the last 20 tunnel failures across all
    /// forwarders, "host:port stage reason" per line, shown by
    /// the proxy test so a screenshot carries the page-load
    /// failure that prompted it. Static + lock-guarded because
    /// clients record from their own queues and the tester
    /// reads from an arbitrary thread.
    private static let failureLogLock = NSLock()
    private static var failureLog: [String] = []

    static func recordFailure(_ line: String) {
        let clean = String(
            line.replacingOccurrences(of: "\n", with: " ").prefix(200)
        )
        failureLogLock.lock()
        defer { failureLogLock.unlock() }
        failureLog.append(clean)
        if failureLog.count > 20 {
            failureLog.removeFirst(failureLog.count - 20)
        }
    }

    static func recentFailures() -> [String] {
        failureLogLock.lock()
        defer { failureLogLock.unlock() }
        return failureLog
    }

    /// Returns the loopback port for this configuration,
    /// starting (or reusing) its forwarder. The
    /// whole check-cache / start / store sequence runs under
    /// `cacheLock`, so concurrent callers cannot start duplicate
    /// listeners or observe a half-started forwarder; the listener
    /// runs on its own queue, so waiting for it here (at most one
    /// second) cannot deadlock it. The cache key is a SHA-256 of
    /// the fingerprint material, never the password itself.
    static func localPort(
        settings: ProxySettings, password: String
    ) -> NWEndpoint.Port? {
        let material = settings.fingerprintMaterial(password: password)
        let key = SHA256.hash(data: Data(material.utf8))
            .map { String(format: "%02x", $0) }.joined()
        cacheLock.lock()
        defer { cacheLock.unlock() }
        if let existing = cache[key] {
            if let port = existing.readyPort, existing.listenerReady {
                return port
            }
            cache.removeValue(forKey: key)
            if existing.readyPort != nil {
                // Stale port with a dead listener: never hand it
                // out again, tear down and rebuild below. A nil
                // port means a same-port restart is in flight;
                // leave its live tunnels alone and let its claim
                // lose to the rebuild (or reclaim if that fails).
                existing.shutdown()
            }
        }
        let forwarder = LocalSocksForwarder(
            settings: settings, password: password, cacheKey: key
        )
        cache[key] = forwarder
        guard forwarder.start(), let port = forwarder.readyPort else {
            if cache[key] === forwarder { cache.removeValue(forKey: key) }
            return nil
        }
        // A failed stable-port attempt evicts this forwarder
        // from the cache before the dynamic fallback succeeds;
        // re-claim the slot so later callers reuse this listener.
        cache[key] = forwarder
        return port
    }

    /// Removes a forwarder whose listener died, so the next
    /// `localPort` call starts a fresh one instead of handing out
    /// a dead port forever.
    fileprivate static func evict(_ forwarder: LocalSocksForwarder) {
        cacheLock.lock()
        if cache[forwarder.cacheKey] === forwarder {
            cache.removeValue(forKey: forwarder.cacheKey)
        }
        cacheLock.unlock()
    }

    /// Claims the cache slot for a (re)started listener. Returns
    /// false when a different forwarder already owns the key, in
    /// which case the caller must tear its listener down.
    fileprivate static func claim(_ forwarder: LocalSocksForwarder) -> Bool {
        if forwarder.isShutdown { return false }
        cacheLock.lock()
        defer { cacheLock.unlock() }
        if let existing = cache[forwarder.cacheKey] {
            return existing === forwarder
        }
        cache[forwarder.cacheKey] = forwarder
        return true
    }

    let settings: ProxySettings
    let password: String
    let cacheKey: String
    private static let queueKey = DispatchSpecificKey<Bool>()
    let queue: DispatchQueue = {
        let queue = DispatchQueue(
            label: "muselauncher.local-socks-forwarder",
            qos: .userInitiated
        )
        queue.setSpecific(key: LocalSocksForwarder.queueKey, value: true)
        return queue
    }()

    private var listener: NWListener?
    /// Monotonic listener generation (guarded by `portLock`):
    /// a superseded attempt's late state handler must not clear
    /// state, evict, or restart over its successor.
    private var listenerGeneration = 0
    /// Set while a same-port restart attempt is outstanding, so a
    /// dying listener restarts at most once per death.
    private var restartAttempted = false
    /// Set when another forwarder owns the cache key: this
    /// listener must die quietly instead of restarting.
    private var superseded = false
    private var clients: [ObjectIdentifier: LocalProxyClient] = [:]
    private var dnsCache: [String: (candidates: [[UInt8]], expires: Date)] = [:]

    private let portLock = NSLock()
    private var storedPort: NWEndpoint.Port?
    private var storedListenerReady = false
    private var storedShutdown = false
    var isShutdown: Bool {
        portLock.lock()
        defer { portLock.unlock() }
        return storedShutdown
    }
    /// Listener liveness, guarded by `portLock` like `storedPort`
    /// so `localPort` can health-check from any thread.
    var listenerReady: Bool {
        portLock.lock()
        defer { portLock.unlock() }
        return storedListenerReady
    }

    /// Tears this forwarder down after a failed health check:
    /// listener cancelled, every client finished, so its sockets
    /// are released instead of leaking alongside the rebuild.
    func shutdown() {
        // Synchronous flag/port clear first: a restart handler
        // racing this shutdown must see it and refuse to claim
        // the cache slot or hand the port out again.
        portLock.lock()
        storedShutdown = true
        storedPort = nil
        storedListenerReady = false
        portLock.unlock()
        // Strong capture: the caller has already evicted this
        // forwarder from the cache, so weak capture could let it
        // dealloc before teardown ever runs.
        queue.async {
            self.superseded = true
            self.listener?.cancel()
            self.listener = nil
            let live = Array(self.clients.values)
            self.clients = [:]
            for client in live { client.abort() }
        }
    }
    private var readyPort: NWEndpoint.Port? {
        portLock.lock()
        defer { portLock.unlock() }
        return storedPort
    }

    init(settings: ProxySettings, password: String, cacheKey: String) {
        self.settings = settings
        self.password = password
        self.cacheKey = cacheKey
    }

    /// Stable loopback port derived from the proxy fingerprint
    /// hash (20000...40000): the same proxy configuration yields
    /// the same ProxyConfiguration across launches, so a
    /// persistent WKWebsiteDataStore never points at a stale
    /// per-launch port and never needs per-launch rotation.
    private var stablePort: NWEndpoint.Port? {
        let hex = Array(cacheKey.prefix(8))
        guard hex.count == 8, let value = UInt32(String(hex), radix: 16)
        else { return nil }
        return NWEndpoint.Port(rawValue: UInt16(20000 + value % 20001))
    }

    private func start() -> Bool {
        // Prefer the fingerprint-stable port; fall back to a
        // dynamic port only when it is occupied (another app or
        // a not-yet-released listener from a previous launch).
        if attemptStart(preferredPort: stablePort) { return true }
        return attemptStart(preferredPort: nil)
    }

    private func attemptStart(preferredPort: NWEndpoint.Port?) -> Bool {
        let semaphore = DispatchSemaphore(value: 0)
        guard startListener(
            preferredPort: preferredPort, semaphore: semaphore
        ) else {
            return false
        }
        _ = semaphore.wait(timeout: .now() + 1)
        if readyPort == nil {
            // Failed or timed out: tear the listener down so it
            // cannot become ready later behind our back and hold
            // a port nobody knows about.
            listener?.cancel()
            portLock.lock()
            storedPort = nil
            storedListenerReady = false
            portLock.unlock()
            listener = nil
            return false
        }
        return true
    }

    /// Creates and starts the loopback listener. With a semaphore
    /// (initial start) the caller waits for readiness; without one
    /// (same-port restart after listener death) readiness is
    /// delivered asynchronously through the state handler, because
    /// the handler runs on `queue` and blocking it would deadlock.
    private func startListener(
        preferredPort: NWEndpoint.Port?,
        semaphore: DispatchSemaphore?
    ) -> Bool {
        let tcpOptions = NWProtocolTCP.Options()
        tcpOptions.noDelay = true
        let parameters = NWParameters(tls: nil, tcp: tcpOptions)
        // Loopback only, three layers: requiredInterfaceType pins
        // the interface, acceptLocalOnly rejects non-local peers,
        // and newConnectionHandler verifies the peer address.
        // NWListener may ignore the host part of
        // requiredLocalEndpoint and bind every interface, which
        // would expose this proxy to the LAN; the loopback hop
        // has no credential, so this is the only line of defence.
        parameters.requiredInterfaceType = .loopback
        parameters.acceptLocalOnly = true
        parameters.allowLocalEndpointReuse = true
        parameters.requiredLocalEndpoint = .hostPort(
            host: NWEndpoint.Host("127.0.0.1"),
            port: preferredPort ?? .any
        )
        guard let listener = try? NWListener(using: parameters) else {
            return false
        }
        self.listener = listener
        portLock.lock()
        listenerGeneration += 1
        let generation = listenerGeneration
        portLock.unlock()
        var signalled = false
        // Weak self only: capturing the listener here would form a
        // cycle (forwarder -> listener -> handler -> listener) and
        // leak both. The port is read back through self.listener.
        listener.stateUpdateHandler = { [weak self] state in
            guard let self else { return }
            // Stale attempt (e.g. stable-port try superseded by
            // the dynamic fallback): only release its waiter,
            // never touch the successor's state.
            self.portLock.lock()
            let isCurrent = generation == self.listenerGeneration
            self.portLock.unlock()
            guard isCurrent else {
                if !signalled { signalled = true; semaphore?.signal() }
                return
            }
            switch state {
            case .ready:
                if self.isShutdown {
                    self.listener?.cancel()
                    if !signalled { signalled = true; semaphore?.signal() }
                    return
                }
                // Restart path only: during initial start the
                // caller already holds cacheLock (and this
                // forwarder already owns the slot), so claiming
                // there would deadlock against the semaphore wait.
                if semaphore == nil, !LocalSocksForwarder.claim(self) {
                    // A newer forwarder owns this configuration;
                    // die quietly without restarting.
                    self.superseded = true
                    self.listener?.cancel()
                    if !signalled { signalled = true; semaphore?.signal() }
                    return
                }
                self.restartAttempted = false
                self.portLock.lock()
                self.storedPort = self.listener?.port
                self.storedListenerReady = true
                self.portLock.unlock()
                if !signalled { signalled = true; semaphore?.signal() }
            case .failed, .cancelled:
                self.portLock.lock()
                let oldPort = self.storedPort
                self.storedPort = nil
                self.storedListenerReady = false
                self.portLock.unlock()
                // Signal before evicting: during start() the
                // caller holds cacheLock while waiting on this
                // semaphore, so evicting first would deadlock.
                if !signalled { signalled = true; semaphore?.signal() }
                // Initial start (semaphore != nil): localPort
                // owns the cache slot and holds cacheLock;
                // evicting here would block this serial queue
                // and starve the dynamic-port fallback attempt
                // queued behind it. Only the async restart path
                // evicts.
                if semaphore == nil {
                    LocalSocksForwarder.evict(self)
                }
                // Self-heal once per death: restart on the same
                // port so existing ProxyConfigurations keep
                // working. The ready handler claims the cache
                // slot only if no newer forwarder took it; if
                // the restart fails, the eviction stands and the
                // next makeConfiguration rebuilds from scratch.
                if let oldPort, !self.restartAttempted, !self.superseded,
                   !self.isShutdown {
                    self.restartAttempted = true
                    self.listener = nil
                    _ = self.startListener(
                        preferredPort: oldPort, semaphore: nil
                    )
                }
            default:
                break
            }
        }
        listener.newConnectionHandler = { [weak self] connection in
            guard let self, !self.isShutdown,
                  Self.isLoopbackPeer(connection.endpoint) else {
                connection.cancel()
                return
            }
            // Bound total tunnels: a page burst plus keep-alive
            // leftovers must not exhaust file descriptors and
            // wedge every later handshake. 256 is far above a
            // single page's parallelism; excess is refused fast
            // (WebKit retries) instead of queueing unboundedly.
            guard self.clients.count < 256 else {
                connection.cancel()
                return
            }
            let client = LocalProxyClient(forwarder: self, connection: connection)
            self.clients[ObjectIdentifier(client)] = client
            client.start()
        }
        listener.start(queue: queue)
        return true
    }

    /// Only 127.0.0.1 / ::1 peers may use the unauthenticated
    /// loopback hop.
    private static func isLoopbackPeer(_ endpoint: NWEndpoint) -> Bool {
        guard case .hostPort(let host, _) = endpoint else { return false }
        return host == NWEndpoint.Host("127.0.0.1")
            || host == NWEndpoint.Host("::1")
    }

    func remove(_ client: LocalProxyClient) {
        queue.async { [weak self] in
            self?.clients.removeValue(forKey: ObjectIdentifier(client))
        }
    }

    // MARK: DNS (called on `queue`, completion delivered on `queue`)

    /// All IPv4 candidates for a host, best first: every A record
    /// from DoH merged with every system-resolver result,
    /// de-duplicated. The client tries them in order, so one dead
    /// or poisoned address does not sink the tunnel. DoH failure
    /// still falls through to the system resolver.
    /// One shared DoH session: a homepage burst resolving dozens
    /// of hosts must not spin up dozens of URLSessions/sockets.
    private static let dohSession: URLSession = {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.timeoutIntervalForRequest = 3
        configuration.timeoutIntervalForResource = 3
        // The DoH lookup itself must go direct, never through a
        // system Wi-Fi proxy (and never through this forwarder).
        configuration.connectionProxyDictionary = [:]
        configuration.httpMaximumConnectionsPerHost = 16
        return URLSession(configuration: configuration)
    }()

    func resolveCandidates(
        host: String,
        completionQueue: DispatchQueue,
        completion: @escaping ([[UInt8]]) -> Void
    ) {
        // Entry hop: callers now run on per-client queues, but
        // dnsCache is forwarder-queue state. Reading it from a
        // client queue would race the writes below.
        if DispatchQueue.getSpecific(key: Self.queueKey) != true {
            queue.async { [weak self] in
                guard let self else {
                    completionQueue.async { completion([]) }
                    return
                }
                self.resolveCandidates(
                    host: host, completionQueue: completionQueue,
                    completion: completion
                )
            }
            return
        }
        if let cached = dnsCache[host], cached.expires > Date() {
            let candidates = cached.candidates
            completionQueue.async { completion(candidates) }
            return
        }
        // Three DoH sources in parallel: any single source can
        // be poisoned, blocked, or down on a given network, and
        // merged candidates are tried in order, so extra
        // addresses only cost retries when earlier ones fail.
        // Merge order is source order (alidns, doh.pub,
        // 1.1.1.1), independent of which answer lands first.
        // Any one source succeeding yields candidates; all
        // failing still falls through to the system resolver
        // in mergeSystemCandidates.
        // Paths differ per provider (curl-verified): AliDNS
        // JSON API is /resolve; its /dns-query expects a wire
        // format `dns` parameter and never answered JSON, so
        // DoH silently never worked before this. doh.pub and
        // 1.1.1.1 answer JSON on /dns-query.
        let dohSources = [
            (host: "dns.alidns.com", path: "/resolve"),
            (host: "doh.pub", path: "/dns-query"),
            (host: "1.1.1.1", path: "/dns-query")
        ]
        // Race the sources instead of waiting for the slowest:
        // a blackholed source (e.g. 1.1.1.1 on some networks)
        // otherwise makes every uncached host wait out the full
        // 3s request timeout even when another source already
        // answered. The first non-empty answer arms a 300ms
        // grace window to collect any other source that returns
        // in time; sources still outstanding when it expires are
        // dropped, and their late answers are discarded. If all
        // sources return first (all succeeding or all failing),
        // merge immediately without waiting out the grace.
        // Prebuild the requests so the expected return count is
        // known before any callback can race the launch loop.
        let requests: [(index: Int, request: URLRequest)] =
            dohSources.enumerated().compactMap { index, source in
                var components = URLComponents()
                components.scheme = "https"
                components.host = source.host
                components.path = source.path
                components.queryItems = [
                    URLQueryItem(name: "name", value: host),
                    URLQueryItem(name: "type", value: "A")
                ]
                guard let url = components.url else { return nil }
                var request = URLRequest(url: url)
                request.setValue(
                    "application/dns-json",
                    forHTTPHeaderField: "Accept"
                )
                request.timeoutInterval = 3
                return (index, request)
            }
        let resultsLock = NSLock()
        var results: [[[UInt8]]] = Array(
            repeating: [], count: dohSources.count
        )
        var returnedCount = 0
        var graceArmed = false
        var finished = false
        let forwarderQueue = queue
        // Merge exactly once, however the sources and the grace
        // timer raced: the first caller flips `finished` under
        // the lock and snapshots the per-source results; every
        // later caller (grace expiry after all returned, or a
        // late source) is a no-op, so completion fires once.
        // Merge on the forwarder queue: mergeSystemCandidates
        // and its dnsCache write stay on that queue.
        let finish = { [weak self] in
            resultsLock.lock()
            if finished {
                resultsLock.unlock()
                return
            }
            finished = true
            let perSource = results
            resultsLock.unlock()
            var dohCandidates: [[UInt8]] = []
            for source in perSource {
                for candidate in source
                where !dohCandidates.contains(candidate) {
                    dohCandidates.append(candidate)
                }
            }
            let owner = self
            forwarderQueue.async {
                guard let owner else {
                    completionQueue.async { completion(dohCandidates) }
                    return
                }
                owner.mergeSystemCandidates(
                    host: host, dohCandidates: dohCandidates,
                    completionQueue: completionQueue,
                    completion: completion
                )
            }
        }
        if requests.isEmpty {
            finish()
            return
        }
        for (index, request) in requests {
            let task = Self.dohSession.dataTask(with: request) {
                data, _, _ in
                var candidates: [[UInt8]] = []
                if let data,
                   let object = try? JSONSerialization.jsonObject(
                       with: data
                   ) as? [String: Any],
                   let answers = object["Answer"] as? [[String: Any]] {
                    for answer in answers {
                        if let type = answer["type"] as? Int, type == 1,
                           let value = answer["data"] as? String,
                           let parsed = LocalProxyClient.parseIPv4(value),
                           !candidates.contains(parsed) {
                            candidates.append(parsed)
                        }
                    }
                }
                resultsLock.lock()
                if finished {
                    // Late source: the merge already happened
                    // without it; discard its answer.
                    resultsLock.unlock()
                    return
                }
                results[index] = candidates
                returnedCount += 1
                let allReturned = returnedCount >= requests.count
                var armGrace = false
                if !candidates.isEmpty, !graceArmed, !allReturned {
                    graceArmed = true
                    armGrace = true
                }
                resultsLock.unlock()
                if allReturned {
                    finish()
                } else if armGrace {
                    forwarderQueue.asyncAfter(
                        deadline: .now() + 0.3
                    ) {
                        finish()
                    }
                }
            }
            task.resume()
        }
    }

    /// Merges system-resolver candidates after the DoH ones,
    /// caches the result, and delivers it on `queue`.
    private func mergeSystemCandidates(
        host: String, dohCandidates: [[UInt8]],
        completionQueue: DispatchQueue,
        completion: @escaping ([[UInt8]]) -> Void
    ) {
        DispatchQueue.global(qos: .utility).async { [weak self] in
            var merged = dohCandidates
            for candidate in LocalProxyClient.systemResolveIPv4Candidates(host)
            where !merged.contains(candidate) {
                merged.append(candidate)
            }
            // Bound the retry loop: each candidate can cost a full
            // handshake timeout in the worst case.
            let capped = Array(merged.prefix(8))
            guard let self else {
                completionQueue.async { completion(capped) }
                return
            }
            self.queue.async {
                if !capped.isEmpty {
                    if self.dnsCache.count >= 256 {
                        self.dnsCache = self.dnsCache.filter {
                            $0.value.expires > Date()
                        }
                        if self.dnsCache.count >= 256 {
                            self.dnsCache.removeAll()
                        }
                    }
                    self.dnsCache[host] = (capped, Date().addingTimeInterval(300))
                }
                completionQueue.async { completion(capped) }
            }
        }
    }
}

/// One loopback client connection: parses the HTTP proxy request,
/// opens the SOCKS5 tunnel to the target, then relays bytes.
/// Every callback runs on this client's OWN serial queue: sharing
/// the forwarder's queue meant a homepage burst of relay data
/// (64KB chunks, two queue hops each) starved new handshakes and
/// timers behind bulk copy work until tunnels reset (-1005) and
/// new CONNECTs timed out, while direct probes still succeeded.
private final class LocalProxyClient: @unchecked Sendable {
    private enum Stage: String {
        case readingRequest, resolving, socksTCP, socksGreeting, socksAuth, socksConnect, relaying, done
    }

    private weak var forwarder: LocalSocksForwarder?
    private let client: NWConnection
    private var upstream: NWConnection?
    private var stage: Stage = .readingRequest
    private var buffer: [UInt8] = []
    private var timer: DispatchWorkItem?

    private var targetHost = ""
    private var targetPort = 0
    private var isConnectMethod = true
    private var pendingClientBytes: [UInt8] = []

    /// Remaining tunnel attempts as (SOCKS address type, address
    /// bytes): resolved IPs first, domain form last.
    private var candidates: [(UInt8, [UInt8])] = []
    /// Hard cap for resolution + all tunnel attempts combined.
    private var tunnelDeadline: Date?
    private var idleTimer: DispatchWorkItem?
    private var lastIdleArm = Date.distantPast
    private var clientEOF = false
    private var upstreamEOF = false

    init(forwarder: LocalSocksForwarder, connection: NWConnection) {
        self.forwarder = forwarder
        self.client = connection
    }

    /// This client's private serial queue. State machine,
    /// handshake, relay pumps and timers all run here, so one
    /// busy tunnel can never starve another client's handshake.
    private let queue = DispatchQueue(
        label: "muselauncher.local-proxy-client", qos: .userInitiated
    )

    /// Immediate teardown from forwarder shutdown. Hops onto the
    /// client queue so it cannot race the state machine.
    func abort() {
        // Strong capture: shutdown clears the clients dictionary
        // (the client's only strong reference) before aborting.
        queue.async { self.finish() }
    }

    func start() {
        // Called from the forwarder queue; all client state lives
        // on the client queue, so hop before touching it.
        queue.async { [weak self] in self?.startOnQueue() }
    }

    private func startOnQueue() {
        armTimer(seconds: 10)
        client.stateUpdateHandler = { [weak self] state in
            guard let self else { return }
            switch state {
            case .ready:
                self.armTimer(seconds: 10)
                self.readRequest()
            case .failed(let error):
                // Pre-tunnel client loss is not a proxy failure;
                // only a relaying tunnel dying is logged. Our
                // own cancel in fail()/finish() lands here with
                // stage already .done, so it never double-logs.
                if self.stage == .relaying {
                    self.recordFailure(
                        reason: "relay-client-failed \(error)"
                    )
                }
                self.finish()
            case .cancelled:
                if self.stage == .relaying {
                    self.recordFailure(reason: "relay-client-cancelled")
                }
                self.finish()
            default:
                break
            }
        }
        client.start(queue: queue)
    }

    // MARK: Request parsing

    private func readRequest() {
        client.receive(minimumIncompleteLength: 1, maximumLength: 16384) {
            [weak self] data, _, isComplete, error in
            guard let self, self.stage == .readingRequest else { return }
            if let data, !data.isEmpty {
                self.buffer += Array(data)
                if self.buffer.count > 65536 {
                    self.fail(reason: "request-too-large")
                    return
                }
                if let headerEnd = self.headerEndIndex() {
                    let header = Array(self.buffer[..<headerEnd])
                    self.pendingClientBytes = Array(self.buffer[headerEnd...])
                    self.buffer = []
                    self.handleRequest(header: header)
                    return
                }
            }
            if error != nil || isComplete {
                self.finish()
                return
            }
            self.readRequest()
        }
    }

    private func headerEndIndex() -> Int? {
        guard buffer.count >= 4 else { return nil }
        for index in 0...(buffer.count - 4) {
            if buffer[index] == 13, buffer[index + 1] == 10,
               buffer[index + 2] == 13, buffer[index + 3] == 10 {
                return index + 4
            }
        }
        return nil
    }

    private func handleRequest(header: [UInt8]) {
        guard let text = String(bytes: header, encoding: .utf8),
              let firstLine = text.components(separatedBy: "\r\n").first else {
            fail(reason: "bad-request")
            return
        }
        let parts = firstLine.split(separator: " ", maxSplits: 2).map(String.init)
        guard parts.count >= 2 else {
            fail(reason: "bad-request")
            return
        }
        let method = parts[0].uppercased()
        let target = parts[1]
        if method == "CONNECT" {
            guard let (host, port) = Self.parseHostPort(target, defaultPort: 443) else {
                fail(reason: "bad-connect-target")
                return
            }
            isConnectMethod = true
            targetHost = host
            targetPort = port
        } else if target.hasPrefix("http://") {
            // Absolute-URI form for cleartext HTTP. Tunnel to the
            // origin and replay the request in origin form.
            let rest = String(target.dropFirst("http://".count))
            let authority = rest.split(separator: "/", maxSplits: 1).first.map(String.init) ?? rest
            guard let (host, port) = Self.parseHostPort(authority, defaultPort: 80) else {
                fail(reason: "bad-http-target")
                return
            }
            isConnectMethod = false
            targetHost = host
            targetPort = port
            let path = rest.dropFirst(authority.count)
            let originTarget = path.isEmpty ? "/" : String(path)
            var lines = text.components(separatedBy: "\r\n")
            lines[0] = "\(method) \(originTarget) HTTP/1.1"
            // Never leak proxy hop headers
            // to the origin server.
            lines = lines.filter { line in
                let name = line.split(separator: ":", maxSplits: 1)
                    .first.map(String.init) ?? ""
                let lowered = name.trimmingCharacters(in: .whitespaces)
                    .lowercased()
                return lowered != "proxy-authorization"
                    && lowered != "proxy-connection"
            }
            let rewritten = Array(lines.joined(separator: "\r\n").utf8)
            pendingClientBytes = rewritten + pendingClientBytes
        } else {
            fail(reason: "unsupported-request")
            return
        }
        resolveAndConnect()
    }

    private static func parseHostPort(_ value: String, defaultPort: Int) -> (String, Int)? {
        var host = value
        var port = defaultPort
        if value.hasPrefix("[") {
            guard let close = value.firstIndex(of: "]") else { return nil }
            host = String(value[value.index(after: value.startIndex)..<close])
            let tail = String(value[value.index(after: close)...])
            if !tail.isEmpty {
                guard tail.hasPrefix(":"), let parsed = Int(tail.dropFirst()) else {
                    return nil
                }
                port = parsed
            }
        } else if let colon = value.lastIndex(of: ":"),
                  let parsed = Int(value[value.index(after: colon)...]) {
            host = String(value[..<colon])
            port = parsed
        }
        guard !host.isEmpty, (1...65535).contains(port) else { return nil }
        return (host, port)
    }

    // MARK: Resolution + SOCKS5 tunnel

    private func resolveAndConnect() {
        tunnelDeadline = Date().addingTimeInterval(25)
        stage = .resolving
        armTimer(seconds: 8)
        if let ipv4 = Self.parseIPv4(targetHost) {
            candidates = [(1, ipv4)]
            openNextCandidate()
            return
        }
        if let ipv6 = Self.parseIPv6(targetHost) {
            candidates = [(4, ipv6)]
            openNextCandidate()
            return
        }
        guard let forwarder else {
            fail(reason: "forwarder-gone")
            return
        }
        let host = targetHost
        forwarder.resolveCandidates(
            host: host, completionQueue: queue
        ) { [weak self] resolved in
            guard let self, self.stage == .resolving else { return }
            self.candidates = resolved.map { (1, $0) }
            // Domain form last: it is the form some paths drop,
            // but it is still better than failing a name whose
            // every resolved address was unreachable.
            let domain = Array(host.utf8)
            if domain.count <= 255 {
                self.candidates.append((3, [UInt8(domain.count)] + domain))
            }
            self.openNextCandidate()
        }
    }

    /// Resolution timed out (slow DoH + system resolver): fall
    /// back to a domain-form CONNECT instead of failing outright.
    /// `openNextCandidate` moves the stage out of `.resolving`,
    /// so a resolution callback arriving late is discarded by
    /// its stage guard and cannot start a second attempt.
    private func fallbackToDomainCandidate() {
        guard stage == .resolving else { return }
        let domain = Array(targetHost.utf8)
        guard domain.count <= 255 else {
            fail(reason: "domain-too-long")
            return
        }
        candidates = [(3, [UInt8(domain.count)] + domain)]
        openNextCandidate()
    }

    private var socksConnectRequest: [UInt8] = []

    /// Starts a tunnel attempt for the next candidate, resetting
    /// per-attempt state. `pendingClientBytes` is deliberately
    /// preserved across retries: it is only flushed once a tunnel
    /// actually succeeds.
    private func openNextCandidate() {
        guard stage != .done, stage != .relaying else { return }
        if let tunnelDeadline, Date() >= tunnelDeadline {
            fail(reason: "deadline")
            return
        }
        guard !candidates.isEmpty else {
            fail(reason: "candidates-exhausted")
            return
        }
        let (addressType, address) = candidates.removeFirst()
        guard let forwarder,
              let remotePort = NWEndpoint.Port(rawValue: UInt16(forwarder.settings.port))
        else {
            fail(reason: "forwarder-gone")
            return
        }
        socksConnectRequest = [5, 1, 0, addressType] + address
            + [UInt8(targetPort >> 8), UInt8(targetPort & 0xFF)]
        buffer = []
        upstream?.cancel()
        stage = .socksTCP
        armTimer(seconds: 8)
        let connection = NWConnection(
            host: NWEndpoint.Host(forwarder.settings.host),
            port: remotePort, using: noProxyTCPParameters()
        )
        upstream = connection
        connection.stateUpdateHandler = { [weak self] state in
            guard let self else { return }
            switch state {
            case .ready:
                guard self.stage == .socksTCP, self.upstream === connection
                else { return }
                self.stage = .socksGreeting
                self.armTimer(seconds: 8)
                let hasCredential = !(self.forwarder?.settings.username.isEmpty ?? true)
                    || !(self.forwarder?.password.isEmpty ?? true)
                // Only offer username/password when configured,
                // so the server cannot downgrade to no-auth.
                let methods: [UInt8] = hasCredential ? [2] : [0]
                self.sendUpstream(
                    [5, UInt8(methods.count)] + methods, on: connection
                )
                self.readUpstreamHandshake(on: connection)
            case .failed(let error):
                guard self.upstream === connection else { return }
                if self.stage == .relaying {
                    self.recordFailure(
                        reason: "relay-upstream-failed \(error)"
                    )
                    self.finish()
                } else if self.stage != .done {
                    // TCP/greeting/auth failures indict the proxy
                    // or credentials, not the target address:
                    // retrying other IPs cannot help.
                    self.failOrRetry(
                        retryable: self.stage == .socksConnect,
                        reason: "upstream-failed \(error)"
                    )
                }
            case .cancelled:
                guard self.upstream === connection else { return }
                if self.stage == .relaying {
                    self.recordFailure(
                        reason: "relay-upstream-cancelled"
                    )
                    self.finish()
                } else if self.stage != .done {
                    self.failOrRetry(
                        retryable: self.stage == .socksConnect,
                        reason: "upstream-cancelled"
                    )
                }
            default:
                break
            }
        }
        connection.start(queue: queue)
    }

    /// A tunnel attempt failed before relaying. Only failures
    /// that indict the target address (CONNECT reply != 0 or
    /// CONNECT timeout) are retryable against the next
    /// candidate; TCP/greeting/auth failures indict the proxy
    /// or credentials and terminate immediately with 502, as
    /// does exhausting the candidates or the 25s deadline.
    private func failOrRetry(retryable: Bool, reason: String) {
        guard stage != .done, stage != .relaying else { return }
        upstream?.cancel()
        upstream = nil
        buffer = []
        let deadlineHit = tunnelDeadline.map { Date() >= $0 } ?? false
        if !retryable || candidates.isEmpty || deadlineHit {
            candidates = []
            // Only the final failure is logged (in fail), with
            // why retrying stopped appended to the last error.
            let suffix = !retryable ? ""
                : deadlineHit ? " deadline" : " candidates-exhausted"
            fail(reason: reason + suffix)
        } else {
            openNextCandidate()
        }
    }

    /// Sends on a specific attempt's connection. The completion
    /// checks identity first: after `failOrRetry` cancels this
    /// connection and starts the next candidate, a late error
    /// from the old attempt must not kill the new one.
    private func sendUpstream(_ bytes: [UInt8], on connection: NWConnection) {
        connection.send(
            content: Data(bytes),
            completion: .contentProcessed { [weak self] error in
                guard let self, self.upstream === connection else { return }
                guard let error, self.stage != .done else { return }
                if self.stage == .relaying {
                    self.recordFailure(
                        reason: "relay-send-failed \(error)"
                    )
                    self.finish()
                } else {
                    self.failOrRetry(
                        retryable: self.stage == .socksConnect,
                        reason: "send-failed \(error)"
                    )
                }
            }
        )
    }

    private func readUpstreamHandshake(on connection: NWConnection) {
        connection.receive(minimumIncompleteLength: 1, maximumLength: 512) {
            [weak self] data, _, isComplete, error in
            guard let self, self.upstream === connection else { return }
            if self.stage == .relaying || self.stage == .done { return }
            if let data, !data.isEmpty {
                self.buffer += Array(data)
                self.processHandshake(on: connection)
                // processHandshake may have failed this attempt
                // and already started the next candidate; nothing
                // below may touch that new attempt.
                guard self.upstream === connection else { return }
                if self.stage == .relaying || self.stage == .done { return }
            }
            if error != nil || isComplete {
                self.failOrRetry(
                    retryable: self.stage == .socksConnect,
                    reason: error.map { "handshake-recv-failed \($0)" }
                        ?? "handshake-closed"
                )
                return
            }
            self.readUpstreamHandshake(on: connection)
        }
    }

    private func processHandshake(on connection: NWConnection) {
        guard upstream === connection else { return }
        switch stage {
        case .socksGreeting:
            guard buffer.count >= 2 else { return }
            let version = buffer[0], method = buffer[1]
            buffer.removeFirst(2)
            guard version == 5, method != 0xFF else {
                failOrRetry(
                    retryable: false,
                    reason: "greeting-rejected v\(version) m\(method)"
                )
                return
            }
            if method == 2 {
                guard let forwarder else {
                    fail(reason: "forwarder-gone")
                    return
                }
                let username = Array(forwarder.settings.username.utf8)
                let password = Array(forwarder.password.utf8)
                guard username.count <= 255, password.count <= 255 else {
                    fail(reason: "credential-too-long")
                    return
                }
                stage = .socksAuth
                armTimer(seconds: 8)
                sendUpstream(
                    [1, UInt8(username.count)] + username
                        + [UInt8(password.count)] + password,
                    on: connection
                )
                processHandshake(on: connection)
            } else if method == 0 {
                // Credentials configured but server chose no-auth:
                // refuse the downgrade instead of tunnelling
                // unauthenticated.
                let hasCredential = !(forwarder?.settings.username.isEmpty ?? true)
                    || !(forwarder?.password.isEmpty ?? true)
                guard !hasCredential else {
                    failOrRetry(
                        retryable: false,
                        reason: "auth-downgrade-refused"
                    )
                    return
                }
                stage = .socksConnect
                armTimer(seconds: 8)
                sendUpstream(socksConnectRequest, on: connection)
                processHandshake(on: connection)
            } else {
                failOrRetry(
                    retryable: false,
                    reason: "greeting-method-\(method)"
                )
            }
        case .socksAuth:
            guard buffer.count >= 2 else { return }
            let status = buffer[1]
            buffer.removeFirst(2)
            guard status == 0 else {
                failOrRetry(
                    retryable: false, reason: "auth-rejected-\(status)"
                )
                return
            }
            stage = .socksConnect
            armTimer(seconds: 8)
            sendUpstream(socksConnectRequest, on: connection)
            processHandshake(on: connection)
        case .socksConnect:
            guard buffer.count >= 4 else { return }
            let reply = buffer[1]
            let addressType = buffer[3]
            let expected: Int
            switch addressType {
            case 1: expected = 10
            case 4: expected = 22
            case 3:
                guard buffer.count >= 5 else { return }
                expected = 7 + Int(buffer[4])
            default:
                failOrRetry(
                    retryable: true,
                    reason: "connect-bad-atyp-\(addressType)"
                )
                return
            }
            guard buffer.count >= expected else { return }
            guard reply == 0 else {
                failOrRetry(
                    retryable: true, reason: "connect-rep-\(reply)"
                )
                return
            }
            let leftover = Array(buffer[expected...])
            buffer = []
            beginRelay(upstreamLeftover: leftover)
        default:
            break
        }
    }

    // MARK: Relay

    private func beginRelay(upstreamLeftover: [UInt8]) {
        stage = .relaying
        timer?.cancel()
        armIdleTimer()
        if isConnectMethod {
            let response = Array("HTTP/1.1 200 Connection Established\r\n\r\n".utf8)
            client.send(
                content: Data(response),
                completion: .contentProcessed { [weak self] error in
                    guard let self else { return }
                    if let error {
                        if self.stage == .relaying {
                            self.recordFailure(
                                reason: "relay-200-send-failed \(error)"
                            )
                        }
                        self.finish()
                        return
                    }
                    self.flushPendingToUpstream()
                    // Start the client pump only after the 200 and
                    // any pipelined bytes are queued upstream, so
                    // relayed bytes cannot overtake them.
                    self.pump(from: self.client, to: self.upstream, isClientSource: true)
                }
            )
        } else {
            flushPendingToUpstream()
            pump(from: client, to: upstream, isClientSource: true)
        }
        if !upstreamLeftover.isEmpty {
            client.send(
                content: Data(upstreamLeftover),
                completion: .contentProcessed { [weak self] error in
                    guard let self, let error,
                          self.stage == .relaying else { return }
                    self.recordFailure(
                        reason: "relay-send-failed \(error)"
                    )
                    self.finish()
                }
            )
        }
        if let upstream {
            pump(from: upstream, to: client, isClientSource: false)
        }
    }

    private func flushPendingToUpstream() {
        guard !pendingClientBytes.isEmpty else { return }
        let bytes = pendingClientBytes
        pendingClientBytes = []
        upstream?.send(
            content: Data(bytes),
            completion: .contentProcessed { [weak self] error in
                guard let self, let error,
                      self.stage == .relaying else { return }
                self.recordFailure(
                    reason: "relay-send-failed \(error)"
                )
                self.finish()
            }
        )
    }

    /// One relay direction with half-close: EOF from the source
    /// sends FIN to the destination and stops only this
    /// direction; the tunnel finishes when both directions have
    /// EOFed, or immediately on any error. Any data resets the
    /// 600-second idle timer.
    private func pump(
        from source: NWConnection, to destination: NWConnection?,
        isClientSource: Bool
    ) {
        source.receive(minimumIncompleteLength: 1, maximumLength: 65536) {
            [weak self] data, _, isComplete, error in
            guard let self, self.stage == .relaying else { return }
            if let error {
                self.recordFailure(
                    reason: "relay-recv-failed "
                        + (isClientSource ? "client " : "upstream ")
                        + "\(error)"
                )
                self.finish()
                return
            }
            if let data, !data.isEmpty {
                self.armIdleTimer()
                guard let destination else {
                    self.recordFailure(reason: "relay-no-destination")
                    self.finish()
                    return
                }
                destination.send(
                    content: data,
                    completion: .contentProcessed { [weak self] sendError in
                        guard let self, self.stage == .relaying else { return }
                        if let sendError {
                            self.recordFailure(
                                reason: "relay-send-failed "
                                    + (isClientSource
                                        ? "client " : "upstream ")
                                    + "\(sendError)"
                            )
                            self.finish()
                            return
                        }
                        if isComplete {
                            self.handleEOF(isClientSource: isClientSource)
                        } else {
                            self.pump(
                                from: source, to: destination,
                                isClientSource: isClientSource
                            )
                        }
                    }
                )
            } else if isComplete {
                self.handleEOF(isClientSource: isClientSource)
            } else {
                self.pump(
                    from: source, to: destination,
                    isClientSource: isClientSource
                )
            }
        }
    }

    private func handleEOF(isClientSource: Bool) {
        guard stage == .relaying else { return }
        if isClientSource {
            clientEOF = true
            upstream?.send(
                content: nil, isComplete: true,
                completion: .contentProcessed { _ in }
            )
        } else {
            upstreamEOF = true
            client.send(
                content: nil, isComplete: true,
                completion: .contentProcessed { _ in }
            )
        }
        if clientEOF && upstreamEOF {
            finish()
        }
    }

    private func armIdleTimer() {
        // Called per relay chunk: re-arming a 600s timer thousands
        // of times per page load is pure churn. Once per 30s is
        // plenty to keep the idle deadline honest.
        let now = Date()
        guard now.timeIntervalSince(lastIdleArm) >= 30 else { return }
        lastIdleArm = now
        idleTimer?.cancel()
        let work = DispatchWorkItem { [weak self] in
            guard let self, self.stage == .relaying else { return }
            self.finish()
        }
        idleTimer = work
        queue.asyncAfter(deadline: .now() + 600, execute: work)
    }

    // MARK: Lifecycle

    private func armTimer(seconds: Double) {
        timer?.cancel()
        let work = DispatchWorkItem { [weak self] in
            guard let self, self.stage != .relaying, self.stage != .done else { return }
            switch self.stage {
            case .resolving:
                self.fallbackToDomainCandidate()
            case .socksConnect:
                // CONNECT timeout indicts the target address.
                self.failOrRetry(
                    retryable: true, reason: "connect-timeout"
                )
            case .socksTCP, .socksGreeting, .socksAuth:
                self.failOrRetry(
                    retryable: false,
                    reason: "\(self.stage.rawValue)-timeout"
                )
            default:
                self.fail(reason: "\(self.stage.rawValue)-timeout")
            }
        }
        timer = work
        // Never let a stage timer run past the global deadline.
        var effective = seconds
        if let tunnelDeadline {
            effective = min(effective, max(0.1, tunnelDeadline.timeIntervalSinceNow))
        }
        queue.asyncAfter(deadline: .now() + effective, execute: work)
    }

    /// One line in the forwarder's recent-failure ring:
    /// "host:port stage reason". Called on the client queue;
    /// the ring itself is lock-guarded.
    private func recordFailure(reason: String) {
        let host = targetHost.isEmpty ? "-" : targetHost
        LocalSocksForwarder.recordFailure(
            "\(host):\(targetPort) \(stage.rawValue) \(reason)"
        )
    }

    /// Pre-tunnel failure: tell the client, then close. The send
    /// completion holds self strongly so the 502 is actually
    /// flushed before the client is removed and released.
    /// Every final 502 is logged exactly once here (the stage
    /// guard), whatever path led to it.
    private func fail(reason: String) {
        guard stage != .done else { return }
        recordFailure(reason: reason)
        let wasRelaying = stage == .relaying
        stage = .done
        timer?.cancel()
        idleTimer?.cancel()
        upstream?.cancel()
        if wasRelaying {
            client.cancel()
            forwarder?.remove(self)
        } else {
            let response = Array(
                "HTTP/1.1 502 Bad Gateway\r\nContent-Length: 0\r\n\r\n".utf8
            )
            client.send(
                content: Data(response),
                completion: .contentProcessed { _ in
                    self.client.cancel()
                    self.forwarder?.remove(self)
                }
            )
        }
    }

    private func finish() {
        guard stage != .done else { return }
        stage = .done
        timer?.cancel()
        idleTimer?.cancel()
        client.cancel()
        upstream?.cancel()
        forwarder?.remove(self)
    }

    // MARK: Address parsing

    static func parseIPv4(_ value: String) -> [UInt8]? {
        let parts = value.split(separator: ".", omittingEmptySubsequences: false)
        guard parts.count == 4 else { return nil }
        var bytes: [UInt8] = []
        for part in parts {
            guard !part.isEmpty, part.count <= 3,
                  part.allSatisfy({ $0.isNumber }),
                  let number = Int(part), number <= 255 else {
                return nil
            }
            bytes.append(UInt8(number))
        }
        return bytes
    }

    static func parseIPv6(_ value: String) -> [UInt8]? {
        guard value.contains(":") else { return nil }
        var address = in6_addr()
        let status = value.withCString { inet_pton(AF_INET6, $0, &address) }
        guard status == 1 else { return nil }
        return withUnsafeBytes(of: &address) { Array($0) }
    }

    /// Every IPv4 result from the system resolver, de-duplicated
    /// in resolver order.
    static func systemResolveIPv4Candidates(_ host: String) -> [[UInt8]] {
        var hints = addrinfo()
        hints.ai_family = AF_INET
        hints.ai_socktype = SOCK_STREAM
        var result: UnsafeMutablePointer<addrinfo>?
        let status = getaddrinfo(host, nil, &hints, &result)
        guard status == 0, let first = result else { return [] }
        defer { freeaddrinfo(result) }
        var candidates: [[UInt8]] = []
        var node: UnsafeMutablePointer<addrinfo>? = first
        while let current = node {
            if let socketAddress = current.pointee.ai_addr {
                let sin = socketAddress.withMemoryRebound(
                    to: sockaddr_in.self, capacity: 1
                ) { $0.pointee }
                let raw = sin.sin_addr.s_addr
                let bytes: [UInt8] = [
                    UInt8(raw & 0xFF),
                    UInt8((raw >> 8) & 0xFF),
                    UInt8((raw >> 16) & 0xFF),
                    UInt8((raw >> 24) & 0xFF)
                ]
                if !candidates.contains(bytes) {
                    candidates.append(bytes)
                }
            }
            node = current.pointee.ai_next
        }
        return candidates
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
