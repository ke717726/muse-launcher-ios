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

    // MARK: - Export

    @MainActor
    static func export(accounts: [Account], store: AccountStore, password: String) async throws -> ExportResult {
        // Preflight against the importer's own limits (see
        // CredentialArchive.validatePayloadJSON): an export the
        // importer would reject -- too many accounts, oversized
        // proxy/tags/cookies, plaintext over the file cap -- must
        // fail here with a clear error, not produce a file that
        // only fails later on the other device.
        guard accounts.count <= 200 else {
            throw CredentialArchive.ArchiveError.tooLarge
        }
        var archiveAccounts: [CredentialArchive.ArchiveAccount] = []
        var missingLoginNames: [String] = []
        var totalAvatarBytes = 0
        var totalCookies = 0

        for account in accounts {
            let cookies = await CookieService.allCookies(for: account.id)
            var archiveCookies = cookies.compactMap(archiveCookie(from:))
            // Importer caps: <=1000 cookies per account, <=20000
            // total, each value <=16384 chars. Keep the session
            // cookie first so capping can never drop the login
            // state the export exists to carry.
            archiveCookies = archiveCookies.filter { cookie in
                cookie.name.count <= 256 && cookie.value.count <= 16384
                    && cookie.path.count <= 2048
                    && cookie.path.hasPrefix("/") && !cookie.path.contains(";")
                    && !cookie.value.unicodeScalars.contains {
                        CharacterSet.controlCharacters.contains($0)
                    }
                    && cookie.name.allSatisfy {
                        $0.isASCII && ($0.isLetter || $0.isNumber
                            || "!#$%&'*+-.^_`|~".contains($0))
                    }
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
            if archiveCookies.count > cookieBudget {
                archiveCookies = Array(archiveCookies.prefix(max(0, cookieBudget)))
            }
            totalCookies += archiveCookies.count
            let captured = CookieService.hasUsableSessionCookie(cookies)
                && archiveCookies.contains {
                    $0.name == CookieService.sessionCookieName
                }
            if !captured {
                missingLoginNames.append(account.displayName)
            }

            var avatarImage: String?
            var avatarExtension = ""
            if let fileName = account.avatarImageFileName,
               let data = store.avatarImageData(fileName: fileName),
               data.count <= 5 * 1024 * 1024,
               totalAvatarBytes + data.count <= 24 * 1024 * 1024 {
                totalAvatarBytes += data.count
                avatarImage = data.base64EncodedString()
                let ext = (fileName as NSString).pathExtension.lowercased()
                // Importer only accepts these extensions; anything
                // else would make the whole archive unimportable.
                if ["png", "jpg", "jpeg", "bmp", "gif"].contains(ext) {
                    avatarExtension = "." + ext
                } else {
                    avatarImage = nil
                    totalAvatarBytes -= data.count
                }
            }

            let proxyURL = account.proxySettings?.exportURLString(
                password: ProxyCredentialStore.password(for: account.id)
            ) ?? ""
            guard proxyURL.count <= 8192 else {
                throw CredentialArchive.ArchiveError.tooLarge
            }
            archiveAccounts.append(CredentialArchive.ArchiveAccount(
                // Archive name cap is 16 chars: never the full
                // email. Custom name as-is; auto accounts export
                // the email local part / phone truncated.
                name: account.credentialExportName,
                avatar: String(account.avatarText.prefix(2)),
                // Full proxy URL including credentials, recombined from
                // the sanitized endpoint + Keychain password for export.
                proxy: proxyURL,
                forceProxy: account.forceProxy,
                tags: Array(account.tags.prefix(100)).map {
                    String($0.prefix(256))
                },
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
        let payload = try await Task.detached(priority: .userInitiated) {
            try CredentialArchive.decrypt(data: data, password: password)
        }.value
        return payload.accounts.map { archive in
            ImportedAccount(
                archive: archive,
                avatarImageData: archive.avatarImage.flatMap { Data(base64Encoded: $0) }
            )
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
        let now = Date()
        let usable = archiveCookies.filter { cookie in
            if cookie.isSession { return true }
            guard let expires = cookie.expiresUnixSeconds else { return false }
            return Date(timeIntervalSince1970: expires) > now
        }
        guard usable.contains(where: { $0.name == CookieService.sessionCookieName }) else {
            return false
        }

        for archiveCookie in usable {
            if let cookie = httpCookie(from: archiveCookie) {
                await CookieService.setCookie(cookie, for: accountID)
            }
        }

        let readBack = await CookieService.allCookies(for: accountID)
        let verified = CookieService.hasUsableSessionCookie(readBack)
            && usable.allSatisfy { expected in
                readBack.contains {
                    $0.name == expected.name
                        && $0.domain.lowercased() == expected.domain.lowercased()
                        && $0.path == expected.path
                        && $0.value == expected.value
                }
            }

        // Pending copy: session cookies only (persistent ones
        // already survive in the data store; keeping a second
        // Keychain copy of every cookie only widens exposure).
        // A failed pending save/clear is a failed restore: the
        // session would silently vanish on relaunch while the
        // import reported success.
        let sessionCookies = usable.filter(\.isSession)
        if sessionCookies.isEmpty {
            // No session cookie to replay: drop any stale pending
            // copy from an earlier import instead of letting it
            // resurrect a superseded login on first open.
            guard KeychainHelper.delete(account: accountID.uuidString) else {
                return false
            }
        } else if let pendingData = try? JSONEncoder().encode(sessionCookies) {
            guard KeychainHelper.save(
                pendingData, account: accountID.uuidString
            ) else {
                return false
            }
        } else {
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
    /// Returns false when pending data exists but could not be cleared;
    /// the caller should not navigate in that case (replay protection).
    /// @MainActor for the same WebKit threading reason as restoreCookies.
    @MainActor
    static func applyPendingCookies(for accountID: UUID) async -> Bool {
        guard let data = KeychainHelper.load(account: accountID.uuidString) else {
            return true
        }
        guard let decoded = try? JSONDecoder().decode(
            [CredentialArchive.ArchiveCookie].self, from: data
        ) else {
            return KeychainHelper.delete(account: accountID.uuidString)
        }
        // Replay only what pending storage is for: unexpired
        // session cookies on muse domains. Anything else found
        // here (older build stored every cookie, tampered item)
        // is dropped, not injected.
        let now = Date()
        let cookies = Array(decoded.filter { cookie in
            cookie.isSession
                && CookieService.isMuseCookieDomain(cookie.domain)
                && (cookie.expiresUnixSeconds.map {
                    Date(timeIntervalSince1970: $0) > now
                } ?? true)
        }.prefix(1000))
        let existing = await CookieService.allCookies(for: accountID)
        if !CookieService.hasUsableSessionCookie(existing) {
            for archiveCookie in cookies {
                if let cookie = httpCookie(from: archiveCookie) {
                    await CookieService.setCookie(cookie, for: accountID)
                }
            }
        }
        return KeychainHelper.delete(account: accountID.uuidString)
    }

    /// Returns false when the pending copy could not be removed
    /// (callers deleting an account must surface that instead of
    /// leaving session cookies behind in the Keychain silently).
    @discardableResult
    static func clearPendingCookies(for accountID: UUID) -> Bool {
        KeychainHelper.delete(account: accountID.uuidString)
    }
}
