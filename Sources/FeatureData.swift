// FeatureData.swift — cookie multi-format import (merged into
// encrypted credentials in 1.5.7 (64)), drafts, bookmarks.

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

/// Archives unreadable bytes under `<key>.corrupt`, rotating
/// up to 3 generations (P2-7: the old write-once archive kept
/// only the earliest corruption forever, so later losses were
/// unrecoverable). Identical bytes are not re-archived.
/// Returns true when an archive copy exists afterwards.
@discardableResult
func archiveCorruptDefaults(_ data: Data, key: String) -> Bool {
    let corruptKey = key + ".corrupt"
    let clipped = Data(data.prefix(1_000_000))
    if UserDefaults.standard.data(forKey: corruptKey) == clipped {
        return true
    }
    for generation in stride(from: 2, through: 1, by: -1) {
        let from = generation == 1
            ? corruptKey : corruptKey + ".\(generation)"
        if let previous = UserDefaults.standard.data(forKey: from) {
            UserDefaults.standard.set(
                previous, forKey: corruptKey + ".\(generation + 1)"
            )
        }
    }
    UserDefaults.standard.set(clipped, forKey: corruptKey)
    return UserDefaults.standard.data(forKey: corruptKey) != nil
}

// MARK: - Cookie multi-format import parser (credential entry)

/// Parses the three shapes desktop tools produce into [HTTPCookie]:
///   1. JSON array — Cookie-Editor / EditThisCookie / plain backup entries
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
            // Present-but-unparseable expiry must not
            // silently become a session cookie.
            if !session, let expiryRaw,
               !(expiryRaw is NSNull),
               parseExpiry(expiryRaw) == nil {
                return nil
            }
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
            if records.count >= maxRecords {
                overflow += 1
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
            var line = String(rawLine)
                .trimmingCharacters(in: .whitespacesAndNewlines)
            if line.isEmpty { continue }
            if records.count >= maxRecords {
                overflow += 1
                continue
            }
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
            // "domain"/"path" are also ordinary cookie
            // names in a Cookie header; treating them as
            // Set-Cookie attributes silently dropped the
            // rest of the line. Only unambiguous
            // attributes (or bare Secure/HttpOnly) count
            // without an explicit Set-Cookie: prefix.
            let attributeNames: Set<String> = [
                "expires", "max-age", "samesite", "partitioned",
            ]
            let hasAttributes = isSetCookie || parts.dropFirst().contains {
                let lower = $0.lowercased()
                if lower == "secure" || lower == "httponly" {
                    return true
                }
                return attributeNames.contains(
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
        // Fail-fast + total deadline (69 fake-dead fix): the
        // first failed/timed-out write aborts the pass
        // instead of paying up to 10s per remaining cookie
        // against a wedged store while the import UI spins.
        // The pending mirror below still runs, so a partial
        // import keeps the same rollback/replay semantics as
        // a read-back mismatch did before.
        let deadline = Date().addingTimeInterval(
            CredentialService.cookiePassDeadline
        )
        var injected = true
        for cookie in cookies {
            let remaining = deadline.timeIntervalSinceNow
            guard remaining > 0.2,
                  await CookieService.setCookie(
                      cookie, for: accountID,
                      timeout: remaining
                  )
            else {
                injected = false
                break
            }
        }
        var verified = 0
        if injected, deadline.timeIntervalSinceNow > 0.2 {
            let readBack = await CookieService.allCookies(
                for: accountID,
                timeout: deadline.timeIntervalSinceNow
            )
            verified = cookies.filter { expected in
                readBack.contains {
                    $0.name == expected.name
                        && $0.domain.lowercased()
                            == expected.domain.lowercased()
                        && $0.path == expected.path
                        && $0.value == expected.value
                }
            }.count
        }

        var pendingSaved = true
        if carriesSessionName {
            // Session-only cookies need the pending copy to survive
            // relaunch; a persistent hatch_sess needs the stale copy
            // gone. Either way pending must mirror this import.
            let sessionArchive = cookies
                .filter {
                    $0.expiresDate == nil
                        && $0.name
                            == CookieService.sessionCookieName
                        && CookieService
                            .isMuseCookieDomain($0.domain)
                }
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

// MARK: - Cookie import view (presented from encrypted credentials)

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

/// Paste/file import with auto-detection preview, then apply to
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
                    .opaqueSheetBackground()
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
    /// Shared decode cache (66): reload-merge runs before
    /// every mutation and on every appear, and each one
    /// used to JSON-decode the whole payload (up to 8MB)
    /// on the main actor. The cache is keyed by the exact
    /// stored bytes -- a hit requires byte equality with
    /// what UserDefaults holds right now, so a stale decode
    /// can never overwrite a newer save from another
    /// instance (content is the generation). Persist
    /// refills it, so the save -> reload cycle is free.
    private nonisolated static let decodeCacheLock = NSLock()
    nonisolated(unsafe) private static var decodeCache:
        [String: (data: Data, drafts: [LocalDraft],
                  blocked: Bool)] = [:]

    /// Memory-warning shed (H4): pure cache, re-decoded
    /// from UserDefaults on next reload.
    nonisolated static func shedDecodeCache() {
        decodeCacheLock.lock()
        decodeCache = [:]
        decodeCacheLock.unlock()
    }

    @Published private(set) var drafts: [LocalDraft] = []
    @Published private(set) var saveError: String?
    /// Stored payload unreadable as a whole: persist is
    /// blocked so the empty list never overwrites it.
    private var loadBlocked = false
    /// Snapshot as last loaded/persisted (66): a mutation
    /// that changed nothing (delete miss, same-title save)
    /// skips the full re-encode. Safe because every
    /// mutation reload-merges first in the same main-actor
    /// turn, so equality means defaults already hold this.
    private var lastPersistedDrafts: [LocalDraft]?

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
        lastPersistedDrafts = drafts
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

    /// Returns false (memory rolled back to the pre-delete
    /// snapshot) when the write fails or the payload is
    /// load-blocked, so the list never shows a deletion the
    /// disk did not take (68 audit P1-4).
    @discardableResult
    func delete(id: UUID) -> Bool {
        reload()
        guard !loadBlocked else {
            saveError = "save_failed"
            return false
        }
        let previous = drafts
        drafts.removeAll { $0.id == id }
        guard persist() else {
            drafts = previous
            return false
        }
        return true
    }

    @discardableResult
    func delete(at offsets: IndexSet) -> Bool {
        // Offsets index the list the user saw; capture IDs
        // first, then reload-merge and delete by ID so a
        // concurrent save is neither overwritten nor
        // resurrected.
        let ids = Set(offsets.compactMap {
            drafts.indices.contains($0) ? drafts[$0].id : nil
        })
        reload()
        guard !loadBlocked else {
            saveError = "save_failed"
            return false
        }
        let previous = drafts
        drafts.removeAll { ids.contains($0.id) }
        guard persist() else {
            drafts = previous
            return false
        }
        return true
    }

    @discardableResult
    private func persist() -> Bool {
        if !loadBlocked, drafts == lastPersistedDrafts {
            saveError = nil
            return true
        }
        guard !loadBlocked,
              let data = try? JSONEncoder().encode(drafts),
              data.count <= Self.maxEncodedBytes else {
            saveError = "save_failed"
            return false
        }
        UserDefaults.standard.set(data, forKey: defaultsKey)
        Self.decodeCacheLock.lock()
        Self.decodeCache[defaultsKey] = (
            data: data, drafts: drafts, blocked: false
        )
        Self.decodeCacheLock.unlock()
        lastPersistedDrafts = drafts
        saveError = nil
        return true
    }

    nonisolated static func load(
        accountID: UUID
    ) -> (drafts: [LocalDraft], blocked: Bool) {
        let key = Self.key(for: accountID)
        guard let data = UserDefaults.standard.data(forKey: key)
        else {
            decodeCacheLock.lock()
            decodeCache[key] = nil
            decodeCacheLock.unlock()
            return ([], false)
        }
        decodeCacheLock.lock()
        let cached = decodeCache[key]
        decodeCacheLock.unlock()
        if let cached, cached.data == data {
            return (cached.drafts, cached.blocked)
        }
        guard data.count <= maxEncodedBytes,
              let elements = try? JSONDecoder().decode(
                  [LossyElement<LocalDraft>].self, from: data
              ) else {
            archiveCorruptDefaults(data, key: key)
            decodeCacheLock.lock()
            decodeCache[key] = (
                data: data, drafts: [], blocked: true
            )
            decodeCacheLock.unlock()
            return ([], true)
        }
        // Any dropped element (damaged, duplicate, over cap)
        // blocks later persists (P2-7): the recovered subset
        // stays readable, but overwriting the original key
        // would silently erase the dropped records.
        var dropped = elements.contains(where: { $0.value == nil })
        let decoded = elements.compactMap(\.value)
        var seen: Set<UUID> = []
        var total = 0
        var result: [LocalDraft] = []
        for var draft in decoded
            .filter({ $0.accountID == accountID })
            .sorted(by: { $0.updatedAt > $1.updatedAt }) {
            guard seen.insert(draft.id).inserted,
                  result.count < maxDrafts else {
                dropped = true
                continue
            }
            draft.title = String(
                draft.title.prefix(maxTitleCharacters)
            )
            draft.body = String(
                draft.body.prefix(maxBodyCharacters)
            )
            if total + draft.body.count
                > maxTotalBodyCharacters {
                dropped = true
                continue
            }
            total += draft.body.count
            result.append(draft)
        }
        if dropped {
            archiveCorruptDefaults(data, key: key)
        }
        decodeCacheLock.lock()
        decodeCache[key] = (
            data: data, drafts: result, blocked: dropped
        )
        decodeCacheLock.unlock()
        return (result, dropped)
    }

    /// Account-deletion hook.
    nonisolated static func clear(accountID: UUID) {
        decodeCacheLock.lock()
        decodeCache[key(for: accountID)] = nil
        decodeCacheLock.unlock()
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
                .opaqueSheetBackground()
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
                .opaqueSheetBackground()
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

    /// Shared decode cache (66), same contract as
    /// DraftBoxStore: byte-equality hit only, persist
    /// refills, reload-merge stays exact.
    private nonisolated static let decodeCacheLock = NSLock()
    nonisolated(unsafe) private static var decodeCache:
        (data: Data, bookmarks: [Bookmark], blocked: Bool)?

    /// Memory-warning shed (H4): pure cache, re-decoded
    /// from UserDefaults on next reload.
    nonisolated static func shedDecodeCache() {
        decodeCacheLock.lock()
        decodeCache = nil
        decodeCacheLock.unlock()
    }

    @Published private(set) var bookmarks: [Bookmark] = []
    @Published private(set) var saveError: String?
    private var loadBlocked = false
    /// Unchanged-snapshot encode skip (66), as DraftBox.
    private var lastPersistedBookmarks: [Bookmark]?

    init() { reload() }

    func reload() {
        guard let data = UserDefaults.standard.data(
            forKey: Self.defaultsKey
        ) else {
            Self.decodeCacheLock.lock()
            Self.decodeCache = nil
            Self.decodeCacheLock.unlock()
            bookmarks = []
            lastPersistedBookmarks = []
            loadBlocked = false
            return
        }
        Self.decodeCacheLock.lock()
        let cached = Self.decodeCache
        Self.decodeCacheLock.unlock()
        if let cached, cached.data == data {
            bookmarks = cached.bookmarks
            lastPersistedBookmarks = bookmarks
            loadBlocked = cached.blocked
            if loadBlocked { saveError = "save_failed" }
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
            Self.decodeCacheLock.lock()
            Self.decodeCache = (
                data: data, bookmarks: [], blocked: true
            )
            Self.decodeCacheLock.unlock()
            lastPersistedBookmarks = bookmarks
            return
        }
        // Same P2-7 rule as drafts: any dropped element
        // blocks persist so the original key is not silently
        // overwritten with the trimmed subset.
        var dropped = elements.contains(where: { $0.value == nil })
        let decoded = elements.compactMap(\.value)
        var seen: Set<UUID> = []
        let filteredBookmarks = decoded
            .sorted { $0.createdAt > $1.createdAt }
            .filter { bookmark in
                guard seen.insert(bookmark.id).inserted,
                      bookmark.urlString.count
                          <= Self.maxURLCharacters,
                      Self.isBookmarkable(
                          URL(string: bookmark.urlString)
                      ) else {
                    dropped = true
                    return false
                }
                return true
            }
        if filteredBookmarks.count > Self.maxBookmarks {
            dropped = true
        }
        loadBlocked = dropped
        if dropped {
            archiveCorruptDefaults(data, key: Self.defaultsKey)
            saveError = "save_failed"
        }
        bookmarks = filteredBookmarks
            .prefix(Self.maxBookmarks)
            .map { bookmark in
                var bookmark = bookmark
                bookmark.title = String(
                    bookmark.title.prefix(Self.maxTitleCharacters)
                )
                return bookmark
            }
        Self.decodeCacheLock.lock()
        Self.decodeCache = (
            data: data, bookmarks: bookmarks, blocked: dropped
        )
        Self.decodeCacheLock.unlock()
        lastPersistedBookmarks = bookmarks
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
            guard replace(updated) else { return nil }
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
            // A failed remove leaves it bookmarked; report
            // the state the disk actually holds.
            return !remove(id: existing.id)
        }
        return add(title: title, url: url, accountID: accountID) != nil
    }

    /// Mutation contract (68 audit P1-4): every path below
    /// snapshots `previous`, refuses outright while
    /// load-blocked, and rolls memory back when persist()
    /// fails, returning false so callers do not dismiss
    /// editors or report a state the disk did not take.
    @discardableResult
    func rename(id: UUID, title: String) -> Bool {
        reload()
        guard !loadBlocked else {
            saveError = "save_failed"
            return false
        }
        guard var target = bookmarks.first(where: { $0.id == id })
        else { return false }
        target.title = String(
            title.trimmingCharacters(in: .whitespacesAndNewlines)
                .prefix(Self.maxTitleCharacters)
        )
        return replace(target)
    }

    @discardableResult
    func markOpened(id: UUID) -> Bool {
        reload()
        guard !loadBlocked else {
            saveError = "save_failed"
            return false
        }
        guard var target = bookmarks.first(where: { $0.id == id })
        else { return false }
        target.lastOpenedAt = Date()
        return replace(target)
    }

    @discardableResult
    func remove(id: UUID) -> Bool {
        reload()
        guard !loadBlocked else {
            saveError = "save_failed"
            return false
        }
        let previous = bookmarks
        bookmarks.removeAll { $0.id == id }
        guard persist() else {
            bookmarks = previous
            return false
        }
        return true
    }

    @discardableResult
    private func replace(_ bookmark: Bookmark) -> Bool {
        guard !loadBlocked else {
            saveError = "save_failed"
            return false
        }
        guard let index = bookmarks.firstIndex(
            where: { $0.id == bookmark.id }
        ) else { return false }
        let previous = bookmarks
        bookmarks[index] = bookmark
        guard persist() else {
            bookmarks = previous
            return false
        }
        return true
    }

    @discardableResult
    private func persist() -> Bool {
        if !loadBlocked, bookmarks == lastPersistedBookmarks {
            saveError = nil
            return true
        }
        guard !loadBlocked,
              let data = try? JSONEncoder().encode(bookmarks),
              data.count <= Self.maxEncodedBytes
        else {
            saveError = "save_failed"
            return false
        }
        UserDefaults.standard.set(data, forKey: Self.defaultsKey)
        Self.decodeCacheLock.lock()
        Self.decodeCache = (
            data: data, bookmarks: bookmarks, blocked: false
        )
        Self.decodeCacheLock.unlock()
        lastPersistedBookmarks = bookmarks
        saveError = nil
        return true
    }

    /// Account-deletion hook: drop that account's own bookmarks
    /// (global ones stay).
    @discardableResult
    static func removeAll(accountID: UUID) -> Bool {
        let store = BookmarkStore()
        guard !store.loadBlocked else {
            store.saveError = "save_failed"
            return false
        }
        let previous = store.bookmarks
        store.bookmarks.removeAll { $0.accountID == accountID }
        guard store.persist() else {
            store.bookmarks = previous
            return false
        }
        return true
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
                                    if !store.remove(
                                        id: existing.id
                                    ) {
                                        status = L10n.text(
                                            "save_failed",
                                            language: language
                                        )
                                    } else {
                                        status = nil
                                    }
                                } else {
                                    status = nil
                                }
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
                prompt: Text(fdText("fd_bookmark_search", language))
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
                        // Keep the editor open on failure: the
                        // rollback restored the old title, and
                        // closing would look like it saved.
                        if store.rename(
                            id: renaming.id, title: renameText
                        ) {
                            self.renaming = nil
                        } else {
                            status = L10n.text(
                                "save_failed", language: language
                            )
                        }
                    } else {
                        renaming = nil
                    }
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
