import Foundation
import WebKit

/// Cookie access per account data store. `getAllCookies` includes HttpOnly
/// cookies, which is what makes credential export/import possible.
///
/// Threading: `WKWebsiteDataStore(forIdentifier:)` traps when called off
/// the main thread (WebKit main-thread assertion, seen in the v1.1.0
/// crash log on iOS 27). Every method that creates a data store or
/// touches its cookie store is therefore @MainActor; only pure value
/// helpers (domain checks, cookie classification) stay nonisolated.
enum CookieService {
    static let sessionCookieName = "hatch_sess"

    /// Persisted data-store identifier per account. Accounts
    /// with a proxy run on a rotated identifier (see
    /// WebViewStore.makeWebView): the loopback forwarder port
    /// changes every launch, and a persistent store that was
    /// already instantiated in this process (e.g. by the
    /// launch-time login-state check) keeps its old network
    /// configuration, so the page never picks up the new
    /// proxy. A virgin identifier per launch guarantees
    /// proxyConfigurations is set before first use. Every
    /// cookie reader/writer must resolve through this mapping
    /// or it would talk to the wrong store.
    private static func identifierKey(for accountID: UUID) -> String {
        "ml.dataStoreID.\(accountID.uuidString)"
    }

    static func currentIdentifier(for accountID: UUID) -> UUID {
        if let raw = UserDefaults.standard.string(
            forKey: identifierKey(for: accountID)
        ), let identifier = UUID(uuidString: raw) {
            return identifier
        }
        return accountID
    }

    static func setCurrentIdentifier(_ identifier: UUID, for accountID: UUID) {
        UserDefaults.standard.set(
            identifier.uuidString, forKey: identifierKey(for: accountID)
        )
    }

    static func clearCurrentIdentifier(for accountID: UUID) {
        UserDefaults.standard.removeObject(
            forKey: identifierKey(for: accountID)
        )
    }

    @MainActor
    static func dataStore(for accountID: UUID) -> WKWebsiteDataStore {
        WKWebsiteDataStore(forIdentifier: currentIdentifier(for: accountID))
    }

    @MainActor
    static func allCookies(inStore identifier: UUID) async -> [HTTPCookie] {
        let store = WKWebsiteDataStore(forIdentifier: identifier).httpCookieStore
        return await withCheckedContinuation { continuation in
            store.getAllCookies { cookies in
                continuation.resume(returning: cookies)
            }
        }
    }

    /// Copies every cookie from one store to another and
    /// verifies by reading the target back. True when the
    /// old store was empty or the target now holds cookies;
    /// false means the copy cannot be trusted and the old
    /// store must be kept (mapping left pointing at it, so
    /// the next launch retries instead of losing the
    /// session). Deletion is separate: callers write the
    /// persisted mapping first, then remove the old store,
    /// so a crash in between never orphans the session.
    @MainActor
    static func copyCookies(from oldID: UUID, to newID: UUID) async -> Bool {
        guard oldID != newID else { return true }
        let cookies = await allCookies(inStore: oldID)
        if cookies.isEmpty { return true }
        let store = WKWebsiteDataStore(forIdentifier: newID).httpCookieStore
        for cookie in cookies {
            await withCheckedContinuation {
                (continuation: CheckedContinuation<Void, Never>) in
                store.setCookie(cookie) { continuation.resume() }
            }
        }
        return !(await allCookies(inStore: newID)).isEmpty
    }

    @MainActor
    static func removeStore(identifier: UUID) async {
        await withCheckedContinuation {
            (continuation: CheckedContinuation<Void, Never>) in
            WKWebsiteDataStore.remove(forIdentifier: identifier) { _ in
                continuation.resume()
            }
        }
    }

    @MainActor
    static func allCookies(for accountID: UUID) async -> [HTTPCookie] {
        let store = dataStore(for: accountID).httpCookieStore
        return await withCheckedContinuation { continuation in
            store.getAllCookies { cookies in
                continuation.resume(returning: cookies)
            }
        }
    }

    @MainActor
    static func setCookie(_ cookie: HTTPCookie, for accountID: UUID) async {
        let store = dataStore(for: accountID).httpCookieStore
        await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
            store.setCookie(cookie) {
                continuation.resume()
            }
        }
    }

    /// Domain rule from the credential format spec: after removing one
    /// leading dot the domain must be exactly muse.ai or a subdomain of it.
    static func isMuseCookieDomain(_ domain: String) -> Bool {
        var host = domain.lowercased()
        if host.hasPrefix(".") {
            host.removeFirst()
        }
        guard host == "muse.ai" || host.hasSuffix(".muse.ai") else {
            return false
        }
        for label in host.split(separator: ".", omittingEmptySubsequences: false) {
            guard (1...63).contains(label.count),
                  !label.hasPrefix("-"), !label.hasSuffix("-"),
                  label.allSatisfy({ $0.isASCII && ($0.isLetter || $0.isNumber || $0 == "-") })
            else {
                return false
            }
        }
        return true
    }

    /// Login state from the session cookie: a persistent, unexpired
    /// `hatch_sess` on muse.ai means signed in; a session-only cookie is
    /// reported as unknown rather than guessing; absence means signed out.
    @MainActor
    static func loginState(for accountID: UUID) async -> LoginState {
        let cookies = await allCookies(for: accountID)
        return loginState(from: cookies)
    }

    static func loginState(from cookies: [HTTPCookie]) -> LoginState {
        let candidates = cookies.filter {
            $0.name == sessionCookieName && isMuseCookieDomain($0.domain) && $0.path == "/"
        }
        if candidates.isEmpty {
            return .loggedOut
        }
        let now = Date()
        for cookie in candidates {
            if let expires = cookie.expiresDate, expires > now {
                return .loggedIn
            }
        }
        // Only session cookies (or expired ones we cannot be sure about):
        // session cookies may still be valid in the live store.
        if candidates.contains(where: { $0.expiresDate == nil }) {
            return .unknown
        }
        return .loggedOut
    }

    static func hasUsableSessionCookie(_ cookies: [HTTPCookie]) -> Bool {
        let now = Date()
        return cookies.contains { cookie in
            guard cookie.name == sessionCookieName,
                  isMuseCookieDomain(cookie.domain) else {
                return false
            }
            guard let expires = cookie.expiresDate else { return true }
            return expires > now
        }
    }

    // MARK: - Identity from cookies (native, no page needed)

    /// First identity source tried: muse.ai cookies themselves.
    /// Session cookies are often JWTs whose payload carries the
    /// account email/phone; some sites also keep a plain identity
    /// cookie. Only the extracted identity string leaves this
    /// function — cookie values are never logged or persisted.
    @MainActor
    static func identityFromCookies(for accountID: UUID) async -> String? {
        let cookies = await allCookies(for: accountID)
        return identity(from: cookies)
    }

    static func identity(from cookies: [HTTPCookie]) -> String? {
        let museCookies = cookies.filter { isMuseCookieDomain($0.domain) }
        // Session/auth-looking cookies first, the rest after.
        let ordered = museCookies.sorted { lhs, rhs in
            cookieIdentityRank(lhs.name) < cookieIdentityRank(rhs.name)
        }
        for cookie in ordered {
            if let identity = identity(fromCookieValue: cookie.value,
                                       cookieName: cookie.name) {
                return identity
            }
        }
        return nil
    }

    private static func cookieIdentityRank(_ name: String) -> Int {
        let lower = name.lowercased()
        if lower == sessionCookieName { return 0 }
        if lower.contains("sess") || lower.contains("auth")
            || lower.contains("token") || lower.contains("login") {
            return 1
        }
        if lower.contains("user") || lower.contains("account")
            || lower.contains("profile") || lower.contains("identity") {
            return 2
        }
        return 3
    }

    private static func identity(fromCookieValue rawValue: String,
                                 cookieName: String) -> String? {
        var value = rawValue.trimmingCharacters(in: .whitespacesAndNewlines)
        if value.count >= 2, value.hasPrefix("\""), value.hasSuffix("\"") {
            value = String(value.dropFirst().dropLast())
        }
        let decoded = value.removingPercentEncoding ?? value

        // JWT: three base64url segments; identity lives in the payload.
        if let payload = jwtPayload(decoded),
           let identity = identity(inJSONObject: payload) {
            return identity
        }
        // JSON cookie (often percent-encoded).
        if decoded.hasPrefix("{") || decoded.hasPrefix("["),
           let data = decoded.data(using: .utf8),
           let object = try? JSONSerialization.jsonObject(with: data),
           let identity = identity(inJSONObject: object) {
            return identity
        }
        // Plain value: an email-shaped value is distinctive enough on
        // its own; a bare phone number is only trusted when the cookie
        // name itself hints at identity (avoids numeric IDs).
        if let email = cleanedEmail(decoded) {
            return email
        }
        let nameHintsIdentity = cookieIdentityRank(cookieName) <= 2
            || cookieName.lowercased().contains("email")
            || cookieName.lowercased().contains("phone")
            || cookieName.lowercased().contains("mobile")
        if nameHintsIdentity, let phone = cleanedPhone(decoded) {
            return phone
        }
        return nil
    }

    private static func jwtPayload(_ value: String) -> Any? {
        let segments = value.split(separator: ".", omittingEmptySubsequences: false)
        guard segments.count == 3, segments.allSatisfy({ !$0.isEmpty }) else {
            return nil
        }
        let base64url = CharacterSet(charactersIn:
            "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789-_")
        guard segments.allSatisfy({
            $0.unicodeScalars.allSatisfy { base64url.contains($0) }
        }) else {
            return nil
        }
        var payload = String(segments[1])
            .replacingOccurrences(of: "-", with: "+")
            .replacingOccurrences(of: "_", with: "/")
        while payload.count % 4 != 0 { payload += "=" }
        guard let data = Data(base64Encoded: payload),
              let object = try? JSONSerialization.jsonObject(with: data),
              object is [String: Any] else {
            return nil
        }
        return object
    }

    /// Bounded walk of a JSON value; only identity-shaped keys are
    /// read, in priority order, and values must fully match an
    /// email/phone format after cleaning.
    static func identity(inJSONObject root: Any) -> String? {
        let priorityKeys = [
            "email", "email_address", "mail", "phone", "phone_number",
            "mobile", "mobile_number", "telephone", "tel",
            "preferred_username", "username", "user_name", "login",
            "account", "identifier", "sub",
        ]
        var budget = 20000
        var stack: [(value: Any, depth: Int)] = [(root, 0)]
        // Collect candidate dictionaries first so key priority applies
        // across nesting levels instead of pure DFS order.
        var dictionaries: [[String: Any]] = []
        while let item = stack.popLast(), budget > 0 {
            budget -= 1
            guard item.depth <= 12 else { continue }
            if let dict = item.value as? [String: Any] {
                dictionaries.append(dict)
                for child in dict.values where child is [String: Any] || child is [Any] {
                    stack.append((child, item.depth + 1))
                }
            } else if let array = item.value as? [Any] {
                for child in array where child is [String: Any] || child is [Any] {
                    stack.append((child, item.depth + 1))
                }
            }
        }
        for key in priorityKeys {
            for dict in dictionaries {
                for (dictKey, child) in dict where dictKey.lowercased() == key {
                    if let text = child as? String,
                       let identity = cleanedIdentity(text) {
                        return identity
                    }
                }
            }
        }
        return nil
    }

    /// Full-format validation shared by every identity source.
    /// Returns the normalized identity or nil.
    static func cleanedIdentity(_ raw: String) -> String? {
        cleanedEmail(raw) ?? cleanedPhone(raw)
    }

    static func cleanedEmail(_ raw: String) -> String? {
        let text = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard text.count >= 5, text.count <= 128,
              text.rangeOfCharacter(from: .whitespacesAndNewlines) == nil,
              text.rangeOfCharacter(from: .controlCharacters) == nil else {
            return nil
        }
        let parts = text.split(separator: "@", omittingEmptySubsequences: false)
        guard parts.count == 2 else { return nil }
        let local = String(parts[0])
        let domain = String(parts[1]).lowercased()
        let localAllowed = CharacterSet(charactersIn:
            "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789._%+-")
        guard !local.isEmpty,
              local.unicodeScalars.allSatisfy({ localAllowed.contains($0) }),
              domain.contains("."),
              !domain.hasPrefix("."), !domain.hasSuffix("."),
              !domain.contains("..") else {
            return nil
        }
        let labels = domain.split(separator: ".", omittingEmptySubsequences: false)
        guard labels.allSatisfy({ label in
            !label.isEmpty && !label.hasPrefix("-") && !label.hasSuffix("-")
                && label.allSatisfy { $0.isASCII && ($0.isLetter || $0.isNumber || $0 == "-") }
        }), let tld = labels.last, tld.count >= 2,
              tld.allSatisfy({ $0.isLetter }) else {
            return nil
        }
        // Role addresses only. "email" is deliberately absent: it
        // is a legitimate account local part (email@domain).
        let badLocals: Set<String> = [
            "noreply", "no-reply", "donotreply", "do-not-reply", "support",
            "help", "info", "contact", "hello", "admin", "postmaster",
            "abuse", "privacy", "legal", "security", "notifications",
            "notification", "mailer-daemon",
        ]
        guard !badLocals.contains(local.lowercased()) else { return nil }
        let badDomains = [
            "anthropic.com", "meta.com", "facebook.com", "instagram.com",
            "muse.ai", "example.com", "example.org", "example.net",
        ]
        guard !badDomains.contains(where: {
            domain == $0 || domain.hasSuffix("." + $0)
        }), !domain.contains("example") else {
            return nil
        }
        return local + "@" + domain
    }

    static func cleanedPhone(_ raw: String) -> String? {
        var text = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        text = text.filter { !$0.isWhitespace && !"().-".contains($0) }
        guard !text.isEmpty, text.count <= 16 else { return nil }
        // Mainland China mobile, with or without country code.
        let chinaPattern = #"^(\+86|86)?1[3-9]\d{9}$"#
        if text.range(of: chinaPattern, options: .regularExpression) != nil {
            if text.hasPrefix("+") { return text }
            if text.hasPrefix("86") { return "+" + text }
            return text
        }
        // Other international numbers must carry the + prefix so bare
        // numeric IDs/timestamps are never mistaken for a phone.
        if text.range(of: #"^\+\d{8,15}$"#, options: .regularExpression) != nil {
            return text
        }
        return nil
    }
}
