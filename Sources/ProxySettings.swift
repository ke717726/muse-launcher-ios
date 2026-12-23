import Foundation
import Network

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
        if !username.isEmpty {
            configuration.applyCredential(username: username, password: password)
        }
        return configuration
    }

    /// Stable fingerprint for detecting proxy changes (including password
    /// changes) without keeping the password around. Callers hash this.
    func fingerprintMaterial(password: String) -> String {
        "\(scheme.rawValue)|\(host.lowercased())|\(port)|\(username)|\(password)"
    }

    // MARK: - Parsing (legacy accounts.json values and .musecred import)

    struct Parsed {
        var settings: ProxySettings?
        var password: String
    }

    /// Parses `[scheme://][user[:password]@]host[:port]` following the
    /// reference rules: scheme in http/https/socks5, default ports
    /// 80/443/1080, credentials percent-decoded exactly once, and any
    /// path/query/fragment/whitespace/control character rejects the value.
    /// Returns nil settings for an empty string; returns nil overall for
    /// an invalid non-empty value.
    static func parse(_ raw: String) -> Parsed? {
        let value = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        if value.isEmpty {
            return Parsed(settings: nil, password: "")
        }
        guard value.count <= 8192,
              !value.unicodeScalars.contains(where: {
                  CharacterSet.whitespacesAndNewlines.contains($0)
                      || CharacterSet.controlCharacters.contains($0)
              }) else {
            return nil
        }

        var rest = value
        var scheme: Scheme = .http
        if let range = rest.range(of: "://") {
            let schemeText = String(rest[..<range.lowerBound]).lowercased()
            guard let parsedScheme = Scheme(rawValue: schemeText) else { return nil }
            scheme = parsedScheme
            rest = String(rest[range.upperBound...])
        }
        guard !rest.isEmpty,
              !rest.contains("/"), !rest.contains("?"), !rest.contains("#") else {
            return nil
        }

        var username = ""
        var password = ""
        var hostPort = rest
        if let atIndex = rest.lastIndex(of: "@") {
            let userInfo = String(rest[..<atIndex])
            hostPort = String(rest[rest.index(after: atIndex)...])
            if let colon = userInfo.firstIndex(of: ":") {
                guard let decodedUser = percentDecodeOnce(String(userInfo[..<colon])),
                      let decodedPassword = percentDecodeOnce(
                          String(userInfo[userInfo.index(after: colon)...])
                      ) else {
                    return nil
                }
                username = decodedUser
                password = decodedPassword
            } else {
                guard let decodedUser = percentDecodeOnce(userInfo) else { return nil }
                username = decodedUser
            }
        }

        let host: String
        var port = scheme.defaultPort
        if hostPort.hasPrefix("[") {
            guard let close = hostPort.firstIndex(of: "]") else { return nil }
            host = String(hostPort[hostPort.index(after: hostPort.startIndex)..<close])
            let tail = String(hostPort[hostPort.index(after: close)...])
            if !tail.isEmpty {
                guard tail.hasPrefix(":"), let parsedPort = Int(tail.dropFirst()) else {
                    return nil
                }
                port = parsedPort
            }
        } else if let colon = hostPort.lastIndex(of: ":") {
            host = String(hostPort[..<colon])
            guard let parsedPort = Int(hostPort[hostPort.index(after: colon)...]) else {
                return nil
            }
            port = parsedPort
        } else {
            host = hostPort
        }

        let settings = ProxySettings(
            scheme: scheme,
            host: host,
            port: port,
            username: username
        )
        guard settings.isValid else { return nil }
        return Parsed(settings: settings, password: password)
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
            return value.allSatisfy { $0.isHexDigit || $0 == ":" || $0 == "." }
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
        configuration.timeoutIntervalForRequest = 10
        configuration.timeoutIntervalForResource = 12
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
        let started = Date()
        do {
            let (data, response) = try await URLSession(configuration: configuration)
                .data(for: request)
            let elapsed = Int(Date().timeIntervalSince(started) * 1000)
            guard let http = response as? HTTPURLResponse,
                  (200...299).contains(http.statusCode) else {
                return Result(succeeded: false, exitIP: nil, milliseconds: elapsed,
                              message: "http")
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
            return Result(succeeded: false, exitIP: nil, milliseconds: elapsed,
                          message: "network")
        }
    }
}


extension ProxyTester {
    /// Three-stage check: TCP reachability, exit IP, Muse reachability.
    static func testStages(settings: ProxySettings?, password: String) async -> String {
        var lines: [String] = []
        if let settings {
            let tcpOK = await tcpReachable(host: settings.host, port: settings.port)
            lines.append(tcpOK ? "① 代理端口连通 ✓" : "① 代理端口不通 ✗")
            if !tcpOK { return lines.joined(separator: "\n") }
        } else {
            lines.append("① 直连（无代理）")
        }
        let ipResult = await test(settings: settings, password: password)
        if ipResult.succeeded, let ip = ipResult.exitIP {
            lines.append("② 出口 IP \(ip) · \(ipResult.milliseconds ?? 0) ms ✓")
        } else {
            lines.append("② 出口 IP 失败（\(ipResult.message)）✗")
            return lines.joined(separator: "\n")
        }
        let museOK = await httpsReachable(settings: settings, password: password, url: "https://muse.ai/")
        lines.append(museOK ? "③ muse.ai 可达 ✓" : "③ muse.ai 不可达 ✗")
        return lines.joined(separator: "\n")
    }

    private static func tcpReachable(host: String, port: Int) async -> Bool {
        await withCheckedContinuation { continuation in
            guard let nwPort = NWEndpoint.Port(rawValue: UInt16(port)) else {
                continuation.resume(returning: false); return
            }
            let connection = NWConnection(host: NWEndpoint.Host(host), port: nwPort, using: .tcp)
            let lock = NSLock(); var done = false
            func finish(_ ok: Bool) {
                lock.lock(); defer { lock.unlock() }
                guard !done else { return }; done = true
                connection.cancel(); continuation.resume(returning: ok)
            }
            connection.stateUpdateHandler = { state in
                switch state {
                case .ready: finish(true)
                case .failed, .cancelled: finish(false)
                default: break
                }
            }
            connection.start(queue: .global(qos: .utility))
            DispatchQueue.global().asyncAfter(deadline: .now() + 5) { finish(false) }
        }
    }

    private static func httpsReachable(settings: ProxySettings?, password: String, url: String) async -> Bool {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.timeoutIntervalForRequest = 10
        if let settings {
            guard let proxy = settings.makeConfiguration(password: password) else { return false }
            configuration.proxyConfigurations = [proxy]
        }
        guard let url = URL(string: url) else { return false }
        var request = URLRequest(url: url); request.httpMethod = "HEAD"
        do {
            let (_, response) = try await URLSession(configuration: configuration).data(for: request)
            return (response as? HTTPURLResponse) != nil
        } catch { return false }
    }
}
