// FeatureData.swift — MuseLauncher 1.5.7 (47) feature pack, data layer.
// Self-contained: no existing file is modified. iOS 17.0+ (device 17.1.2),
// Swift 5.0, ObservableObject (no @Observable).
//
// Contents:
//   A4  CookieImportParser   — JSON array / Netscape cookies.txt / raw
//       Cookie header (incl. Set-Cookie lines) -> [HTTPCookie], plus
//       CookieImportView and CookieImportTutorialView.
//   A5  CookieJSONBackup     — plain cookie JSON backup, desktop format:
//       [{"name","value","domain","path","expires","secure","httpOnly"}]
//       (expires = unix seconds or null for session cookies), plus
//       CookieBackupView. CookieToolsView bundles A4+A5+tutorial.
//   B8  LocalDraft/DraftBoxStore/DraftBoxView — per-account local drafts
//       in UserDefaults (ml.feature.drafts.v1.<accountUUID>).
//   C3  Bookmark/BookmarkStore/BookmarkListView/BookmarkButton —
//       bookmarks in UserDefaults (ml.feature.bookmarks.v1), per-account
//       or global (accountID == nil), bookmark-current-URL support.
//
// Integration hooks (see also the delivery report):
//   * Cookie import applies through CookieService.setCookie/allCookies
//     (main-actor, legacy-store aware) and mirrors CredentialService's
//     pending-session Keychain copy when hatch_sess is imported, so a
//     session-only login survives relaunch via applyPendingCookies.
//   * Views take `language: LanguageMode` (pass store.languageMode) and
//     plain account id/name + callbacks; they do not observe
//     AccountStore/WebViewStore themselves.
//   * DraftBoxView.onUse(text) — integrator fills the composer (never
//     auto-sends). BookmarkListView.onOpen(url) — integrator navigates
//     the current account. Bookmark current page: pass the web view's
//     current URL/title (WebViewStore) into BookmarkListView or
//     BookmarkButton.
//   * On account deletion call DraftBoxStore.clear(accountID:) and
//     BookmarkStore.removeAll(accountID:) to drop that account's data.
//
// New L10n keys (add to Localization.swift table; until then fdText()
// below falls back to the identical in-file table, so the UI is never
// showing raw keys):
//   "fd_cookie_import_title": zh "Cookie 导入" / en "Cookie Import"
//   "fd_cookie_import_note": zh "粘贴或选择文件，自动识别 JSON 数组、Netscape cookies.txt、原始 Cookie 头。导入到当前账号，覆盖同名 Cookie。" / en "Paste or pick a file; JSON array, Netscape cookies.txt and raw Cookie header are auto-detected. Imports into the current account, replacing same-name cookies."
//   "fd_cookie_paste_placeholder": zh "在此粘贴 Cookie 文本…" / en "Paste cookie text here…"
//   "fd_cookie_pick_file": zh "从文件导入" / en "Import from File"
//   "fd_cookie_paste_clipboard": zh "粘贴剪贴板" / en "Paste from Clipboard"
//   "fd_cookie_only_muse": zh "仅导入 muse.ai 域名" / en "Only import muse.ai domains"
//   "fd_cookie_preview_format": zh "识别格式：%@" / en "Detected format: %@"
//   "fd_cookie_format_json": zh "JSON 数组" / en "JSON array"
//   "fd_cookie_format_netscape": zh "Netscape cookies.txt" / en "Netscape cookies.txt"
//   "fd_cookie_format_header": zh "原始 Cookie 头" / en "Raw Cookie header"
//   "fd_cookie_preview_count": zh "可导入 %d 个，已跳过 %d 个（过期/无效/域名不符）" / en "%d ready to import, %d skipped (expired/invalid/domain)"
//   "fd_cookie_has_session": zh "含登录会话 Cookie（hatch_sess）" / en "Includes the sign-in session cookie (hatch_sess)"
//   "fd_cookie_no_session": zh "未发现登录会话 Cookie，导入后可能仍需登录" / en "No sign-in session cookie found; you may still need to sign in after import"
//   "fd_cookie_import_button": zh "导入到当前账号" / en "Import into Current Account"
//   "fd_cookie_import_done": zh "已导入 %d 个 Cookie" / en "Imported %d cookies"
//   "fd_cookie_import_failed": zh "导入失败：没有可导入的 Cookie，或写入未通过校验" / en "Import failed: nothing importable, or the write did not verify"
//   "fd_cookie_parse_failed": zh "无法识别这段文本，请确认是 JSON 数组、cookies.txt 或 Cookie 头" / en "Could not recognize this text; make sure it is a JSON array, cookies.txt, or a Cookie header"
//   "fd_cookie_tutorial": zh "导入教程" / en "Import Guide"
//   "fd_cookie_tutorial_title": zh "如何从电脑导出 Cookie" / en "How to Export Cookies from a Computer"
//   "fd_cookie_tutorial_body": zh/en multiline steps (see table below)
//   "fd_cookie_backup_title": zh "Cookie JSON 备份" / en "Cookie JSON Backup"
//   "fd_cookie_backup_note": zh "纯 Cookie JSON（未加密，含登录凭证，与桌面端同格式）。请像密码一样保管，不要发给他人。" / en "Plain cookie JSON (unencrypted, contains sign-in credentials, same format as desktop). Guard it like a password; do not share it."
//   "fd_cookie_export": zh "导出当前账号 Cookie" / en "Export Current Account Cookies"
//   "fd_cookie_export_copy": zh "复制 JSON" / en "Copy JSON"
//   "fd_cookie_export_share": zh "分享 JSON 文件" / en "Share JSON File"
//   "fd_cookie_export_done": zh "已生成 %d 个 Cookie 的备份" / en "Backup ready with %d cookies"
//   "fd_cookie_export_empty": zh "当前账号没有可导出的 Cookie" / en "No cookies to export for this account"
//   "fd_cookie_import_backup": zh "导入 JSON 备份" / en "Import JSON Backup"
//   "fd_drafts_title": zh "本地草稿箱" / en "Local Drafts"
//   "fd_draft_new": zh "新建草稿" / en "New Draft"
//   "fd_draft_empty": zh "还没有草稿，点右上角新建。草稿只存在本机，按账号隔离。" / en "No drafts yet; tap + to create one. Drafts stay on this device, isolated per account."
//   "fd_draft_title_placeholder": zh "标题（可选，留空取首行）" / en "Title (optional; blank uses the first line)"
//   "fd_draft_body_placeholder": zh "在此写草稿…" / en "Write your draft…"
//   "fd_draft_use": zh "填入输入框" / en "Fill into Composer"
//   "fd_draft_copy": zh "复制草稿" / en "Copy Draft"
//   "fd_draft_copied": zh "已复制" / en "Copied"
//   "fd_draft_saved": zh "已保存" / en "Saved"
//   "fd_draft_delete_title": zh "删除这条草稿？" / en "Delete this draft?"
//   "fd_draft_untitled": zh "无标题草稿" / en "Untitled draft"
//   "fd_draft_chars": zh "%d 字" / en "%d characters"
//   "fd_bookmarks_title": zh "书签" / en "Bookmarks"
//   "fd_bookmark_add_current": zh "收藏当前页" / en "Bookmark Current Page"
//   "fd_bookmark_added": zh "已收藏" / en "Bookmarked"
//   "fd_bookmark_empty": zh "还没有书签。打开对话页后点「收藏当前页」即可保存，之后一键跳回。" / en "No bookmarks yet. Open a conversation and tap Bookmark Current Page to save it for one-tap return."
//   "fd_bookmark_search": zh "搜索书签" / en "Search bookmarks"
//   "fd_bookmark_title_placeholder": zh "书签标题" / en "Bookmark title"
//   "fd_bookmark_no_current": zh "当前没有可收藏的页面" / en "No page to bookmark right now"
//   "fd_bookmark_remove": zh "取消收藏" / en "Remove Bookmark"
//   "fd_common_copy": zh "复制" / en "Copy"

import Foundation
import SwiftUI
import UIKit
import UniformTypeIdentifiers

// MARK: - Localized text (central table first, in-file fallback)

private struct FDEntry {
    let zh: String
    let en: String
}

private let fdTable: [String: FDEntry] = [
    "fd_cookie_import_title": FDEntry(zh: "Cookie 导入", en: "Cookie Import"),
    "fd_cookie_import_note": FDEntry(
        zh: "粘贴或选择文件，自动识别 JSON 数组、Netscape cookies.txt、原始 Cookie 头。导入到当前账号，覆盖同名 Cookie。",
        en: "Paste or pick a file; JSON array, Netscape cookies.txt and raw Cookie header are auto-detected. Imports into the current account, replacing same-name cookies."
    ),
    "fd_cookie_paste_placeholder": FDEntry(zh: "在此粘贴 Cookie 文本…", en: "Paste cookie text here…"),
    "fd_cookie_pick_file": FDEntry(zh: "从文件导入", en: "Import from File"),
    "fd_cookie_paste_clipboard": FDEntry(zh: "粘贴剪贴板", en: "Paste from Clipboard"),
    "fd_cookie_only_muse": FDEntry(zh: "仅导入 muse.ai 域名", en: "Only import muse.ai domains"),
    "fd_cookie_preview_format": FDEntry(zh: "识别格式：%@", en: "Detected format: %@"),
    "fd_cookie_format_json": FDEntry(zh: "JSON 数组", en: "JSON array"),
    "fd_cookie_format_netscape": FDEntry(zh: "Netscape cookies.txt 格式", en: "Netscape cookies.txt"),
    "fd_cookie_format_header": FDEntry(zh: "原始 Cookie 头", en: "Raw Cookie header"),
    "fd_cookie_preview_count": FDEntry(
        zh: "可导入 %d 个，已跳过 %d 个（过期/无效/域名不符）",
        en: "%d ready to import, %d skipped (expired/invalid/domain)"
    ),
    "fd_cookie_has_session": FDEntry(
        zh: "含登录会话 Cookie（hatch_sess）",
        en: "Includes the sign-in session cookie (hatch_sess)"
    ),
    "fd_cookie_no_session": FDEntry(
        zh: "未发现登录会话 Cookie，导入后可能仍需登录",
        en: "No sign-in session cookie found; you may still need to sign in after import"
    ),
    "fd_cookie_import_button": FDEntry(zh: "导入到当前账号", en: "Import into Current Account"),
    "fd_cookie_import_done": FDEntry(zh: "已导入 %d 个 Cookie", en: "Imported %d cookies"),
    "fd_cookie_import_failed": FDEntry(
        zh: "导入失败：没有可导入的 Cookie，或写入未通过校验",
        en: "Import failed: nothing importable, or the write did not verify"
    ),
    "fd_cookie_parse_failed": FDEntry(
        zh: "无法识别这段文本，请确认是 JSON 数组、cookies.txt 或 Cookie 头",
        en: "Could not recognize this text; make sure it is a JSON array, cookies.txt, or a Cookie header"
    ),
    "fd_cookie_tutorial": FDEntry(zh: "导入教程", en: "Import Guide"),
    "fd_cookie_tutorial_title": FDEntry(zh: "如何从电脑导出 Cookie", en: "How to Export Cookies from a Computer"),
    "fd_cookie_tutorial_body": FDEntry(
        zh: """
        1. 在电脑浏览器登录 muse.ai，确认已进入对话页。
        2. 用浏览器扩展导出该站 Cookie（如 Cookie-Editor / EditThisCookie 的 Export），选 JSON 格式；或导出 Netscape cookies.txt。也可以在开发者工具的网络请求里复制 Cookie 请求头。
        3. 把导出的文件传到手机（隔空投送、文件 App、微信文件等），或把文本复制过来。
        4. 回到本页：点「从文件导入」选文件，或粘贴文本。先看预览：格式识别正确、可导入数量合理，并提示「含登录会话 Cookie」。
        5. 点「导入到当前账号」，然后打开该账号页面确认已登录。

        注意：Cookie 等同登录凭证，不要发给他人；导出后请删除电脑和聊天记录里的副本。原始 Cookie 头没有域名信息，会按 muse.ai 导入。
        """,
        en: """
        1. Sign in to muse.ai in a desktop browser and open a conversation.
        2. Export the site's cookies with a browser extension (e.g. Cookie-Editor / EditThisCookie Export) as JSON, or as a Netscape cookies.txt. Copying the Cookie request header from DevTools also works.
        3. Transfer the file to this phone (AirDrop, Files, etc.) or copy the text over.
        4. Back here, tap Import from File or paste the text. Check the preview first: format detected, a sensible count, and "includes the sign-in session cookie".
        5. Tap Import into Current Account, then open the account page to confirm you are signed in.

        Note: cookies are sign-in credentials — never share them, and delete the copies on your computer and in chats afterwards. A raw Cookie header carries no domain, so it is imported as muse.ai.
        """
    ),
    "fd_cookie_backup_title": FDEntry(zh: "Cookie JSON 备份", en: "Cookie JSON Backup"),
    "fd_cookie_backup_note": FDEntry(
        zh: "纯 Cookie JSON（未加密，含登录凭证，与桌面端同格式）。请像密码一样保管，不要发给他人。",
        en: "Plain cookie JSON (unencrypted, contains sign-in credentials, same format as desktop). Guard it like a password; do not share it."
    ),
    "fd_cookie_export": FDEntry(zh: "导出当前账号 Cookie", en: "Export Current Account Cookies"),
    "fd_cookie_export_copy": FDEntry(zh: "复制 JSON", en: "Copy JSON"),
    "fd_cookie_export_share": FDEntry(zh: "分享 JSON 文件", en: "Share JSON File"),
    "fd_cookie_export_done": FDEntry(zh: "已生成 %d 个 Cookie 的备份", en: "Backup ready with %d cookies"),
    "fd_cookie_export_empty": FDEntry(zh: "当前账号没有可导出的 Cookie", en: "No cookies to export for this account"),
    "fd_cookie_import_backup": FDEntry(zh: "导入 JSON 备份", en: "Import JSON Backup"),
    "fd_drafts_title": FDEntry(zh: "本地草稿箱", en: "Local Drafts"),
    "fd_draft_new": FDEntry(zh: "新建草稿", en: "New Draft"),
    "fd_draft_empty": FDEntry(
        zh: "还没有草稿，点右上角新建。草稿只存在本机，按账号隔离。",
        en: "No drafts yet; tap + to create one. Drafts stay on this device, isolated per account."
    ),
    "fd_draft_title_placeholder": FDEntry(zh: "标题（可选，留空取首行）", en: "Title (optional; blank uses the first line)"),
    "fd_draft_body_placeholder": FDEntry(zh: "在此写草稿…", en: "Write your draft…"),
    "fd_draft_use": FDEntry(zh: "填入输入框", en: "Fill into Composer"),
    "fd_draft_copy": FDEntry(zh: "复制草稿", en: "Copy Draft"),
    "fd_draft_copied": FDEntry(zh: "已复制", en: "Copied"),
    "fd_draft_saved": FDEntry(zh: "已保存", en: "Saved"),
    "fd_draft_delete_title": FDEntry(zh: "删除这条草稿？", en: "Delete this draft?"),
    "fd_draft_untitled": FDEntry(zh: "无标题草稿", en: "Untitled draft"),
    "fd_draft_chars": FDEntry(zh: "%d 字", en: "%d characters"),
    "fd_bookmarks_title": FDEntry(zh: "书签", en: "Bookmarks"),
    "fd_bookmark_add_current": FDEntry(zh: "收藏当前页", en: "Bookmark Current Page"),
    "fd_bookmark_added": FDEntry(zh: "已收藏", en: "Bookmarked"),
    "fd_bookmark_empty": FDEntry(
        zh: "还没有书签。打开对话页后点「收藏当前页」即可保存，之后一键跳回。",
        en: "No bookmarks yet. Open a conversation and tap Bookmark Current Page to save it for one-tap return."
    ),
    "fd_bookmark_search": FDEntry(zh: "搜索书签", en: "Search bookmarks"),
    "fd_bookmark_title_placeholder": FDEntry(zh: "书签标题", en: "Bookmark title"),
    "fd_bookmark_no_current": FDEntry(zh: "当前没有可收藏的页面", en: "No page to bookmark right now"),
    "fd_bookmark_remove": FDEntry(zh: "取消收藏", en: "Remove Bookmark"),
    "fd_common_copy": FDEntry(zh: "复制", en: "Copy"),
]

/// Central L10n wins once the keys above are added there (L10n.text
/// returns the key itself when missing); otherwise the in-file table.
func fdText(_ key: String, _ language: LanguageMode) -> String {
    let central = L10n.text(key, language: language)
    if central != key { return central }
    guard let entry = fdTable[key] else { return key }
    return L10n.resolvedLanguage(language) == .zh ? entry.zh : entry.en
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
        /// Input size cap; a cookie export is never legitimately bigger.
        var maxInputBytes: Int = 4 * 1024 * 1024
    }

    struct Result {
        var format: Format
        var cookies: [HTTPCookie]
        /// Entries dropped: invalid, expired, off-domain, over cap.
        var skipped: Int
        var hasSessionCookie: Bool {
            cookies.contains {
                $0.name == CookieService.sessionCookieName
                    && CookieService.isMuseCookieDomain($0.domain)
            }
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
        let records: [RawRecord]
        if trimmed.hasPrefix("[") || trimmed.hasPrefix("{") {
            format = .jsonArray
            records = try parseJSONRecords(trimmed)
        } else if looksLikeNetscape(trimmed) {
            format = .netscape
            records = parseNetscapeRecords(trimmed)
        } else {
            format = .cookieHeader
            records = parseHeaderRecords(trimmed)
        }
        guard !records.isEmpty else { throw ParseError.unrecognized }
        let result = build(
            records: records, format: format, options: options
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
        records: [RawRecord], format: Format, options: Options
    ) -> Result {
        let now = Date()
        var skipped = 0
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
        _ text: String
    ) throws -> [RawRecord] {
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
        return entries.compactMap { entry in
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
        _ text: String
    ) -> [RawRecord] {
        var records: [RawRecord] = []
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
        return records
    }

    // MARK: Raw Cookie / Set-Cookie header

    private static func parseHeaderRecords(
        _ text: String
    ) -> [RawRecord] {
        var records: [RawRecord] = []
        for rawLine in text.split(separator: "\n",
                                  omittingEmptySubsequences: false) {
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
            let parts = line.split(separator: ";",
                                   omittingEmptySubsequences: false)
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
        return records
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
    private static var chains: [UUID: Task<ApplyResult, Never>] = [:]

    @MainActor
    static func apply(
        _ cookies: [HTTPCookie], to accountID: UUID,
        accountExists: @escaping @MainActor () -> Bool = { true }
    ) async -> ApplyResult {
        let previous = chains[accountID]
        let task = Task { @MainActor in
            _ = await previous?.value
            return await applySerialized(
                cookies, to: accountID,
                accountExists: accountExists
            )
        }
        chains[accountID] = task
        let result = await task.value
        if chains[accountID] == task {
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
        let hasSession = cookies.contains {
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
        if hasSession {
            // Session-only cookies need the pending copy to survive
            // relaunch; a persistent hatch_sess needs the stale copy
            // gone. Either way pending must mirror this import.
            let sessionArchive = cookies
                .filter { $0.expiresDate == nil }
                .compactMap(CredentialService.archiveCookie(from:))
            pendingSaved = await Task.detached(
                priority: .userInitiated
            ) { () -> Bool in
                if sessionArchive.isEmpty {
                    return KeychainHelper.delete(
                        account: accountID.uuidString
                    )
                }
                guard let data = try? JSONEncoder()
                    .encode(sessionArchive) else { return false }
                return KeychainHelper.save(
                    data, account: accountID.uuidString
                )
            }.value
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
            ) {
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
        try exportData(from: await CookieService.allCookies(for: accountID))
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

/// FileDocument wrapper so the backup can go through fileExporter.
struct CookieJSONDocument: FileDocument {
    static var readableContentTypes: [UTType] { [.json, .text, .data] }
    static var writableContentTypes: [UTType] { [.json] }

    var data: Data

    init(data: Data) { self.data = data }

    init(configuration: ReadConfiguration) throws {
        data = configuration.file.regularFileContents ?? Data()
    }

    func fileWrapper(
        configuration: WriteConfiguration
    ) throws -> FileWrapper {
        FileWrapper(regularFileWithContents: data)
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
                        working || (preview?.cookies.isEmpty ?? true)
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
            .onChange(of: text) { _, _ in refreshPreview() }
            .onChange(of: onlyMuseDomain) { _, _ in refreshPreview() }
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
        let trimmed = text.trimmingCharacters(
            in: .whitespacesAndNewlines
        )
        guard !trimmed.isEmpty else {
            preview = nil
            parseFailed = false
            return
        }
        var options = CookieImportParser.Options()
        options.restrictToMuseDomain = onlyMuseDomain
        do {
            preview = try CookieImportParser.parse(text, options: options)
            parseFailed = false
        } catch {
            preview = nil
            parseFailed = true
        }
    }

    private func importPreview() {
        guard let preview, !preview.cookies.isEmpty else { return }
        working = true
        status = nil
        let cookies = preview.cookies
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
                            LocalPasteboard.setString(json, sensitive: true)
                            status = fdText("fd_draft_copied", language)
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
                    withIntermediateDirectories: true
                )
                let url = directory.appendingPathComponent(
                    CookieJSONBackup.fileName(accountName: name)
                )
                try data.write(to: url, options: .atomic)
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

    private var defaultsKey: String { Self.key(for: accountID) }

    nonisolated static func key(for accountID: UUID) -> String {
        "ml.feature.drafts.v1.\(accountID.uuidString)"
    }

    init(accountID: UUID) {
        self.accountID = accountID
        reload()
    }

    func reload() {
        drafts = Self.load(accountID: accountID)
            .sorted { $0.updatedAt > $1.updatedAt }
    }

    /// Insert or update; returns the stored draft (caps applied),
    /// or nil when both title and body are empty.
    @discardableResult
    func upsert(_ draft: LocalDraft) -> LocalDraft? {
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
        persist()
        return stored
    }

    func delete(id: UUID) {
        drafts.removeAll { $0.id == id }
        persist()
    }

    func delete(at offsets: IndexSet) {
        drafts.remove(atOffsets: offsets)
        persist()
    }

    private func persist() {
        guard let data = try? JSONEncoder().encode(drafts),
              data.count <= Self.maxEncodedBytes else { return }
        UserDefaults.standard.set(data, forKey: defaultsKey)
    }

    nonisolated static func load(accountID: UUID) -> [LocalDraft] {
        let key = key(for: accountID)
        guard let data = UserDefaults.standard.data(forKey: key),
              data.count <= maxEncodedBytes
        else { return [] }
        guard let decoded = try? JSONDecoder().decode(
            [LocalDraft].self, from: data
        ) else {
            // Keep the unreadable copy aside once instead of letting
            // the next save silently overwrite it.
            let corruptKey = key + ".corrupt"
            if UserDefaults.standard.data(forKey: corruptKey) == nil {
                UserDefaults.standard.set(data, forKey: corruptKey)
            }
            return []
        }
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
        return result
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
                    onSave: { store.upsert($0) },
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
                    onSave: { store.upsert($0) },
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
    var onSave: (LocalDraft) -> Void = { _ in }
    var onUse: (String) -> Void = { _ in }

    @Environment(\.dismiss) private var dismiss
    @State private var title: String
    @State private var bodyText: String
    @State private var saved = false

    init(
        draft: LocalDraft, language: LanguageMode = .system,
        onSave: @escaping (LocalDraft) -> Void = { _ in },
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
                    if saved {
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
                        save()
                        dismiss()
                    }
                    .disabled(isEmpty)
                }
            }
        }
    }

    private func save() {
        var updated = draft
        updated.title = title
        updated.body = bodyText
        onSave(updated)
        saved = true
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
/// Share one instance between BookmarkButton and BookmarkListView
/// when both are on screen, or rely on reload() on appear.
@MainActor
final class BookmarkStore: ObservableObject {
    nonisolated static let defaultsKey = "ml.feature.bookmarks.v1"
    nonisolated static let maxBookmarks = 500
    nonisolated static let maxTitleCharacters = 200
    nonisolated static let maxURLCharacters = 2048
    nonisolated static let maxEncodedBytes = 2 * 1024 * 1024

    @Published private(set) var bookmarks: [Bookmark] = []

    init() { reload() }

    func reload() {
        guard let data = UserDefaults.standard.data(
            forKey: Self.defaultsKey
        ), data.count <= Self.maxEncodedBytes else {
            bookmarks = []
            return
        }
        guard let decoded = try? JSONDecoder().decode(
            [Bookmark].self, from: data
        ) else {
            let corruptKey = Self.defaultsKey + ".corrupt"
            if UserDefaults.standard.data(forKey: corruptKey) == nil {
                UserDefaults.standard.set(data, forKey: corruptKey)
            }
            bookmarks = []
            return
        }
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
        persist()
        return created
    }

    /// Star-toggle for the current page; returns the new state.
    @discardableResult
    func toggle(title: String, url: URL, accountID: UUID?) -> Bool {
        if let existing = bookmark(url: url, accountID: accountID) {
            remove(id: existing.id)
            return false
        }
        return add(title: title, url: url, accountID: accountID) != nil
    }

    func rename(id: UUID, title: String) {
        guard var target = bookmarks.first(where: { $0.id == id })
        else { return }
        target.title = String(
            title.trimmingCharacters(in: .whitespacesAndNewlines)
                .prefix(Self.maxTitleCharacters)
        )
        replace(target)
    }

    func markOpened(id: UUID) {
        guard var target = bookmarks.first(where: { $0.id == id })
        else { return }
        target.lastOpenedAt = Date()
        replace(target)
    }

    func remove(id: UUID) {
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

    private func persist() {
        guard let data = try? JSONEncoder().encode(bookmarks),
              data.count <= Self.maxEncodedBytes
        else { return }
        UserDefaults.standard.set(data, forKey: Self.defaultsKey)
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

/// Toolbar star for the current page.
struct BookmarkButton: View {
    @ObservedObject var store: BookmarkStore
    var accountID: UUID?
    var currentURL: URL?
    var currentTitle: String = ""
    var language: LanguageMode = .system

    var body: some View {
        let active = store.isBookmarked(
            url: currentURL, accountID: accountID
        )
        Button {
            guard let currentURL else { return }
            store.toggle(
                title: currentTitle, url: currentURL,
                accountID: accountID
            )
        } label: {
            Image(systemName: active ? "star.fill" : "star")
        }
        .disabled(!BookmarkStore.isBookmarkable(currentURL))
        .accessibilityLabel(fdText(
            active ? "fd_bookmark_remove" : "fd_bookmark_add_current",
            language
        ))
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
                                store.add(
                                    title: currentTitle,
                                    url: currentURL,
                                    accountID: accountID
                                )
                                status = fdText(
                                    "fd_bookmark_added", language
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
