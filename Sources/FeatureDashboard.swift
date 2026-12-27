// FeatureDashboard.swift
// A2 账号仪表盘 + A3 额度模型/读取 + A6 排序/重命名/多选删除。
// Self-contained: this file only ADDS types; it does not modify any
// existing file. iOS 17.1.2 compatible (no iOS 18+ APIs).
//
// MARK: - Integration hooks (集成钩子, for the integrator)
//
// 1. Entry point: present `FeatureDashboardView` from ContentView /
//    ToolbarSheetHost exactly like AccountListView, e.g.
//      .sheet(isPresented: $state.showingDashboard) {
//          FeatureDashboardView(
//              store: accountStore,
//              webViewStore: webViewStore,
//              onSelect: onSelect,   // ContentView.selectAccount
//              onDelete: onDelete    // ContentView.deleteAccount (!)
//          )
//      }
//    onDelete MUST be ContentView's deleteAccount closure, not
//    store.deleteAccount directly: the closure also removes the
//    account from activatedAccountIDs and calls
//    webViewStore.forgetAccount(id:) (web-view teardown). This file
//    loops onDelete once per selected account for multi-delete.
// 2. Quota refresh on page load (optional but recommended): in
//    ContentView's webViewStore.onPageFinished, after the identity /
//    avatar probes, add
//      if let wv = webStore?.existingWebView(for: accountID),
//         let account = store?.accounts.first(where: { $0.id == accountID }) {
//          await AccountQuotaProbe.refresh(
//              account: account, webView: wv, into: .shared)
//      }
//    Without this hook the dashboard still refreshes every already
//    activated account's existing web view on appear / manual refresh.
//    It never creates or loads a web view for a non-activated account.
// 3. Localization: add the keys below to L10n.table in
//    Localization.swift. Until then this file falls back to an
//    identical built-in table (FeatureDashboardL10n) whenever
//    store.t(key) returns the key itself, so the view is fully
//    bilingual before and after integration.
// 4. Missing AccountStore interface (接口缺失): there is no
//    single-commit reorder API. `moveAccounts(fromOffsets:toOffset:)`
//    is the only reorder primitive and each call commits
//    (serialize + backup rotation + fsync). "Apply as list order"
//    therefore places accounts left-to-right with at most N-1
//    moveAccounts calls (FeatureDashboardLogic.applyOrder). Ideal
//    future API: `func reorderAccounts(ids: [UUID]) -> Bool` doing
//    one commit; swap it in there when it exists. Rename and delete
//    need no new API: rename goes through updateAccount(draft:)
//    (AccountDraft(account:) preserves avatar/color/tags), delete
//    through the onDelete closure above.
// 5. Quota cache: UserDefaults key "ml.featureDashboard.quota.v1"
//    (JSON [accountUUID: AccountQuota]). Purged per account on
//    delete from this view and pruned to live account IDs on appear.
//    No account data model / accounts.json change is required.
//
// MARK: - New localization keys (双语新键, zh / en)
//
//   dashboard_title          账号仪表盘 / Dashboard
//   dashboard_total_quota    总剩余额度 / Total remaining quota
//   dashboard_highest_quota  额度最高 / Highest quota
//   dashboard_no_accounts    还没有账号 / No accounts yet
//   dashboard_sort           排序 / Sort
//   dashboard_sort_manual    手动顺序 / Manual order
//   dashboard_sort_quota     额度最高置顶 / Highest quota first
//   dashboard_sort_name      按名称 / By name
//   dashboard_apply_order    应用为列表顺序 / Apply as list order
//   dashboard_refresh_quota  刷新额度 / Refresh quotas
//   dashboard_select         多选 / Select
//   dashboard_select_all     全选 / Select all
//   dashboard_deselect_all   取消全选 / Deselect all
//   dashboard_selected_count 已选 {count} 个 / {count} selected
//   dashboard_delete_selected 删除所选 / Delete selected
//   dashboard_delete_selected_title
//                            删除所选 {count} 个账号？ /
//                            Delete the {count} selected accounts?
//   dashboard_delete_selected_message
//                            这些账号的登录状态、Cookie 和网页数据都会被删除，此操作不可恢复。 /
//                            These accounts' sign-in state, cookies and web data will be deleted. This cannot be undone.
//   dashboard_rename         重命名 / Rename
//   dashboard_rename_hint    留空恢复自动显示邮箱/手机号；最多 16 字。 /
//                            Leave blank to show the email/phone automatically; max 16 characters.
//   dashboard_rename_failed  保存失败，名称未修改。 /
//                            Save failed; the name was not changed.
//   dashboard_move_to_top    置顶 / Move to top
//   quota_free               免费额度 / Free quota
//   quota_extra              额外额度 / Extra quota
//   quota_remaining          剩余 / Remaining
//   quota_unknown            额度未知 / Quota unknown
//   quota_plan               套餐 / Plan
//   quota_resets             重置 / Resets
//   quota_updated            更新于 / Updated
//   quota_never_updated      尚未读取额度，打开该账号页面后自动读取。 /
//                            Quota not read yet; it is read automatically after opening this account.
//   (reused existing keys: logged_in, logged_out, login_unknown,
//    delete, cancel, save, done, delete_account_title,
//    delete_account_message, name_placeholder, name_too_long)
//
// MARK: - Quota reading notes (A3)
//
// AccountQuotaProbe.script is a read-only, best-effort DOM /
// embedded-JSON / web-storage scan of the account's own muse.ai
// page (host-checked with URLPolicy.isMuseHost before injection).
// It extracts only numbers, a plan name and a reset date near
// quota/usage/subscription keywords; keys matching
// token/password/secret/auth/cookie/email/phone/session are never
// read, and nothing is sent anywhere. Any failure (login page,
// changed markup, JS error, timeout) is silent and the cached
// values are kept; a partial result only overwrites the fields it
// actually found. Free vs extra: context containing
// extra/bonus/add-on/purchased/额外/加量/购买/赠送 counts as extra,
// everything else as the free/included bucket.

import Combine
import Foundation
import SwiftUI
import WebKit

// MARK: - A3: Quota model

/// Last known quota for one account. Free (included with the
/// plan) and extra (purchased/bonus) buckets are kept separately;
/// every field is optional because the page may only expose some
/// of them. Fractions are remaining/total in 0...1 when known.
struct AccountQuota: Codable, Equatable {
    var accountID: UUID
    var freeRemaining: Double?
    var freeTotal: Double?
    var freeFraction: Double?
    var extraRemaining: Double?
    var extraTotal: Double?
    var extraFraction: Double?
    var planName: String?
    var resetAt: Date?
    var unit: String?
    var source: String?
    var updatedAt: Date

    init(accountID: UUID, updatedAt: Date = Date()) {
        self.accountID = accountID
        self.updatedAt = updatedAt
    }

    /// Remaining fraction for a bucket: explicit fraction wins,
    /// otherwise remaining/total, otherwise nil (unknown bar).
    static func fraction(
        remaining: Double?, total: Double?, explicit: Double?
    ) -> Double? {
        if let explicit, explicit.isFinite {
            return min(1, max(0, explicit))
        }
        guard let remaining, let total, total > 0,
              remaining.isFinite, total.isFinite else {
            return nil
        }
        return min(1, max(0, remaining / total))
    }

    var freeBarFraction: Double? {
        Self.fraction(
            remaining: freeRemaining, total: freeTotal,
            explicit: freeFraction
        )
    }

    var extraBarFraction: Double? {
        Self.fraction(
            remaining: extraRemaining, total: extraTotal,
            explicit: extraFraction
        )
    }

    var hasExtra: Bool {
        extraRemaining != nil || extraTotal != nil || extraFraction != nil
    }

    var hasAnyValue: Bool {
        freeRemaining != nil || freeTotal != nil || freeFraction != nil
            || hasExtra || planName != nil
    }

    /// Sort key for "highest quota first". Absolute remaining
    /// (free + extra) when known; a fraction-only account ranks
    /// below any absolute value but above unknown, scaled into
    /// (0, 1) so ordering stays deterministic. nil = unknown.
    var sortScore: Double? {
        let absolute = [freeRemaining, extraRemaining]
            .compactMap { $0 }
        if !absolute.isEmpty {
            return absolute.reduce(0, +)
        }
        if let freeBarFraction {
            return freeBarFraction
        }
        if let extraBarFraction {
            return extraBarFraction
        }
        return nil
    }
}

/// Partial probe result; nil fields mean "not found this time"
/// and must never erase cached values.
struct ParsedAccountQuota: Equatable {
    var freeRemaining: Double?
    var freeTotal: Double?
    var freeFraction: Double?
    var extraRemaining: Double?
    var extraTotal: Double?
    var extraFraction: Double?
    var planName: String?
    var resetAt: Date?
    var unit: String?
    var source: String?

    var isEmpty: Bool {
        freeRemaining == nil && freeTotal == nil && freeFraction == nil
            && extraRemaining == nil && extraTotal == nil
            && extraFraction == nil && planName == nil
            && resetAt == nil
    }
}

/// Per-account quota cache, persisted in UserDefaults. The shared
/// instance is what the dashboard and the optional onPageFinished
/// hook both write to.
@MainActor
final class AccountQuotaStore: ObservableObject {
    static let shared = AccountQuotaStore()

    @Published private(set) var quotas: [UUID: AccountQuota] = [:]

    private let defaults: UserDefaults
    private static let defaultsKey = "ml.featureDashboard.quota.v1"

    init(defaults: UserDefaults = .standard) {
        self.defaults = defaults
        quotas = Self.load(from: defaults)
    }

    func quota(for accountID: UUID) -> AccountQuota? {
        quotas[accountID]
    }

    /// Merge a probe result over the cached value. Empty/failed
    /// probes are a silent no-op (old values kept, updatedAt not
    /// touched). Returns true when something was stored.
    @discardableResult
    func apply(_ parsed: ParsedAccountQuota, for accountID: UUID) -> Bool {
        guard !parsed.isEmpty else { return false }
        var quota = quotas[accountID] ?? AccountQuota(accountID: accountID)
        if let value = parsed.freeRemaining { quota.freeRemaining = value }
        if let value = parsed.freeTotal { quota.freeTotal = value }
        if let value = parsed.freeFraction { quota.freeFraction = value }
        if let value = parsed.extraRemaining { quota.extraRemaining = value }
        if let value = parsed.extraTotal { quota.extraTotal = value }
        if let value = parsed.extraFraction { quota.extraFraction = value }
        if let value = parsed.planName { quota.planName = value }
        if let value = parsed.resetAt { quota.resetAt = value }
        if let value = parsed.unit { quota.unit = value }
        if let value = parsed.source { quota.source = value }
        quota.updatedAt = Date()
        quotas[accountID] = quota
        save()
        return true
    }

    func purge(accountID: UUID) {
        guard quotas.removeValue(forKey: accountID) != nil else { return }
        save()
    }

    /// Drop cache entries for accounts that no longer exist
    /// (deleted from another screen, import replaced, ...).
    func prune(validAccountIDs: Set<UUID>) {
        let stale = quotas.keys.filter { !validAccountIDs.contains($0) }
        guard !stale.isEmpty else { return }
        for id in stale {
            quotas.removeValue(forKey: id)
        }
        save()
    }

    private func save() {
        let keyed = Dictionary(
            quotas.map { ($0.key.uuidString, $0.value) },
            uniquingKeysWith: { first, _ in first }
        )
        guard let data = try? JSONEncoder().encode(keyed) else { return }
        defaults.set(data, forKey: Self.defaultsKey)
    }

    private static func load(
        from defaults: UserDefaults
    ) -> [UUID: AccountQuota] {
        guard let data = defaults.data(forKey: defaultsKey),
              let keyed = try? JSONDecoder().decode(
                  [String: AccountQuota].self, from: data
              ) else {
            return [:]
        }
        var result: [UUID: AccountQuota] = [:]
        for (key, quota) in keyed {
            // Trust the dictionary key over the embedded ID.
            guard let id = UUID(uuidString: key) else { continue }
            var quota = quota
            quota.accountID = id
            result[id] = quota
        }
        return result
    }
}

// MARK: - A3: Quota probe (injected JS + parsing)

enum AccountQuotaProbe {
    /// Read-only best-effort scan. Returns a JSON string with the
    /// ParsedAccountQuota field names (null = not found). DOM text
    /// is scanned first (what the user sees wins), then embedded
    /// JSON / window globals / web storage fill the gaps. Bounded
    /// work: element/node/key caps throughout, no network, no
    /// clicks, no mutation.
    static let script = #"""
    (function () {
      'use strict';
      var out = {
        freeRemaining: null, freeTotal: null, freeFraction: null,
        extraRemaining: null, extraTotal: null, extraFraction: null,
        planName: null, resetAt: null, unit: null, source: null
      };
      var used = { free: null, extra: null };
      var EXTRA = /(extra|bonus|add[\s_-]?on|purchased|top[\s_-]?up|额外|加量|购买|赠送)/i;
      var BAD = /(token|password|secret|auth|cookie|email|phone|session|credential)/i;
      var KEYWORD = /(quota|usage|remaining|credits?|allowance|subscription|plan|额度|剩余|用量|积分|订阅|套餐|extra|bonus|额外|加量)/i;

      function num(v) {
        if (typeof v === 'number') { return isFinite(v) ? v : null; }
        if (typeof v === 'string') {
          var m = v.replace(/,/g, '').match(/-?\d+(?:\.\d+)?\s*([kKmM])?/);
          if (!m) { return null; }
          var n = parseFloat(m[0]);
          if (m[1]) { n *= (m[1].toLowerCase() === 'k' ? 1e3 : 1e6); }
          return isFinite(n) ? n : null;
        }
        return null;
      }
      function set(bucket, field, value, source) {
        if (value === null || value === undefined ||
            !isFinite(value) || value < 0 || value > 1e9) { return; }
        var key = bucket + field;
        if (out[key] === null) {
          out[key] = value;
          if (!out.source) { out.source = source; }
        }
      }
      function bucketFor(context) {
        return EXTRA.test(context) ? 'extra' : 'free';
      }
      function noteUnit(text) {
        if (out.unit) { return; }
        if (/(credits?|积分|点数)/i.test(text)) { out.unit = 'credits'; }
        else if (/(messages?|条消息|次对话)/i.test(text)) { out.unit = 'messages'; }
      }

      // ---- DOM text scan ----
      function scanText(t) {
        if (!KEYWORD.test(t)) { return; }
        noteUnit(t);
        var bucket = bucketFor(t);
        var isUsed = /(used|usage|consumed|已用|已使用)/i.test(t) &&
                     !/(remaining|left|available|剩余|可用)/i.test(t);
        if (!out.planName &&
            /(plan|subscription|套餐|订阅|当前方案)/i.test(t)) {
          var plan = t.match(/(free|plus|pro|premium|team|enterprise|免费版|基础版|高级版|专业版)/i);
          if (plan) { out.planName = plan[1]; }
        }
        if (!out.resetAt) {
          var date = t.match(/\d{4}-\d{2}-\d{2}(?:[T ]\d{2}:\d{2}(?::\d{2})?)?/);
          if (date && /(reset|renew|expire|重置|续费|到期|恢复)/i.test(t)) {
            out.resetAt = date[0];
          }
        }
        var pair = t.match(/([\d,]+(?:\.\d+)?\s*[kKmM]?)\s*\/\s*([\d,]+(?:\.\d+)?\s*[kKmM]?)/);
        if (pair) {
          var first = num(pair[1]);
          var total = num(pair[2]);
          if (first !== null && total !== null && total > 0) {
            set(bucket, 'Total', total, 'dom');
            set(bucket, 'Remaining',
                isUsed ? Math.max(0, total - first) : first, 'dom');
            return;
          }
        }
        var pct = t.match(/(\d+(?:\.\d+)?)\s*%/);
        if (pct) {
          var f = parseFloat(pct[1]) / 100;
          if (f >= 0 && f <= 1) {
            set(bucket, 'Fraction', isUsed ? 1 - f : f, 'dom');
          }
        }
        var after = t.match(/(?:remaining|left|available|balance|剩余|可用|余额)[^\d]{0,16}([\d,]+(?:\.\d+)?\s*[kKmM]?)/i);
        if (after) { set(bucket, 'Remaining', num(after[1]), 'dom'); return; }
        var before = t.match(/([\d,]+(?:\.\d+)?\s*[kKmM]?)\s*(?:credits?\s*)?(?:remaining|left|available|剩余|可用)/i);
        if (before) { set(bucket, 'Remaining', num(before[1]), 'dom'); }
      }
      try {
        var els = document.querySelectorAll('body *');
        var scanned = 0;
        var textBudget = 200000;
        for (var i = 0; i < Math.min(els.length, 20000) &&
             scanned < 1200 && textBudget > 0; i++) {
          // Early exit once both buckets and the plan are
          // known; scanning the rest cannot change the result.
          if (out.freeRemaining !== null &&
              out.extraRemaining !== null && out.planName) { break; }
          var el = els[i];
          if (el.children && el.children.length > 3) { continue; }
          // textContent, never innerText: innerText forces a
          // synchronous layout per element, and this scan runs
          // on the page the user is looking at.
          var rawText = el.textContent || '';
          textBudget -= Math.min(rawText.length, 4096);
          if (rawText.length > 4096) { continue; }
          var text = rawText.replace(/\s+/g, ' ').trim();
          if (!text || text.length > 160) { continue; }
          scanned++;
          scanText(text);
        }
      } catch (e) { /* DOM scan is best-effort */ }

      // ---- Structured data (embedded JSON / globals / storage) ----
      var nodes = 0;
      function visitKey(key, value, context, source) {
        var k = String(key).toLowerCase();
        if (BAD.test(k)) { return; }
        var ctx = context + ' ' + k;
        if (/(plan|tier|subscription|套餐|订阅)/.test(k) &&
            typeof value === 'string' && value.length > 0 &&
            value.length <= 64 && !out.planName &&
            !/^\d+$/.test(value)) {
          out.planName = value;
          return;
        }
        if (/(reset|renew|expire|refresh|重置|续费|到期)/.test(k) &&
            (typeof value === 'string' || typeof value === 'number') &&
            !out.resetAt) {
          out.resetAt = String(value);
          return;
        }
        var n = num(value);
        if (n === null) { return; }
        noteUnit(k);
        var bucket = bucketFor(ctx);
        if (/(percent|percentage|pct|ratio|fraction)/.test(k)) {
          var f = n > 1 ? n / 100 : n;
          if (f >= 0 && f <= 1) {
            if (/(used|usage|consumed|已用)/.test(ctx)) { f = 1 - f; }
            set(bucket, 'Fraction', f, source);
          }
          return;
        }
        if (/(remaining|remain|balance|available|left|剩余|可用|余额)/.test(k)) {
          set(bucket, 'Remaining', n, source);
        } else if (/(total|limit|quota|allowance|cap|总额|上限|额度)/.test(k)) {
          set(bucket, 'Total', n, source);
        } else if (/(used|usage|consumed|已用)/.test(k)) {
          if (used[bucket] === null) { used[bucket] = n; }
        } else if (/(credits?|points?|积分|点数)/.test(k)) {
          set(bucket, 'Remaining', n, source);
        }
      }
      function walk(value, context, depth, source) {
        if (nodes++ > 4000 || depth > 6 || value === null ||
            value === undefined) { return; }
        if (Array.isArray(value)) {
          for (var i = 0; i < Math.min(value.length, 50); i++) {
            walk(value[i], context, depth + 1, source);
          }
          return;
        }
        if (typeof value === 'object') {
          for (var key in value) {
            if (nodes++ > 4000) { return; }
            if (!Object.prototype.hasOwnProperty.call(value, key)) {
              continue;
            }
            var child = value[key];
            if (child === null || child === undefined ||
                typeof child === 'function') { continue; }
            if (typeof child === 'object') {
              walk(child, context + ' ' + key, depth + 1, source);
            } else {
              visitKey(key, child, context, source);
            }
          }
        }
      }
      try {
        var scripts = document.querySelectorAll(
          'script[type="application/json"], script#__NEXT_DATA__');
        var scriptBudget = 4194304;
        for (var s = 0; s < Math.min(scripts.length, 20); s++) {
          var raw = scripts[s].textContent || '';
          if (!raw || raw.length > 2097152 ||
              raw.length > scriptBudget) { continue; }
          scriptBudget -= raw.length;
          try { walk(JSON.parse(raw), '', 0, 'embedded-json'); }
          catch (e) { /* not JSON */ }
        }
      } catch (e) { /* best-effort */ }
      try {
        var windowScanned = 0;
        for (var g in window) {
          if (++windowScanned > 2000) { break; }
          if (/(subscription|quota|usage|billing)/i.test(g) &&
              !BAD.test(g)) {
            try { walk(window[g], g, 0, 'window'); } catch (e) {}
          }
        }
      } catch (e) { /* best-effort */ }
      try {
        var stores = [window.localStorage, window.sessionStorage];
        for (var st = 0; st < stores.length; st++) {
          var storage = stores[st];
          if (!storage) { continue; }
          for (var ki = 0; ki < Math.min(storage.length, 200); ki++) {
            var skey = storage.key(ki);
            if (!skey || BAD.test(skey) ||
                !/(quota|usage|subscription|billing|plan|credit)/i.test(skey)) {
              continue;
            }
            var sval = storage.getItem(skey);
            if (!sval || sval.length > 524288 ||
                sval.length > scriptBudget) { continue; }
            scriptBudget -= sval.length;
            try { walk(JSON.parse(sval), skey, 0, 'storage'); }
            catch (e) { /* not JSON */ }
          }
        }
      } catch (e) { /* storage may be unavailable */ }

      // Derive remaining from total - used when only those exist.
      ['free', 'extra'].forEach(function (bucket) {
        if (out[bucket + 'Remaining'] === null &&
            out[bucket + 'Total'] !== null && used[bucket] !== null) {
          set(bucket, 'Remaining',
              Math.max(0, out[bucket + 'Total'] - used[bucket]),
              'derived');
        }
      });
      return JSON.stringify(out);
    })()
    """#

    /// Validate/clamp a JS result. Anything unusable becomes nil;
    /// a fully empty result is returned as ParsedAccountQuota()
    /// with isEmpty == true (caller keeps cached values).
    static func parse(_ raw: Any?) -> ParsedAccountQuota {
        var parsed = ParsedAccountQuota()
        guard let json = raw as? String,
              json.count <= 65_536,
              let data = json.data(using: .utf8),
              let object = try? JSONSerialization.jsonObject(with: data)
                  as? [String: Any] else {
            return parsed
        }
        func amount(_ key: String) -> Double? {
            guard let number = object[key] as? NSNumber else { return nil }
            let value = number.doubleValue
            guard value.isFinite, value >= 0, value <= 1e9 else {
                return nil
            }
            return value
        }
        func fraction(_ key: String) -> Double? {
            guard let value = amount(key), value <= 1 else { return nil }
            return value
        }
        parsed.freeRemaining = amount("freeRemaining")
        parsed.freeTotal = amount("freeTotal")
        parsed.freeFraction = fraction("freeFraction")
        parsed.extraRemaining = amount("extraRemaining")
        parsed.extraTotal = amount("extraTotal")
        parsed.extraFraction = fraction("extraFraction")
        if let plan = object["planName"] as? String {
            let trimmed = plan.trimmingCharacters(
                in: .whitespacesAndNewlines
            )
            if !trimmed.isEmpty {
                parsed.planName = String(trimmed.prefix(64))
            }
        }
        if let unit = object["unit"] as? String, !unit.isEmpty {
            parsed.unit = String(unit.prefix(16))
        }
        if let source = object["source"] as? String, !source.isEmpty {
            parsed.source = String(source.prefix(32))
        }
        parsed.resetAt = parseResetDate(object["resetAt"])
        return parsed
    }

    private static func parseResetDate(_ raw: Any?) -> Date? {
        let now = Date()
        let horizon = now.addingTimeInterval(366 * 24 * 3600)
        func valid(_ date: Date) -> Date? {
            // A reset in the past is stale page data; ignore it
            // rather than overwriting a cached future reset.
            date > now.addingTimeInterval(-3600) && date <= horizon
                ? date : nil
        }
        if let number = raw as? NSNumber {
            let value = number.doubleValue
            // Epoch seconds or milliseconds.
            let seconds = value > 1e11 ? value / 1000 : value
            guard seconds.isFinite, seconds > 0 else { return nil }
            return valid(Date(timeIntervalSince1970: seconds))
        }
        guard let string = raw as? String, !string.isEmpty else {
            return nil
        }
        if let epoch = Double(string) {
            return parseResetDate(NSNumber(value: epoch))
        }
        let iso = ISO8601DateFormatter()
        iso.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        if let date = iso.date(from: string) { return valid(date) }
        iso.formatOptions = [.withInternetDateTime]
        if let date = iso.date(from: string) { return valid(date) }
        for format in ["yyyy-MM-dd HH:mm:ss", "yyyy-MM-dd HH:mm",
                       "yyyy-MM-dd"] {
            let formatter = DateFormatter()
            formatter.locale = Locale(identifier: "en_US_POSIX")
            formatter.dateFormat = format
            if let date = formatter.date(from: string) {
                return valid(date)
            }
        }
        return nil
    }

    /// Inject the probe into one account's existing web view and
    /// merge the result into the cache. Silent on every failure:
    /// non-muse.ai page, JS error, timeout, empty result.
    @MainActor
    @discardableResult
    static func refresh(
        account: Account,
        webView: WKWebView,
        into quotaStore: AccountQuotaStore
    ) async -> Bool {
        guard URLPolicy.isMuseHost(webView.url?.host) else {
            return false
        }
        // B7: quota probes are expensive DOM scans; the
        // governor caps concurrency and per-account rate so a
        // dashboard refresh + page-finish probe cannot stack
        // scans on the same page. No retry: re-running the
        // scan would double its cost for a best-effort read.
        let raw = try? await RequestGovernor.sharedPageProbe.run(
            key: "quota-probe:\(account.id.uuidString)"
        ) { @MainActor in
            // Host re-check after the governor wait: the page may
            // have navigated off muse.ai while queued, and the
            // probe must not run its DOM scan there.
            guard URLPolicy.isMuseHost(webView.url?.host) else {
                return nil as String?
            }
            let result = await evaluateWithTimeout(script, in: webView)
            guard URLPolicy.isMuseHost(webView.url?.host) else {
                return nil as String?
            }
            return result
        }
        let parsed = parse(raw)
        guard !parsed.isEmpty else { return false }
        return quotaStore.apply(parsed, for: account.id)
    }

    /// Refresh every account that already has a live web view,
    /// serially (one DOM scan at a time). Never creates/loads a
    /// web view for a non-activated account.
    @MainActor
    static func refreshActivated(
        accounts: [Account],
        webViewStore: WebViewStore,
        into quotaStore: AccountQuotaStore
    ) async {
        for account in accounts {
            guard !Task.isCancelled,
                  let webView = webViewStore.existingWebView(
                      for: account.id
                  ) else {
                continue
            }
            await refresh(
                account: account, webView: webView, into: quotaStore
            )
        }
    }

    /// evaluateJavaScript with a 5s timeout race, same pattern as
    /// TaskBoardStore: a hung WebContent process must not stall
    /// the refresh loop; the late completion is dropped.
    @MainActor
    private final class EvaluationRace {
        private var resumed = false
        private let continuation: CheckedContinuation<String?, Never>
        var timeoutWorkItem: DispatchWorkItem?

        init(_ continuation: CheckedContinuation<String?, Never>) {
            self.continuation = continuation
        }

        func resume(_ value: String?) {
            guard !resumed else { return }
            resumed = true
            timeoutWorkItem?.cancel()
            timeoutWorkItem = nil
            continuation.resume(returning: value)
        }
    }

    @MainActor
    private static func evaluateWithTimeout(
        _ script: String, in webView: WKWebView
    ) async -> String? {
        await withCheckedContinuation { continuation in
            let race = EvaluationRace(continuation)
            webView.evaluateJavaScript(script) { result, _ in
                let value = result as? String
                MainActor.assumeIsolated { race.resume(value) }
            }
            let timeout = DispatchWorkItem {
                MainActor.assumeIsolated { race.resume(nil) }
            }
            race.timeoutWorkItem = timeout
            DispatchQueue.main.asyncAfter(
                deadline: .now() + 5, execute: timeout
            )
        }
    }
}

// MARK: - A6: Sorting / rename / multi-select logic

enum AccountDashboardSortMode: String, CaseIterable {
    case manual
    case quota
    case name
}

/// Pure, testable logic behind the dashboard. All mutations go
/// through existing AccountStore interfaces (see header note 4).
enum FeatureDashboardLogic {
    /// Display order for a sort mode. Manual = store order.
    static func sorted(
        accounts: [Account],
        quotas: [UUID: AccountQuota],
        mode: AccountDashboardSortMode
    ) -> [Account] {
        switch mode {
        case .manual:
            return accounts
        case .quota:
            return sortedByQuota(accounts: accounts, quotas: quotas)
        case .name:
            return sortedByName(accounts: accounts)
        }
    }

    /// A2: highest quota first. Known scores descending; unknown
    /// quota sinks to the bottom; ties (and unknowns) keep store
    /// order, so the result is stable across refreshes that do
    /// not change the ranking.
    static func sortedByQuota(
        accounts: [Account],
        quotas: [UUID: AccountQuota]
    ) -> [Account] {
        accounts.enumerated().sorted { lhs, rhs in
            let left = quotas[lhs.element.id]?.sortScore
            let right = quotas[rhs.element.id]?.sortScore
            switch (left, right) {
            case let (left?, right?) where left != right:
                return left > right
            case (_?, nil):
                return true
            case (nil, _?):
                return false
            default:
                return lhs.offset < rhs.offset
            }
        }.map(\.element)
    }

    static func sortedByName(accounts: [Account]) -> [Account] {
        accounts.enumerated().sorted { lhs, rhs in
            let order = lhs.element.displayName
                .localizedStandardCompare(rhs.element.displayName)
            if order != .orderedSame {
                return order == .orderedAscending
            }
            return lhs.offset < rhs.offset
        }.map(\.element)
    }

    // MARK: Selection

    static func toggleSelection(
        _ selected: Set<UUID>, accountID: UUID
    ) -> Set<UUID> {
        var next = selected
        if next.contains(accountID) {
            next.remove(accountID)
        } else {
            next.insert(accountID)
        }
        return next
    }

    /// Selected accounts in store order (deletion order), ignoring
    /// IDs that no longer exist.
    static func selectedAccounts(
        accounts: [Account], selected: Set<UUID>
    ) -> [Account] {
        accounts.filter { selected.contains($0.id) }
    }

    // MARK: Mutations (existing interfaces only)

    /// Rename via updateAccount(draft:). AccountDraft(account:)
    /// carries avatar/color/tags over unchanged; an empty name
    /// restores automatic email/phone display, matching the edit
    /// form. Returns false on invalid name (>16) or save failure.
    @MainActor
    @discardableResult
    static func rename(
        store: AccountStore, account: Account, to newName: String
    ) -> Bool {
        let trimmed = newName.trimmingCharacters(
            in: .whitespacesAndNewlines
        )
        guard trimmed.count <= 16 else { return false }
        var draft = AccountDraft(account: account)
        draft.name = trimmed
        return store.updateAccount(draft: draft)
    }

    /// Move one account to the top of the manual order.
    @MainActor
    static func moveToTop(store: AccountStore, account: Account) {
        guard let index = store.accounts.firstIndex(
            where: { $0.id == account.id }
        ), index > 0 else {
            return
        }
        store.moveAccounts(fromOffsets: IndexSet(integer: index), toOffset: 0)
    }

    /// Persist a full display order (e.g. quota-sorted) as the
    /// manual list order in ONE commit (AccountStore
    /// .reorderAccounts): all-or-nothing, one serialize/rotate/
    /// fsync, instead of up to N-1 move commits that could stop
    /// half-applied. Returns (moves performed, success); moves
    /// is 1 when a commit landed, 0 for a no-op/failure.
    @MainActor
    @discardableResult
    static func applyOrder(
        store: AccountStore, orderedIDs: [UUID]
    ) -> (moves: Int, success: Bool) {
        guard orderedIDs.count == store.accounts.count,
              Set(orderedIDs) == Set(store.accounts.map(\.id)) else {
            return (0, false)
        }
        if store.accounts.map(\.id) == orderedIDs {
            return (0, true)
        }
        let ok = store.reorderAccounts(orderedIDs: orderedIDs)
        return (ok ? 1 : 0, ok)
    }

    /// Multi-delete: one onDelete call per selected account, in
    /// store order, so ContentView's teardown (activated set,
    /// webViewStore.forgetAccount, selection replacement) runs
    /// for each. Quota cache entries are purged here. Returns
    /// the IDs actually handed to onDelete.
    @MainActor
    @discardableResult
    static func deleteSelected(
        accounts: [Account],
        selected: Set<UUID>,
        quotaStore: AccountQuotaStore,
        onDelete: (Account) -> Void
    ) -> [UUID] {
        let targets = selectedAccounts(
            accounts: accounts, selected: selected
        )
        for account in targets {
            onDelete(account)
            quotaStore.purge(accountID: account.id)
        }
        return targets.map(\.id)
    }
}

// MARK: - Bilingual fallback (until keys land in Localization.swift)

/// Identical wording to the header key table. Used only when
/// store.t(key) returns the key itself (key not yet integrated).
enum FeatureDashboardL10n {
    @MainActor
    static func text(_ key: String, store: AccountStore) -> String {
        let integrated = store.t(key)
        if integrated != key {
            return integrated
        }
        let isChinese = L10n.resolvedLanguage(store.languageMode) == .zh
        guard let entry = table[key] else { return key }
        return isChinese ? entry.zh : entry.en
    }

    @MainActor
    static func text(
        _ key: String, store: AccountStore, count: Int
    ) -> String {
        text(key, store: store)
            .replacingOccurrences(of: "{count}", with: String(count))
    }

    private struct Entry {
        let zh: String
        let en: String
    }

    private static let table: [String: Entry] = [
        "dashboard_title": Entry(zh: "账号仪表盘", en: "Dashboard"),
        "dashboard_total_quota": Entry(
            zh: "总剩余额度", en: "Total remaining quota"
        ),
        "dashboard_highest_quota": Entry(
            zh: "额度最高", en: "Highest quota"
        ),
        "dashboard_no_accounts": Entry(
            zh: "还没有账号", en: "No accounts yet"
        ),
        "dashboard_sort": Entry(zh: "排序", en: "Sort"),
        "dashboard_sort_manual": Entry(
            zh: "手动顺序", en: "Manual order"
        ),
        "dashboard_sort_quota": Entry(
            zh: "额度最高置顶", en: "Highest quota first"
        ),
        "dashboard_sort_name": Entry(zh: "按名称", en: "By name"),
        "dashboard_apply_order": Entry(
            zh: "应用为列表顺序", en: "Apply as list order"
        ),
        "dashboard_refresh_quota": Entry(
            zh: "刷新额度", en: "Refresh quotas"
        ),
        "dashboard_select": Entry(zh: "多选", en: "Select"),
        "dashboard_select_all": Entry(zh: "全选", en: "Select all"),
        "dashboard_deselect_all": Entry(
            zh: "取消全选", en: "Deselect all"
        ),
        "dashboard_selected_count": Entry(
            zh: "已选 {count} 个", en: "{count} selected"
        ),
        "dashboard_delete_selected": Entry(
            zh: "删除所选", en: "Delete selected"
        ),
        "dashboard_delete_selected_title": Entry(
            zh: "删除所选 {count} 个账号？",
            en: "Delete the {count} selected accounts?"
        ),
        "dashboard_delete_selected_message": Entry(
            zh: "这些账号的登录状态、Cookie 和网页数据都会被删除，此操作不可恢复。",
            en: "These accounts' sign-in state, cookies and web data will be deleted. This cannot be undone."
        ),
        "dashboard_rename": Entry(zh: "重命名", en: "Rename"),
        "dashboard_rename_hint": Entry(
            zh: "留空恢复自动显示邮箱/手机号；最多 16 字。",
            en: "Leave blank to show the email/phone automatically; max 16 characters."
        ),
        "dashboard_rename_failed": Entry(
            zh: "保存失败，名称未修改。",
            en: "Save failed; the name was not changed."
        ),
        "dashboard_move_to_top": Entry(zh: "置顶", en: "Move to top"),
        "quota_free": Entry(zh: "免费额度", en: "Free quota"),
        "quota_extra": Entry(zh: "额外额度", en: "Extra quota"),
        "quota_remaining": Entry(zh: "剩余", en: "Remaining"),
        "quota_unknown": Entry(zh: "额度未知", en: "Quota unknown"),
        "quota_plan": Entry(zh: "套餐", en: "Plan"),
        "quota_resets": Entry(zh: "重置", en: "Resets"),
        "quota_updated": Entry(zh: "更新于", en: "Updated"),
        "quota_never_updated": Entry(
            zh: "尚未读取额度，打开该账号页面后自动读取。",
            en: "Quota not read yet; it is read automatically after opening this account."
        )
    ]
}

// MARK: - A2: Dashboard view

/// Account card grid: avatar / name / login state / quota bars,
/// with sort modes (manual, highest-quota-first, name), rename,
/// move-to-top and multi-select delete (A6).
struct FeatureDashboardView: View {
    @Environment(\.featureDensity) private var density
    @ObservedObject var store: AccountStore
    @ObservedObject private var quotaStore: AccountQuotaStore
    var webViewStore: WebViewStore?
    @Environment(\.dismiss) private var dismiss

    @AppStorage("ml.featureDashboard.sortMode")
    private var sortModeRaw = AccountDashboardSortMode.quota.rawValue
    @State private var isSelecting = false
    @State private var selectedIDs: Set<UUID> = []
    @State private var renamingAccount: Account?
    @State private var deletingAccount: Account?
    @State private var confirmingMultiDelete = false
    @State private var isRefreshingQuota = false
    @State private var showingApplyOrderFailure = false
    @State private var refreshTask: Task<Void, Never>?

    var onSelect: (Account) -> Void
    var onDelete: (Account) -> Void

    init(
        store: AccountStore,
        quotaStore: AccountQuotaStore = .shared,
        webViewStore: WebViewStore? = nil,
        onSelect: @escaping (Account) -> Void,
        onDelete: @escaping (Account) -> Void
    ) {
        self.store = store
        self.quotaStore = quotaStore
        self.webViewStore = webViewStore
        self.onSelect = onSelect
        self.onDelete = onDelete
    }

    private func t(_ key: String) -> String {
        FeatureDashboardL10n.text(key, store: store)
    }

    private var sortMode: AccountDashboardSortMode {
        AccountDashboardSortMode(rawValue: sortModeRaw) ?? .quota
    }

    private var displayedAccounts: [Account] {
        FeatureDashboardLogic.sorted(
            accounts: store.accounts,
            quotas: quotaStore.quotas,
            mode: sortMode
        )
    }

    /// Sum of known absolute remaining quota across accounts.
    private var totalRemaining: Double? {
        let values = store.accounts.compactMap { account -> Double? in
            guard let quota = quotaStore.quota(for: account.id) else {
                return nil
            }
            let parts = [quota.freeRemaining, quota.extraRemaining]
                .compactMap { $0 }
            return parts.isEmpty ? nil : parts.reduce(0, +)
        }
        return values.isEmpty ? nil : values.reduce(0, +)
    }

    var body: some View {
        NavigationStack {
            Group {
                if store.accounts.isEmpty {
                    VStack(spacing: 12) {
                        Image(systemName: "person.crop.circle.badge.questionmark")
                            .font(.largeTitle)
                            .foregroundColor(.secondary)
                        Text(t("dashboard_no_accounts"))
                            .foregroundColor(.secondary)
                    }
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                } else {
                    ScrollView {
                        VStack(
                            alignment: .leading,
                            spacing: density.rowSpacing
                        ) {
                            summaryHeader
                            LazyVGrid(
                                columns: [
                                    GridItem(
                                        .adaptive(minimum: 160),
                                        spacing: density.rowSpacing
                                    )
                                ],
                                spacing: density.rowSpacing
                            ) {
                                ForEach(
                                    Array(displayedAccounts.enumerated()),
                                    id: \.element.id
                                ) { index, account in
                                    card(account, index: index)
                                }
                            }
                        }
                        .padding(density.horizontalPadding)
                    }
                }
            }
            .navigationTitle(t("dashboard_title"))
            .navigationBarTitleDisplayMode(.inline)
            .toolbar { toolbarContent }
            .safeAreaInset(edge: .bottom) {
                if isSelecting {
                    selectionBar
                }
            }
            .sheet(item: $renamingAccount) { account in
                AccountRenameSheet(store: store, account: account)
            }
            .confirmationDialog(
                store.t("delete_account_title"),
                isPresented: Binding(
                    get: { deletingAccount != nil },
                    set: { if !$0 { deletingAccount = nil } }
                ),
                titleVisibility: .visible
            ) {
                Button(store.t("delete"), role: .destructive) {
                    if let deletingAccount {
                        onDelete(deletingAccount)
                        quotaStore.purge(accountID: deletingAccount.id)
                        selectedIDs.remove(deletingAccount.id)
                    }
                    deletingAccount = nil
                }
                Button(store.t("cancel"), role: .cancel) {
                    deletingAccount = nil
                }
            } message: {
                Text(store.t("delete_account_message"))
            }
            .confirmationDialog(
                FeatureDashboardL10n.text(
                    "dashboard_delete_selected_title",
                    store: store, count: selectedIDs.count
                ),
                isPresented: $confirmingMultiDelete,
                titleVisibility: .visible
            ) {
                Button(t("dashboard_delete_selected"), role: .destructive) {
                    FeatureDashboardLogic.deleteSelected(
                        accounts: store.accounts,
                        selected: selectedIDs,
                        quotaStore: quotaStore,
                        onDelete: onDelete
                    )
                    selectedIDs = []
                    isSelecting = false
                }
                Button(store.t("cancel"), role: .cancel) {}
            } message: {
                Text(t("dashboard_delete_selected_message"))
            }
            .alert(
                store.t("save_failed"),
                isPresented: $showingApplyOrderFailure
            ) {
                Button(store.t("ok"), role: .cancel) {}
            }
            .onAppear {
                quotaStore.prune(
                    validAccountIDs: Set(store.accounts.map(\.id))
                )
                // Same deferral as AccountListView: past the
                // sheet animation.
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.4) {
                    store.refreshLoginStates()
                }
                refreshQuotas()
            }
            .onDisappear {
                refreshTask?.cancel()
                refreshTask = nil
            }
            .onChange(of: store.accounts) { _, accounts in
                // Drop selections for accounts deleted elsewhere.
                selectedIDs.formIntersection(Set(accounts.map(\.id)))
            }
        }
    }

    private var summaryHeader: some View {
        HStack(spacing: 8) {
            Image(systemName: "gauge.with.dots.needle.67percent")
                .foregroundColor(.secondary)
            Text(t("dashboard_total_quota"))
                .font(.subheadline)
                .foregroundColor(.secondary)
            Spacer()
            Text(
                totalRemaining.map {
                    AccountQuotaFormat.number($0)
                } ?? t("quota_unknown")
            )
            .font(.subheadline.weight(.semibold))
        }
    }

    @ViewBuilder
    private func card(_ account: Account, index: Int) -> some View {
        let isTopQuota = sortMode == .quota && index == 0
            && quotaStore.quota(for: account.id)?.sortScore != nil
        AccountQuotaCard(
            store: store,
            account: account,
            quota: quotaStore.quota(for: account.id),
            isSelectedAccount: account.id == store.selectedAccountID,
            isTopQuota: isTopQuota,
            isSelecting: isSelecting,
            isChecked: selectedIDs.contains(account.id)
        )
        .onTapGesture {
            if isSelecting {
                selectedIDs = FeatureDashboardLogic.toggleSelection(
                    selectedIDs, accountID: account.id
                )
            } else {
                onSelect(account)
                dismiss()
            }
        }
        .contextMenu {
            Button {
                renamingAccount = account
            } label: {
                Label(t("dashboard_rename"), systemImage: "pencil")
            }
            Button {
                FeatureDashboardLogic.moveToTop(
                    store: store, account: account
                )
            } label: {
                Label(
                    t("dashboard_move_to_top"),
                    systemImage: "arrow.up.to.line"
                )
            }
            Button(role: .destructive) {
                deletingAccount = account
            } label: {
                Label(store.t("delete"), systemImage: "trash")
            }
        }
        .accessibilityAddTraits(.isButton)
    }

    @ToolbarContentBuilder
    private var toolbarContent: some ToolbarContent {
        ToolbarItem(placement: .cancellationAction) {
            Button(store.t("done")) { dismiss() }
        }
        ToolbarItem(placement: .primaryAction) {
            HStack(spacing: 16) {
                Button {
                    refreshQuotas()
                } label: {
                    if isRefreshingQuota {
                        ProgressView()
                    } else {
                        Image(systemName: "arrow.clockwise")
                    }
                }
                .disabled(isRefreshingQuota || webViewStore == nil)
                .accessibilityLabel(t("dashboard_refresh_quota"))

                Menu {
                    ForEach(
                        AccountDashboardSortMode.allCases, id: \.rawValue
                    ) { mode in
                        Button {
                            sortModeRaw = mode.rawValue
                        } label: {
                            if mode == sortMode {
                                Label(
                                    sortModeTitle(mode),
                                    systemImage: "checkmark"
                                )
                            } else {
                                Text(sortModeTitle(mode))
                            }
                        }
                    }
                    if sortMode != .manual {
                        Divider()
                        Button {
                            let result = FeatureDashboardLogic
                                .applyOrder(
                                    store: store,
                                    orderedIDs: displayedAccounts
                                        .map(\.id)
                                )
                            if result.success {
                                sortModeRaw =
                                    AccountDashboardSortMode.manual
                                        .rawValue
                            } else {
                                showingApplyOrderFailure = true
                            }
                        } label: {
                            Label(
                                t("dashboard_apply_order"),
                                systemImage: "list.number"
                            )
                        }
                    }
                } label: {
                    Image(systemName: "arrow.up.arrow.down")
                }
                .accessibilityLabel(t("dashboard_sort"))

                Button(
                    isSelecting
                        ? store.t("done") : t("dashboard_select")
                ) {
                    withAnimation {
                        isSelecting.toggle()
                        if !isSelecting {
                            selectedIDs = []
                        }
                    }
                }
            }
        }
    }

    private func sortModeTitle(
        _ mode: AccountDashboardSortMode
    ) -> String {
        switch mode {
        case .manual: return t("dashboard_sort_manual")
        case .quota: return t("dashboard_sort_quota")
        case .name: return t("dashboard_sort_name")
        }
    }

    private var selectionBar: some View {
        HStack(spacing: 16) {
            Button(
                selectedIDs.count == store.accounts.count
                    ? t("dashboard_deselect_all")
                    : t("dashboard_select_all")
            ) {
                selectedIDs = selectedIDs.count == store.accounts.count
                    ? []
                    : Set(store.accounts.map(\.id))
            }
            .font(.subheadline)
            Spacer()
            Text(
                FeatureDashboardL10n.text(
                    "dashboard_selected_count",
                    store: store, count: selectedIDs.count
                )
            )
            .font(.subheadline)
            .foregroundColor(.secondary)
            Spacer()
            Button(role: .destructive) {
                confirmingMultiDelete = true
            } label: {
                Label(
                    t("dashboard_delete_selected"),
                    systemImage: "trash"
                )
            }
            .font(.subheadline.weight(.semibold))
            .disabled(selectedIDs.isEmpty)
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 10)
        .background(.bar)
    }

    private func refreshQuotas() {
        guard let webViewStore, !isRefreshingQuota else { return }
        isRefreshingQuota = true
        let accounts = store.accounts
        let quotas = quotaStore
        refreshTask = Task { @MainActor in
            await AccountQuotaProbe.refreshActivated(
                accounts: accounts,
                webViewStore: webViewStore,
                into: quotas
            )
            isRefreshingQuota = false
        }
    }
}

// MARK: - A2: Account card + quota bars

enum AccountQuotaFormat {
    // Cached: card bodies call this per bucket per render,
    // and NumberFormatter allocation is comparatively heavy.
    // Main-thread view use only.
    private static let formatter: NumberFormatter = {
        let formatter = NumberFormatter()
        formatter.numberStyle = .decimal
        formatter.minimumFractionDigits = 0
        return formatter
    }()

    static func number(_ value: Double) -> String {
        formatter.maximumFractionDigits =
            value < 10 && value != value.rounded() ? 1 : 0
        return formatter.string(from: NSNumber(value: value))
            ?? String(Int(value.rounded()))
    }

    /// "剩余 80 / 100", "剩余 80", "30%", or nil when unknown.
    static func bucketText(
        remaining: Double?,
        total: Double?,
        fraction: Double?,
        remainingLabel: String
    ) -> String? {
        if let remaining, let total {
            return "\(remainingLabel) \(number(remaining)) / \(number(total))"
        }
        if let remaining {
            return "\(remainingLabel) \(number(remaining))"
        }
        if let fraction {
            return "\(Int((fraction * 100).rounded()))%"
        }
        if let total {
            return "\(remainingLabel) ? / \(number(total))"
        }
        return nil
    }
}

/// One dashboard card: avatar, name, login state, plan, and
/// free/extra quota bars.
struct AccountQuotaCard: View {
    @ObservedObject var store: AccountStore
    var account: Account
    var quota: AccountQuota?
    var isSelectedAccount: Bool
    var isTopQuota: Bool
    var isSelecting: Bool
    var isChecked: Bool

    private func t(_ key: String) -> String {
        FeatureDashboardL10n.text(key, store: store)
    }

    private var loginState: LoginState {
        store.loginStates[account.id] ?? .unknown
    }

    private var loginStateText: String {
        switch loginState {
        case .loggedIn: return store.t("logged_in")
        case .loggedOut: return store.t("logged_out")
        case .unknown: return store.t("login_unknown")
        }
    }

    private var loginDotColor: Color {
        switch loginState {
        case .loggedIn: return Color(red: 0.20, green: 0.78, blue: 0.35)
        case .loggedOut: return Color.secondary.opacity(0.55)
        case .unknown: return Color.orange.opacity(0.8)
        }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(alignment: .top, spacing: 10) {
                AccountAvatarView(
                    store: store, account: account,
                    size: 48, circular: true
                )
                VStack(alignment: .leading, spacing: 2) {
                    Text(account.displayName)
                        .font(.subheadline.weight(.semibold))
                        .lineLimit(1)
                    if let identity = account.identity,
                       identity != account.displayName {
                        Text(identity)
                            .font(.caption2)
                            .foregroundColor(.secondary)
                            .lineLimit(1)
                    }
                    HStack(spacing: 4) {
                        Circle()
                            .fill(loginDotColor)
                            .frame(width: 7, height: 7)
                        Text(loginStateText)
                            .font(.caption2)
                            .foregroundColor(.secondary)
                            .lineLimit(1)
                    }
                }
                Spacer(minLength: 0)
                if isSelecting {
                    Image(
                        systemName: isChecked
                            ? "checkmark.circle.fill" : "circle"
                    )
                    .foregroundColor(
                        isChecked ? .accentColor : .secondary
                    )
                } else if isSelectedAccount {
                    Image(systemName: "checkmark.circle.fill")
                        .foregroundColor(.accentColor)
                }
            }

            if isTopQuota || quota?.planName != nil {
                HStack(spacing: 6) {
                    if isTopQuota {
                        badge(
                            t("dashboard_highest_quota"),
                            color: .orange
                        )
                    }
                    if let planName = quota?.planName {
                        badge(
                            "\(t("quota_plan")) \(planName)",
                            color: account.color
                        )
                    }
                }
            }

            if let quota, quota.hasAnyValue {
                QuotaBar(
                    label: t("quota_free"),
                    valueText: AccountQuotaFormat.bucketText(
                        remaining: quota.freeRemaining,
                        total: quota.freeTotal,
                        fraction: quota.freeBarFraction,
                        remainingLabel: t("quota_remaining")
                    ),
                    fraction: quota.freeBarFraction,
                    color: account.color
                )
                if quota.hasExtra {
                    QuotaBar(
                        label: t("quota_extra"),
                        valueText: AccountQuotaFormat.bucketText(
                            remaining: quota.extraRemaining,
                            total: quota.extraTotal,
                            fraction: quota.extraBarFraction,
                            remainingLabel: t("quota_remaining")
                        ),
                        fraction: quota.extraBarFraction,
                        color: .purple
                    )
                }
                footer(quota)
            } else {
                QuotaBar(
                    label: t("quota_free"),
                    valueText: t("quota_unknown"),
                    fraction: nil,
                    color: account.color
                )
                Text(t("quota_never_updated"))
                    .font(.caption2)
                    .foregroundColor(.secondary)
                    .lineLimit(2)
            }
        }
        .padding(12)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(
            RoundedRectangle(cornerRadius: 16, style: .continuous)
                .fill(Color(.secondarySystemBackground))
        )
        .overlay(
            RoundedRectangle(cornerRadius: 16, style: .continuous)
                .stroke(
                    isChecked
                        ? Color.accentColor
                        : Color.primary.opacity(0.06),
                    lineWidth: isChecked ? 2 : 1
                )
        )
        .contentShape(
            RoundedRectangle(cornerRadius: 16, style: .continuous)
        )
    }

    private func badge(_ text: String, color: Color) -> some View {
        Text(text)
            .font(.caption2.weight(.semibold))
            .foregroundColor(color)
            .lineLimit(1)
            .padding(.horizontal, 6)
            .padding(.vertical, 2)
            .background(color.opacity(0.14))
            .clipShape(Capsule())
    }

    @ViewBuilder
    private func footer(_ quota: AccountQuota) -> some View {
        VStack(alignment: .leading, spacing: 1) {
            if let resetAt = quota.resetAt, resetAt > Date() {
                Text(
                    "\(t("quota_resets")) "
                        + resetAt.formatted(
                            date: .abbreviated, time: .shortened
                        )
                )
                .font(.caption2)
                .foregroundColor(.secondary)
                .lineLimit(1)
            }
            Text(
                "\(t("quota_updated")) "
                    + quota.updatedAt.formatted(
                        date: .abbreviated, time: .shortened
                    )
            )
            .font(.caption2)
            .foregroundColor(.secondary)
            .lineLimit(1)
        }
    }
}

/// Label + value + remaining-fraction bar. Unknown fraction
/// renders an empty track (never a fake full/empty claim beyond
/// the value text next to it). Low quota turns orange/red.
struct QuotaBar: View {
    var label: String
    var valueText: String?
    var fraction: Double?
    var color: Color

    private var barColor: Color {
        guard let fraction else { return color }
        if fraction < 0.1 { return .red }
        if fraction < 0.25 { return .orange }
        return color
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 3) {
            HStack(spacing: 6) {
                Text(label)
                    .font(.caption2)
                    .foregroundColor(.secondary)
                Spacer(minLength: 0)
                Text(valueText ?? "—")
                    .font(.caption2.weight(.medium))
                    .lineLimit(1)
            }
            GeometryReader { geometry in
                ZStack(alignment: .leading) {
                    Capsule()
                        .fill(Color.primary.opacity(0.10))
                    if let fraction {
                        Capsule()
                            .fill(barColor)
                            .frame(
                                width: max(
                                    fraction > 0 ? 4 : 0,
                                    geometry.size.width
                                        * min(1, max(0, fraction))
                                )
                            )
                    }
                }
            }
            .frame(height: 6)
        }
        .accessibilityElement(children: .combine)
        .accessibilityLabel(
            "\(label) \(valueText ?? "")"
        )
    }
}

// MARK: - A6: Rename sheet

/// Standalone rename (full edit stays in AccountEditView).
/// Empty name = automatic email/phone display, same rule as the
/// edit form; >16 characters is rejected before saving.
struct AccountRenameSheet: View {
    @ObservedObject var store: AccountStore
    var account: Account
    @Environment(\.dismiss) private var dismiss

    @State private var name: String
    @State private var saveFailed = false

    init(store: AccountStore, account: Account) {
        self.store = store
        self.account = account
        _name = State(
            initialValue: account.nameIsCustom ? account.name : ""
        )
    }

    private func t(_ key: String) -> String {
        FeatureDashboardL10n.text(key, store: store)
    }

    private var trimmedName: String {
        name.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    var body: some View {
        NavigationStack {
            Form {
                Section {
                    TextField(
                        store.t("name_placeholder"), text: $name
                    )
                    .textInputAutocapitalization(.never)
                    .autocorrectionDisabled()
                    if trimmedName.count > 16 {
                        Text(store.t("name_too_long"))
                            .font(.footnote)
                            .foregroundColor(.red)
                    }
                    if saveFailed {
                        Text(t("dashboard_rename_failed"))
                            .font(.footnote)
                            .foregroundColor(.red)
                    }
                } footer: {
                    Text(t("dashboard_rename_hint"))
                }
            }
            .navigationTitle(t("dashboard_rename"))
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button(store.t("cancel")) { dismiss() }
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button(store.t("save")) {
                        // Re-read the live account so a concurrent
                        // identity/avatar update is not clobbered
                        // by the stale copy this sheet opened with.
                        let live = store.accounts.first(
                            where: { $0.id == account.id }
                        ) ?? account
                        if FeatureDashboardLogic.rename(
                            store: store, account: live, to: name
                        ) {
                            dismiss()
                        } else {
                            saveFailed = true
                        }
                    }
                    .disabled(trimmedName.count > 16)
                }
            }
        }
        .presentationDetents([.medium])
    }
}
