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
        // GCD recursion, no Swift Task: this runs on the
        // cold-launch chain (build 22 crash class).
        DispatchQueue.main.async {
            MainActor.assumeIsolated {
                processNextWebsiteDataDeletion()
            }
        }
    }

    @MainActor
    private static func processNextWebsiteDataDeletion() {
        guard let id = pendingWebsiteDataDeletions().first(
            where: { !deletionAttempted.contains($0) }
        ) else {
            deletionProcessing = false
            deletionAttempted = []
            return
        }
        deletionAttempted.insert(id)
        if websiteDataLiveCheck?(id) == true {
            dequeueWebsiteDataDeletion(id)
            processNextWebsiteDataDeletion()
            return
        }
        attemptWebsiteDataDeletion(id: id, attempt: 0)
    }

    @MainActor
    private static func attemptWebsiteDataDeletion(
        id: UUID, attempt: Int
    ) {
        // The account may have been restored while retrying;
        // never delete live data.
        if websiteDataLiveCheck?(id) == true {
            finishWebsiteDataDeletion(id: id, removed: true)
            return
        }
        WKWebsiteDataStore.remove(
            forIdentifier: id
        ) { error in
            DispatchQueue.main.async {
                MainActor.assumeIsolated {
                    if error == nil {
                        finishWebsiteDataDeletion(
                            id: id, removed: true
                        )
                    } else if attempt < 7 {
                        DispatchQueue.main.asyncAfter(
                            deadline: .now() + 0.25
                        ) {
                            MainActor.assumeIsolated {
                                attemptWebsiteDataDeletion(
                                    id: id, attempt: attempt + 1
                                )
                            }
                        }
                    } else {
                        finishWebsiteDataDeletion(
                            id: id, removed: false
                        )
                    }
                }
            }
        }
    }

    @MainActor
    private static func finishWebsiteDataDeletion(
        id: UUID, removed: Bool
    ) {
        if removed {
            dequeueWebsiteDataDeletion(id)
        } else {
            // Stay queued for the next launch/enqueue;
            // surface once to whoever enqueued it.
            deletionFailureHandlers.removeValue(forKey: id)?()
        }
        processNextWebsiteDataDeletion()
    }

    @MainActor
    static func dataStore(for accountID: UUID) -> WKWebsiteDataStore {
        WKWebsiteDataStore(forIdentifier: accountID)
    }

    @MainActor
    static func allCookies(
        for accountID: UUID, timeout: TimeInterval = 15
    ) async -> [HTTPCookie] {
        let store = dataStore(for: accountID).httpCookieStore
        // Bounded wait: a wedged WebKit cookie store must not
        // hang credential export/login checks forever. The
        // timeout is generous; on expiry the caller sees an
        // empty store (and export verification fails closed).
        // Concrete resume-once box + GCD timeout, no
        // withTaskCancellationHandler nesting and no generic
        // continuation box (build 22 crash class on
        // iOS 17.1.2): cancellation no longer resumes early,
        // the timeout cap is the bound and callers discard
        // cancelled results anyway. The cap is 15s by
        // default (export/restore verification); the
        // login-state sweep passes 5s so one wedged store
        // cannot stall every account's dot behind it.
        let once = CookieListOnce()
        store.getAllCookies { cookies in
            once.resume(cookies)
        }
        once.startTimeout(seconds: timeout, value: [])
        while true {
            if let value = once.finishedValue() { return value }
            try? await Task.sleep(nanoseconds: 200_000_000)
        }
    }

    @MainActor
    @discardableResult
    static func setCookie(
        _ cookie: HTTPCookie, for accountID: UUID,
        timeout: TimeInterval = 15
    ) async -> Bool {
        guard timeout > 0 else { return false }
        let store = dataStore(for: accountID).httpCookieStore
        let once = CookieVoidOnce()
        store.setCookie(cookie) {
            once.resume(true)
        }
        once.startTimeout(seconds: timeout)
        while true {
            if let value = once.finishedValue() { return value }
            try? await Task.sleep(nanoseconds: 200_000_000)
        }
    }

    /// Completion core for the cold-launch chain: no Swift
    /// Task/continuation, GCD timeout, completion exactly
    /// once on the main actor.
    @MainActor
    static func allCookies(
        for accountID: UUID, timeout: TimeInterval = 15,
        completion: @escaping @MainActor ([HTTPCookie]) -> Void
    ) {
        guard timeout > 0 else {
            completion([])
            return
        }
        let store = dataStore(for: accountID).httpCookieStore
        let once = CookieListOnce()
        once.onFinish = { cookies in
            DispatchQueue.main.async {
                MainActor.assumeIsolated { completion(cookies) }
            }
        }
        store.getAllCookies { cookies in
            once.resume(cookies)
        }
        once.startTimeout(seconds: timeout, value: [])
    }

    @MainActor
    static func setCookie(
        _ cookie: HTTPCookie, for accountID: UUID,
        timeout: TimeInterval = 15,
        completion: @escaping @MainActor (Bool) -> Void
    ) {
        guard timeout > 0 else {
            completion(false)
            return
        }
        let store = dataStore(for: accountID).httpCookieStore
        let once = CookieVoidOnce()
        once.onFinish = { ok in
            DispatchQueue.main.async {
                MainActor.assumeIsolated { completion(ok) }
            }
        }
        store.setCookie(cookie) {
            once.resume(true)
        }
        once.startTimeout(seconds: timeout)
    }

    /// Sequential batch write under ONE total deadline
    /// (P1-2): per-cookie 15s caps alone let a wedged store
    /// stall restore/replay for cookies x 15s (up to 1000).
    /// Each write gets only the time left; expiry or a
    /// shouldContinue veto fails the batch (callers keep
    /// the pending copy / report restore failure).
    @MainActor
    static func setCookies(
        _ cookies: [HTTPCookie], for accountID: UUID,
        totalTimeout: TimeInterval,
        shouldContinue: @escaping @MainActor () -> Bool = { true },
        completion: @escaping @MainActor (Bool) -> Void
    ) {
        let deadline = Date().addingTimeInterval(totalTimeout)
        func step(_ index: Int) {
            if index >= cookies.count {
                completion(true)
                return
            }
            guard shouldContinue() else {
                completion(false)
                return
            }
            let remaining = deadline.timeIntervalSinceNow
            guard remaining > 0 else {
                completion(false)
                return
            }
            setCookie(
                cookies[index], for: accountID,
                timeout: min(15, remaining)
            ) { ok in
                guard ok else {
                    completion(false)
                    return
                }
                step(index + 1)
            }
        }
        step(0)
    }

    /// Concrete resume-once boxes for the cookie-store
    /// timeout race. A result that arrives before the
    /// continuation registers is stored and delivered when
    /// it registers; the GCD timeout is cancelled on any
    /// resume instead of lingering for the full 15s.
    private final class CookieListOnce: @unchecked Sendable {
        private let lock = NSLock()
        private var result: [HTTPCookie]?
        private var finished = false
        private var timeoutItem: DispatchWorkItem?
        var onFinish: (([HTTPCookie]) -> Void)?

        func startTimeout(seconds: TimeInterval, value: [HTTPCookie]) {
            let item = DispatchWorkItem { [weak self] in
                self?.resume(value)
            }
            lock.lock()
            if finished {
                lock.unlock()
                item.cancel()
                return
            }
            timeoutItem = item
            lock.unlock()
            DispatchQueue.global().asyncAfter(
                deadline: .now() + seconds, execute: item
            )
        }

        func resume(_ value: [HTTPCookie]) {
            lock.lock()
            guard !finished else {
                lock.unlock()
                return
            }
            finished = true
            result = value
            let item = timeoutItem
            timeoutItem = nil
            let finish = onFinish
            onFinish = nil
            lock.unlock()
            item?.cancel()
            finish?(value)
        }

        func finishedValue() -> [HTTPCookie]? {
            lock.lock(); defer { lock.unlock() }
            return finished ? result : nil
        }
    }

    private final class CookieVoidOnce: @unchecked Sendable {
        private let lock = NSLock()
        private var result: Bool?
        private var finished = false
        private var timeoutItem: DispatchWorkItem?
        var onFinish: ((Bool) -> Void)?

        func startTimeout(seconds: TimeInterval) {
            let item = DispatchWorkItem { [weak self] in
                self?.resume(false)
            }
            lock.lock()
            if finished {
                lock.unlock()
                item.cancel()
                return
            }
            timeoutItem = item
            lock.unlock()
            DispatchQueue.global().asyncAfter(
                deadline: .now() + seconds, execute: item
            )
        }

        func resume(_ value: Bool) {
            lock.lock()
            guard !finished else {
                lock.unlock()
                return
            }
            finished = true
            result = value
            let item = timeoutItem
            timeoutItem = nil
            let finish = onFinish
            onFinish = nil
            lock.unlock()
            item?.cancel()
            finish?(value)
        }

        func finishedValue() -> Bool? {
            lock.lock(); defer { lock.unlock() }
            return finished ? result : nil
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
    static func loginState(
        for accountID: UUID, timeout: TimeInterval = 15
    ) async -> LoginState {
        let cookies = await allCookies(for: accountID, timeout: timeout)
        return loginState(from: cookies)
    }

    @MainActor
    static func loginState(
        for accountID: UUID, timeout: TimeInterval = 15,
        completion: @escaping @MainActor (LoginState) -> Void
    ) {
        allCookies(for: accountID, timeout: timeout) { cookies in
            completion(loginState(from: cookies))
        }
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
