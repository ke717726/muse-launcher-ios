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

    /// One path口径 everywhere: an empty cookie path means
    /// "/" (RFC 6265 default-path), so identity, read-back
    /// verification and session checks all compare the
    /// normalized form instead of disagreeing on "" vs "/".
    static func normalizedPath(_ path: String) -> String {
        path.isEmpty ? "/" : path
    }

    /// Session-cookie predicate shared by login state and
    /// usability: muse domain AND root path. A hatch_sess
    /// scoped to /api is never sent to the chat pages, so
    /// it is not a usable sign-in for this app -- the old
    /// hasUsableSessionCookie ignored path while loginState
    /// required "/", and export/restore disagreed with the
    /// login badge about the same cookie.
    static func isSessionCookie(_ cookie: HTTPCookie) -> Bool {
        isSessionCookie(
            name: cookie.name, domain: cookie.domain,
            path: cookie.path
        )
    }

    /// Archive/record form of the same predicate (57 P1-1):
    /// every hatch_sess usability decision -- import preview,
    /// restore gate, pending replay -- must agree that only a
    /// root-path muse-domain cookie is the sign-in. A non-root
    /// hatch_sess is an ordinary cookie: importing it must
    /// neither claim a login nor leave a pending copy that
    /// applyPendingCookies can never verify as usable (which
    /// blocked the account's first navigation forever).
    static func isSessionCookie(
        name: String, domain: String, path: String
    ) -> Bool {
        name == sessionCookieName
            && isMuseCookieDomain(domain)
            && normalizedPath(path) == "/"
    }

    /// The account's own id is its stable data-store identifier.
    /// Compat: older builds could instead point an account at a
    /// rotated identifier (derived from the removed proxy
    /// fingerprint) persisted under `ml.dataStoreID.<uuid>`;
    /// when that legacy mapping exists,
    /// `migrateLegacyStoreIfNeeded` copies the cookies back
    /// into the account.id store once, then deletes the mapping
    /// and the old store. Every cookie reader/writer resolves
    /// through that migration first, so no caller can talk to
    /// the wrong store during the transition.
    private static func legacyIdentifierKey(for accountID: UUID) -> String {
        "ml.dataStoreID.\(accountID.uuidString)"
    }

    static func legacyIdentifier(for accountID: UUID) -> UUID? {
        guard let raw = UserDefaults.standard.string(
            forKey: legacyIdentifierKey(for: accountID)
        ) else {
            return nil
        }
        return UUID(uuidString: raw)
    }

    static func clearLegacyIdentifier(for accountID: UUID) {
        UserDefaults.standard.removeObject(
            forKey: legacyIdentifierKey(for: accountID)
        )
    }

    /// Accounts deleted this launch. A migration task that
    /// outlives its account must not rewrite the mapping,
    /// copy cookies into a fresh store, or otherwise resurrect
    /// deleted data. Account UUIDs are never reused, so the
    /// tombstone is permanent for the process; across launches
    /// the mapping was already cleared by the deletion.
    @MainActor
    private static var deletedAccountIDs: Set<UUID> = []
    /// Lock-guarded mirror of the tombstone set for
    /// off-main readers (69 audit P1-3): a detached
    /// Keychain save abandoned by its deadline re-checks
    /// the tombstone inside the per-account serial queue
    /// right before writing, on a background thread where
    /// the MainActor set cannot be read. Written only by
    /// markAccountDeleted, under the lock.
    private nonisolated static let deletedMirrorLock = NSLock()
    nonisolated(unsafe) private static var deletedMirror: Set<UUID> = []

    @MainActor
    static func markAccountDeleted(_ accountID: UUID) {
        deletedAccountIDs.insert(accountID)
        deletedMirrorLock.lock()
        deletedMirror.insert(accountID)
        deletedMirrorLock.unlock()
    }

    @MainActor
    static func isAccountDeleted(_ accountID: UUID) -> Bool {
        deletedAccountIDs.contains(accountID)
    }

    /// Any-thread tombstone read (see deletedMirror).
    nonisolated static func isAccountDeletedAnyThread(
        _ accountID: UUID
    ) -> Bool {
        deletedMirrorLock.lock()
        defer { deletedMirrorLock.unlock() }
        return deletedMirror.contains(accountID)
    }

    /// Live account ids, registered by AccountStore on load
    /// and on every accounts change (57 P1-3). A legacy-store
    /// mapping that points at ANOTHER live account's id is
    /// corrupt/tampered: migrating it would copy that
    /// account's cookies into this one and then DELETE the
    /// other account's store. The migration refuses instead.
    @MainActor
    private static var knownAccountIDs: Set<UUID> = []

    @MainActor
    static func registerKnownAccountIDs(_ ids: Set<UUID>) {
        knownAccountIDs = ids
    }

    /// In-flight legacy migrations, so concurrent cookie
    /// readers share one copy instead of racing two copies
    /// (the first deletes the old store; a second copy could
    /// then read emptiness over the migrated session).
    /// Mutable expectation shared with an in-flight migration:
    /// a caller that knows a session should exist
    /// (expectSourceCookies) joining a migration started by a
    /// caller that did not must upgrade the in-flight copy's
    /// empty-source verdict, not just share its result. The
    /// copy checks this box after reading the source, and
    /// the migration checks it again before clearing the
    /// mapping, so an upgrade landing any time before the
    /// mapping is cleared still takes effect.
    @MainActor
    final class MigrationExpectation {
        var expectSourceCookies: Bool
        /// Set by the copy when the legacy source read empty.
        /// The migration re-checks (expectSourceCookies &&
        /// sourceWasEmpty) synchronously before clearing the
        /// mapping: an expectation upgraded after the copy's
        /// own empty-source verdict but before the mapping is
        /// cleared must still fail the migration, or the
        /// mapping (and then the old store) would be deleted
        /// over a session a caller knows should exist.
        var sourceWasEmpty = false
        init(_ expect: Bool) { expectSourceCookies = expect }
    }

    @MainActor private static var legacyMigrationTasks:
        [UUID: (token: UUID, task: Task<Bool, Never>,
                expectation: MigrationExpectation)] = [:]

    /// One-time cookie migration from a legacy rotated store
    /// back to the account.id store. True when no migration is
    /// needed or it completed (mapping and old store deleted);
    /// false when the copy could not be verified -- the mapping
    /// is kept so the next access retries instead of losing the
    /// session, and navigation is blocked meanwhile (see
    /// WebViewStore). `expectSourceCookies` (a known identity)
    /// makes an empty legacy store a failure rather than a
    /// successful nothing-to-migrate, so a temporarily
    /// unreadable store is retried instead of abandoned.
    @MainActor
    static func migrateLegacyStoreIfNeeded(
        for accountID: UUID, expectSourceCookies: Bool = false
    ) async -> Bool {
        if let existing = legacyMigrationTasks[accountID] {
            if expectSourceCookies {
                existing.expectation.expectSourceCookies = true
            }
            return await existing.task.value
        }
        guard !deletedAccountIDs.contains(accountID) else {
            return false
        }
        guard let legacy = legacyIdentifier(for: accountID) else {
            // No mapping, or a corrupt one that cannot name a
            // store: drop the corrupt value so it is not
            // re-read forever; the session, if any, is in the
            // account.id store.
            if UserDefaults.standard.object(
                forKey: legacyIdentifierKey(for: accountID)
            ) != nil {
                clearLegacyIdentifier(for: accountID)
                clearLegacyCacheRecord(for: accountID)
            }
            return true
        }
        if legacy == accountID {
            clearLegacyIdentifier(for: accountID)
            clearLegacyCacheRecord(for: accountID)
            return true
        }
        if knownAccountIDs.contains(legacy) {
            // Mapping points at another live account (57
            // P1-3): never copy from or delete that store.
            // Drop only the bogus mapping; both accounts keep
            // their own stores and this account proceeds on
            // its own id store.
            clearLegacyIdentifier(for: accountID)
            clearLegacyCacheRecord(for: accountID)
            return true
        }
        let expectation = MigrationExpectation(expectSourceCookies)
        let token = UUID()
        let task = Task { @MainActor in
            let copied = await copyCookies(
                from: legacy, to: accountID,
                forAccount: accountID,
                expectation: expectation
            )
            // Second expectation check, in the same synchronous
            // MainActor segment as the mapping clear below (no
            // await in between, so no upgrade can slip past):
            // covers an upgrade that landed after copyCookies
            // returned its empty-source verdict.
            let expectationFailed = expectation.expectSourceCookies
                && expectation.sourceWasEmpty
            guard copied, !expectationFailed,
                  !deletedAccountIDs.contains(accountID) else {
                // Self-unregister before returning so a caller
                // arriving after completion starts fresh (and
                // re-reads the mapping) instead of sharing a
                // finished result it cannot upgrade.
                if legacyMigrationTasks[accountID]?.token == token {
                    legacyMigrationTasks[accountID] = nil
                }
                return false
            }
            // Mapping first, deletion second: a crash between
            // them leaves an orphan store, never a lost session.
            clearLegacyIdentifier(for: accountID)
            clearLegacyCacheRecord(for: accountID)
            await removeStore(identifier: legacy)
            if legacyMigrationTasks[accountID]?.token == token {
                legacyMigrationTasks[accountID] = nil
            }
            return true
        }
        legacyMigrationTasks[accountID] = (
            token: token, task: task, expectation: expectation
        )
        let result = await task.value
        // Token compare: only clear our own entry. If a newer
        // migration was registered after ours finished (failed
        // copy, immediate retry by another caller), clearing
        // unconditionally would drop its dedupe entry and let a
        // third caller start a parallel copy.
        if legacyMigrationTasks[accountID]?.token == token {
            legacyMigrationTasks[accountID] = nil
        }
        return result
    }

    /// Drops the per-account network-cache purge record older
    /// builds kept alongside the rotated store; nothing reads
    /// it any more.
    /// Defaults key of the per-account network-cache purge
    /// record older builds kept alongside the rotated store.
    private static func legacyCacheRecordKey(
        for accountID: UUID
    ) -> String {
        "ml.networkCacheClearedFingerprint.\(accountID.uuidString)"
    }

    private static func clearLegacyCacheRecord(for accountID: UUID) {
        UserDefaults.standard.removeObject(
            forKey: legacyCacheRecordKey(for: accountID)
        )
    }

    /// Store identifier a cookie reader/writer must use: always
    /// account.id, the same store the account's web view uses.
    /// Fail-closed (68 audit P1-2): when a legacy migration is
    /// still pending and fails, returns nil -- reading the
    /// (possibly empty) account.id store would report logged
    /// out / export empty, and writing there would fork the
    /// session away from the legacy store that still holds it.
    /// Callers treat nil as unreadable/refused, exactly like a
    /// timeout or a deleted account.
    /// F-09: the migration WAIT is bounded by the caller's
    /// remaining `timeout`. It used to be unbounded from the
    /// caller's side: the migration's copyCookies has its
    /// own 30s budget and queues on copyChainTail behind
    /// other copies/removals, so a caller with a 30s total
    /// budget (import/restore) could park 45s+ before its
    /// own timed store operation even started. Timing out
    /// here does not cancel the migration task -- it keeps
    /// running, clears the mapping on success, and the next
    /// access resolves normally; this call simply reports
    /// unreadable/refused, preserving the pending semantics.
    /// With no legacy mapping the migration returns
    /// immediately and the race costs one task hop.
    @MainActor
    private static func resolvedIdentifier(
        for accountID: UUID, timeout: TimeInterval
    ) async -> UUID? {
        let migrated = await withTimeout(
            max(0.2, timeout), fallback: false
        ) { box in
            Task { @MainActor in
                box.resume(
                    await migrateLegacyStoreIfNeeded(
                        for: accountID
                    )
                )
            }
        }
        guard migrated else { return nil }
        return accountID
    }

    /// Resume-once race box for cookie-store timeouts. The
    /// store's completion handlers are not guaranteed to
    /// fire (wedged WebContent); without a cap, every caller
    /// -- migration copy chain included -- parked forever.
    @MainActor
    private final class TimeoutBox<T> {
        private var resumed = false
        private let continuation: CheckedContinuation<T, Never>
        var work: DispatchWorkItem?
        init(_ continuation: CheckedContinuation<T, Never>) {
            self.continuation = continuation
        }
        func resume(_ value: T) {
            guard !resumed else { return }
            resumed = true
            work?.cancel()
            work = nil
            continuation.resume(returning: value)
        }
    }

    @MainActor
    private static func withTimeout<T>(
        _ timeout: TimeInterval,
        fallback: T,
        _ body: @escaping @MainActor (TimeoutBox<T>) -> Void
    ) async -> T {
        await withCheckedContinuation { continuation in
            let box = TimeoutBox(continuation)
            // Assign + schedule the timeout BEFORE body can
            // resume the box synchronously: resuming first left
            // work nil to cancel, then the late assignment
            // scheduled a dead timer retaining the box.
            let work = DispatchWorkItem {
                MainActor.assumeIsolated { box.resume(fallback) }
            }
            box.work = work
            DispatchQueue.main.asyncAfter(
                deadline: .now() + timeout, execute: work
            )
            body(box)
        }
    }

    /// All cookies in a store, or nil on timeout -- distinct
    /// from a genuinely empty store, which migration logic
    /// must never confuse with an unreadable one.
    @MainActor
    static func allCookiesIfReadable(
        inStore identifier: UUID,
        timeout: TimeInterval = 10
    ) async -> [HTTPCookie]? {
        let store = WKWebsiteDataStore(
            forIdentifier: identifier
        ).httpCookieStore
        return await withTimeout(
            min(10, max(0.2, timeout)), fallback: nil
        ) { box in
            store.getAllCookies { cookies in
                MainActor.assumeIsolated {
                    box.resume(cookies as [HTTPCookie]?)
                }
            }
        }
    }

    @MainActor
    static func allCookies(
        inStore identifier: UUID,
        timeout: TimeInterval = 10
    ) async -> [HTTPCookie] {
        await allCookiesIfReadable(
            inStore: identifier, timeout: timeout
        ) ?? []
    }

    /// Serial chain for every cookie copy / store removal.
    /// Two migrations for the same account (rebuild while the
    /// old task is still copying) must never interleave: the
    /// first deletes the source store, the second would read
    /// emptiness and "succeed" over the session. Deletion
    /// removal joins the same chain for the same reason.
    @MainActor
    private static var copyChainTail: Task<Void, Never>?
    @MainActor
    private static var copyChainTailID: UUID?

    @MainActor
    private static func enqueueSerialized<T>(
        _ work: @escaping @MainActor () async -> T
    ) async -> T {
        let previous = copyChainTail
        let task = Task { @MainActor in
            await previous?.value
            return await work()
        }
        let tailID = UUID()
        copyChainTailID = tailID
        copyChainTail = Task { @MainActor in _ = await task.value }
        let result = await task.value
        // Release the chain once its tail completes: each link
        // captures the previous task, so a tail kept forever
        // would retain every copy/removal task (and its
        // captures) for the life of the process.
        if copyChainTailID == tailID {
            copyChainTail = nil
            copyChainTailID = nil
        }
        return result
    }

    /// Copies every cookie from one store to another and
    /// verifies by reading the target back: every source
    /// cookie must be present in the target under the same
    /// identity (name/domain/path) with the same value.
    /// Expired cookies are filtered out (copying them is at
    /// best useless, and a target store may drop them on
    /// write, which would fail read-back forever) and
    /// duplicates collapse to the latest-expiring copy.
    /// An empty source counts as success ONLY when no cookies
    /// were expected (`expectSourceCookies` false): a source
    /// that should hold a session but reads empty (deleted by
    /// a racing task, store lost) is a failure, so the caller
    /// keeps the mapping and blocks instead of forking the
    /// session into an empty store. A source whose cookies
    /// are all expired is a genuine nothing-to-migrate.
    /// Serialized on the copy chain; aborts without writing
    /// when the account was deleted before or during the copy.
    /// Deletion is separate: callers clear the persisted
    /// mapping first, then remove the old store, so a crash in
    /// between never orphans the session.
    @MainActor
    static func copyCookies(
        from oldID: UUID, to newID: UUID,
        forAccount accountID: UUID? = nil,
        expectSourceCookies: Bool = false,
        expectation: MigrationExpectation? = nil
    ) async -> Bool {
        guard oldID != newID else { return true }
        return await enqueueSerialized {
            if let accountID, deletedAccountIDs.contains(accountID) {
                return false
            }
            // 30 s total for read + every write + read-back:
            // per-cookie 10 s caps alone let a wedged store
            // park the serial chain for 10 s x N cookies,
            // blocking every later migration/deletion.
            // Each step gets only the time remaining.
            let deadline = Date().addingTimeInterval(30)
            // Timeout (nil) is a failed read, never an empty
            // source: treating it as empty would clear the
            // mapping and delete the only session copy.
            guard let rawCookies = await allCookiesIfReadable(
                inStore: oldID,
                timeout: deadline.timeIntervalSinceNow
            ) else {
                return false
            }
            if rawCookies.isEmpty {
                expectation?.sourceWasEmpty = true
                // Checked after the read, so an expectation
                // upgraded while this copy was queued/reading
                // still governs the empty-source verdict.
                let expect = expectation?.expectSourceCookies
                    ?? expectSourceCookies
                return !expect
            }
            let now = Date()
            struct CookieIdentity: Hashable {
                var name: String
                var domain: String
                var path: String
            }
            func identity(of cookie: HTTPCookie) -> CookieIdentity {
                CookieIdentity(
                    name: cookie.name,
                    domain: cookie.domain.lowercased(),
                    path: normalizedPath(cookie.path)
                )
            }
            var byIdentity: [CookieIdentity: HTTPCookie] = [:]
            for cookie in rawCookies {
                if let expires = cookie.expiresDate, expires <= now {
                    continue
                }
                let key = identity(of: cookie)
                if let existing = byIdentity[key] {
                    // Keep the later-expiring duplicate; a
                    // session cookie (no expiry) loses to a
                    // persistent one.
                    let existingExpiry = existing.expiresDate
                        ?? .distantPast
                    let newExpiry = cookie.expiresDate ?? .distantPast
                    if newExpiry < existingExpiry { continue }
                }
                byIdentity[key] = cookie
            }
            let cookies = Array(byIdentity.values)
            if cookies.isEmpty {
                // Source held only expired cookies: nothing
                // usable to migrate, not a lost session.
                return true
            }
            let store = WKWebsiteDataStore(
                forIdentifier: newID
            ).httpCookieStore
            for cookie in cookies {
                if let accountID,
                   deletedAccountIDs.contains(accountID) {
                    return false
                }
                let remaining = deadline.timeIntervalSinceNow
                guard remaining > 0.2 else { return false }
                let written = await withTimeout(
                    min(10, remaining), fallback: false
                ) { box in
                    store.setCookie(cookie) {
                        MainActor.assumeIsolated {
                            box.resume(true)
                        }
                    }
                }
                guard written else { return false }
            }
            if let accountID, deletedAccountIDs.contains(accountID) {
                return false
            }
            struct CookieIdentityValue: Hashable {
                var name: String
                var domain: String
                var path: String
                var value: String
            }
            func identityValue(
                of cookie: HTTPCookie
            ) -> CookieIdentityValue {
                CookieIdentityValue(
                    name: cookie.name,
                    domain: cookie.domain.lowercased(),
                    path: normalizedPath(cookie.path),
                    value: cookie.value
                )
            }
            let readRemaining = deadline.timeIntervalSinceNow
            guard readRemaining > 0.2,
                  let readBackCookies = await allCookiesIfReadable(
                    inStore: newID, timeout: readRemaining
                  ) else {
                return false
            }
            let readBack = Set(
                readBackCookies.map(identityValue(of:))
            )
            return cookies.allSatisfy {
                readBack.contains(identityValue(of: $0))
            }
        }
    }

    /// Removes a store on the copy chain. Returns whether
    /// the removal actually succeeded (bounded by timeout):
    /// the old Void version swallowed the error, so a failed
    /// legacy-store deletion looked exactly like success.
    @MainActor
    @discardableResult
    static func removeStore(identifier: UUID) async -> Bool {
        await enqueueSerialized {
            await withTimeout(15, fallback: false) { box in
                WKWebsiteDataStore.remove(
                    forIdentifier: identifier
                ) { error in
                    MainActor.assumeIsolated {
                        box.resume(error == nil)
                    }
                }
            }
        }
    }

    /// Account-deletion store removal on the copy chain (see
    /// copyChainTail). True when every store was removed.
    @MainActor
    static func removeStoresAfterPendingCopies(
        identifiers: [UUID],
        deadline: Date? = nil
    ) async -> Bool {
        await enqueueSerialized {
            for identifier in identifiers {
                // Shared caller deadline: 15 s per store
                // summed past the deletion cleanup budget,
                // and a chain wait that already consumed it
                // must fail fast instead of starting fresh.
                let timeout: TimeInterval
                if let deadline {
                    let remaining =
                        deadline.timeIntervalSinceNow
                    guard remaining > 0 else { return false }
                    timeout = min(15, remaining)
                } else {
                    timeout = 15
                }
                let removed = await withTimeout(
                    timeout, fallback: false
                ) { box in
                    WKWebsiteDataStore.remove(
                        forIdentifier: identifier
                    ) { error in
                        MainActor.assumeIsolated {
                            box.resume(error == nil)
                        }
                    }
                }
                guard removed else { return false }
            }
            return true
        }
    }

    /// All cookies for an account, or nil when the store
    /// could not be read (timeout / deleted account).
    /// Callers must not read nil as "empty store": a timeout
    /// is unknown, and treating it as empty reported
    /// logged-out, exported empty credentials, and cleared
    /// identity gates on a merely wedged WebContent process.
    @MainActor
    static func allCookiesIfReadable(
        for accountID: UUID,
        timeout: TimeInterval = 10
    ) async -> [HTTPCookie]? {
        // Deleted accounts refuse reads: touching their store
        // again would recreate a persistent store for a ghost
        // account (and could resurrect data deletion removed).
        guard !deletedAccountIDs.contains(accountID) else {
            return nil
        }
        // F-09: one shared deadline -- the migration wait
        // and the store read split the caller's budget
        // instead of each getting a fresh `timeout`.
        let deadline = Date().addingTimeInterval(
            max(0.2, timeout)
        )
        guard let identifier = await resolvedIdentifier(
            for: accountID,
            timeout: deadline.timeIntervalSinceNow
        ), !deletedAccountIDs.contains(accountID) else {
            return nil
        }
        return await allCookiesIfReadable(
            inStore: identifier,
            timeout: deadline.timeIntervalSinceNow
        )
    }

    @MainActor
    static func allCookies(
        for accountID: UUID,
        timeout: TimeInterval = 10
    ) async -> [HTTPCookie] {
        await allCookiesIfReadable(
            for: accountID, timeout: timeout
        ) ?? []
    }

    /// Writes one cookie; false when the account is deleted,
    /// the write timed out, or it was refused. Callers that
    /// verify by read-back may ignore the result; callers
    /// that cannot verify now have a failure signal instead
    /// of silent success.
    @MainActor
    @discardableResult
    static func setCookie(
        _ cookie: HTTPCookie, for accountID: UUID,
        timeout: TimeInterval = 10
    ) async -> Bool {
        guard !deletedAccountIDs.contains(accountID) else {
            return false
        }
        // F-09: shared deadline, as in allCookiesIfReadable.
        let deadline = Date().addingTimeInterval(
            max(0.2, timeout)
        )
        guard let identifier = await resolvedIdentifier(
            for: accountID,
            timeout: deadline.timeIntervalSinceNow
        ), !deletedAccountIDs.contains(accountID) else {
            return false
        }
        let store = WKWebsiteDataStore(
            forIdentifier: identifier
        ).httpCookieStore
        return await withTimeout(
            min(10, max(0.2, deadline.timeIntervalSinceNow)),
            fallback: false
        ) { box in
            store.setCookie(cookie) {
                MainActor.assumeIsolated { box.resume(true) }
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
        guard !deletedAccountIDs.contains(accountID) else {
            return .unknown
        }
        // A legacy store that could not be migrated yet still
        // holds the session: reading the (empty) account.id
        // store would misreport loggedOut. Unknown until the
        // migration lands; never guess signed-out.
        guard await migrateLegacyStoreIfNeeded(for: accountID) else {
            return .unknown
        }
        // Timeout is unknown, never loggedOut.
        guard let cookies = await allCookiesIfReadable(
            inStore: accountID
        ) else {
            return .unknown
        }
        return loginState(from: cookies)
    }

    static func loginState(from cookies: [HTTPCookie]) -> LoginState {
        let candidates = cookies.filter(isSessionCookie)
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
            guard isSessionCookie(cookie) else {
                return false
            }
            guard let expires = cookie.expiresDate else { return true }
            return expires > now
        }
    }

    // MARK: - Identity from cookies (native, no page needed)

    static func identity(from cookies: [HTTPCookie]) -> String? {
        let museCookies = cookies.filter { isMuseCookieDomain($0.domain) }
        // Session/auth-looking cookies first, the rest after.
        let ordered = museCookies.sorted { lhs, rhs in
            cookieIdentityRank(lhs.name) < cookieIdentityRank(rhs.name)
        }
        for cookie in ordered {
            // Oversized values are never a JWT/JSON identity
            // payload worth parsing (and percent-decoding +
            // JSON-walking them on the main actor is the cost
            // this cap exists to avoid); skip, don't truncate.
            guard cookie.value.utf8.count <= 64 * 1024 else { continue }
            if let identity = Self.identity(fromCookieValue: cookie.value,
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
           let identity = Self.identity(inJSONObject: payload) {
            return identity
        }
        // JSON cookie (often percent-encoded).
        if decoded.hasPrefix("{") || decoded.hasPrefix("["),
           let data = decoded.data(using: .utf8),
           let object = try? JSONSerialization.jsonObject(with: data),
           let identity = Self.identity(inJSONObject: object) {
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
        // Same bounds as the JS walkJSON: budget deducted
        // on push (8000), depth 10, 200 keys/children per
        // container, 2000 stack entries. Pop-side budget
        // let one huge container push unbounded entries.
        var budget = 8000
        var stack: [(value: Any, depth: Int)] = []
        func push(_ value: Any, _ depth: Int) {
            guard budget > 0, stack.count < 2000 else {
                return
            }
            budget -= 1
            stack.append((value, depth))
        }
        push(root, 0)
        // Collect candidate dictionaries first so key priority applies
        // across nesting levels instead of pure DFS order.
        var dictionaries: [[String: Any]] = []
        while let item = stack.popLast() {
            guard item.depth <= 10 else { continue }
            if let dict = item.value as? [String: Any] {
                dictionaries.append(dict)
                for child in dict.values.prefix(200)
                where child is [String: Any] || child is [Any] {
                    push(child, item.depth + 1)
                }
            } else if let array = item.value as? [Any] {
                for child in array.prefix(200)
                where child is [String: Any] || child is [Any] {
                    push(child, item.depth + 1)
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
        // Pre-check before trimming a huge value.
        guard raw.count >= 5, raw.count <= 300 else {
            return nil
        }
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
        guard raw.count >= 7, raw.count <= 64 else {
            return nil
        }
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
