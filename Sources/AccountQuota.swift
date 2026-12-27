// AccountQuota.swift
// A3 quota model / cache / read-only page probe. This is a
// data layer only: it feeds group-chat quota-aware account
// picking (WorkGroupViews adapter -> GroupQuotaSnapshot) and
// has no UI of its own. iOS 17.1.2 compatible.
//
// Quota cache: UserDefaults key "ml.accountQuota.v1"
// (JSON [accountUUID: AccountQuota]), purged per account on
// deletion. AccountQuotaProbe.script is a read-only,
// best-effort DOM / embedded-JSON / web-storage scan of the
// account's own muse.ai page (host-checked with
// URLPolicy.isMuseHost before injection). It extracts only
// numbers, a plan name and a reset date near quota/usage/
// subscription keywords; keys matching
// token/password/secret/auth/cookie/email/phone/session are
// never read, and nothing is sent anywhere. Any failure
// (login page, changed markup, JS error, timeout) is silent
// and cached values are kept; a partial result only
// overwrites the fields it actually found.

import Combine
import Foundation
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

/// Per-account quota cache, persisted in UserDefaults. The
/// shared instance is written by the onPageFinished probe and
/// read by group-chat quota-aware account picking.
@MainActor
final class AccountQuotaStore: ObservableObject {
    static let shared = AccountQuotaStore()

    @Published private(set) var quotas: [UUID: AccountQuota] = [:]

    private let defaults: UserDefaults
    private static let defaultsKey = "ml.accountQuota.v1"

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
        // governor caps concurrency and per-account rate so
        // repeated page-finish probes cannot stack scans on
        // the same page. No retry: re-running the scan would
        // double its cost for a best-effort read.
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

