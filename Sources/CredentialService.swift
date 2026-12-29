import Foundation

/// Export/import orchestration for `.musecred` files: cookie capture and
/// injection through each account's data store, pending-cookie storage in
/// the Keychain, and restore verification.
enum CredentialService {
    struct ExportResult {
        var data: Data
        var fileName: String
        /// Accounts whose sign-in state could not be captured.
        var missingLoginNames: [String]
    }

    struct ImportedAccount {
        var archive: CredentialArchive.ArchiveAccount
        var avatarImageData: Data?
    }

    // MARK: - Pending marker fast path (56 audit P1-6)
    // First navigation used to pay a Keychain read (detached,
    // but the load gate waited on it) for every account, even
    // though pending copies exist only right after an import.
    // UserDefaults mirrors presence: `pending` set BEFORE the
    // Keychain save (a crash between leaves marker-without-
    // item, which the full path clears), `checked` records
    // accounts proven absent once (legacy installs). Fast
    // path = checked && !pending: no Keychain at all.
    private nonisolated static let pendingMarkerKey =
        "muselauncher.pendingCookieAccounts.v1"
    private nonisolated static let pendingCheckedKey =
        "muselauncher.pendingCookieChecked.v1"

    // Per-account keys (57 P1-2): the old shared string-array
    // set was a read-modify-write from detached tasks, so two
    // accounts marking concurrently could each write back a
    // set missing the other's id -- a lost `pending` marker
    // makes the fast path skip a real pending copy. One Bool
    // key per account has no RMW to lose. Legacy array values
    // are still honoured on read (upgrade path) but never
    // written again; the first per-account write supersedes.
    private nonisolated static func markerPresent(
        _ key: String, _ id: UUID
    ) -> Bool {
        let defaults = UserDefaults.standard
        if let value = defaults.object(
            forKey: key + "." + id.uuidString
        ) as? Bool {
            return value
        }
        return Set(
            defaults.stringArray(forKey: key) ?? []
        ).contains(id.uuidString)
    }

    private nonisolated static func setMarker(
        _ key: String, _ id: UUID, _ present: Bool
    ) {
        UserDefaults.standard.set(
            present, forKey: key + "." + id.uuidString
        )
    }

    nonisolated static func markPendingPresent(_ id: UUID) {
        setMarker(pendingMarkerKey, id, true)
        setMarker(pendingCheckedKey, id, true)
    }

    nonisolated static func markPendingAbsent(_ id: UUID) {
        setMarker(pendingMarkerKey, id, false)
        setMarker(pendingCheckedKey, id, true)
    }

    private nonisolated static func pendingFastPathClear(
        _ id: UUID
    ) -> Bool {
        markerPresent(pendingCheckedKey, id)
            && !markerPresent(pendingMarkerKey, id)
    }

    // MARK: - Export

    @MainActor
    static func export(accounts: [Account], store: AccountStore, password: String) async throws -> ExportResult {
        // Preflight against the importer's own limits (see
        // CredentialArchive.validatePayloadJSON): an export the
        // importer would reject -- too many accounts, oversized
        // tags/cookies, plaintext over the file cap -- must
        // fail here with a clear error, not produce a file that
        // only fails later on the other device.
        guard accounts.count <= 200 else {
            throw CredentialArchive.ArchiveError.tooLarge
        }
        var archiveAccounts: [CredentialArchive.ArchiveAccount] = []
        var missingLoginNames: [String] = []
        var totalAvatarBytes = 0
        var totalCookies = 0

        for snapshotAccount in accounts {
            // Identity re-check (68 audit P2): the account
            // list is a snapshot; an account deleted (or
            // replaced) since the export sheet opened must
            // not be exported from stale data. Export the
            // store's current record for the same id.
            guard let account = store.accounts.first(where: {
                $0.id == snapshotAccount.id
            }), !CookieService.isAccountDeleted(account.id)
            else {
                throw CredentialArchive.ArchiveError
                    .authenticationFailed
            }
            // Timeout (nil) is not an empty store: it is
            // reported as missing login below, never as a
            // captured-but-empty credential set.
            let readableCookies = await CookieService
                .allCookiesIfReadable(for: account.id)
            let cookies = readableCookies ?? []
            var archiveCookies = cookies.compactMap(archiveCookie(from:))
            let preFilterCount = archiveCookies.count
            // Importer caps: <=1000 cookies per account, <=20000
            // total, each value <=16384 chars. Keep the session
            // cookie first so capping can never drop the login
            // state the export exists to carry.
            // Reuse the import-side validator (69 audit
            // P2-12): the old inline filter was weaker than
            // isValidArchiveCookie (no value-";" / path-space
            // / SameSite=None-needs-Secure checks), so export
            // could produce an archive its own importer
            // rejected. One口径 both directions; the count
            // check below still turns any drop into an error.
            archiveCookies = archiveCookies.filter(
                isValidArchiveCookie
            )
            // Truncation is an error, never silent (68 P2):
            // a cookie dropped by the importer-cap filter
            // would produce an archive missing data the user
            // believes was exported.
            guard archiveCookies.count == preFilterCount else {
                throw CredentialArchive.ArchiveError.tooLarge
            }
            archiveCookies.sort {
                ($0.name == CookieService.sessionCookieName ? 0 : 1)
                    < ($1.name == CookieService.sessionCookieName ? 0 : 1)
            }
            // The importer rejects duplicate cookie identities;
            // keep the first of each (session cookie sorted first
            // above wins its identity).
            var seenCookieIdentities = Set<String>()
            archiveCookies = archiveCookies.filter {
                seenCookieIdentities.insert(
                    $0.domain.lowercased() + "\u{1}" + $0.path + "\u{1}" + $0.name
                ).inserted
            }
            let cookieBudget = min(1000, 20000 - totalCookies)
            guard archiveCookies.count <= cookieBudget else {
                throw CredentialArchive.ArchiveError.tooLarge
            }
            totalCookies += archiveCookies.count
            let captured = readableCookies != nil
                && CookieService.hasUsableSessionCookie(cookies)
                && archiveCookies.contains {
                    CookieService.isSessionCookie(
                        name: $0.name, domain: $0.domain,
                        path: $0.path
                    )
                }
            if !captured {
                missingLoginNames.append(account.displayName)
            }

            // Identity re-check after the cookie await, and
            // truncation-as-error for tags/avatar (68 P2).
            guard store.accounts.contains(where: {
                $0.id == account.id
            }), account.tags.count <= 100,
                  account.tags.allSatisfy({ $0.count <= 256 })
            else {
                throw CredentialArchive.ArchiveError.tooLarge
            }
            var avatarImage: String?
            var avatarExtension = ""
            if let fileName = account.avatarImageFileName {
                guard let payload = await store
                    .avatarExportPayload(fileName: fileName),
                      totalAvatarBytes + payload.byteCount
                        <= 24 * 1024 * 1024
                else {
                    throw CredentialArchive.ArchiveError.tooLarge
                }
                let ext = (fileName as NSString)
                    .pathExtension.lowercased()
                guard ["png", "jpg", "jpeg", "bmp", "gif"]
                    .contains(ext)
                else {
                    throw CredentialArchive.ArchiveError.tooLarge
                }
                totalAvatarBytes += payload.byteCount
                avatarImage = payload.base64
                avatarExtension = "." + ext
            }

            archiveAccounts.append(CredentialArchive.ArchiveAccount(
                // Archive name cap is 16 chars: never the full
                // email. Custom name as-is; auto accounts export
                // the email local part / phone truncated.
                name: account.credentialExportName,
                avatar: String(account.avatarText.prefix(2)),
                tags: account.tags,
                avatarImage: avatarImage,
                avatarExtension: avatarExtension,
                cookiesCaptured: captured,
                cookies: captured ? archiveCookies : []
            ))
        }

        let formatter = ISO8601DateFormatter()
        formatter.formatOptions = [.withInternetDateTime]
        let payload = CredentialArchive.Payload(
            version: 1,
            createdUtc: formatter.string(from: Date()),
            accounts: archiveAccounts
        )
        let data = try await Task.detached(priority: .userInitiated) {
            try CredentialArchive.encrypt(payload: payload, password: password)
        }.value
        guard data.count <= CredentialArchive.maxFileLength else {
            throw CredentialArchive.ArchiveError.tooLarge
        }

        let dayFormatter = DateFormatter()
        dayFormatter.dateFormat = "yyyyMMdd"
        dayFormatter.locale = Locale(identifier: "en_US_POSIX")
        return ExportResult(
            data: data,
            fileName: "Muse-accounts-\(dayFormatter.string(from: Date())).musecred",
            missingLoginNames: missingLoginNames
        )
    }

    static func archiveCookie(from cookie: HTTPCookie) -> CredentialArchive.ArchiveCookie? {
        guard CookieService.isMuseCookieDomain(cookie.domain) else { return nil }
        let now = Date()
        if let expires = cookie.expiresDate, expires <= now {
            return nil // drop expired persistent cookies; session cookies stay
        }
        let sameSite: String
        if let raw = cookie.properties?[.sameSitePolicy] as? String {
            switch raw.lowercased() {
            case "strict": sameSite = "Strict"
            case "none": sameSite = "None"
            default: sameSite = "Lax"
            }
        } else {
            sameSite = "Lax"
        }
        return CredentialArchive.ArchiveCookie(
            name: cookie.name,
            value: cookie.value,
            domain: cookie.domain,
            path: cookie.path.isEmpty ? "/" : cookie.path,
            isSecure: cookie.isSecure,
            isHttpOnly: cookie.isHTTPOnly,
            isSession: cookie.expiresDate == nil,
            sameSite: sameSite,
            expiresUnixSeconds: cookie.expiresDate?.timeIntervalSince1970
        )
    }

    // MARK: - Import

    static func parseImport(data: Data, password: String) async throws -> [ImportedAccount] {
        // Base64 avatar decoding (up to 5MB per account) joins
        // the detached decrypt instead of running on the
        // caller's actor after it.
        try await Task.detached(priority: .userInitiated) {
            let payload = try CredentialArchive.decrypt(
                data: data, password: password
            )
            return payload.accounts.map { archive in
                ImportedAccount(
                    archive: archive,
                    avatarImageData: archive.avatarImage.flatMap {
                        Data(base64Encoded: $0)
                    }
                )
            }
        }.value
    }

    /// Entry-point validation for archive cookies, applied
    /// wherever they enter (restore, pending replay) rather
    /// than trusting that every caller arrived via the
    /// archive validator: muse domain only, RFC 6265 token
    /// name, bounded value without separators/controls, and
    /// a sane absolute path. A cookie failing this is never
    /// injected into an account store.
    static func isValidArchiveCookie(
        _ cookie: CredentialArchive.ArchiveCookie
    ) -> Bool {
        guard CookieService.isMuseCookieDomain(cookie.domain),
              !cookie.name.isEmpty, cookie.name.count <= 256,
              cookie.name.allSatisfy({
                  $0.isASCII && ($0.isLetter || $0.isNumber
                      || "!#$%&'*+-.^_`|~".contains($0))
              }),
              cookie.value.count <= 16384,
              !cookie.value.contains(";"),
              !cookie.value.unicodeScalars.contains(where: {
                  CharacterSet.controlCharacters.contains($0)
              }),
              cookie.path.hasPrefix("/"),
              cookie.path.count <= 2048,
              !cookie.path.contains(";"),
              !cookie.path.unicodeScalars.contains(where: {
                  CharacterSet.controlCharacters.contains($0)
                      || $0 == " "
              }),
              ["Strict", "Lax", "None"].contains(cookie.sameSite),
              // SameSite=None without Secure is rejected by
              // browsers (and would silently drop on import
              // while restore reported success).
              cookie.sameSite != "None" || cookie.isSecure
        else { return false }
        return true
    }

    /// Per-account pending-cookie chain: applyPending,
    /// restore and pending replacement for one account
    /// serialize instead of interleaving Keychain reads/
    /// writes with cookie-store injection (a restore saving
    /// a fresh pending copy while an apply was deleting the
    /// old one could lose the new login, or resurrect the
    /// old one over it).
    @MainActor
    private static var pendingChains:
        [UUID: (token: UUID, task: Task<Bool, Never>)] = [:]

    /// Total budget for one restore / applyPending / import
    /// injection pass. Each setCookie / allCookies caps
    /// at 10s inside CookieService, but a wedged store
    /// made a 1000-cookie loop park for hours at 10s
    /// apiece while the UI spun. Callers pass only the
    /// time remaining to each step and abort the pass on
    /// the first failed write, so the pass itself --
    /// not just the gaps between steps -- is bounded.
    nonisolated static let cookiePassDeadline: TimeInterval = 30
    /// Cap for one detached Keychain read/write/delete. A
    /// stalled Keychain must not park the per-account chain
    /// (and every later restore/apply/clear queued on it)
    /// forever; the abandoned operation may still land, and
    /// every caller treats the timeout exactly like the
    /// failure it already handles (pending kept / not saved).
    nonisolated static let keychainDeadline: TimeInterval = 15

    /// Resume-once race box for `withDeadline`, mirroring
    /// CookieService.TimeoutBox.
    @MainActor
    private final class DeadlineBox<T> {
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

    /// Runs `work`, returning `fallback` if it has not
    /// finished within `seconds`. The work itself is not
    /// cancelled (a detached Keychain call cannot be); it is
    /// abandoned and its late result discarded.
    @MainActor
    static func withDeadline<T>(
        _ seconds: TimeInterval,
        fallback: T,
        _ work: @escaping @MainActor () async -> T
    ) async -> T {
        await withCheckedContinuation { continuation in
            let box = DeadlineBox(continuation)
            let timer = DispatchWorkItem {
                MainActor.assumeIsolated { box.resume(fallback) }
            }
            box.work = timer
            DispatchQueue.main.asyncAfter(
                deadline: .now() + max(0, seconds), execute: timer
            )
            Task { @MainActor in
                box.resume(await work())
            }
        }
    }

    /// Per-account serial queue for the DETACHED Keychain
    /// operations themselves (69 audit P1-3). The pending
    /// chain serializes callers, but a caller abandoned by
    /// keychainDeadline released the chain while its
    /// detached save was still in flight: a later
    /// clearPendingCookies delete could land first and the
    /// abandoned save then resurrected the deleted
    /// account's session copy. Running every detached
    /// save/delete/load for an account on one serial queue
    /// preserves enqueue order for the operations
    /// themselves, however long a stalled Keychain takes;
    /// caller deadlines still abandon the WAIT, never the
    /// ordering. Saves additionally re-check the tombstone
    /// inside the queue, immediately before writing, so a
    /// save enqueued before deletion but executed after
    /// the delete still cannot resurrect the copy.
    private nonisolated static let keychainQueueLock = NSLock()
    nonisolated(unsafe) private static var keychainQueues:
        [UUID: DispatchQueue] = [:]

    nonisolated static func keychainSerial<T>(
        accountID: UUID, _ work: () -> T
    ) -> T {
        keychainQueueLock.lock()
        let queue = keychainQueues[accountID] ?? {
            let created = DispatchQueue(
                label: "ml.keychain.\(accountID.uuidString)"
            )
            keychainQueues[accountID] = created
            return created
        }()
        keychainQueueLock.unlock()
        return queue.sync(execute: work)
    }

    /// Drop the per-account queue on deletion; in-flight
    /// closures hold their own queue reference and finish.
    nonisolated static func forgetKeychainQueue(accountID: UUID) {
        keychainQueueLock.lock()
        keychainQueues[accountID] = nil
        keychainQueueLock.unlock()
    }

    @MainActor
    private static func enqueuePending(
        accountID: UUID,
        _ work: @escaping @MainActor () async -> Bool
    ) async -> Bool {
        let previous = pendingChains[accountID]?.task
        let token = UUID()
        let task = Task { @MainActor in
            _ = await previous?.value
            return await work()
        }
        pendingChains[accountID] = (token: token, task: task)
        let result = await task.value
        if pendingChains[accountID]?.token == token {
            pendingChains.removeValue(forKey: accountID)
        }
        return result
    }

    /// Replaces (or, with nil/empty, clears) the pending
    /// session copy on the per-account chain. Used by the
    /// plain-cookie import path so its Keychain write cannot
    /// race an in-flight applyPending/restore.
    @MainActor
    static func replacePendingCookies(
        _ sessionCookies: [CredentialArchive.ArchiveCookie]?,
        for accountID: UUID
    ) async -> Bool {
        await enqueuePending(accountID: accountID) {
            // Tombstone check before any pending write (68
            // audit P2): a deleted account's session copy
            // must never be (re)written to the Keychain.
            guard !CookieService.isAccountDeleted(accountID)
            else { return false }
            return await withDeadline(
                keychainDeadline, fallback: false
            ) {
                await Task.detached(priority: .userInitiated) {
                    () -> Bool in
                    keychainSerial(accountID: accountID) {
                        guard let sessionCookies,
                              !sessionCookies.isEmpty else {
                            let deleted = KeychainHelper.delete(
                                account: accountID.uuidString
                            )
                            if deleted {
                                markPendingAbsent(accountID)
                            }
                            return deleted
                        }
                        // Tombstone re-check inside the
                        // serial queue (P1-3).
                        guard !CookieService
                            .isAccountDeletedAnyThread(accountID),
                              let data = try? JSONEncoder()
                                .encode(sessionCookies) else {
                            return false
                        }
                        markPendingPresent(accountID)
                        return KeychainHelper.save(
                            data, account: accountID.uuidString
                        )
                    }
                }.value
            }
        }
    }

    /// Injects imported cookies into the account's data store and verifies
    /// by reading back. Returns true only when an unexpired session cookie
    /// is present after injection. Session cookies are also kept in the
    /// Keychain as "pending" so they can be re-injected on first open if
    /// the persistent store drops them across a relaunch.
    /// @MainActor: creates WKWebsiteDataStore instances via CookieService,
    /// which traps off the main thread.
    @MainActor
    static func restoreCookies(
        _ archiveCookies: [CredentialArchive.ArchiveCookie],
        for accountID: UUID
    ) async -> Bool {
        await enqueuePending(accountID: accountID) {
            await restoreCookiesSerialized(
                archiveCookies, for: accountID
            )
        }
    }

    @MainActor
    private static func restoreCookiesSerialized(
        _ archiveCookies: [CredentialArchive.ArchiveCookie],
        for accountID: UUID
    ) async -> Bool {
        guard !CookieService.isAccountDeleted(accountID) else {
            return false
        }
        let now = Date()
        let usable = archiveCookies.filter { cookie in
            if cookie.isSession { return true }
            guard let expires = cookie.expiresUnixSeconds else { return false }
            return Date(timeIntervalSince1970: expires) > now
        }
        // Entry validation: one invalid cookie fails the
        // whole restore rather than silently importing a
        // subset the caller believes landed complete.
        guard usable.allSatisfy(isValidArchiveCookie) else {
            return false
        }
        // Root-path muse hatch_sess only (57 P1-1): a
        // non-root namesake is not a usable sign-in, and
        // accepting it here saved a pending copy that
        // applyPendingCookies could never verify, blocking
        // first navigation forever.
        guard usable.contains(where: {
            CookieService.isSessionCookie(
                name: $0.name, domain: $0.domain, path: $0.path
            )
        }) else {
            return false
        }

        // Fail-fast + total deadline (69 fake-dead fix): the
        // first failed/timed-out write (or an unconstructible
        // cookie, previously skipped silently) aborts the
        // injection pass instead of paying up to 10s per
        // remaining cookie against a wedged store. Aborting
        // still falls through to the pending save below, so
        // the rollback semantics are unchanged: restore
        // reports false and applyPendingCookies can replay
        // the session copy on first open.
        let deadline = Date().addingTimeInterval(cookiePassDeadline)
        var injected = true
        for archiveCookie in usable {
            let remaining = deadline.timeIntervalSinceNow
            guard remaining > 0.2,
                  let cookie = httpCookie(from: archiveCookie),
                  await CookieService.setCookie(
                      cookie, for: accountID,
                      timeout: remaining
                  )
            else {
                injected = false
                break
            }
        }

        var verified = false
        if injected, deadline.timeIntervalSinceNow > 0.2 {
            let readBack = await CookieService.allCookies(
                for: accountID,
                timeout: deadline.timeIntervalSinceNow
            )
            verified = CookieService.hasUsableSessionCookie(readBack)
                && usable.allSatisfy { expected in
                    readBack.contains {
                        $0.name == expected.name
                            && $0.domain.lowercased() == expected.domain.lowercased()
                            && $0.path == expected.path
                            && $0.value == expected.value
                    }
                }
        }

        // Pending copy: session cookies only (persistent ones
        // already survive in the data store; keeping a second
        // Keychain copy of every cookie only widens exposure).
        // A failed pending save/clear is a failed restore: the
        // session would silently vanish on relaunch while the
        // import reported success.
        let sessionCookies = usable.filter(\.isSession)
        // Tombstone re-check immediately before the pending
        // write (68 P2): deletion during the cookie awaits
        // above must not let this save resurrect the copy.
        guard !CookieService.isAccountDeleted(accountID) else {
            return false
        }
        // Keychain writes can stall; keep them off the main
        // actor (the cookie-store work above must stay on it)
        // and cap the wait so a stalled Keychain cannot park
        // the chain. Timeout reads as a failed save, exactly
        // like the existing save-failure path.
        let pendingSaved = await withDeadline(
            keychainDeadline, fallback: false
        ) {
            await Task.detached(
                priority: .userInitiated
            ) { () -> Bool in
              keychainSerial(accountID: accountID) {
                if sessionCookies.isEmpty {
                    // No session cookie to replay: drop any stale
                    // pending copy from an earlier import instead of
                    // letting it resurrect a superseded login on
                    // first open.
                    let deleted = KeychainHelper.delete(
                        account: accountID.uuidString
                    )
                    if deleted { markPendingAbsent(accountID) }
                    return deleted
                }
                // Tombstone re-check inside the serial
                // queue (P1-3): deletion landing while this
                // save waited (or after its caller timed
                // out) must not resurrect the copy.
                guard !CookieService
                    .isAccountDeletedAnyThread(accountID),
                      let pendingData = try? JSONEncoder()
                        .encode(sessionCookies) else {
                    return false
                }
                markPendingPresent(accountID)
                return KeychainHelper.save(
                    pendingData, account: accountID.uuidString
                )
              }
            }.value
        }
        guard pendingSaved else { return false }
        return verified
    }

    static func httpCookie(from archive: CredentialArchive.ArchiveCookie) -> HTTPCookie? {
        guard isValidArchiveCookie(archive) else { return nil }
        // Attributes are restored as archived; only hatch_sess
        // is forced Secure+HttpOnly so a weakened archive entry
        // cannot downgrade the session cookie.
        let isSession = archive.name == CookieService.sessionCookieName
            && CookieService.isMuseCookieDomain(archive.domain)
        var properties: [HTTPCookiePropertyKey: Any] = [
            .name: archive.name,
            .value: archive.value,
            .domain: archive.domain,
            .path: archive.path,
            .sameSitePolicy: archive.sameSite
        ]
        if archive.isSecure || isSession {
            properties[.secure] = "TRUE"
        }
        if archive.isHttpOnly || isSession {
            // Not a documented public key; WebKit honours it on current iOS.
            // If ignored, the cookie is still set and usable by the page.
            properties[HTTPCookiePropertyKey(rawValue: "HttpOnly")] = "TRUE"
        }
        if !archive.isSession, let expires = archive.expiresUnixSeconds {
            properties[.expires] = Date(timeIntervalSince1970: expires)
        }
        return HTTPCookie(properties: properties)
    }

    /// Re-injects pending session cookies before the account's first
    /// navigation after import/relaunch, then clears the pending copy.
    ///
    /// The pending copy is deleted only after the cookies are
    /// provably in the data store: either they already are (exact
    /// name/domain/path/value match on read-back, with a usable
    /// session cookie when one is pending), or injection followed
    /// by the same read-back verification succeeds. Every failure
    /// — undecodable data, nothing usable to replay, a cookie that
    /// cannot be constructed, a read-back mismatch, or the delete
    /// itself failing — keeps the pending copy for the next retry
    /// and returns false; the caller must not navigate then
    /// (replay protection). Deleting on failure would silently
    /// lose the imported login, which is the one thing pending
    /// storage exists to prevent.
    /// @MainActor for the same WebKit threading reason as restoreCookies.
    @MainActor
    static func applyPendingCookies(for accountID: UUID) async -> Bool {
        if pendingFastPathClear(accountID),
           !CookieService.isAccountDeleted(accountID) {
            return true
        }
        return await enqueuePending(accountID: accountID) {
            await applyPendingCookiesSerialized(for: accountID)
        }
    }

    @MainActor
    private static func applyPendingCookiesSerialized(
        for accountID: UUID
    ) async -> Bool {
        guard !CookieService.isAccountDeleted(accountID) else {
            return false
        }
        // Total deadline for the whole replay (69 fake-dead
        // fix): first navigation waits on this, so a wedged
        // store/Keychain must surface as a bounded failure
        // (pending kept, caller stays blocked, retry on
        // rebuild) instead of parking the page swap forever.
        let deadline = Date().addingTimeInterval(cookiePassDeadline)
        // Keychain read + decode off the main actor: this runs
        // on every account's first navigation, and a slow
        // Keychain used to hitch the page swap. Only the
        // cookie-store work below needs the main actor. The
        // wait is capped; a timeout is `.unreadable`, never
        // `.absent`, so pending is kept.
        enum PendingLoad {
            case absent
            case unreadable
            case decoded([CredentialArchive.ArchiveCookie])
        }
        let load = await withDeadline(
            keychainDeadline, fallback: PendingLoad.unreadable
        ) {
            await Task.detached(priority: .userInitiated) {
                () -> PendingLoad in
              keychainSerial(accountID: accountID) { () -> PendingLoad in
                // loadDetailed, not load: a Keychain read FAILURE
                // (locked device, transient error) is not proof
                // no pending copy exists. The old load() collapsed
                // both to nil, so a failed read reported "absent",
                // navigation proceeded, and the pending login was
                // silently never replayed.
                switch KeychainHelper.loadDetailed(
                    account: accountID.uuidString
                ) {
                case .notFound:
                    return .absent
                case .failed:
                    return .unreadable
                case .found(let data):
                    guard let decoded = try? JSONDecoder().decode(
                        [CredentialArchive.ArchiveCookie].self,
                        from: data
                    ) else {
                        return .unreadable
                    }
                    return .decoded(decoded)
                }
              }
            }.value
        }
        let decoded: [CredentialArchive.ArchiveCookie]
        switch load {
        case .absent:
            markPendingAbsent(accountID)
            return true
        case .decoded(let cookies):
            decoded = cookies
        case .unreadable:
            // Undecodable/unreadable is not proof the login is
            // gone: a future build may read what this one
            // cannot, and a transient Keychain failure may
            // clear. Keep the only copy and stay blocked
            // rather than delete or navigate past it.
            return false
        }
        // Replay only what pending storage is for: unexpired
        // session cookies on muse domains. Anything else found
        // here (older build stored every cookie, tampered item)
        // is not injected — but its presence means the pending
        // copy cannot be verified as applied, so it is kept.
        let now = Date()
        let filtered = decoded.filter { cookie in
            cookie.isSession
                && isValidArchiveCookie(cookie)
                && (cookie.expiresUnixSeconds.map {
                    Date(timeIntervalSince1970: $0) > now
                } ?? true)
        }
        // Dedupe by identity, last copy wins (the store keeps
        // one cookie per identity, so verifying against a
        // duplicate set could never pass).
        var byIdentity: [String: CredentialArchive.ArchiveCookie] = [:]
        for cookie in filtered {
            byIdentity[
                cookie.domain.lowercased() + "\u{1}" + cookie.path
                    + "\u{1}" + cookie.name
            ] = cookie
        }
        let cookies = Array(byIdentity.values)
        guard !cookies.isEmpty, cookies.count <= 1000 else {
            // Nothing verifiable to replay (empty, all expired /
            // off-domain, or over the importer's own cap). An
            // already-usable session in the store is the one
            // proof that makes the pending copy redundant;
            // without it, keep pending and stay blocked.
            let existing = await CookieService.allCookies(
                for: accountID,
                timeout: deadline.timeIntervalSinceNow
            )
            guard CookieService.hasUsableSessionCookie(existing) else {
                return false
            }
            return await deletePendingOffMain(accountID: accountID)
        }

        func isVerified(in storeCookies: [HTTPCookie]) -> Bool {
            let allPresent = cookies.allSatisfy { expected in
                storeCookies.contains {
                    $0.name == expected.name
                        && $0.domain.lowercased() == expected.domain.lowercased()
                        && $0.path == expected.path
                        && $0.value == expected.value
                }
            }
            guard allPresent else { return false }
            // When a usable (root-path muse) session cookie is
            // pending, it must also be usable in the store
            // (unexpired), not merely present. A pending copy
            // holding only a NON-root hatch_sess (older build /
            // cookie import) is verified by the exact read-back
            // above alone (57 P1-1): requiring hasUsable there
            // could never pass and blocked first navigation
            // permanently; exact presence lets pending be
            // deleted and navigation proceed.
            if cookies.contains(where: {
                CookieService.isSessionCookie(
                    name: $0.name, domain: $0.domain,
                    path: $0.path
                )
            }) {
                return CookieService.hasUsableSessionCookie(storeCookies)
            }
            return true
        }

        // Already applied (the persistent store kept the imported
        // session across relaunch): verified by exact read-back,
        // so the pending copy may go without re-injecting. An
        // existing session that does not match pending exactly is
        // NOT treated as proof — pending is injected below and
        // verified, so a different/stale login never causes the
        // imported copy to be discarded unapplied.
        guard deadline.timeIntervalSinceNow > 0.2 else {
            return false
        }
        let existing = await CookieService.allCookies(
            for: accountID,
            timeout: deadline.timeIntervalSinceNow
        )
        if isVerified(in: existing) {
            return await deletePendingOffMain(accountID: accountID)
        }

        // Construct every cookie before injecting any: a cookie
        // that cannot be built fails the whole replay with
        // pending kept, instead of silently skipping it and
        // deleting the copy anyway.
        var httpCookies: [HTTPCookie] = []
        httpCookies.reserveCapacity(cookies.count)
        for archiveCookie in cookies {
            guard let cookie = httpCookie(from: archiveCookie) else {
                return false
            }
            httpCookies.append(cookie)
        }
        // Fail-fast + deadline (69 fake-dead fix): first
        // failed/timed-out write aborts the replay with
        // pending kept, instead of paying 10s per remaining
        // cookie against a wedged store while first
        // navigation waits.
        for cookie in httpCookies {
            let remaining = deadline.timeIntervalSinceNow
            guard remaining > 0.2,
                  await CookieService.setCookie(
                      cookie, for: accountID,
                      timeout: remaining
                  )
            else {
                return false
            }
        }
        guard deadline.timeIntervalSinceNow > 0.2 else {
            return false
        }
        let readBack = await CookieService.allCookies(
            for: accountID,
            timeout: deadline.timeIntervalSinceNow
        )
        guard isVerified(in: readBack) else {
            // Injection did not land (store dropped/rejected a
            // cookie): keep pending for the retry rebuild.
            return false
        }
        // Verified in the store; only now may pending be deleted.
        // A failed delete keeps it and returns false, so the
        // caller stays blocked and the retry re-verifies (exact
        // match above) and retries the delete.
        return await deletePendingOffMain(accountID: accountID)
    }

    @MainActor
    private static func deletePendingOffMain(
        accountID: UUID
    ) async -> Bool {
        // Capped wait (69 fake-dead fix): a stalled Keychain
        // delete must not park the pending chain forever.
        // Timeout = failed delete; pending is treated as
        // kept and the retry re-verifies. If the abandoned
        // delete lands late, the retry sees `.absent`.
        await withDeadline(keychainDeadline, fallback: false) {
            await Task.detached(priority: .userInitiated) {
              keychainSerial(accountID: accountID) {
                // Delete, then re-check: SecItemDelete reporting
                // success (or not-found) is not proof the item is
                // gone if a racing writer re-added it; only a
                // verified notFound lets the caller proceed as if
                // no pending session copy remains. A read failure
                // is likewise not proof of absence.
                guard KeychainHelper.delete(
                    account: accountID.uuidString
                ) else {
                    return false
                }
                if case .notFound = KeychainHelper.loadDetailed(
                    account: accountID.uuidString
                ) {
                    markPendingAbsent(accountID)
                    return true
                }
                return false
              }
            }.value
        }
    }

    /// Returns false when the pending copy could not be removed
    /// (callers deleting an account must surface that instead of
    /// leaving session cookies behind in the Keychain silently).
    /// Runs on the per-account pending chain: a synchronous
    /// delete could land before an in-flight restore/apply
    /// re-saved the pending copy, resurrecting session cookies
    /// for a deleted account after the clear reported success.
    @MainActor
    @discardableResult
    static func clearPendingCookies(
        for accountID: UUID
    ) async -> Bool {
        await enqueuePending(accountID: accountID) {
            await deletePendingOffMain(accountID: accountID)
        }
    }
}
