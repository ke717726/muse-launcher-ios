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

    // MARK: - Persistent website-data deletion queue
    //
    // Deleting an account must eventually remove its
    // WKWebsiteDataStore, but removal can fail while WebKit
    // still holds the store, and the app can be killed
    // mid-retry. IDs are persisted (UserDefaults) before the
    // first attempt and removed only after removal succeeds
    // (or the account provably exists again, e.g. restored
    // from a backup, in which case its data is live again).
    // Processing retries at every launch and on enqueue.
    private static let deletionQueueKey =
        "pendingWebsiteDataDeletions.v1"
    /// Set by AccountStore; true means the ID is a live (or
    /// rollback-able) account whose data must not be deleted.
    @MainActor static var websiteDataLiveCheck: ((UUID) -> Bool)?
    @MainActor private static var deletionProcessing = false
    @MainActor private static var deletionAttempted: Set<UUID> = []
    @MainActor private static var deletionFailureHandlers:
        [UUID: () -> Void] = [:]

    @MainActor
    static func enqueueWebsiteDataDeletion(
        _ accountID: UUID, onFailure: (() -> Void)? = nil
    ) {
        var queue = pendingWebsiteDataDeletions()
        if !queue.contains(accountID) {
            queue.append(accountID)
            UserDefaults.standard.set(
                queue.map(\.uuidString), forKey: deletionQueueKey
            )
        }
        if let onFailure {
            deletionFailureHandlers[accountID] = onFailure
        }
        // A re-enqueue after a failed pass (e.g. a restore
        // re-injected cookies after removal succeeded) must
        // be attempted again in this launch too.
        deletionAttempted.remove(accountID)
        processPendingWebsiteDataDeletions()
    }

    @MainActor
    private static func pendingWebsiteDataDeletions() -> [UUID] {
        let raw = UserDefaults.standard.stringArray(
            forKey: deletionQueueKey
        ) ?? []
        // Bounded, deduplicated: a damaged defaults value
        // must not turn launch into an unbounded loop.
        var seen: Set<UUID> = []
        return raw.prefix(1_000).compactMap { value in
            guard let id = UUID(uuidString: value),
                  seen.insert(id).inserted else { return nil }
            return id
        }
    }

    @MainActor
    private static func dequeueWebsiteDataDeletion(_ id: UUID) {
        let queue = pendingWebsiteDataDeletions().filter { $0 != id }
        if queue.isEmpty {
            UserDefaults.standard.removeObject(
                forKey: deletionQueueKey
            )
        } else {
            UserDefaults.standard.set(
                queue.map(\.uuidString), forKey: deletionQueueKey
            )
        }
        deletionFailureHandlers.removeValue(forKey: id)
    }

    @MainActor
    static func processPendingWebsiteDataDeletions() {
        guard !deletionProcessing else { return }
        deletionProcessing = true
        Task { @MainActor in
            defer {
                deletionProcessing = false
                deletionAttempted = []
            }
            while let id = pendingWebsiteDataDeletions().first(
                where: { !deletionAttempted.contains($0) }
            ) {
                deletionAttempted.insert(id)
                if websiteDataLiveCheck?(id) == true {
                    dequeueWebsiteDataDeletion(id)
                    continue
                }
                var removed = false
                for attempt in 0..<8 {
                    // The account may have been restored while
                    // retrying; never delete live data.
                    if websiteDataLiveCheck?(id) == true {
                        removed = true
                        break
                    }
                    do {
                        try await WKWebsiteDataStore.remove(
                            forIdentifier: id
                        )
                        removed = true
                        break
                    } catch {
                        if attempt < 7 {
                            try? await Task.sleep(
                                nanoseconds: 250_000_000
                            )
                        }
                    }
                }
                if removed {
                    dequeueWebsiteDataDeletion(id)
                } else {
                    // Stay queued for the next launch/enqueue;
                    // surface once to whoever enqueued it.
                    deletionFailureHandlers.removeValue(
                        forKey: id
                    )?()
                }
            }
        }
    }

    @MainActor
    static func dataStore(for accountID: UUID) -> WKWebsiteDataStore {
        WKWebsiteDataStore(forIdentifier: accountID)
    }

    @MainActor
    static func allCookies(for accountID: UUID) async -> [HTTPCookie] {
        let store = dataStore(for: accountID).httpCookieStore
        // Bounded wait: a wedged WebKit cookie store must not
        // hang credential export/login checks forever. The
        // timeout is generous; on expiry the caller sees an
        // empty store (and export verification fails closed).
        let once = CookieContinuation<[HTTPCookie]>()
        return await withTaskCancellationHandler {
            await withCheckedContinuation { continuation in
                once.setContinuation(continuation)
                store.getAllCookies { cookies in
                    once.resume(cookies)
                }
                once.startTimeout(after: 15_000_000_000, value: [])
            }
        } onCancel: {
            // Caller gave up: do not hold it for the full
            // timeout, and do not leave the timer running.
            once.resume([])
        }
    }

    @MainActor
    static func setCookie(_ cookie: HTTPCookie, for accountID: UUID) async {
        let store = dataStore(for: accountID).httpCookieStore
        let once = CookieContinuation<Void>()
        await withTaskCancellationHandler {
            await withCheckedContinuation {
                (continuation: CheckedContinuation<Void, Never>) in
                once.setContinuation(continuation)
                store.setCookie(cookie) {
                    once.resume(())
                }
                once.startTimeout(after: 15_000_000_000, value: ())
            }
        } onCancel: {
            once.resume(())
        }
    }

    /// Resume-once box for the cookie-store timeout/cancel
    /// races. Cancellation can fire before the continuation
    /// exists (already-cancelled task), so a result that
    /// arrives first is stored and delivered when the
    /// continuation registers -- the old shape could lose the
    /// resume entirely and hang the caller past the timeout.
    /// The timeout task is cancelled on any resume instead of
    /// lingering for the full 15s per call.
    private final class CookieContinuation<Value>: @unchecked Sendable {
        private let lock = NSLock()
        private var continuation: CheckedContinuation<Value, Never>?
        private var earlyResult: Value?
        private var finished = false
        private var timeoutTask: Task<Void, Never>?

        func setContinuation(
            _ continuation: CheckedContinuation<Value, Never>
        ) {
            lock.lock()
            if finished, let earlyResult {
                self.earlyResult = nil
                lock.unlock()
                continuation.resume(returning: earlyResult)
                return
            }
            self.continuation = continuation
            lock.unlock()
        }

        func startTimeout(after nanoseconds: UInt64, value: Value) {
            let task = Task { [weak self] in
                try? await Task.sleep(nanoseconds: nanoseconds)
                guard !Task.isCancelled else { return }
                self?.resume(value)
            }
            lock.lock()
            if finished {
                lock.unlock()
                task.cancel()
            } else {
                timeoutTask = task
                lock.unlock()
            }
        }

        func resume(_ value: Value) {
            lock.lock()
            guard !finished else {
                lock.unlock()
                return
            }
            finished = true
            let pending = continuation
            continuation = nil
            if pending == nil {
                earlyResult = value
            }
            let timeout = timeoutTask
            timeoutTask = nil
            lock.unlock()
            timeout?.cancel()
            pending?.resume(returning: value)
        }
    }

    /// Canonical cookie identity for dedupe/verification,
    /// shared by export, import validation and pending
    /// replay so they can never disagree: ".muse.ai",
    /// "muse.ai", "MUSE.AI." are one domain to the browser.
    /// Export previously folded only case, so a store holding
    /// both spellings exported duplicates the importer then
    /// rejected -- failing the whole archive.
    static func cookieIdentity(
        domain: String, path: String, name: String
    ) -> String {
        var folded = domain.lowercased()
        while folded.hasPrefix(".") { folded.removeFirst() }
        while folded.hasSuffix(".") { folded.removeLast() }
        return folded + "\u{1}" + path + "\u{1}" + name
    }

    /// Domain rule from the credential format spec: after removing one
    /// leading dot the domain must be exactly muse.ai or a subdomain of it.
    static func isMuseCookieDomain(_ domain: String) -> Bool {
        var host = domain.lowercased()
        if host.hasPrefix(".") {
            host.removeFirst()
        }
        if host.hasSuffix(".") {
            host.removeLast()
        }
        guard host.count <= 253 else { return false }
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
            // Same rule as loginState: the session cookie
            // counts only at path "/". A same-named cookie
            // scoped to a subpath is not proof of sign-in and
            // must not make export/restore claim success.
            guard cookie.name == sessionCookieName,
                  cookie.path == "/",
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
    static func identity(from cookies: [HTTPCookie]) -> String? {
        // Single pass into rank buckets (session/auth first),
        // capped per bucket and by total value bytes scanned:
        // the old filter+prefix+sort lowercased names
        // O(n log n) times on the caller's (main) thread and
        // could miss the session cookie entirely when it sat
        // past the first 2000 cookies. Bucketing sees every
        // cookie's name/domain once and parses at most a
        // bounded candidate set.
        var buckets: [[HTTPCookie]] = [[], [], [], []]
        for cookie in cookies
        where isMuseCookieDomain(cookie.domain) {
            let rank = cookieIdentityRank(cookie.name)
            if buckets[rank].count < 64 {
                buckets[rank].append(cookie)
            }
        }
        var scannedValueBytes = 0
        for bucket in buckets {
            for cookie in bucket {
                scannedValueBytes += (cookie.value as NSString).length
                guard scannedValueBytes <= 1024 * 1024 else {
                    return nil
                }
                if let identity = identity(
                    fromCookieValue: cookie.value,
                    cookieName: cookie.name
                ) {
                    return identity
                }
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
        // Identity cookies/JWTs are small; never percent-decode
        // and JSON-parse an unbounded cookie value on this path.
        guard rawValue.count <= 64 * 1024 else { return nil }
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
        guard segments.count == 3,
              segments.allSatisfy({ !$0.isEmpty && $0.count <= 32768 }) else {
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
        guard !local.isEmpty, local.count <= 64,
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
