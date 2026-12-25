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
        /// Everything that was trimmed or dropped to fit the
        /// archive limits, by account name. Export must never
        /// silently discard data the user believes is in the
        /// file; the result sheet lists these.
        var warnings: [ExportWarning]
    }

    struct ExportWarning {
        enum Kind {
            case avatarDropped
            case cookiesTrimmed
            case proxyInvalid
            case nameClipped
            case tagsTrimmed
            case identityNotExported
        }
        var kind: Kind
        var names: [String]
    }

    private struct ExportPreparedAccount {
        var account: Account
        var cookies: [CredentialArchive.ArchiveCookie]
        var captured: Bool
        var proxyURL: String
        var cookiesTrimmed: Bool
        var estimatedBytes: Int
    }

    struct ImportedAccount {
        var archive: CredentialArchive.ArchiveAccount
        var avatarImageData: Data?
    }

    enum ExportError: Error {
        /// A valid proxy's password could not be read from the
        /// Keychain. Export fails outright rather than writing
        /// the proxy with an empty password (which would import
        /// as a silently different, unauthenticated proxy).
        case proxyPasswordUnavailable
        /// An exported account was deleted or its proxy/profile
        /// changed while cookies were being captured; the file
        /// would pair stale settings with current credentials.
        case changedDuringExport
    }

    // MARK: - Operation isolation
    //
    // Export cookie capture, import cookie restore and pending
    // replay all touch the same per-account stores/Keychain
    // item. Interleaving them could capture a half-restored
    // session or let a replay delete a pending copy a restore
    // just wrote. One FIFO lock serializes them; a per-account
    // generation, bumped by clearPendingCookies (account
    // deletion), lets an in-flight restore/replay notice the
    // deletion and drop its pending copy instead of
    // resurrecting credentials for a deleted account.
    @MainActor private static var operationOwner: UUID?
    @MainActor private static var operationQueue: [UUID] = []
    @MainActor private static var pendingGenerations: [UUID: Int] = [:]

    // Deliberately concrete (no generic/rethrows/@TaskLocal):
    // 1.5.5(22) crash log FD74313F shows swift_task_dealloc ->
    // swift_Concurrency_fatalError in the generic
    // withOperationLock specialization on iOS 17.1.2 when built
    // with Xcode 26.4 (task-allocator LIFO violation). Keep this
    // lock in plain Bool/UUID form, release explicitly exactly
    // once, and resume each waiter exactly once by removing it
    // on the main actor before resuming. No nested caller needs
    // re-entry: export/restore/apply impls never call the lock.
    @MainActor
    private static func acquireOperationLock() async -> UUID? {
        if Task.isCancelled { return nil }
        let token = UUID()
        if operationOwner == nil, operationQueue.isEmpty {
            operationOwner = token
            return token
        }
        operationQueue.append(token)
        // Bounded queue wait (C-02): a leaked/long owner must
        // not park waiters forever. 90s exceeds the longest
        // legitimate holder (restore 60s + replay 30s budgets
        // are per-operation, queueing behind one is normal).
        let queueDeadline = Date().addingTimeInterval(90)
        while true {
            if Date() >= queueDeadline {
                operationQueue.removeAll { $0 == token }
                return nil
            }
            if Task.isCancelled {
                operationQueue.removeAll { $0 == token }
                return nil
            }
            if operationOwner == nil,
               operationQueue.first == token {
                operationQueue.removeFirst()
                operationOwner = token
                if Task.isCancelled {
                    releaseOperationLock(token)
                    return nil
                }
                return token
            }
            try? await Task.sleep(nanoseconds: 200_000_000)
        }
    }

    /// Completion form for the cold-launch chain: GCD
    /// polling on the main queue, no Swift Task frame.
    /// No cancellation (the launch caller is not
    /// cancellable); FIFO order matches the async form.
    @MainActor
    private static func acquireOperationLock(
        completion: @escaping @MainActor (UUID?) -> Void
    ) {
        let token = UUID()
        if operationOwner == nil, operationQueue.isEmpty {
            operationOwner = token
            completion(token)
            return
        }
        operationQueue.append(token)
        // Bounded wait: a leaked owner must not leave the
        // first page blank forever (build 23 blank page).
        // 0.2s polling also keeps wakeups far below the
        // 150/s resource limit (0.01s was 100/s alone).
        let deadline = Date().addingTimeInterval(10)
        func poll() {
            DispatchQueue.main.asyncAfter(
                deadline: .now() + 0.2
            ) {
                MainActor.assumeIsolated {
                    if operationOwner == nil,
                       operationQueue.first == token {
                        operationQueue.removeFirst()
                        operationOwner = token
                        completion(token)
                    } else if Date() >= deadline {
                        operationQueue.removeAll { $0 == token }
                        completion(nil)
                    } else {
                        poll()
                    }
                }
            }
        }
        poll()
    }

    @MainActor
    private static func releaseOperationLock(_ token: UUID) {
        guard operationOwner == token else { return }
        operationOwner = nil
    }

    @MainActor
    private static func pendingGeneration(for accountID: UUID) -> Int {
        pendingGenerations[accountID] ?? 0
    }

    // MARK: - Export

    @MainActor
    static func export(accounts: [Account], store: AccountStore, password: String) async throws -> ExportResult {
        guard let token = await acquireOperationLock() else {
            throw CancellationError()
        }
        do {
            let result = try await exportImpl(
                accounts: accounts, store: store, password: password
            )
            releaseOperationLock(token)
            return result
        } catch {
            releaseOperationLock(token)
            throw error
        }
    }

    @MainActor
    private static func exportImpl(accounts: [Account], store: AccountStore, password: String) async throws -> ExportResult {
        // Preflight against the importer's own limits (see
        // CredentialArchive.validatePayload): an export the
        // importer would reject -- too many accounts, oversized
        // proxy/tags/cookies, plaintext over the file cap -- must
        // fail here with a clear error, not produce a file that
        // only fails later on the other device.
        guard accounts.count <= 200 else {
            throw CredentialArchive.ArchiveError.tooLarge
        }
        // Main-actor phase: cookie capture (WebKit) and Keychain
        // reads only. Avatar file reads + base64 (up to 24MB)
        // and encryption run detached below.
        var prepared: [ExportPreparedAccount] = []
        var missingLoginNames: [String] = []
        var totalCookies = 0
        // Plaintext budget well under the 64MB file cap, enforced
        // while capturing: cookie values alone (20000 x 16KB)
        // could otherwise build a >300MB payload that only
        // failed after full assembly/encryption.
        let plaintextBudget = 56 * 1024 * 1024
        var totalEstimatedBytes = 0

        for account in accounts {
            let cookies = await CookieService.allCookies(for: account.id)
            // Baseline for the trim warning: muse-domain cookies
            // only (other domains are excluded by design, not
            // "trimmed").
            let museCookieCount = cookies.filter {
                CookieService.isMuseCookieDomain($0.domain)
            }.count
            var archiveCookies = cookies.compactMap(archiveCookie(from:))
            // Importer caps: <=1000 cookies per account, <=20000
            // total, each value <=16384 chars. Keep the session
            // cookie first so capping can never drop the login
            // state the export exists to carry.
            // Mirror every importer rule here: a cookie the
            // importer would reject must be trimmed (and
            // counted in the trim warning), never exported to
            // fail the whole archive on the receiving device.
            archiveCookies = archiveCookies.filter { cookie in
                !cookie.name.isEmpty
                    && cookie.name.count <= 256
                    && cookie.value.count <= 16384
                    && cookie.domain.count <= 253
                    && cookie.path.count <= 2048
                    && cookie.path.hasPrefix("/")
                    && !cookie.path.contains(";")
                    && !cookie.value.unicodeScalars.contains {
                        CharacterSet.controlCharacters.contains($0)
                    }
                    && !cookie.path.unicodeScalars.contains {
                        CharacterSet.controlCharacters.contains($0)
                    }
                    && cookie.name.allSatisfy {
                        $0.isASCII && ($0.isLetter || $0.isNumber
                            || "!#$%&'*+-.^_`|~".contains($0))
                    }
                    && (cookie.isSession
                        ? cookie.expiresUnixSeconds == nil
                        : cookie.expiresUnixSeconds.map {
                            $0.isFinite
                                && $0 >= -62135596800
                                && $0 < 253402300800
                        } ?? false)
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
                    CookieService.cookieIdentity(
                        domain: $0.domain, path: $0.path, name: $0.name
                    )
                ).inserted
            }
            let cookieBudget = min(1000, 20000 - totalCookies)
            if archiveCookies.count > cookieBudget {
                archiveCookies = Array(archiveCookies.prefix(max(0, cookieBudget)))
            }
            // Byte budget: drop lowest-priority cookies (session
            // cookie sorted first) until this account fits the
            // remaining plaintext budget.
            func estimatedBytes(
                _ list: [CredentialArchive.ArchiveCookie]
            ) -> Int {
                1024 + account.name.utf8.count
                    + account.avatarText.utf8.count
                    + account.tags.reduce(0) { $0 + $1.utf8.count + 8 }
                    + list.reduce(0) {
                        $0 + 256 + $1.name.utf8.count
                            + $1.value.utf8.count
                            + $1.domain.utf8.count
                            + $1.path.utf8.count
                    }
            }
            // Single cumulative pass (the old loop re-estimated
            // the whole list per dropped cookie: O(n^2)).
            // Session cookie is first and always kept.
            var byteTrimmed = false
            if archiveCookies.count > 1 {
                let base = estimatedBytes([])
                var running = totalEstimatedBytes + base
                var keep = 0
                for cookie in archiveCookies {
                    let cost = 256 + cookie.name.utf8.count
                        + cookie.value.utf8.count
                        + cookie.domain.utf8.count
                        + cookie.path.utf8.count
                    if keep > 0, running + cost > plaintextBudget {
                        byteTrimmed = true
                        break
                    }
                    running += cost
                    keep += 1
                }
                if keep < archiveCookies.count {
                    byteTrimmed = true
                    archiveCookies = Array(
                        archiveCookies.prefix(max(1, keep))
                    )
                }
            }
            totalCookies += archiveCookies.count
            let captured = CookieService.hasUsableSessionCookie(cookies)
                && archiveCookies.contains {
                    $0.name == CookieService.sessionCookieName
                }
            if !captured {
                missingLoginNames.append(account.displayName)
            }
            // An invalid retained proxy exports as empty (never
            // a garbage endpoint, never its password paired with
            // a placeholder host) and is reported by name;
            // forceProxy still travels so import stays
            // fail-closed.
            let proxyURL: String
            if let settings = account.proxySettings, settings.isValid {
                guard let password = ProxyCredentialStore
                    .passwordState(for: account.id).passwordValue else {
                    throw ExportError.proxyPasswordUnavailable
                }
                proxyURL = settings.exportURLString(password: password)
            } else {
                proxyURL = ""
            }
            guard proxyURL.count <= 8192 else {
                throw CredentialArchive.ArchiveError.tooLarge
            }
            let accountEstimate = estimatedBytes(
                captured ? archiveCookies : []
            ) + proxyURL.utf8.count
            guard totalEstimatedBytes + accountEstimate
                    <= plaintextBudget else {
                throw CredentialArchive.ArchiveError.tooLarge
            }
            totalEstimatedBytes += accountEstimate
            prepared.append(ExportPreparedAccount(
                account: account,
                cookies: captured ? archiveCookies : [],
                captured: captured,
                proxyURL: proxyURL,
                cookiesTrimmed: captured
                    && (archiveCookies.count < museCookieCount
                        || byteTrimmed),
                estimatedBytes: accountEstimate
            ))
        }

        // Revalidate against the live store: an account deleted
        // or edited during capture must not export stale
        // settings paired with current cookies/password. The
        // password itself is part of the check: a password-only
        // edit leaves `proxySettings` untouched, so comparing
        // settings alone paired the old password with the newly
        // captured cookies. Rebuilding the export URL from the
        // live Keychain password and comparing it with the
        // captured one is the password fingerprint check (no
        // extra copy of the password is stored for it).
        func revalidatePrepared() throws {
            for item in prepared {
                guard let current = store.accounts.first(
                    where: { $0.id == item.account.id }
                ), current.proxySettings == item.account.proxySettings,
                   current.forceProxy == item.account.forceProxy,
                   current.name == item.account.name,
                   current.nameIsCustom == item.account.nameIsCustom,
                   current.avatarText == item.account.avatarText,
                   current.tags == item.account.tags,
                   current.avatarImageFileName
                       == item.account.avatarImageFileName else {
                    throw ExportError.changedDuringExport
                }
                if let settings = current.proxySettings,
                   settings.isValid {
                    guard let password = ProxyCredentialStore
                        .passwordState(for: current.id)
                        .passwordValue else {
                        throw ExportError.proxyPasswordUnavailable
                    }
                    guard settings.exportURLString(
                        password: password
                    ) == item.proxyURL else {
                        throw ExportError.changedDuringExport
                    }
                } else {
                    guard item.proxyURL.isEmpty else {
                        throw ExportError.changedDuringExport
                    }
                }
            }
        }
        try revalidatePrepared()
        let avatarsDirectory = store.avatarDirectoryURL
        let preparedEstimatedBytes = totalEstimatedBytes
        let formatter = ISO8601DateFormatter()
        formatter.formatOptions = [.withInternetDateTime]
        let createdUtc = formatter.string(from: Date())
        // Detached phase: avatar reads/base64, archive assembly,
        // PBKDF2 + AES-GCM. Nothing here touches WebKit or the
        // main actor.
        let assembled: (data: Data, warnings: [ExportWarning]) =
            try await Task.detached(priority: .userInitiated) {
                var archiveAccounts: [CredentialArchive.ArchiveAccount] = []
                var avatarDropped: [String] = []
                var cookiesTrimmed: [String] = []
                var proxyInvalid: [String] = []
                var nameClipped: [String] = []
                var tagsTrimmed: [String] = []
                var identityNotExported: [String] = []
                var totalAvatarBytes = 0
                var estimatedBytes = preparedEstimatedBytes
                for item in prepared {
                    let account = item.account
                    if item.cookiesTrimmed {
                        cookiesTrimmed.append(account.displayName)
                    }
                    if account.hasInvalidProxy {
                        proxyInvalid.append(account.displayName)
                    }
                    if (account.nameIsCustom && account.name.count > 16)
                        || account.avatarText.count > 2 {
                        nameClipped.append(account.displayName)
                    }
                    // The archive format has no identity
                    // field (Windows-compatible strict keys):
                    // the detected email/phone does not travel
                    // and is re-detected after import. Say so
                    // instead of a silent round-trip loss.
                    if let identity = account.identity,
                       !identity.isEmpty {
                        identityNotExported.append(account.displayName)
                    }
                    if account.tags.count > 100
                        || account.tags.contains(where: {
                            $0.count > 256
                        }) {
                        tagsTrimmed.append(account.displayName)
                    }
                    var avatarImage: String?
                    var avatarExtension = ""
                    if let fileName = account.avatarImageFileName {
                        let url = avatarsDirectory.appendingPathComponent(
                            (fileName as NSString).lastPathComponent
                        )
                        // Bounded read: stat-then-read could
                        // load a replaced oversized file whole.
                        let data = AccountStore.boundedRead(
                            url, limit: 5 * 1024 * 1024
                        ).flatMap { $0.isEmpty ? nil : $0 }
                        let ext = (fileName as NSString)
                            .pathExtension.lowercased()
                        let base64Bytes = (data?.count ?? 0) * 4 / 3 + 8
                        if let data, data.count <= 5 * 1024 * 1024,
                           totalAvatarBytes + data.count
                               <= 24 * 1024 * 1024,
                           estimatedBytes + base64Bytes
                               <= 60 * 1024 * 1024,
                           ["png", "jpg", "jpeg", "bmp", "gif"]
                               .contains(ext) {
                            totalAvatarBytes += data.count
                            estimatedBytes += base64Bytes
                            avatarImage = data.base64EncodedString()
                            avatarExtension = "." + ext
                        } else {
                            // Missing/oversized/unsupported avatar
                            // or the 24MB total budget ran out:
                            // reported, never silent.
                            avatarDropped.append(account.displayName)
                        }
                    }
                    archiveAccounts.append(CredentialArchive.ArchiveAccount(
                        // Archive name cap is 16 chars: never the
                        // full email (see credentialExportName).
                        name: cleanedExportText(
                            account.credentialExportName
                        ),
                        avatar: cleanedExportText(
                            String(account.avatarText.prefix(2))
                        ),
                        // Full proxy URL including credentials,
                        // recombined from the sanitized endpoint
                        // + Keychain password for export.
                        proxy: item.proxyURL,
                        // Preserve fail-closed across the
                        // round trip even when the invalid
                        // proxy itself could not be exported.
                        forceProxy: account.forceProxy
                            || account.hasInvalidProxy,
                        tags: Array(account.tags.prefix(100)).map {
                            cleanedExportText(String($0.prefix(256)))
                        },
                        avatarImage: avatarImage,
                        avatarExtension: avatarExtension,
                        cookiesCaptured: item.captured,
                        cookies: item.cookies
                    ))
                }
                let payload = CredentialArchive.Payload(
                    version: 1,
                    createdUtc: createdUtc,
                    accounts: archiveAccounts
                )
                let data = try CredentialArchive.encrypt(
                    payload: payload, password: password
                )
                var warnings: [ExportWarning] = []
                if !avatarDropped.isEmpty {
                    warnings.append(ExportWarning(
                        kind: .avatarDropped, names: avatarDropped
                    ))
                }
                if !cookiesTrimmed.isEmpty {
                    warnings.append(ExportWarning(
                        kind: .cookiesTrimmed, names: cookiesTrimmed
                    ))
                }
                if !proxyInvalid.isEmpty {
                    warnings.append(ExportWarning(
                        kind: .proxyInvalid, names: proxyInvalid
                    ))
                }
                if !nameClipped.isEmpty {
                    warnings.append(ExportWarning(
                        kind: .nameClipped, names: nameClipped
                    ))
                }
                if !tagsTrimmed.isEmpty {
                    warnings.append(ExportWarning(
                        kind: .tagsTrimmed, names: tagsTrimmed
                    ))
                }
                if !identityNotExported.isEmpty {
                    warnings.append(ExportWarning(
                        kind: .identityNotExported,
                        names: identityNotExported
                    ))
                }
                return (data: data, warnings: warnings)
            }.value
        guard assembled.data.count <= CredentialArchive.maxFileLength else {
            throw CredentialArchive.ArchiveError.tooLarge
        }

        // The detached assembly/encryption phase is long enough
        // for an edit (including a password-only edit) to land
        // in between: repeat the full revalidation, password
        // fingerprint included, before handing out the file.
        try revalidatePrepared()
        let dayFormatter = DateFormatter()
        dayFormatter.dateFormat = "yyyyMMdd"
        dayFormatter.locale = Locale(identifier: "en_US_POSIX")
        return ExportResult(
            data: assembled.data,
            fileName: "Muse-accounts-\(dayFormatter.string(from: Date())).musecred",
            missingLoginNames: missingLoginNames,
            warnings: assembled.warnings
        )
    }

    /// Importer rejects control characters in name/avatar/
    /// tags; strip them at export instead of failing the
    /// whole archive for one account's stray newline.
    private static func cleanedExportText(_ text: String) -> String {
        String(text.unicodeScalars.filter {
            !CharacterSet.controlCharacters.contains($0)
        })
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
        // Decrypt and base64-decode avatars (up to ~48MB total)
        // detached; the caller is on the main actor.
        try await Task.detached(priority: .userInitiated) {
            let payload = try CredentialArchive.decrypt(
                data: data, password: password
            )
            var totalAvatarBytes = 0
            return try payload.accounts.map { item in
                var archive = item
                let imageData = archive.avatarImage.flatMap {
                    Data(base64Encoded: $0)
                }
                // Release the base64 string once decoded: keeping
                // both pinned ~1.75x the avatar bytes for the
                // whole import.
                archive.avatarImage = nil
                totalAvatarBytes += imageData?.count ?? 0
                guard totalAvatarBytes <= 48 * 1024 * 1024 else {
                    throw CredentialArchive.ArchiveError.tooLarge
                }
                return ImportedAccount(
                    archive: archive,
                    avatarImageData: imageData
                )
            }
        }.value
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
        guard let token = await acquireOperationLock() else {
            return false
        }
        let result = await restoreCookiesImpl(
            archiveCookies, for: accountID
        )
        releaseOperationLock(token)
        return result
    }

    /// Cookies kept as the Keychain pending copy: session
    /// cookies (the persistent store may drop them across a
    /// relaunch) plus the login cookie itself even when
    /// persistent, so a kill between the account commit and
    /// cookie injection still replays the sign-in on first
    /// open instead of stranding an imported-but-logged-out
    /// account. Other persistent cookies survive in the data
    /// store; a second Keychain copy only widens exposure.
    private static func pendingSubset(
        of usable: [CredentialArchive.ArchiveCookie]
    ) -> [CredentialArchive.ArchiveCookie] {
        usable.filter {
            $0.isSession
                || $0.name == CookieService.sessionCookieName
        }
    }

    private static func usableCookies(
        from archiveCookies: [CredentialArchive.ArchiveCookie]
    ) -> [CredentialArchive.ArchiveCookie] {
        let now = Date()
        return archiveCookies.filter { cookie in
            guard CookieService.isMuseCookieDomain(cookie.domain)
            else { return false }
            if cookie.isSession { return true }
            guard let expires = cookie.expiresUnixSeconds else {
                return false
            }
            return Date(timeIntervalSince1970: expires) > now
        }
    }

    /// Saves the pending copy during import preparation,
    /// before the account commit: the import is then atomic
    /// across a kill at any point after the commit (first
    /// open replays pending), and a pending-save failure
    /// aborts the import before anything is published
    /// instead of reporting a login that vanishes on
    /// relaunch. Callable from detached preparation; the
    /// caller registers the account ID against the orphan
    /// sweep before calling.
    static func savePendingCookiesForImport(
        _ archiveCookies: [CredentialArchive.ArchiveCookie],
        for accountID: UUID
    ) -> Bool {
        let pending = pendingSubset(
            of: usableCookies(from: archiveCookies)
        )
        if pending.isEmpty {
            return KeychainHelper.delete(
                account: accountID.uuidString
            )
        }
        guard let data = try? JSONEncoder().encode(pending) else {
            return false
        }
        return KeychainHelper.save(
            data, account: accountID.uuidString
        )
    }

    /// Rollback counterpart of savePendingCookiesForImport.
    @discardableResult
    static func discardPendingCookiesForImport(
        for accountID: UUID
    ) -> Bool {
        KeychainHelper.delete(account: accountID.uuidString)
    }

    @MainActor
    private static func restoreCookiesImpl(
        _ archiveCookies: [CredentialArchive.ArchiveCookie],
        for accountID: UUID
    ) async -> Bool {
        let generation = pendingGeneration(for: accountID)
        let usable = usableCookies(from: archiveCookies)
        guard usable.contains(where: { $0.name == CookieService.sessionCookieName }) else {
            return false
        }
        // Construct every cookie before injecting any: an
        // unbuildable cookie fails the restore cleanly
        // instead of half-injecting the set.
        var httpCookies: [HTTPCookie] = []
        httpCookies.reserveCapacity(usable.count)
        for archiveCookie in usable {
            guard let cookie = httpCookie(from: archiveCookie) else {
                return false
            }
            httpCookies.append(cookie)
        }
        // Pending copy BEFORE injection (it is normally
        // already saved by import preparation; re-saving is
        // idempotent): a failed save fails the restore
        // without touching the store, and a kill during
        // injection leaves a replayable copy.
        guard pendingGeneration(for: accountID) == generation,
              savePendingCookiesForImport(
                  archiveCookies, for: accountID
              ) else {
            return false
        }
        // One total deadline for the whole batch (P1-2):
        // per-cookie 15s caps alone stall a wedged store
        // for cookies x 15s. Expiry fails the restore;
        // the pending copy stays for replay.
        let batchDeadline = Date().addingTimeInterval(60)
        for cookie in httpCookies {
            // Account deleted mid-injection: stop before
            // writing another cookie into a store deletion
            // is removing, and queue a (re-)removal for
            // anything already written.
            guard pendingGeneration(for: accountID) == generation
            else {
                _ = KeychainHelper.delete(
                    account: accountID.uuidString
                )
                CookieService.enqueueWebsiteDataDeletion(accountID)
                return false
            }
            let remaining = batchDeadline.timeIntervalSinceNow
            guard remaining > 0,
                  await CookieService.setCookie(
                      cookie, for: accountID,
                      timeout: min(15, remaining)
                  ) else {
                return false
            }
        }
        guard pendingGeneration(for: accountID) == generation
        else {
            _ = KeychainHelper.delete(account: accountID.uuidString)
            CookieService.enqueueWebsiteDataDeletion(accountID)
            return false
        }

        let readRemaining = batchDeadline.timeIntervalSinceNow
        guard readRemaining > 0 else { return false }
        let readBack = await CookieService.allCookies(
            for: accountID, timeout: min(15, readRemaining)
        )
        let verified = CookieService.hasUsableSessionCookie(readBack)
            && usable.allSatisfy { expected in
                readBack.contains {
                    $0.value == expected.value
                        && CookieService.cookieIdentity(
                            domain: $0.domain, path: $0.path,
                            name: $0.name
                        ) == CookieService.cookieIdentity(
                            domain: expected.domain,
                            path: expected.path,
                            name: expected.name
                        )
                }
            }
        // Account deleted (pending cleared) while injecting:
        // drop any pending copy instead of resurrecting it.
        guard pendingGeneration(for: accountID) == generation else {
            _ = KeychainHelper.delete(account: accountID.uuidString)
            CookieService.enqueueWebsiteDataDeletion(accountID)
            return false
        }
        return verified
    }

    static func httpCookie(from archive: CredentialArchive.ArchiveCookie) -> HTTPCookie? {
        var properties: [HTTPCookiePropertyKey: Any] = [
            .name: archive.name,
            .value: archive.value,
            .domain: archive.domain,
            .path: archive.path,
            .sameSitePolicy: archive.sameSite
        ]
        if archive.isSecure {
            properties[.secure] = "TRUE"
        }
        if archive.isHttpOnly {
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
        guard let token = await acquireOperationLock() else {
            return false
        }
        let result = await applyPendingCookiesImpl(for: accountID)
        releaseOperationLock(token)
        return result
    }

    @MainActor
    private static func applyPendingCookiesImpl(for accountID: UUID) async -> Bool {
        let generation = pendingGeneration(for: accountID)
        // A failed Keychain read is not "nothing pending":
        // returning true here would let the caller navigate
        // without replaying the imported session (and the
        // pending copy would be stranded). Only a provably
        // absent item means there is nothing to replay.
        let data: Data
        switch KeychainHelper.loadResult(account: accountID.uuidString) {
        case .notFound:
            return true
        case .failed:
            return false
        case .found(let found):
            data = found
        }
        guard let decoded = try? JSONDecoder().decode(
            [CredentialArchive.ArchiveCookie].self, from: data
        ) else {
            // Undecodable is not proof the login is gone: a
            // future build may read what this one cannot. Keep
            // the only copy and stay blocked rather than delete.
            return false
        }
        // Replay only what pending storage is for: unexpired
        // session cookies (plus the login cookie even when
        // persistent, see pendingSubset) on muse domains.
        // Anything else found here (older build stored every
        // cookie, tampered item) is not injected — but its
        // presence means the pending copy cannot be verified
        // as applied, so it is kept.
        let now = Date()
        let filtered = decoded.filter { cookie in
            (cookie.isSession
                || cookie.name == CookieService.sessionCookieName)
                && CookieService.isMuseCookieDomain(cookie.domain)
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
                CookieService.cookieIdentity(
                    domain: cookie.domain, path: cookie.path,
                    name: cookie.name
                )
            ] = cookie
        }
        let cookies = Array(byIdentity.values)
        guard !cookies.isEmpty, cookies.count <= 1000 else {
            // Nothing verifiable to replay (empty, all expired /
            // off-domain, or over the importer's own cap). An
            // already-usable session in the store is the one
            // proof that makes the pending copy redundant;
            // without it, keep pending and stay blocked.
            let existing = await CookieService.allCookies(for: accountID)
            guard CookieService.hasUsableSessionCookie(existing) else {
                return false
            }
            return KeychainHelper.delete(account: accountID.uuidString)
        }

        func isVerified(in storeCookies: [HTTPCookie]) -> Bool {
            let allPresent = cookies.allSatisfy { expected in
                storeCookies.contains {
                    $0.value == expected.value
                        && CookieService.cookieIdentity(
                            domain: $0.domain, path: $0.path,
                            name: $0.name
                        ) == CookieService.cookieIdentity(
                            domain: expected.domain,
                            path: expected.path,
                            name: expected.name
                        )
                }
            }
            guard allPresent else { return false }
            // When the session cookie itself is pending, it must
            // also be usable (right domain, unexpired), not
            // merely present.
            if cookies.contains(where: {
                $0.name == CookieService.sessionCookieName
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
        let existing = await CookieService.allCookies(for: accountID)
        if isVerified(in: existing) {
            return KeychainHelper.delete(account: accountID.uuidString)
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
        let batchDeadline = Date().addingTimeInterval(30)
        for cookie in httpCookies {
            guard pendingGeneration(for: accountID) == generation
            else {
                _ = KeychainHelper.delete(
                    account: accountID.uuidString
                )
                CookieService.enqueueWebsiteDataDeletion(accountID)
                return false
            }
            let remaining = batchDeadline.timeIntervalSinceNow
            guard remaining > 0,
                  await CookieService.setCookie(
                      cookie, for: accountID,
                      timeout: min(15, remaining)
                  ) else {
                return false
            }
        }
        guard pendingGeneration(for: accountID) == generation
        else {
            _ = KeychainHelper.delete(account: accountID.uuidString)
            CookieService.enqueueWebsiteDataDeletion(accountID)
            return false
        }
        let readRemaining = batchDeadline.timeIntervalSinceNow
        guard readRemaining > 0 else { return false }
        let readBack = await CookieService.allCookies(
            for: accountID, timeout: min(15, readRemaining)
        )
        guard isVerified(in: readBack) else {
            // Injection did not land (store dropped/rejected a
            // cookie): keep pending for the retry rebuild.
            return false
        }
        guard pendingGeneration(for: accountID) == generation else {
            _ = KeychainHelper.delete(account: accountID.uuidString)
            CookieService.enqueueWebsiteDataDeletion(accountID)
            return false
        }
        // Verified in the store; only now may pending be deleted.
        // A failed delete keeps it and returns false, so the
        // caller stays blocked and the retry re-verifies (exact
        // match above) and retries the delete.
        return KeychainHelper.delete(account: accountID.uuidString)
    }

    /// True only when Keychain positively reports no pending
    /// record: first navigation may then skip the operation
    /// lock entirely (1.5.4 direct path). A failed read is
    /// NOT "no pending" and must go through the gate.
    @MainActor
    static func hasNoPendingCookies(for accountID: UUID) -> Bool {
        if case .notFound = KeychainHelper.loadResult(
            account: accountID.uuidString
        ) { return true }
        return false
    }

    /// Completion form for first navigation (cold-launch
    /// chain, P1-1): GCD + callbacks only, no Swift Task
    /// frame. Same semantics and 30s total batch deadline
    /// (P1-2) as the async form; completion exactly once
    /// on the main actor.
    @MainActor
    static func applyPendingCookies(
        for accountID: UUID,
        completion: @escaping @MainActor (Bool) -> Void
    ) {
        acquireOperationLock { token in
            guard let token else {
                completion(false)
                return
            }
            applyPendingCookiesImpl(
                for: accountID
            ) { result in
                releaseOperationLock(token)
                completion(result)
            }
        }
    }

    @MainActor
    private static func applyPendingCookiesImpl(
        for accountID: UUID,
        completion: @escaping @MainActor (Bool) -> Void
    ) {
        let deadline = Date().addingTimeInterval(30)
        func remaining() -> TimeInterval {
            deadline.timeIntervalSinceNow
        }
        let generation = pendingGeneration(for: accountID)
        let data: Data
        switch KeychainHelper.loadResult(account: accountID.uuidString) {
        case .notFound:
            completion(true)
            return
        case .failed:
            completion(false)
            return
        case .found(let found):
            data = found
        }
        guard let decoded = try? JSONDecoder().decode(
            [CredentialArchive.ArchiveCookie].self, from: data
        ) else {
            completion(false)
            return
        }
        let now = Date()
        let filtered = decoded.filter { cookie in
            (cookie.isSession
                || cookie.name == CookieService.sessionCookieName)
                && CookieService.isMuseCookieDomain(cookie.domain)
                && (cookie.expiresUnixSeconds.map {
                    Date(timeIntervalSince1970: $0) > now
                } ?? true)
        }
        var byIdentity: [String: CredentialArchive.ArchiveCookie] = [:]
        for cookie in filtered {
            byIdentity[
                CookieService.cookieIdentity(
                    domain: cookie.domain, path: cookie.path,
                    name: cookie.name
                )
            ] = cookie
        }
        let cookies = Array(byIdentity.values)
        func isVerified(in storeCookies: [HTTPCookie]) -> Bool {
            let allPresent = cookies.allSatisfy { expected in
                storeCookies.contains {
                    $0.value == expected.value
                        && CookieService.cookieIdentity(
                            domain: $0.domain, path: $0.path,
                            name: $0.name
                        ) == CookieService.cookieIdentity(
                            domain: expected.domain,
                            path: expected.path,
                            name: expected.name
                        )
                }
            }
            guard allPresent else { return false }
            if cookies.contains(where: {
                $0.name == CookieService.sessionCookieName
            }) {
                return CookieService.hasUsableSessionCookie(storeCookies)
            }
            return true
        }
        guard !cookies.isEmpty, cookies.count <= 1000 else {
            guard remaining() > 0 else {
                completion(false)
                return
            }
            CookieService.allCookies(
                for: accountID, timeout: min(15, remaining())
            ) { existing in
                guard CookieService.hasUsableSessionCookie(existing)
                else {
                    completion(false)
                    return
                }
                completion(KeychainHelper.delete(
                    account: accountID.uuidString
                ))
            }
            return
        }
        guard remaining() > 0 else {
            completion(false)
            return
        }
        CookieService.allCookies(
            for: accountID, timeout: min(15, remaining())
        ) { existing in
            if isVerified(in: existing) {
                completion(KeychainHelper.delete(
                    account: accountID.uuidString
                ))
                return
            }
            var httpCookies: [HTTPCookie] = []
            httpCookies.reserveCapacity(cookies.count)
            for archiveCookie in cookies {
                guard let cookie = httpCookie(from: archiveCookie)
                else {
                    completion(false)
                    return
                }
                httpCookies.append(cookie)
            }
            guard remaining() > 0 else {
                completion(false)
                return
            }
            CookieService.setCookies(
                httpCookies, for: accountID,
                totalTimeout: remaining(),
                shouldContinue: {
                    pendingGeneration(for: accountID) == generation
                }
            ) { ok in
                guard pendingGeneration(for: accountID) == generation
                else {
                    _ = KeychainHelper.delete(
                        account: accountID.uuidString
                    )
                    CookieService.enqueueWebsiteDataDeletion(accountID)
                    completion(false)
                    return
                }
                guard ok, remaining() > 0 else {
                    completion(false)
                    return
                }
                CookieService.allCookies(
                    for: accountID, timeout: min(15, remaining())
                ) { readBack in
                    guard isVerified(in: readBack),
                          pendingGeneration(for: accountID) == generation
                    else {
                        completion(false)
                        return
                    }
                    completion(KeychainHelper.delete(
                        account: accountID.uuidString
                    ))
                }
            }
        }
    }

    /// Returns false when the pending copy could not be removed
    /// (callers deleting an account must surface that instead of
    /// leaving session cookies behind in the Keychain silently).
    @MainActor
    @discardableResult
    static func clearPendingCookies(for accountID: UUID) -> Bool {
        pendingGenerations[accountID] =
            pendingGeneration(for: accountID) + 1
        return KeychainHelper.delete(account: accountID.uuidString)
    }
}
