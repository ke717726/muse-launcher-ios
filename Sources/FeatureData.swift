// FeatureData.swift — cookie import/backup, drafts, bookmarks.

import Foundation
import SwiftUI
import UIKit
import UniformTypeIdentifiers

// MARK: - Localized text

/// All fd_* keys live in the central L10n table
/// (Localization.swift); the former in-file duplicate table
/// was removed in 1.5.7 (50) -- it could only drift.
func fdText(_ key: String, _ language: LanguageMode) -> String {
    L10n.text(key, language: language)
}

/// Per-element lossy decode (56 P2-19): one damaged draft/
/// bookmark skips only itself instead of emptying the list.
struct LossyElement<T: Decodable>: Decodable {
    var value: T?
    init(from decoder: Decoder) throws {
        value = try? T(from: decoder)
    }
}

/// Archives unreadable bytes once under `<key>.corrupt`.
/// Returns true when an archive copy exists afterwards.
@discardableResult
func archiveCorruptDefaults(_ data: Data, key: String) -> Bool {
    let corruptKey = key + ".corrupt"
    if UserDefaults.standard.data(forKey: corruptKey) != nil {
        return true
    }
    UserDefaults.standard.set(
        Data(data.prefix(1_000_000)), forKey: corruptKey
    )
    return UserDefaults.standard.data(forKey: corruptKey) != nil
}

// MARK: - A4: Cookie multi-format import parser

/// Parses the three shapes desktop tools produce into [HTTPCookie]:
///   1. JSON array — Cookie-Editor / EditThisCookie / A5 backup entries
///      (also a {"cookies": [...]} wrapper). Key aliases accepted:
///      expirationDate/expires, isSecure/secure, isHttpOnly/httpOnly,
///      hostOnly, session, sameSite.
///   2. Netscape cookies.txt — tab-separated 7 fields, `#HttpOnly_`
///      prefix honoured, `#` comments skipped, expires 0 = session.
///   3. Raw Cookie header — `Cookie: a=b; c=d`, bare `a=b; c=d`, and
///      Set-Cookie lines (Domain/Path/Expires/Max-Age/Secure/HttpOnly/
///      SameSite attributes honoured). Header pairs carry no domain,
///      so `Options.defaultDomain` applies.
/// Pure value parsing (no WebKit store access), safe off the main actor;
/// applying the result is CookieImportService (main actor).
enum CookieImportParser {
    enum Format: String, Equatable {
        case jsonArray
        case netscape
        case cookieHeader

        var l10nKey: String {
            switch self {
            case .jsonArray: return "fd_cookie_format_json"
            case .netscape: return "fd_cookie_format_netscape"
            case .cookieHeader: return "fd_cookie_format_header"
            }
        }
    }

    struct Options {
        /// Domain for header pairs / JSON entries without one.
        var defaultDomain: String = ".muse.ai"
        /// This app only browses muse.ai; dropping foreign domains by
        /// default keeps a whole-browser export from planting unrelated
        /// cookies in an account store. Turn off only deliberately.
        var restrictToMuseDomain: Bool = true
        var dropExpired: Bool = true
        /// Matches the credential importer's per-account cap.
        var maxCookies: Int = 1000
        /// Raw-record cap applied DURING record extraction, not
        /// after: a 4MB input can encode ~100k tiny records,
        /// and materializing/validating all of them to keep
        /// 1000 was the parse-time hang. Excess counts as
        /// skipped.
        var maxRawRecords: Int = 5000
        /// Input size cap; a cookie export is never legitimately bigger.
        var maxInputBytes: Int = 4 * 1024 * 1024
    }

    struct Result {
        var format: Format
        var cookies: [HTTPCookie]
        /// Entries dropped: invalid, expired, off-domain, over cap.
        var skipped: Int
        var hasSessionCookie: Bool {
            // Root-path muse only (57 P1-1), same predicate as
            // login state / restore / pending replay.
            cookies.contains(where: CookieService.isSessionCookie)
        }
    }

    enum ParseError: Error, Equatable {
        case empty
        case tooLarge
        case unrecognized
        case noValidCookies(skipped: Int)
    }

    /// Auto-detecting entry point. Throws only when nothing usable was
    /// found; partial success returns cookies plus the skipped count.
    static func parse(
        _ text: String, options: Options = Options()
    ) throws -> Result {
        guard text.utf8.count <= options.maxInputBytes else {
            throw ParseError.tooLarge
        }
        var body = text
        if body.hasPrefix("\u{FEFF}") { body.removeFirst() }
        let trimmed = body.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { throw ParseError.empty }

        let format: Format
        let extracted: (records: [RawRecord], overflow: Int)
        if trimmed.hasPrefix("[") || trimmed.hasPrefix("{") {
            format = .jsonArray
            extracted = try parseJSONRecords(
                trimmed, maxRecords: options.maxRawRecords
            )
        } else if looksLikeNetscape(trimmed) {
            format = .netscape
            extracted = parseNetscapeRecords(
                trimmed, maxRecords: options.maxRawRecords
            )
        } else {
            format = .cookieHeader
            extracted = parseHeaderRecords(
                trimmed, maxRecords: options.maxRawRecords
            )
        }
        guard !extracted.records.isEmpty else {
            throw ParseError.unrecognized
        }
        let result = build(
            records: extracted.records, overflow: extracted.overflow,
            format: format, options: options
        )
        guard !result.cookies.isEmpty else {
            throw ParseError.noValidCookies(skipped: result.skipped)
        }
        return result
    }

    static func parse(
        data: Data, options: Options = Options()
    ) throws -> Result {
        guard data.count <= options.maxInputBytes else {
            throw ParseError.tooLarge
        }
        let text = String(data: data, encoding: .utf8)
            ?? String(data: data, encoding: .utf16)
        guard let text else { throw ParseError.unrecognized }
        return try parse(text, options: options)
    }

    // MARK: Raw record + validation/build

    private struct RawRecord {
        var name: String
        var value: String
        var domain: String?
        var path: String?
        var expires: Date?
        var isSession: Bool = false
        var secure: Bool = false
        var httpOnly: Bool = false
        var sameSite: String?
    }

    private static func build(
        records: [RawRecord], overflow: Int = 0,
        format: Format, options: Options
    ) -> Result {
        let now = Date()
        var skipped = overflow
        var order: [String] = []
        var byIdentity: [String: HTTPCookie] = [:]
        for record in records {
            guard let cookie = makeCookie(
                record, options: options, now: now
            ) else {
                skipped += 1
                continue
            }
            // One cookie per identity in a store; last copy wins,
            // first position kept (stable preview order).
            let identity = cookie.domain.lowercased() + "\u{1}"
                + cookie.path + "\u{1}" + cookie.name
            if byIdentity[identity] == nil { order.append(identity) }
            byIdentity[identity] = cookie
        }
        var cookies = order.compactMap { byIdentity[$0] }
        if cookies.count > options.maxCookies {
            // Session cookie first so capping never drops the login.
            let session = cookies.filter {
                $0.name == CookieService.sessionCookieName
            }
            let rest = cookies.filter {
                $0.name != CookieService.sessionCookieName
            }
            let capped = Array((session + rest).prefix(
                max(0, options.maxCookies)
            ))
            skipped += cookies.count - capped.count
            cookies = capped
        }
        return Result(format: format, cookies: cookies, skipped: skipped)
    }

    private static func makeCookie(
        _ record: RawRecord, options: Options, now: Date
    ) -> HTTPCookie? {
        // Name: RFC 6265 token, same rule as the credential importer.
        let name = record.name.trimmingCharacters(in: .whitespaces)
        guard !name.isEmpty, name.count <= 256,
              name.allSatisfy({
                  $0.isASCII && ($0.isLetter || $0.isNumber
                      || "!#$%&'*+-.^_`|~".contains($0))
              }) else { return nil }

        var value = record.value.trimmingCharacters(in: .whitespaces)
        if value.count >= 2, value.hasPrefix("\""), value.hasSuffix("\"") {
            value = String(value.dropFirst().dropLast())
        }
        guard value.count <= 16384,
              !value.contains(";"),
              !value.unicodeScalars.contains(where: {
                  CharacterSet.controlCharacters.contains($0)
              }) else { return nil }

        guard let domain = normalizedDomain(
            record.domain ?? options.defaultDomain
        ) else { return nil }
        if options.restrictToMuseDomain,
           !CookieService.isMuseCookieDomain(domain) {
            return nil
        }

        var path = (record.path ?? "/")
            .trimmingCharacters(in: .whitespaces)
        if path.isEmpty { path = "/" }
        guard path.hasPrefix("/"), path.count <= 2048,
              !path.contains(";"),
              !path.unicodeScalars.contains(where: {
                  CharacterSet.controlCharacters.contains($0)
                      || $0 == " "
              }) else { return nil }

        var expires = record.isSession ? nil : record.expires
        if let expiry = expires, expiry <= now {
            if options.dropExpired { return nil }
            expires = expiry
        }

        // Do not invent attributes the source did not carry:
        // absent SameSite stays absent, Secure/HttpOnly stay as
        // exported. The one exception is hatch_sess, forced
        // Secure+HttpOnly+Lax so an imported session is never
        // weaker than the real one. SameSite=None without
        // Secure is dropped (WebKit rejects it) rather than
        // silently upgrading the cookie to Secure.
        let isSession = name == CookieService.sessionCookieName
            && CookieService.isMuseCookieDomain(domain)
        var sameSite = normalizedSameSite(record.sameSite)
        if sameSite == "None", !record.secure, !isSession {
            sameSite = nil
        }
        if isSession, sameSite == nil { sameSite = "Lax" }
        let secure = record.secure || isSession
        let httpOnly = record.httpOnly || isSession

        var properties: [HTTPCookiePropertyKey: Any] = [
            .name: name,
            .value: value,
            .domain: domain,
            .path: path,
        ]
        if let sameSite {
            properties[.sameSitePolicy] = sameSite
        }
        if secure { properties[.secure] = "TRUE" }
        if httpOnly {
            // Same undocumented key CredentialService.httpCookie uses;
            // WebKit honours it on current iOS, harmless if ignored.
            properties[HTTPCookiePropertyKey(rawValue: "HttpOnly")] = "TRUE"
        }
        if let expires { properties[.expires] = expires }
        return HTTPCookie(properties: properties)
    }

    /// Lowercases, strips scheme/port/path from a pasted URL-ish domain,
    /// keeps one leading dot. Nil when not a plausible host name.
    private static func normalizedDomain(_ raw: String) -> String? {
        var host = raw.trimmingCharacters(in: .whitespacesAndNewlines)
            .lowercased()
        if let range = host.range(of: "://") {
            host = String(host[range.upperBound...])
        }
        if let slash = host.firstIndex(of: "/") {
            host = String(host[..<slash])
        }
        if let colon = host.firstIndex(of: ":") {
            host = String(host[..<colon])
        }
        while host.hasSuffix(".") { host.removeLast() }
        let bare = host.hasPrefix(".") ? String(host.dropFirst()) : host
        guard !bare.isEmpty, bare.count <= 253,
              bare.contains(".") || bare == "localhost" else { return nil }
        for label in bare.split(separator: ".",
                                omittingEmptySubsequences: false) {
            guard (1...63).contains(label.count),
                  !label.hasPrefix("-"), !label.hasSuffix("-"),
                  label.allSatisfy({
                      $0.isASCII && ($0.isLetter || $0.isNumber || $0 == "-")
                  }) else { return nil }
        }
        return host
    }

    private static func normalizedSameSite(
        _ raw: String?
    ) -> String? {
        switch raw?.trimmingCharacters(in: .whitespaces).lowercased() {
        case "strict": return "Strict"
        case "lax": return "Lax"
        case "none", "no_restriction": return "None"
        default: return nil
        }
    }

    /// Unix seconds (or milliseconds when implausibly large), ISO-8601,
    /// or RFC 1123 — the shapes exporters actually emit.
    static func parseExpiry(_ raw: Any?) -> Date? {
        if let number = raw as? NSNumber,
           CFGetTypeID(number) != CFBooleanGetTypeID() {
            return date(fromUnix: number.doubleValue)
        }
        guard let text = (raw as? String)?
            .trimmingCharacters(in: .whitespaces), !text.isEmpty
        else { return nil }
        if let seconds = Double(text) {
            return date(fromUnix: seconds)
        }
        let iso = ISO8601DateFormatter()
        iso.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        if let date = iso.date(from: text) { return date }
        iso.formatOptions = [.withInternetDateTime]
        if let date = iso.date(from: text) { return date }
        let rfc = DateFormatter()
        rfc.locale = Locale(identifier: "en_US_POSIX")
        rfc.timeZone = TimeZone(secondsFromGMT: 0)
        rfc.dateFormat = "EEE, dd MMM yyyy HH:mm:ss zzz"
        return rfc.date(from: text)
    }

    private static func date(fromUnix raw: Double) -> Date? {
        guard raw.isFinite, raw > 0 else { return nil }
        // >1e11 cannot be seconds for any real cookie (year 5138);
        // it is milliseconds.
        let seconds = raw > 100_000_000_000 ? raw / 1000 : raw
        return Date(timeIntervalSince1970: seconds)
    }

    // MARK: JSON array

    private static func parseJSONRecords(
        _ text: String, maxRecords: Int
    ) throws -> (records: [RawRecord], overflow: Int) {
        guard let data = text.data(using: .utf8),
              let object = try? JSONSerialization.jsonObject(with: data)
        else { throw ParseError.unrecognized }
        let entries: [Any]
        if let array = object as? [Any] {
            entries = array
        } else if let dict = object as? [String: Any],
                  let nested = dict["cookies"] as? [Any] {
            entries = nested
        } else if let dict = object as? [String: Any],
                  dict["name"] != nil {
            entries = [dict]
        } else {
            throw ParseError.unrecognized
        }
        let overflow = max(0, entries.count - maxRecords)
        let records: [RawRecord] = entries.prefix(maxRecords).compactMap { entry in
            guard let dict = entry as? [String: Any],
                  let name = stringValue(dict["name"]) else { return nil }
            // Value may legitimately be empty or numeric in exports.
            let value = stringValue(dict["value"]) ?? ""
            var domain = stringValue(dict["domain"])
            if boolValue(dict["hostOnly"]) == true,
               let raw = domain, raw.hasPrefix(".") {
                domain = String(raw.dropFirst())
            }
            let session = boolValue(dict["session"]) == true
            let expiryRaw = dict["expires"] ?? dict["expirationDate"]
                ?? dict["expiry"] ?? dict["expiresUnixSeconds"]
            return RawRecord(
                name: name,
                value: value,
                domain: domain,
                path: stringValue(dict["path"]),
                expires: session ? nil : parseExpiry(expiryRaw),
                isSession: session || expiryRaw == nil
                    || expiryRaw is NSNull,
                secure: boolValue(dict["secure"])
                    ?? boolValue(dict["isSecure"]) ?? false,
                httpOnly: boolValue(dict["httpOnly"])
                    ?? boolValue(dict["isHttpOnly"]) ?? false,
                sameSite: stringValue(dict["sameSite"])
                    ?? stringValue(dict["same_site"])
            )
        }
        return (records, overflow)
    }

    private static func stringValue(_ raw: Any?) -> String? {
        if let text = raw as? String { return text }
        if let number = raw as? NSNumber,
           CFGetTypeID(number) != CFBooleanGetTypeID() {
            return number.stringValue
        }
        return nil
    }

    private static func boolValue(_ raw: Any?) -> Bool? {
        if let number = raw as? NSNumber,
           CFGetTypeID(number) == CFBooleanGetTypeID() {
            return number.boolValue
        }
        if let text = raw as? String {
            switch text.lowercased() {
            case "true", "1", "yes": return true
            case "false", "0", "no": return false
            default: return nil
            }
        }
        return nil
    }

    // MARK: Netscape cookies.txt

    private static func looksLikeNetscape(_ text: String) -> Bool {
        for line in text.split(separator: "\n") {
            let trimmed = line.trimmingCharacters(in: .whitespaces)
            if trimmed.hasPrefix("#HttpOnly_") { return true }
            if trimmed.lowercased().contains("netscape http cookie") {
                return true
            }
            if !trimmed.hasPrefix("#"),
               line.filter({ $0 == "\t" }).count >= 6 {
                return true
            }
        }
        return false
    }

    private static func parseNetscapeRecords(
        _ text: String, maxRecords: Int
    ) -> (records: [RawRecord], overflow: Int) {
        var records: [RawRecord] = []
        var overflow = 0
        for rawLine in text.split(separator: "\n",
                                  omittingEmptySubsequences: false) {
            if records.count >= maxRecords {
                overflow += 1
                continue
            }
            var line = String(rawLine)
            if line.hasSuffix("\r") { line.removeLast() }
            var httpOnly = false
            if line.hasPrefix("#HttpOnly_") {
                httpOnly = true
                line = String(line.dropFirst("#HttpOnly_".count))
            } else if line.trimmingCharacters(in: .whitespaces)
                .hasPrefix("#") {
                continue
            }
            if line.trimmingCharacters(in: .whitespaces).isEmpty {
                continue
            }
            // domain, tailmatch, path, secure, expires, name, value
            var fields = line.split(
                separator: "\t", maxSplits: 6,
                omittingEmptySubsequences: false
            ).map(String.init)
            if fields.count < 7 {
                // Some tools space-separate; only trust it when the
                // expires field is numeric (values have no spaces).
                let spaced = line.split(
                    separator: " ", omittingEmptySubsequences: true
                ).map(String.init)
                guard spaced.count == 7,
                      Double(spaced[4]) != nil else { continue }
                fields = spaced
            }
            let expiresUnix = Double(fields[4]) ?? 0
            records.append(RawRecord(
                name: fields[5],
                value: fields[6],
                domain: fields[0],
                path: fields[2],
                expires: expiresUnix > 0
                    ? Date(timeIntervalSince1970: expiresUnix) : nil,
                isSession: expiresUnix <= 0,
                secure: fields[3].uppercased() == "TRUE",
                httpOnly: httpOnly,
                sameSite: nil
            ))
        }
        return (records, overflow)
    }

    // MARK: Raw Cookie / Set-Cookie header

    private static func parseHeaderRecords(
        _ text: String, maxRecords: Int
    ) -> (records: [RawRecord], overflow: Int) {
        var records: [RawRecord] = []
        var overflow = 0
        for rawLine in text.split(separator: "\n",
                                  omittingEmptySubsequences: false) {
            if records.count >= maxRecords {
                overflow += 1
                continue
            }
            var line = String(rawLine)
                .trimmingCharacters(in: .whitespacesAndNewlines)
            if line.isEmpty { continue }
            let lower = line.lowercased()
            var isSetCookie = false
            if lower.hasPrefix("set-cookie:") {
                isSetCookie = true
                line = String(line.dropFirst("set-cookie:".count))
                    .trimmingCharacters(in: .whitespaces)
            } else if lower.hasPrefix("cookie:") {
                line = String(line.dropFirst("cookie:".count))
                    .trimmingCharacters(in: .whitespaces)
            }
            // maxSplits bounds materialization of a single
            // giant header line; anything past the cap is
            // overflow, not records.
            let parts = line.split(
                separator: ";",
                maxSplits: maxRecords + 64,
                omittingEmptySubsequences: false
            )
                .map { $0.trimmingCharacters(in: .whitespaces) }
                .filter { !$0.isEmpty }
            guard !parts.isEmpty else { continue }
            // A Set-Cookie line has attributes after the first pair;
            // a Cookie header is pairs all the way down.
            let attributeNames: Set<String> = [
                "domain", "path", "expires", "max-age", "secure",
                "httponly", "samesite", "partitioned",
            ]
            let hasAttributes = isSetCookie || parts.dropFirst().contains {
                attributeNames.contains(
                    $0.split(separator: "=", maxSplits: 1)
                        .first.map { $0.lowercased() } ?? ""
                )
            }
            if hasAttributes {
                if let record = parseSetCookieParts(parts) {
                    records.append(record)
                }
            } else {
                for part in parts {
                    if records.count >= maxRecords {
                        overflow += 1
                        continue
                    }
                    guard let pair = splitPair(part) else { continue }
                    records.append(RawRecord(
                        name: pair.name, value: pair.value,
                        domain: nil, path: "/",
                        expires: nil, isSession: true,
                        // A bare header carries no attributes;
                        // do not invent them. makeCookie forces
                        // Secure/HttpOnly/Lax for hatch_sess only.
                        secure: false, httpOnly: false,
                        sameSite: nil
                    ))
                }
            }
        }
        return (records, overflow)
    }

    private static func splitPair(
        _ part: String
    ) -> (name: String, value: String)? {
        guard let equals = part.firstIndex(of: "=") else { return nil }
        let name = String(part[..<equals])
            .trimmingCharacters(in: .whitespaces)
        let value = String(part[part.index(after: equals)...])
            .trimmingCharacters(in: .whitespaces)
        guard !name.isEmpty else { return nil }
        return (name, value)
    }

    private static func parseSetCookieParts(
        _ parts: [String]
    ) -> RawRecord? {
        guard let first = parts.first,
              let pair = splitPair(first) else { return nil }
        var record = RawRecord(
            name: pair.name, value: pair.value,
            domain: nil, path: "/", expires: nil,
            isSession: true, secure: false, httpOnly: false,
            sameSite: nil
        )
        var maxAge: TimeInterval?
        for part in parts.dropFirst() {
            let attr = splitPair(part)
            let key = (attr?.name ?? part).lowercased()
            switch key {
            case "domain": record.domain = attr?.value
            case "path": record.path = attr?.value
            case "expires":
                record.expires = parseExpiry(attr?.value)
                record.isSession = record.expires == nil
            case "max-age":
                maxAge = attr.flatMap { TimeInterval($0.value) }
            case "secure": record.secure = true
            case "httponly": record.httpOnly = true
            case "samesite": record.sameSite = attr?.value
            default: break
            }
        }
        // Max-Age wins over Expires (RFC 6265 §5.3).
        if let maxAge {
            record.expires = Date().addingTimeInterval(maxAge)
            record.isSession = false
        }
        return record
    }
}

// MARK: - Applying imported cookies to an account

/// Writes parsed cookies into the account's data store through
/// CookieService (legacy-store migration included) and verifies by
/// read-back, mirroring CredentialService.restoreCookies. When the
/// import carries hatch_sess, the pending-session Keychain copy is
/// replaced/cleared to match, so applyPendingCookies can never
/// resurrect the previous login over the imported one; imports
/// without hatch_sess leave pending state untouched.
enum CookieImportService {
    struct ApplyResult {
        var attempted: Int
        var verified: Int
        var hasSessionCookie: Bool
        var pendingSaved: Bool
        var succeeded: Bool {
            attempted > 0 && verified == attempted && pendingSaved
        }
    }

    /// Per-account import chain: concurrent imports into one
    /// account serialize instead of interleaving setCookie /
    /// pending writes.
    @MainActor
    private static var chains: [UUID: (token: UUID, task: Task<ApplyResult, Never>)] = [:]

    @MainActor
    static func apply(
        _ cookies: [HTTPCookie], to accountID: UUID,
        accountExists: @escaping @MainActor () -> Bool = { true }
    ) async -> ApplyResult {
        let previous = chains[accountID]?.task
        let token = UUID()
        let task = Task { @MainActor in
            _ = await previous?.value
            return await applySerialized(
                cookies, to: accountID,
                accountExists: accountExists
            )
        }
        chains[accountID] = (token: token, task: task)
        let result = await task.value
        // Task is not Equatable; the UUID token identifies our
        // registration so a superseded chain link finishing late
        // cannot unregister the newer one.
        if chains[accountID]?.token == token {
            chains.removeValue(forKey: accountID)
        }
        return result
    }

    @MainActor
    private static func applySerialized(
        _ cookies: [HTTPCookie], to accountID: UUID,
        accountExists: @escaping @MainActor () -> Bool
    ) async -> ApplyResult {
        // Account deleted while queued: never write cookies or
        // pending for a ghost account.
        guard accountExists() else {
            return ApplyResult(
                attempted: cookies.count, verified: 0,
                hasSessionCookie: false, pendingSaved: false
            )
        }
        let hasSession = cookies.contains(
            where: CookieService.isSessionCookie
        )
        // Any muse hatch_sess (even non-root) means this
        // import supersedes the previous login state, so the
        // pending copy must be replaced/cleared to mirror it
        // even though only a root-path one counts as a login.
        let carriesSessionName = cookies.contains {
            $0.name == CookieService.sessionCookieName
                && CookieService.isMuseCookieDomain($0.domain)
        }
        guard !cookies.isEmpty else {
            return ApplyResult(
                attempted: 0, verified: 0,
                hasSessionCookie: false, pendingSaved: true
            )
        }
        for cookie in cookies {
            await CookieService.setCookie(cookie, for: accountID)
        }
        let readBack = await CookieService.allCookies(for: accountID)
        let verified = cookies.filter { expected in
            readBack.contains {
                $0.name == expected.name
                    && $0.domain.lowercased()
                        == expected.domain.lowercased()
                    && $0.path == expected.path
                    && $0.value == expected.value
            }
        }.count

        var pendingSaved = true
        if carriesSessionName {
            // Session-only cookies need the pending copy to survive
            // relaunch; a persistent hatch_sess needs the stale copy
            // gone. Either way pending must mirror this import.
            let sessionArchive = cookies
                .filter { $0.expiresDate == nil }
                .compactMap(CredentialService.archiveCookie(from:))
            // Serialized with applyPending/restore on
            // CredentialService's per-account chain: a direct
            // Keychain write here could interleave with an
            // in-flight apply deleting the old copy.
            pendingSaved = await CredentialService
                .replacePendingCookies(
                    sessionArchive.isEmpty ? nil : sessionArchive,
                    for: accountID
                )
        }
        return ApplyResult(
            attempted: cookies.count, verified: verified,
            hasSessionCookie: hasSession, pendingSaved: pendingSaved
        )
    }
}

// MARK: - A5: Plain cookie JSON backup (desktop format)

/// Desktop-compatible plain backup: a JSON array of
/// {"name","value","domain","path","expires","secure","httpOnly"},
/// expires = unix seconds, null for session cookies. Unencrypted —
/// the UI warns accordingly; .musecred stays the encrypted path.
enum CookieJSONBackup {
    struct Entry: Codable, Equatable {
        var name: String
        var value: String
        var domain: String
        var path: String
        var expires: Double?
        var secure: Bool
        var httpOnly: Bool
        /// SameSite policy as stored ("Strict"/"Lax"/"None"),
        /// nil when the cookie carries none. Older backups
        /// without the key decode as nil.
        var sameSite: String?

        init(cookie: HTTPCookie) {
            name = cookie.name
            value = cookie.value
            domain = cookie.domain
            path = cookie.path.isEmpty ? "/" : cookie.path
            expires = cookie.expiresDate?.timeIntervalSince1970
            secure = cookie.isSecure
            httpOnly = cookie.isHTTPOnly
            sameSite = (cookie.properties?[.sameSitePolicy]
                as? String).flatMap { raw in
                switch raw.lowercased() {
                case "strict": return "Strict"
                case "lax": return "Lax"
                case "none": return "None"
                default: return nil
                }
            }
        }

        init(
            name: String, value: String, domain: String, path: String,
            expires: Double?, secure: Bool, httpOnly: Bool,
            sameSite: String? = nil
        ) {
            self.name = name
            self.value = value
            self.domain = domain
            self.path = path
            self.expires = expires
            self.secure = secure
            self.httpOnly = httpOnly
            self.sameSite = sameSite
        }

        private enum CodingKeys: String, CodingKey {
            case name, value, domain, path, expires, secure, httpOnly, sameSite
        }

        init(from decoder: Decoder) throws {
            let container = try decoder.container(keyedBy: CodingKeys.self)
            name = try container.decode(String.self, forKey: .name)
            value = try container.decodeIfPresent(
                String.self, forKey: .value
            ) ?? ""
            domain = try container.decodeIfPresent(
                String.self, forKey: .domain
            ) ?? ".muse.ai"
            path = try container.decodeIfPresent(
                String.self, forKey: .path
            ) ?? "/"
            // Tolerate expires as number, numeric/ISO string, or null.
            if let number = try? container.decodeIfPresent(
                Double.self, forKey: .expires
            ) {
                expires = number
            } else if let text = try? container.decodeIfPresent(
                String.self, forKey: .expires
            ), let text = text ?? nil {
                expires = CookieImportParser.parseExpiry(text)?
                    .timeIntervalSince1970
            } else {
                expires = nil
            }
            secure = try container.decodeIfPresent(
                Bool.self, forKey: .secure
            ) ?? false
            httpOnly = try container.decodeIfPresent(
                Bool.self, forKey: .httpOnly
            ) ?? false
            sameSite = try container.decodeIfPresent(
                String.self, forKey: .sameSite
            )
        }

        func encode(to encoder: Encoder) throws {
            var container = encoder.container(keyedBy: CodingKeys.self)
            try container.encode(name, forKey: .name)
            try container.encode(value, forKey: .value)
            try container.encode(domain, forKey: .domain)
            try container.encode(path, forKey: .path)
            // Explicit null for session cookies: desktop tools expect
            // the key to exist.
            if let expires {
                try container.encode(expires, forKey: .expires)
            } else {
                try container.encodeNil(forKey: .expires)
            }
            try container.encode(secure, forKey: .secure)
            try container.encode(httpOnly, forKey: .httpOnly)
            try container.encodeIfPresent(sameSite, forKey: .sameSite)
        }
    }

    /// Export: muse.ai cookies only (the account store should hold
    /// nothing else, and a backup must not leak foreign cookies),
    /// expired dropped, session cookie first, stable sort after that.
    static func exportData(from cookies: [HTTPCookie]) throws -> Data {
        let now = Date()
        let entries = cookies
            .filter {
                CookieService.isMuseCookieDomain($0.domain)
                    && ($0.expiresDate.map { $0 > now } ?? true)
            }
            .map(Entry.init(cookie:))
            .sorted {
                let lhsSession = $0.name == CookieService.sessionCookieName
                let rhsSession = $1.name == CookieService.sessionCookieName
                if lhsSession != rhsSession { return lhsSession }
                if $0.domain != $1.domain { return $0.domain < $1.domain }
                if $0.path != $1.path { return $0.path < $1.path }
                return $0.name < $1.name
            }
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        return try encoder.encode(entries)
    }

    @MainActor
    static func exportData(for accountID: UUID) async throws -> Data {
        // Timeout is not an empty store: refuse instead of
        // writing an empty export the user trusts.
        guard let cookies = await CookieService
            .allCookiesIfReadable(for: accountID) else {
            throw NSError(
                domain: "MuseLauncher.CookieExport", code: 1
            )
        }
        return try exportData(from: cookies)
    }

    /// Import goes through the A4 parser so validation, caps, dedupe
    /// and domain restriction are identical for every entry point.
    static func importCookies(
        from data: Data,
        options: CookieImportParser.Options = .init()
    ) throws -> CookieImportParser.Result {
        let result = try CookieImportParser.parse(data: data, options: options)
        guard result.format == .jsonArray else {
            throw CookieImportParser.ParseError.unrecognized
        }
        return result
    }

    static func fileName(accountName: String, date: Date = Date()) -> String {
        let formatter = DateFormatter()
        formatter.dateFormat = "yyyyMMdd"
        formatter.locale = Locale(identifier: "en_US_POSIX")
        let safe = accountName.unicodeScalars.filter {
            CharacterSet.alphanumerics.contains($0)
                || $0 == "-" || $0 == "_"
        }
        let stem = String(String.UnicodeScalarView(safe)).prefix(32)
        return stem.isEmpty
            ? "muse-cookies-\(formatter.string(from: date)).json"
            : "muse-cookies-\(stem)-\(formatter.string(from: date)).json"
    }
}

// MARK: - A4/A5 views

/// Reads a picked file with the security scope held, size-capped.
/// The declared size is checked before any read and the body is
/// streamed in chunks with a hard cap, so a huge (or lying) file
/// is never materialised whole just to be rejected.
private func fdReadPickedFile(_ url: URL, maxBytes: Int) -> Data? {
    let scoped = url.startAccessingSecurityScopedResource()
    defer { if scoped { url.stopAccessingSecurityScopedResource() } }
    if let size = (try? url.resourceValues(forKeys: [.fileSizeKey]))?
        .fileSize, size > maxBytes {
        return nil
    }
    guard let handle = try? FileHandle(forReadingFrom: url) else {
        return nil
    }
    defer { try? handle.close() }
    var data = Data()
    while data.count <= maxBytes {
        let chunk: Data?
        do {
            chunk = try handle.read(
                upToCount: min(256 * 1024, maxBytes + 1 - data.count)
            )
        } catch { return nil }
        guard let chunk, !chunk.isEmpty else { break }
        data.append(chunk)
    }
    return data.count <= maxBytes ? data : nil
}

/// Background variant: fileImporter completions run on the main
/// actor, and even a capped 4MB read + decode there is a hitch.
private func fdReadPickedFileAsync(
    _ url: URL, maxBytes: Int
) async -> Data? {
    await Task.detached(priority: .userInitiated) {
        fdReadPickedFile(url, maxBytes: maxBytes)
    }.value
}

private var fdCookieFileTypes: [UTType] {
    var types: [UTType] = [.json, .text, .data]
    if let txt = UTType(filenameExtension: "txt") { types.append(txt) }
    return types
}

struct CookieImportTutorialView: View {
    var language: LanguageMode = .system
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(alignment: .leading, spacing: 16) {
                    Text(fdText("fd_cookie_tutorial_body", language))
                        .font(.body)
                    Group {
                        Text(fdText("fd_cookie_format_json", language))
                            .font(.headline)
                        Text("[{\"name\":\"hatch_sess\",\"value\":\"…\",\"domain\":\".muse.ai\",\"path\":\"/\",\"expires\":null,\"secure\":true,\"httpOnly\":true}]")
                        Text(fdText("fd_cookie_format_netscape", language))
                            .font(.headline)
                        Text(".muse.ai\tTRUE\t/\tTRUE\t0\thatch_sess\t…")
                        Text(fdText("fd_cookie_format_header", language))
                            .font(.headline)
                        Text("Cookie: hatch_sess=…; other=…")
                    }
                    .font(.system(.caption, design: .monospaced))
                    .textSelection(.enabled)
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding()
            }
            .navigationTitle(fdText("fd_cookie_tutorial_title", language))
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .confirmationAction) {
                    Button(L10n.text("done", language: language)) {
                        dismiss()
                    }
                }
            }
        }
    }
}

/// A4: paste/file import with auto-detection preview, then apply to
/// the given account. `onImported` fires after a verified import so
/// the integrator can reload/refresh the account page.
struct CookieImportView: View {
    var accountID: UUID
    var accountName: String
    var language: LanguageMode = .system
    var onImported: () -> Void = {}
    var accountExists: () -> Bool = { true }

    @Environment(\.dismiss) private var dismiss
    @State private var text: String = ""
    @State private var onlyMuseDomain = true
    @State private var preview: CookieImportParser.Result?
    @State private var parseFailed = false
    @State private var status: String?
    @State private var working = false
    @State private var showingFileImporter = false
    @State private var showingTutorial = false
    /// Debounced background preview parse; generation guards
    /// against a slow parse of old text landing after a newer
    /// edit, and previewStale disables import while the shown
    /// preview does not match the current text/options (the
    /// old synchronous parse made staleness impossible, at
    /// the cost of re-parsing up to 4MB on every keystroke).
    @State private var previewTask: Task<Void, Never>?
    @State private var previewGeneration = 0
    @State private var previewStale = false
    /// Set when the success path clears the plaintext itself:
    /// the resulting onChange(of: text) must not run
    /// refreshPreview(), whose status=nil wiped the
    /// "imported N cookies" confirmation before it was seen.
    @State private var suppressNextPreviewRefresh = false

    var body: some View {
        NavigationStack {
            Form {
                Section {
                    Text(fdText("fd_cookie_import_note", language))
                        .font(.footnote)
                        .foregroundColor(.secondary)
                    TextEditor(text: $text)
                        .frame(minHeight: 140)
                        .font(.system(.caption, design: .monospaced))
                        .autocorrectionDisabled()
                        .textInputAutocapitalization(.never)
                        .overlay(alignment: .topLeading) {
                            if text.isEmpty {
                                Text(fdText(
                                    "fd_cookie_paste_placeholder", language
                                ))
                                .font(.caption)
                                .foregroundColor(.secondary)
                                .padding(.top, 8)
                                .padding(.leading, 4)
                                .allowsHitTesting(false)
                            }
                        }
                    HStack {
                        Button(fdText("fd_cookie_pick_file", language)) {
                            showingFileImporter = true
                        }
                        Spacer()
                        Button(fdText(
                            "fd_cookie_paste_clipboard", language
                        )) {
                            if let pasted = UIPasteboard.general.string {
                                text = pasted
                            }
                        }
                    }
                    Toggle(
                        fdText("fd_cookie_only_muse", language),
                        isOn: $onlyMuseDomain
                    )
                } header: {
                    Text(accountName)
                }

                if let preview {
                    Section {
                        Text(String(
                            format: fdText(
                                "fd_cookie_preview_format", language
                            ),
                            fdText(preview.format.l10nKey, language)
                        ))
                        Text(String(
                            format: fdText(
                                "fd_cookie_preview_count", language
                            ),
                            preview.cookies.count, preview.skipped
                        ))
                        Label(
                            fdText(
                                preview.hasSessionCookie
                                    ? "fd_cookie_has_session"
                                    : "fd_cookie_no_session",
                                language
                            ),
                            systemImage: preview.hasSessionCookie
                                ? "checkmark.shield" : "exclamationmark.triangle"
                        )
                        .foregroundColor(
                            preview.hasSessionCookie ? .green : .orange
                        )
                    }
                } else if parseFailed {
                    Section {
                        Text(fdText("fd_cookie_parse_failed", language))
                            .foregroundColor(.red)
                    }
                }

                Section {
                    Button(fdText("fd_cookie_import_button", language)) {
                        importPreview()
                    }
                    .disabled(
                        working || previewStale
                            || (preview?.cookies.isEmpty ?? true)
                    )
                    Button(fdText("fd_cookie_tutorial", language)) {
                        showingTutorial = true
                    }
                    if let status {
                        Text(status).font(.footnote)
                    }
                }
            }
            .navigationTitle(fdText("fd_cookie_import_title", language))
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button(L10n.text("cancel", language: language)) {
                        dismiss()
                    }
                }
            }
            .onChange(of: text) { _, _ in
                if suppressNextPreviewRefresh {
                    suppressNextPreviewRefresh = false
                    return
                }
                refreshPreview()
            }
            .onChange(of: onlyMuseDomain) { _, _ in refreshPreview() }
            .onDisappear {
                // Plaintext session cookies do not outlive the
                // sheet in view state.
                previewTask?.cancel()
                previewTask = nil
                text = ""
                preview = nil
                parseFailed = false
                status = nil
            }
            .fileImporter(
                isPresented: $showingFileImporter,
                allowedContentTypes: fdCookieFileTypes
            ) { result in
                guard case .success(let url) = result else {
                    parseFailed = true
                    preview = nil
                    return
                }
                Task { @MainActor in
                    guard let data = await fdReadPickedFileAsync(
                              url, maxBytes: 4 * 1024 * 1024
                          ),
                          let contents = String(data: data, encoding: .utf8)
                              ?? String(data: data, encoding: .utf16)
                    else {
                        parseFailed = true
                        preview = nil
                        return
                    }
                    text = contents
                }
            }
            .sheet(isPresented: $showingTutorial) {
                CookieImportTutorialView(language: language)
            }
        }
    }

    private func refreshPreview() {
        status = nil
        previewTask?.cancel()
        previewGeneration += 1
        let generation = previewGeneration
        let snapshot = text
        let trimmed = snapshot.trimmingCharacters(
            in: .whitespacesAndNewlines
        )
        guard !trimmed.isEmpty else {
            preview = nil
            parseFailed = false
            previewStale = false
            return
        }
        previewStale = true
        var options = CookieImportParser.Options()
        options.restrictToMuseDomain = onlyMuseDomain
        previewTask = Task { @MainActor in
            // 300ms debounce, then parse detached: typing or
            // pasting a large export no longer re-parses the
            // whole input synchronously per keystroke.
            try? await Task.sleep(nanoseconds: 300_000_000)
            guard !Task.isCancelled,
                  generation == previewGeneration else { return }
            let parsed = await Task.detached(
                priority: .userInitiated
            ) { () -> CookieImportParser.Result? in
                try? CookieImportParser.parse(
                    snapshot, options: options
                )
            }.value
            guard !Task.isCancelled,
                  generation == previewGeneration else { return }
            preview = parsed
            parseFailed = parsed == nil
            previewStale = false
        }
    }

    private func importPreview() {
        guard let previewResult = preview, !previewResult.cookies.isEmpty else { return }
        working = true
        status = nil
        let cookies = previewResult.cookies
        let target = accountID
        Task { @MainActor in
            let exists = accountExists
            let result = await CookieImportService.apply(
                cookies, to: target, accountExists: exists
            )
            working = false
            if result.succeeded {
                // Clear the plaintext immediately on success;
                // it has done its job and must not sit in the
                // editor (or a state snapshot) afterwards.
                previewTask?.cancel()
                previewTask = nil
                suppressNextPreviewRefresh = true
                text = ""
                preview = nil
                parseFailed = false
                previewStale = false
                status = String(
                    format: fdText("fd_cookie_import_done", language),
                    result.verified
                )
                onImported()
            } else {
                status = fdText("fd_cookie_import_failed", language)
            }
        }
    }
}

/// A5: export the account's cookies as plain desktop-format JSON
/// (share file / copy), and import such a backup back.
struct CookieBackupView: View {
    var accountID: UUID
    var accountName: String
    var language: LanguageMode = .system
    var onImported: () -> Void = {}
    var accountExists: () -> Bool = { true }

    @Environment(\.dismiss) private var dismiss
    @State private var exportData: Data?
    @State private var exportFileURL: URL?
    @State private var status: String?
    @State private var working = false
    @State private var showingFileImporter = false
    @State private var pendingImport: CookieImportParser.Result?
    @State private var showingImportConfirm = false

    var body: some View {
        NavigationStack {
            Form {
                Section {
                    Text(fdText("fd_cookie_backup_note", language))
                        .font(.footnote)
                        .foregroundColor(.secondary)
                    Button(fdText("fd_cookie_export", language)) {
                        makeExport()
                    }
                    .disabled(working)
                    if let exportFileURL {
                        ShareLink(item: exportFileURL) {
                            Text(fdText(
                                "fd_cookie_export_share", language
                            ))
                        }
                    }
                    if let exportData,
                       let json = String(data: exportData, encoding: .utf8) {
                        Button(fdText("fd_cookie_export_copy", language)) {
                            // Plaintext session cookies to the
                            // pasteboard: re-authenticate first.
                            Task { @MainActor in
                                let ok = await DeviceOwnerAuth.authenticate(
                                    reason: L10n.text("device_auth_reason", language: language)
                                )
                                if ok {
                                    LocalPasteboard.setString(json, sensitive: true)
                                    status = fdText("fd_draft_copied", language)
                                } else {
                                    status = L10n.text("device_auth_failed", language: language)
                                }
                            }
                        }
                    }
                } header: {
                    Text(accountName)
                }
                Section {
                    Button(fdText("fd_cookie_import_backup", language)) {
                        showingFileImporter = true
                    }
                    .disabled(working)
                    if let status {
                        Text(status).font(.footnote)
                    }
                }
            }
            .navigationTitle(fdText("fd_cookie_backup_title", language))
            .onDisappear {
                if let exportFileURL {
                    try? FileManager.default.removeItem(
                        at: exportFileURL
                            .deletingLastPathComponent()
                    )
                }
                exportFileURL = nil
                exportData = nil
                pendingImport = nil
                status = nil
            }
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button(L10n.text("cancel", language: language)) {
                        dismiss()
                    }
                }
            }
            .fileImporter(
                isPresented: $showingFileImporter,
                allowedContentTypes: fdCookieFileTypes
            ) { result in
                guard case .success(let url) = result else {
                    status = fdText("fd_cookie_parse_failed", language)
                    return
                }
                Task { @MainActor in
                    // Read + parse off-main; only the result lands here.
                    let parsed = await Task.detached(
                        priority: .userInitiated
                    ) { () -> CookieImportParser.Result? in
                        guard let data = fdReadPickedFile(
                            url, maxBytes: 4 * 1024 * 1024
                        ) else { return nil }
                        return try? CookieJSONBackup.importCookies(
                            from: data
                        )
                    }.value
                    guard let parsed, !parsed.cookies.isEmpty else {
                        status = fdText(
                            "fd_cookie_parse_failed", language
                        )
                        return
                    }
                    pendingImport = parsed
                    showingImportConfirm = true
                }
            }
            .confirmationDialog(
                fdText("fd_cookie_import_backup", language),
                isPresented: $showingImportConfirm,
                titleVisibility: .visible
            ) {
                Button(fdText("fd_cookie_import_button", language)) {
                    applyPendingImport()
                }
                Button(
                    L10n.text("cancel", language: language),
                    role: .cancel
                ) {
                    pendingImport = nil
                }
            } message: {
                if let pendingImport {
                    Text(String(
                        format: fdText(
                            "fd_cookie_preview_count", language
                        ),
                        pendingImport.cookies.count,
                        pendingImport.skipped
                    ))
                }
            }
        }
    }

    private func makeExport() {
        guard !working else { return }
        working = true
        status = nil
        Task { @MainActor in
            let ok = await DeviceOwnerAuth.authenticate(
                reason: L10n.text("device_auth_reason", language: language)
            )
            guard ok else {
                working = false
                status = L10n.text("device_auth_failed", language: language)
                return
            }
            makeExportAuthed()
        }
    }

    private func makeExportAuthed() {
        working = true
        status = nil
        let target = accountID
        let name = accountName
        Task { @MainActor in
            defer { working = false }
            do {
                let data = try await CookieJSONBackup.exportData(
                    for: target
                )
                let entries = ((try? JSONSerialization.jsonObject(
                    with: data
                )) as? [Any])?.count ?? 0
                guard entries > 0 else {
                    exportData = nil
                    exportFileURL = nil
                    status = fdText("fd_cookie_export_empty", language)
                    return
                }
                // Plaintext cookies: unique per-export directory
                // (no fixed predictable name), previous export
                // deleted, and the file removed on disappear.
                if let previous = exportFileURL {
                    try? FileManager.default.removeItem(
                        at: previous.deletingLastPathComponent()
                    )
                }
                let directory = FileManager.default
                    .temporaryDirectory
                    .appendingPathComponent(
                        "cookie-export-\(UUID().uuidString)",
                        isDirectory: true
                    )
                try FileManager.default.createDirectory(
                    at: directory,
                    withIntermediateDirectories: true,
                    attributes: [
                        .protectionKey:
                            FileProtectionType.complete
                    ]
                )
                let url = directory.appendingPathComponent(
                    CookieJSONBackup.fileName(accountName: name)
                )
                // Plaintext session cookies on disk, even
                // briefly: complete file protection, not just
                // atomicity.
                try data.write(
                    to: url,
                    options: [.atomic, .completeFileProtection]
                )
                exportData = data
                exportFileURL = url
                status = String(
                    format: fdText("fd_cookie_export_done", language),
                    entries
                )
            } catch {
                status = fdText("fd_cookie_export_empty", language)
            }
        }
    }

    private func applyPendingImport() {
        guard let pendingImport else { return }
        self.pendingImport = nil
        working = true
        let cookies = pendingImport.cookies
        let target = accountID
        Task { @MainActor in
            let exists = accountExists
            let result = await CookieImportService.apply(
                cookies, to: target, accountExists: exists
            )
            working = false
            if result.succeeded {
                status = String(
                    format: fdText("fd_cookie_import_done", language),
                    result.verified
                )
                onImported()
            } else {
                status = fdText("fd_cookie_import_failed", language)
            }
        }
    }
}

/// A4+A5+tutorial in one sheet for a single integration point.
struct CookieToolsView: View {
    var accountID: UUID
    var accountName: String
    var language: LanguageMode = .system
    var onImported: () -> Void = {}
    var accountExists: () -> Bool = { true }

    @Environment(\.dismiss) private var dismiss
    @State private var showingImport = false
    @State private var showingBackup = false
    @State private var showingTutorial = false

    var body: some View {
        NavigationStack {
            List {
                Section {
                    Button(fdText("fd_cookie_import_title", language)) {
                        showingImport = true
                    }
                    Button(fdText("fd_cookie_backup_title", language)) {
                        showingBackup = true
                    }
                    Button(fdText("fd_cookie_tutorial", language)) {
                        showingTutorial = true
                    }
                } header: {
                    Text(accountName)
                } footer: {
                    Text(fdText("fd_cookie_backup_note", language))
                }
            }
            .navigationTitle(fdText("feature_cookie_tools", language))
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button(L10n.text("done", language: language)) {
                        dismiss()
                    }
                }
            }
            .sheet(isPresented: $showingImport) {
                CookieImportView(
                    accountID: accountID, accountName: accountName,
                    language: language, onImported: onImported,
                    accountExists: accountExists
                )
            }
            .sheet(isPresented: $showingBackup) {
                CookieBackupView(
                    accountID: accountID, accountName: accountName,
                    language: language, onImported: onImported,
                    accountExists: accountExists
                )
            }
            .sheet(isPresented: $showingTutorial) {
                CookieImportTutorialView(language: language)
            }
        }
    }
}

// MARK: - B8: Local draft box (per account)

/// One local draft. Stored only on this device, keyed by account;
/// never synced into the web page until the user fills it manually.
struct LocalDraft: Identifiable, Codable, Equatable {
    var id: UUID
    var accountID: UUID
    var title: String
    var body: String
    var createdAt: Date
    var updatedAt: Date

    init(
        id: UUID = UUID(), accountID: UUID,
        title: String = "", body: String = "",
        createdAt: Date = Date(), updatedAt: Date = Date()
    ) {
        self.id = id
        self.accountID = accountID
        self.title = title
        self.body = body
        self.createdAt = createdAt
        self.updatedAt = updatedAt
    }

    /// Title as shown in the list: explicit title, else first
    /// non-empty body line, else empty (view shows "untitled").
    var displayTitle: String {
        let trimmed = title.trimmingCharacters(
            in: .whitespacesAndNewlines
        )
        if !trimmed.isEmpty { return trimmed }
        for line in body.split(separator: "\n") {
            let candidate = line.trimmingCharacters(in: .whitespaces)
            if !candidate.isEmpty {
                return String(candidate.prefix(80))
            }
        }
        return ""
    }
}

/// Per-account draft storage in UserDefaults. One instance per
/// account view; `reload()` re-reads so multiple instances agree.
@MainActor
final class DraftBoxStore: ObservableObject {
    nonisolated static let maxDrafts = 200
    nonisolated static let maxBodyCharacters = 100_000
    nonisolated static let maxTitleCharacters = 200
    /// Total body budget across all drafts (defaults-backed).
    nonisolated static let maxTotalBodyCharacters = 2_000_000
    nonisolated static let maxEncodedBytes = 8 * 1024 * 1024

    let accountID: UUID
    @Published private(set) var drafts: [LocalDraft] = []
    @Published private(set) var saveError: String?
    /// Stored payload unreadable as a whole: persist is
    /// blocked so the empty list never overwrites it.
    private var loadBlocked = false

    private var defaultsKey: String { Self.key(for: accountID) }

    nonisolated static func key(for accountID: UUID) -> String {
        "ml.feature.drafts.v1.\(accountID.uuidString)"
    }

    init(accountID: UUID) {
        self.accountID = accountID
        reload()
    }

    func reload() {
        let loaded = Self.load(accountID: accountID)
        drafts = loaded.drafts.sorted { $0.updatedAt > $1.updatedAt }
        loadBlocked = loaded.blocked
        if loadBlocked { saveError = "save_failed" }
    }

    /// Insert or update; returns the stored draft (caps applied),
    /// or nil when both title and body are empty.
    @discardableResult
    func upsert(_ draft: LocalDraft) -> LocalDraft? {
        // Reload-merge before persisting: another instance
        // (sheet + list) may have saved/deleted since this
        // one loaded, and persisting the stale array would
        // overwrite its changes and resurrect deletions.
        reload()
        var stored = draft
        stored.accountID = accountID
        stored.title = String(
            stored.title.prefix(Self.maxTitleCharacters)
        )
        stored.body = String(stored.body.prefix(Self.maxBodyCharacters))
        guard !stored.title.trimmingCharacters(
            in: .whitespacesAndNewlines
        ).isEmpty || !stored.body.trimmingCharacters(
            in: .whitespacesAndNewlines
        ).isEmpty else { return nil }
        stored.updatedAt = Date()
        if let index = drafts.firstIndex(where: { $0.id == stored.id }) {
            stored.createdAt = drafts[index].createdAt
            drafts[index] = stored
        } else {
            drafts.insert(stored, at: 0)
        }
        drafts.sort { $0.updatedAt > $1.updatedAt }
        if drafts.count > Self.maxDrafts {
            drafts = Array(drafts.prefix(Self.maxDrafts))
        }
        // Total budget: drop oldest until within cap (the
        // just-saved draft is newest, so it survives).
        var total = drafts.reduce(0) { $0 + $1.body.count }
        while total > Self.maxTotalBodyCharacters,
              drafts.count > 1 {
            total -= drafts.removeLast().body.count
        }
        guard persist() else {
            reload()
            return nil
        }
        return stored
    }

    func delete(id: UUID) {
        reload()
        drafts.removeAll { $0.id == id }
        persist()
    }

    func delete(at offsets: IndexSet) {
        // Offsets index the list the user saw; capture IDs
        // first, then reload-merge and delete by ID so a
        // concurrent save is neither overwritten nor
        // resurrected.
        let ids = Set(offsets.compactMap {
            drafts.indices.contains($0) ? drafts[$0].id : nil
        })
        reload()
        drafts.removeAll { ids.contains($0.id) }
        persist()
    }

    @discardableResult
    private func persist() -> Bool {
        guard !loadBlocked,
              let data = try? JSONEncoder().encode(drafts),
              data.count <= Self.maxEncodedBytes else {
            saveError = "save_failed"
            return false
        }
        UserDefaults.standard.set(data, forKey: defaultsKey)
        saveError = nil
        return true
    }

    nonisolated static func load(
        accountID: UUID
    ) -> (drafts: [LocalDraft], blocked: Bool) {
        let key = Self.key(for: accountID)
        guard let data = UserDefaults.standard.data(forKey: key)
        else { return ([], false) }
        guard data.count <= maxEncodedBytes,
              let elements = try? JSONDecoder().decode(
                  [LossyElement<LocalDraft>].self, from: data
              ) else {
            archiveCorruptDefaults(data, key: key)
            return ([], true)
        }
        if elements.contains(where: { $0.value == nil }) {
            // Preserve original bytes before any later save
            // rewrites the list without the damaged elements.
            archiveCorruptDefaults(data, key: key)
        }
        let decoded = elements.compactMap(\.value)
        var seen: Set<UUID> = []
        var total = 0
        var result: [LocalDraft] = []
        for var draft in decoded
            .filter({ $0.accountID == accountID })
            .sorted(by: { $0.updatedAt > $1.updatedAt }) {
            guard seen.insert(draft.id).inserted,
                  result.count < maxDrafts else { continue }
            draft.title = String(
                draft.title.prefix(maxTitleCharacters)
            )
            draft.body = String(
                draft.body.prefix(maxBodyCharacters)
            )
            if total + draft.body.count
                > maxTotalBodyCharacters { continue }
            total += draft.body.count
            result.append(draft)
        }
        return (result, false)
    }

    /// Account-deletion hook.
    nonisolated static func clear(accountID: UUID) {
        UserDefaults.standard.removeObject(forKey: key(for: accountID))
        UserDefaults.standard.removeObject(
            forKey: key(for: accountID) + ".corrupt"
        )
    }
}

struct DraftBoxView: View {
    var accountID: UUID
    var accountName: String
    var language: LanguageMode = .system
    /// Fill the account composer with this text (never auto-send).
    var onUse: (String) -> Void = { _ in }

    @Environment(\.dismiss) private var dismiss
    @StateObject private var store: DraftBoxStore
    @State private var editing: LocalDraft?
    @State private var creatingNew = false
    @State private var status: String?

    init(
        accountID: UUID, accountName: String,
        language: LanguageMode = .system,
        onUse: @escaping (String) -> Void = { _ in }
    ) {
        self.accountID = accountID
        self.accountName = accountName
        self.language = language
        self.onUse = onUse
        _store = StateObject(
            wrappedValue: DraftBoxStore(accountID: accountID)
        )
    }

    var body: some View {
        NavigationStack {
            List {
                if store.drafts.isEmpty {
                    Text(fdText("fd_draft_empty", language))
                        .foregroundColor(.secondary)
                }
                ForEach(store.drafts) { draft in
                    Button {
                        editing = draft
                    } label: {
                        VStack(alignment: .leading, spacing: 2) {
                            Text(draft.displayTitle.isEmpty
                                ? fdText("fd_draft_untitled", language)
                                : draft.displayTitle)
                                .foregroundColor(.primary)
                                .lineLimit(1)
                            Text(
                                draft.updatedAt.formatted(
                                    date: .abbreviated, time: .shortened
                                ) + " · " + String(
                                    format: fdText(
                                        "fd_draft_chars", language
                                    ),
                                    draft.body.count
                                )
                            )
                            .font(.caption)
                            .foregroundColor(.secondary)
                            if !draft.body.isEmpty {
                                Text(draft.body)
                                    .font(.caption)
                                    .foregroundColor(.secondary)
                                    .lineLimit(2)
                            }
                        }
                    }
                    .buttonStyle(.plain)
                    .swipeActions(edge: .leading) {
                        Button(fdText("fd_draft_use", language)) {
                            onUse(draft.body)
                            dismiss()
                        }
                        .tint(.blue)
                    }
                    .contextMenu {
                        Button(fdText("fd_draft_use", language)) {
                            onUse(draft.body)
                            dismiss()
                        }
                        Button(fdText("fd_draft_copy", language)) {
                            LocalPasteboard.setString(draft.body)
                            status = fdText("fd_draft_copied", language)
                        }
                        Button(
                            L10n.text("delete", language: language),
                            role: .destructive
                        ) {
                            store.delete(id: draft.id)
                        }
                    }
                }
                .onDelete { store.delete(at: $0) }
                if let status {
                    Text(status).font(.footnote)
                }
                if store.saveError != nil {
                    Text(L10n.text("save_failed", language: language))
                        .font(.footnote)
                        .foregroundColor(.red)
                }
            }
            .navigationTitle(fdText("fd_drafts_title", language))
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button(L10n.text("done", language: language)) {
                        dismiss()
                    }
                }
                ToolbarItem(placement: .primaryAction) {
                    Button {
                        creatingNew = true
                    } label: {
                        Image(systemName: "plus")
                    }
                    .accessibilityLabel(
                        fdText("fd_draft_new", language)
                    )
                }
            }
            .onAppear { store.reload() }
            .sheet(isPresented: $creatingNew) {
                DraftEditorView(
                    draft: LocalDraft(accountID: accountID),
                    language: language,
                    onSave: { store.upsert($0) != nil },
                    onUse: { text in
                        onUse(text)
                        dismiss()
                    }
                )
            }
            .sheet(item: $editing) { draft in
                DraftEditorView(
                    draft: draft,
                    language: language,
                    onSave: { store.upsert($0) != nil },
                    onUse: { text in
                        onUse(text)
                        dismiss()
                    }
                )
            }
        }
    }
}

struct DraftEditorView: View {
    var draft: LocalDraft
    var language: LanguageMode = .system
    var onSave: (LocalDraft) -> Bool = { _ in true }
    var onUse: (String) -> Void = { _ in }

    @Environment(\.dismiss) private var dismiss
    @State private var title: String
    @State private var bodyText: String
    @State private var saved = false
    @State private var saveFailed = false

    init(
        draft: LocalDraft, language: LanguageMode = .system,
        onSave: @escaping (LocalDraft) -> Bool = { _ in true },
        onUse: @escaping (String) -> Void = { _ in }
    ) {
        self.draft = draft
        self.language = language
        self.onSave = onSave
        self.onUse = onUse
        _title = State(initialValue: draft.title)
        _bodyText = State(initialValue: draft.body)
    }

    private var isEmpty: Bool {
        title.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            && bodyText.trimmingCharacters(
                in: .whitespacesAndNewlines
            ).isEmpty
    }

    var body: some View {
        NavigationStack {
            Form {
                Section {
                    TextField(
                        fdText("fd_draft_title_placeholder", language),
                        text: $title
                    )
                    TextEditor(text: $bodyText)
                        .frame(minHeight: 220)
                        .overlay(alignment: .topLeading) {
                            if bodyText.isEmpty {
                                Text(fdText(
                                    "fd_draft_body_placeholder", language
                                ))
                                .foregroundColor(.secondary)
                                .padding(.top, 8)
                                .padding(.leading, 4)
                                .allowsHitTesting(false)
                            }
                        }
                    Text(String(
                        format: fdText("fd_draft_chars", language),
                        bodyText.count
                    ))
                    .font(.caption)
                    .foregroundColor(.secondary)
                }
                Section {
                    Button(fdText("fd_draft_use", language)) {
                        save()
                        onUse(bodyText)
                        dismiss()
                    }
                    .disabled(bodyText.trimmingCharacters(
                        in: .whitespacesAndNewlines
                    ).isEmpty)
                    Button(fdText("fd_draft_copy", language)) {
                        LocalPasteboard.setString(bodyText)
                    }
                    .disabled(bodyText.isEmpty)
                    if saveFailed {
                        Text(L10n.text("save_failed", language: language))
                            .font(.footnote)
                            .foregroundColor(.red)
                    } else if saved {
                        Text(fdText("fd_draft_saved", language))
                            .font(.footnote)
                            .foregroundColor(.secondary)
                    }
                }
            }
            .navigationTitle(fdText("fd_drafts_title", language))
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button(L10n.text("cancel", language: language)) {
                        dismiss()
                    }
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button(L10n.text("save", language: language)) {
                        if save() { dismiss() }
                    }
                    .disabled(isEmpty)
                }
            }
        }
    }

    @discardableResult
    private func save() -> Bool {
        var updated = draft
        updated.title = title
        updated.body = bodyText
        let ok = onSave(updated)
        saved = ok
        saveFailed = !ok
        return ok
    }
}

// MARK: - C3: Bookmarks

/// One bookmark. `accountID == nil` means global (shown for every
/// account); otherwise it belongs to that account only.
struct Bookmark: Identifiable, Codable, Equatable {
    var id: UUID
    var title: String
    var urlString: String
    var accountID: UUID?
    var createdAt: Date
    var lastOpenedAt: Date?

    init(
        id: UUID = UUID(), title: String, urlString: String,
        accountID: UUID? = nil, createdAt: Date = Date(),
        lastOpenedAt: Date? = nil
    ) {
        self.id = id
        self.title = title
        self.urlString = urlString
        self.accountID = accountID
        self.createdAt = createdAt
        self.lastOpenedAt = lastOpenedAt
    }

    var url: URL? { URL(string: urlString) }
    var host: String { url?.host ?? "" }
    var displayTitle: String {
        let trimmed = title.trimmingCharacters(
            in: .whitespacesAndNewlines
        )
        return trimmed.isEmpty ? urlString : trimmed
    }
}

/// All bookmarks in one UserDefaults array; views filter by account.
/// BookmarkListView owns one instance and reloads on appear.
@MainActor
final class BookmarkStore: ObservableObject {
    nonisolated static let defaultsKey = "ml.feature.bookmarks.v1"
    nonisolated static let maxBookmarks = 500
    nonisolated static let maxTitleCharacters = 200
    nonisolated static let maxURLCharacters = 2048
    nonisolated static let maxEncodedBytes = 2 * 1024 * 1024

    @Published private(set) var bookmarks: [Bookmark] = []
    @Published private(set) var saveError: String?
    private var loadBlocked = false

    init() { reload() }

    func reload() {
        guard let data = UserDefaults.standard.data(
            forKey: Self.defaultsKey
        ) else {
            bookmarks = []
            loadBlocked = false
            return
        }
        guard data.count <= Self.maxEncodedBytes,
              let elements = try? JSONDecoder().decode(
                  [LossyElement<Bookmark>].self, from: data
              ) else {
            archiveCorruptDefaults(data, key: Self.defaultsKey)
            bookmarks = []
            loadBlocked = true
            saveError = "save_failed"
            return
        }
        loadBlocked = false
        if elements.contains(where: { $0.value == nil }) {
            archiveCorruptDefaults(data, key: Self.defaultsKey)
        }
        let decoded = elements.compactMap(\.value)
        var seen: Set<UUID> = []
        bookmarks = decoded
            .sorted { $0.createdAt > $1.createdAt }
            .filter { bookmark in
                guard seen.insert(bookmark.id).inserted,
                      bookmark.urlString.count
                          <= Self.maxURLCharacters,
                      Self.isBookmarkable(
                          URL(string: bookmark.urlString)
                      ) else { return false }
                return true
            }
            .prefix(Self.maxBookmarks)
            .map { bookmark in
                var bookmark = bookmark
                bookmark.title = String(
                    bookmark.title.prefix(Self.maxTitleCharacters)
                )
                return bookmark
            }
    }

    /// Bookmarks visible to an account: its own plus global ones.
    /// Pass nil for global only.
    func bookmarks(for accountID: UUID?) -> [Bookmark] {
        bookmarks.filter {
            $0.accountID == nil || $0.accountID == accountID
        }
    }

    nonisolated static func isBookmarkable(_ url: URL?) -> Bool {
        guard let url,
              let scheme = url.scheme?.lowercased(),
              scheme == "https" || scheme == "http",
              url.host != nil,
              url.absoluteString.count <= maxURLCharacters
        else { return false }
        return true
    }

    func bookmark(url: URL, accountID: UUID?) -> Bookmark? {
        bookmarks.first {
            $0.urlString == url.absoluteString
                && $0.accountID == accountID
        }
    }

    func isBookmarked(url: URL?, accountID: UUID?) -> Bool {
        guard let url else { return false }
        return bookmark(url: url, accountID: accountID) != nil
    }

    /// Add (or refresh title of) a bookmark. Returns nil for
    /// non-http(s) or oversized URLs.
    @discardableResult
    func add(
        title: String, url: URL, accountID: UUID?
    ) -> Bookmark? {
        guard Self.isBookmarkable(url) else { return nil }
        // Reload-merge (see DraftBoxStore.upsert): never
        // persist a stale array over another instance's
        // saves/deletions.
        reload()
        let cleanTitle = String(
            title.trimmingCharacters(in: .whitespacesAndNewlines)
                .prefix(Self.maxTitleCharacters)
        )
        if let existing = bookmark(url: url, accountID: accountID) {
            var updated = existing
            if !cleanTitle.isEmpty { updated.title = cleanTitle }
            replace(updated)
            return updated
        }
        let created = Bookmark(
            title: cleanTitle.isEmpty
                ? (url.host ?? url.absoluteString) : cleanTitle,
            urlString: url.absoluteString,
            accountID: accountID
        )
        bookmarks.insert(created, at: 0)
        if bookmarks.count > Self.maxBookmarks {
            bookmarks = Array(bookmarks.prefix(Self.maxBookmarks))
        }
        guard persist() else {
            reload()
            return nil
        }
        return created
    }

    /// Star-toggle for the current page; returns the new state.
    @discardableResult
    func toggle(title: String, url: URL, accountID: UUID?) -> Bool {
        reload()
        if let existing = bookmark(url: url, accountID: accountID) {
            remove(id: existing.id)
            return false
        }
        return add(title: title, url: url, accountID: accountID) != nil
    }

    func rename(id: UUID, title: String) {
        reload()
        guard var target = bookmarks.first(where: { $0.id == id })
        else { return }
        target.title = String(
            title.trimmingCharacters(in: .whitespacesAndNewlines)
                .prefix(Self.maxTitleCharacters)
        )
        replace(target)
    }

    func markOpened(id: UUID) {
        reload()
        guard var target = bookmarks.first(where: { $0.id == id })
        else { return }
        target.lastOpenedAt = Date()
        replace(target)
    }

    func remove(id: UUID) {
        reload()
        bookmarks.removeAll { $0.id == id }
        persist()
    }

    private func replace(_ bookmark: Bookmark) {
        guard let index = bookmarks.firstIndex(
            where: { $0.id == bookmark.id }
        ) else { return }
        bookmarks[index] = bookmark
        persist()
    }

    @discardableResult
    private func persist() -> Bool {
        guard !loadBlocked,
              let data = try? JSONEncoder().encode(bookmarks),
              data.count <= Self.maxEncodedBytes
        else {
            saveError = "save_failed"
            return false
        }
        UserDefaults.standard.set(data, forKey: Self.defaultsKey)
        saveError = nil
        return true
    }

    /// Account-deletion hook: drop that account's own bookmarks
    /// (global ones stay).
    @MainActor
    static func removeAll(accountID: UUID) {
        let store = BookmarkStore()
        store.bookmarks.removeAll { $0.accountID == accountID }
        store.persist()
    }
}

struct BookmarkListView: View {
    var accountID: UUID?
    var currentURL: URL?
    var currentTitle: String = ""
    var language: LanguageMode = .system
    /// Navigate the current account to this URL.
    var onOpen: (URL) -> Void = { _ in }

    @Environment(\.dismiss) private var dismiss
    @StateObject private var store = BookmarkStore()
    @State private var searchText = ""
    @State private var renaming: Bookmark?
    @State private var renameText = ""
    @State private var status: String?

    private var visible: [Bookmark] {
        let scoped = store.bookmarks(for: accountID)
        let query = searchText.trimmingCharacters(in: .whitespaces)
            .lowercased()
        guard !query.isEmpty else { return scoped }
        return scoped.filter {
            $0.displayTitle.lowercased().contains(query)
                || $0.urlString.lowercased().contains(query)
        }
    }

    var body: some View {
        NavigationStack {
            List {
                Section {
                    if BookmarkStore.isBookmarkable(currentURL),
                       let currentURL {
                        let already = store.isBookmarked(
                            url: currentURL, accountID: accountID
                        )
                        Button {
                            if already {
                                if let existing = store.bookmark(
                                    url: currentURL,
                                    accountID: accountID
                                ) {
                                    store.remove(id: existing.id)
                                }
                                status = nil
                            } else {
                                let added = store.add(
                                    title: currentTitle,
                                    url: currentURL,
                                    accountID: accountID
                                )
                                status = added != nil
                                    ? fdText(
                                        "fd_bookmark_added", language
                                    )
                                    : L10n.text(
                                        "save_failed",
                                        language: language
                                    )
                            }
                        } label: {
                            Label(
                                fdText(
                                    already
                                        ? "fd_bookmark_remove"
                                        : "fd_bookmark_add_current",
                                    language
                                ),
                                systemImage: already
                                    ? "star.fill" : "star"
                            )
                        }
                        Text(currentTitle.isEmpty
                            ? currentURL.absoluteString : currentTitle)
                            .font(.caption)
                            .foregroundColor(.secondary)
                            .lineLimit(2)
                    } else {
                        Text(fdText(
                            "fd_bookmark_no_current", language
                        ))
                        .foregroundColor(.secondary)
                    }
                    if let status {
                        Text(status).font(.footnote)
                    }
                }

                Section {
                    if visible.isEmpty {
                        Text(fdText("fd_bookmark_empty", language))
                            .foregroundColor(.secondary)
                    }
                    ForEach(visible) { bookmark in
                        Button {
                            guard let url = bookmark.url else { return }
                            store.markOpened(id: bookmark.id)
                            onOpen(url)
                            dismiss()
                        } label: {
                            VStack(alignment: .leading, spacing: 2) {
                                Text(bookmark.displayTitle)
                                    .foregroundColor(.primary)
                                    .lineLimit(1)
                                Text(bookmark.host.isEmpty
                                    ? bookmark.urlString
                                    : bookmark.host)
                                    .font(.caption)
                                    .foregroundColor(.secondary)
                                    .lineLimit(1)
                            }
                        }
                        .buttonStyle(.plain)
                        .contextMenu {
                            Button(L10n.text(
                                "edit", language: language
                            )) {
                                renameText = bookmark.title
                                renaming = bookmark
                            }
                            Button(fdText("fd_common_copy", language)) {
                                LocalPasteboard.setString(
                                    bookmark.urlString
                                )
                            }
                            Button(
                                L10n.text("delete", language: language),
                                role: .destructive
                            ) {
                                store.remove(id: bookmark.id)
                            }
                        }
                    }
                    .onDelete { offsets in
                        // Snapshot ids first: remove() mutates the
                        // store, so indexing `visible` per offset
                        // shifts under us and can go out of range.
                        let ids = offsets.compactMap {
                            visible.indices.contains($0)
                                ? visible[$0].id : nil
                        }
                        for id in ids { store.remove(id: id) }
                    }
                }
            }
            .searchable(
                text: $searchText,
                prompt: fdText("fd_bookmark_search", language)
            )
            .navigationTitle(fdText("fd_bookmarks_title", language))
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button(L10n.text("done", language: language)) {
                        dismiss()
                    }
                }
            }
            .onAppear { store.reload() }
            .alert(
                fdText("fd_bookmark_title_placeholder", language),
                isPresented: Binding(
                    get: { renaming != nil },
                    set: { if !$0 { renaming = nil } }
                )
            ) {
                TextField(
                    fdText("fd_bookmark_title_placeholder", language),
                    text: $renameText
                )
                Button(L10n.text("save", language: language)) {
                    if let renaming {
                        store.rename(id: renaming.id, title: renameText)
                    }
                    renaming = nil
                }
                Button(
                    L10n.text("cancel", language: language),
                    role: .cancel
                ) {
                    renaming = nil
                }
            }
        }
    }
}
