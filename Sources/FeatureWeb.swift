import Combine
import Foundation
import SwiftUI
import UIKit
import WebKit

// MARK: - FeatureWeb integration notes
//
// Self-contained components for A1 / A9 / B2 / C1 / C2 / A8.
// This file intentionally modifies no existing type; every hook
// below is opt-in so integration can land one feature at a time.
//
// New L10n keys to add to Localization.swift's table (until they
// land, FeatureWebL10n falls back to the same wording inline, so
// the UI never shows a raw key):
//
//   "feature_desktop_ua"
//       zh: "桌面版网页（桌面 UA）"
//       en: "Desktop site (desktop user agent)"
//   "feature_desktop_ua_note"
//       zh: "开启后以桌面 Safari 的身份加载页面，布局可能变为桌面版；切换会刷新当前页面。"
//       en: "Loads pages as desktop Safari; the layout may switch to the desktop version. Toggling reloads the current page."
//   "feature_find_in_page"
//       zh: "页内查找"
//       en: "Find in page"
//   "feature_download_complete"
//       zh: "下载完成"
//       en: "Download complete"
//   "feature_download_saved"
//       zh: "已保存到「文件 → 我的 iPhone → Muse Launcher → Downloads」。"
//       en: "Saved to Files > On My iPhone > Muse Launcher > Downloads."
//   "feature_download_share"
//       zh: "分享文件"
//       en: "Share file"
//   "feature_download_too_large"
//       zh: "文件超过 512MB 上限，已取消下载，未保存到本地。"
//       en: "The file exceeds the 512 MB limit; the download was cancelled and nothing was saved."
//   "feature_login_title"
//       zh: "这个账号尚未登录"
//       en: "This account is not signed in"
//   "feature_login_message"
//       zh: "登录后即可继续使用该账号的对话。登录状态只保存在本机，并与其他账号隔离。"
//       en: "Sign in to continue with this account's conversations. The sign-in state stays on this device and is isolated from other accounts."
//   "feature_login_continue"
//       zh: "前往登录"
//       en: "Go to sign in"
//   "feature_login_dismiss"
//       zh: "稍后再说"
//       en: "Not now"
//   "feature_login_account"
//       zh: "账号"
//       en: "Account"
//
// Existing keys reused as-is: "ok", "cancel", "download_failed",
// "download_missing".
//
// Integration hooks (detail in each section):
//   A1  WebViewStore.makeWebView:
//       `DesktopUserAgent.apply(to: webView, reload: false)`
//       (desktop UA off = customUserAgent nil, system UA);
//       SettingsView: add DesktopUserAgentToggle and, on change,
//       apply to every live web view (existingWebView(for:)).
//   A9  WebViewStore: seed resumeURLs / initialURL from
//       LastChatURLStore.load(accountID:) when no in-memory
//       resume URL exists; save on navigation-state URL change
//       (or in handlePageFinished) and clear in forgetAccount.
//   B2  WebViewStore.installUserScripts: add
//       ReadingPosition.userScript() there (NOT one-off: that
//       function removeAllUserScripts() on every theme change
//       and would wipe a script installed anywhere else).
//   C1  WebViewStore.makeWebView: FindInPage.enable(on:);
//       toolbar button: FindInPage.present(on: selectedWebView).
//   C2  BrowserWebViewDelegate already implements the full
//       WKDownload -> Documents/Downloads path for account
//       pages; do NOT forward those downloads here as well.
//       FeatureDownloadHandler is for web views that have no
//       such delegate (popups, a future login web view), or as
//       a drop-in if the share sheet is preferred over the
//       existing export-picker completion dialog.
//   A8  ContentView.webViewArea overlay: show LoginPromptOverlay
//       when the selected account's login state is .loggedOut
//       (never .unknown) and the user has not dismissed it for
//       this account/session.

/// L10n lookup with an inline fallback for keys that have not
/// been added to Localization.swift yet. Once a key lands in
/// the table, L10n.text returns the table wording and the
/// fallback is never reached.
enum FeatureWebL10n {
    static func text(_ key: String, language: LanguageMode) -> String {
        let fromTable = L10n.text(key, language: language)
        if fromTable != key { return fromTable }
        guard let entry = fallback[key] else { return key }
        return L10n.resolvedLanguage(language) == .zh ? entry.zh : entry.en
    }

    private struct Entry {
        let zh: String
        let en: String
    }

    private static let fallback: [String: Entry] = [
        "feature_desktop_ua": Entry(
            zh: "桌面版网页（桌面 UA）",
            en: "Desktop site (desktop user agent)"
        ),
        "feature_desktop_ua_note": Entry(
            zh: "开启后以桌面 Safari 的身份加载页面，布局可能变为桌面版；切换会刷新当前页面。",
            en: "Loads pages as desktop Safari; the layout may switch to the desktop version. Toggling reloads the current page."
        ),
        "feature_find_in_page": Entry(zh: "页内查找", en: "Find in page"),
        "feature_download_complete": Entry(zh: "下载完成", en: "Download complete"),
        "feature_download_saved": Entry(
            zh: "已保存到「文件 → 我的 iPhone → Muse Launcher → Downloads」。",
            en: "Saved to Files > On My iPhone > Muse Launcher > Downloads."
        ),
        "feature_download_share": Entry(zh: "分享文件", en: "Share file"),
        "feature_download_too_large": Entry(
            zh: "文件超过 512MB 上限，已取消下载，未保存到本地。",
            en: "The file exceeds the 512 MB limit; the download was cancelled and nothing was saved."
        ),
        "feature_login_title": Entry(
            zh: "这个账号尚未登录",
            en: "This account is not signed in"
        ),
        "feature_login_message": Entry(
            zh: "登录后即可继续使用该账号的对话。登录状态只保存在本机，并与其他账号隔离。",
            en: "Sign in to continue with this account's conversations. The sign-in state stays on this device and is isolated from other accounts."
        ),
        "feature_login_continue": Entry(zh: "前往登录", en: "Go to sign in"),
        "feature_login_dismiss": Entry(zh: "稍后再说", en: "Not now"),
        "feature_login_account": Entry(zh: "账号", en: "Account")
    ]
}

// MARK: - A1 Desktop user agent

/// Desktop-UA switch. One global preference (not per account):
/// the layout choice is a device habit, and a per-account UA
/// would make the same page render differently while switching
/// accounts. Default off, matching the current iPhone UA.
enum DesktopUserAgent {
    static let defaultsKey = "ml.desktopUA"

    /// Desktop Safari on macOS, used only when the user opts in.
    /// With the switch off there is no custom UA at all:
    /// customUserAgent = nil lets WebKit send this OS version's
    /// real Safari UA instead of a pinned, ageing string.
    static let desktopUserAgent =
        "Mozilla/5.0 (Macintosh; Intel Mac OS X 10_15_7) "
        + "AppleWebKit/605.1.15 (KHTML, like Gecko) "
        + "Version/18.3 Safari/605.1.15"

    /// UserDefaults.bool(forKey:) is false for a missing key,
    /// which is exactly the required default.
    static var isEnabled: Bool {
        get { UserDefaults.standard.bool(forKey: defaultsKey) }
        set { UserDefaults.standard.set(newValue, forKey: defaultsKey) }
    }

    /// Nil when disabled: assign straight to customUserAgent so
    /// WebKit falls back to the system UA for the running iOS.
    static func userAgent(enabled: Bool) -> String? {
        enabled ? desktopUserAgent : nil
    }

    /// Applies the stored preference. Returns true when the UA
    /// actually changed. Reloads only on a real change and only
    /// when a page is already loaded, so calling this from
    /// makeWebView (before the first navigation) never causes
    /// a spurious reload, and re-applying the same value from
    /// Settings is a no-op.
    @MainActor
    @discardableResult
    static func apply(to webView: WKWebView, reload: Bool = true) -> Bool {
        apply(to: webView, enabled: isEnabled, reload: reload)
    }

    @MainActor
    @discardableResult
    static func apply(
        to webView: WKWebView,
        enabled: Bool,
        reload: Bool = true
    ) -> Bool {
        let target = userAgent(enabled: enabled)
        guard webView.customUserAgent != target else { return false }
        webView.customUserAgent = target
        if reload, webView.url != nil {
            webView.reload()
        }
        return true
    }
}

/// Settings row for A1. Owns the @AppStorage binding so
/// SettingsView only has to drop it into a Section and react
/// to onChange by applying the new UA to live web views:
///
///     DesktopUserAgentToggle(language: store.languageMode) { enabled in
///         for account in store.accounts {
///             if let webView = webViewStore.existingWebView(for: account.id) {
///                 DesktopUserAgent.apply(to: webView, enabled: enabled)
///             }
///         }
///     }
struct DesktopUserAgentToggle: View {
    var language: LanguageMode
    var onChange: ((Bool) -> Void)?

    @AppStorage("ml.desktopUA") private var desktopUAEnabled = false

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            Toggle(
                FeatureWebL10n.text("feature_desktop_ua", language: language),
                isOn: $desktopUAEnabled
            )
            Text(FeatureWebL10n.text(
                "feature_desktop_ua_note", language: language
            ))
            .font(.footnote)
            .foregroundColor(.secondary)
        }
        .onChange(of: desktopUAEnabled) { _, newValue in
            onChange?(newValue)
        }
    }
}

// MARK: - A9 Last chat URL persistence

/// Per-account last muse.ai URL, persisted across launches.
/// WebViewStore.resumeURLs already covers eviction within one
/// launch; this is the on-disk counterpart used to seed it.
///
/// Only https muse.ai URLs are stored (validated on both save
/// and load, so a tampered/legacy defaults value can never
/// steer the first navigation off-domain), fragments are
/// dropped, and sign-in paths are never recorded: restoring
/// into a login page after the session was fixed elsewhere
/// would strand the user there. The URL can contain a
/// conversation id; it stays in this device's UserDefaults,
/// like the existing per-account meta-identity location.
enum LastChatURLStore {
    private static let keyPrefix = "ml.lastChatURL."
    private static let maxURLLength = 2048

    /// Path segments that mark an auth flow rather than a chat.
    private static let authPathSegments: Set<String> = [
        "login", "logout", "signin", "sign-in", "signup", "sign-up",
        "auth", "oauth", "oauth2", "callback", "sso"
    ]

    static func defaultsKey(accountID: UUID) -> String {
        keyPrefix + accountID.uuidString
    }

    /// The storable form of `url`, or nil when it must not be
    /// recorded/restored.
    static func validatedURL(_ url: URL?) -> URL? {
        guard let url,
              url.absoluteString.count <= maxURLLength,
              url.scheme?.lowercased() == "https",
              URLPolicy.isMuseHost(url.host),
              url.user == nil, url.password == nil,
              url.port == nil || url.port == 443,
              var components = URLComponents(
                  url: url, resolvingAgainstBaseURL: false
              ) else {
            return nil
        }
        let segments = components.path
            .lowercased()
            .split(separator: "/")
            .map(String.init)
        // The root is the home page, not a chat: recording it
        // would let a logged-out redirect to home overwrite
        // the conversation the user should return to, and
        // home is the fallback initial URL anyway.
        guard !segments.isEmpty,
              !segments.contains(where: { authPathSegments.contains($0) })
        else {
            return nil
        }
        components.fragment = nil
        return components.url
    }

    /// Records `url` for the account when it is a valid chat
    /// URL; invalid URLs (external sites, auth pages, about:)
    /// are ignored rather than clearing the previous value, so
    /// a detour to an external page does not lose the chat.
    /// Returns whether anything was stored.
    @discardableResult
    static func save(_ url: URL?, accountID: UUID) -> Bool {
        guard let validated = validatedURL(url) else { return false }
        UserDefaults.standard.set(
            validated.absoluteString,
            forKey: defaultsKey(accountID: accountID)
        )
        return true
    }

    /// The stored URL for the account, re-validated on the way
    /// out. A value that no longer validates is purged so it
    /// is not re-checked on every launch.
    static func load(accountID: UUID) -> URL? {
        let key = defaultsKey(accountID: accountID)
        guard let raw = UserDefaults.standard.string(forKey: key) else {
            return nil
        }
        guard let validated = validatedURL(URL(string: raw)) else {
            UserDefaults.standard.removeObject(forKey: key)
            return nil
        }
        return validated
    }

    /// Call from WebViewStore.forgetAccount / account deletion
    /// so a deleted account leaves no conversation URL behind.
    static func clear(accountID: UUID) {
        UserDefaults.standard.removeObject(
            forKey: defaultsKey(accountID: accountID)
        )
    }
}

// MARK: - B2 Reading-position restore

/// Records and restores the reading position (window scrollY
/// plus the inner chat scroller, which is where muse.ai
/// actually scrolls) per conversation URL.
///
/// Storage is the page's own localStorage: the per-account
/// WKWebsiteDataStore already isolates it by account, so no
/// account id needs to cross into JS and one account's
/// positions can never surface in another. Entries older than
/// 7 days are pruned; a position at the very top or pinned to
/// the bottom is not restored (top is the default, bottom is
/// where the page lands on its own).
///
/// Integration: add `ReadingPosition.userScript()` inside
/// WebViewStore.installUserScripts(on:) alongside the existing
/// scripts. Installing it anywhere else is futile: that
/// function calls removeAllUserScripts() on every theme change.
enum ReadingPosition {
    static func userScript() -> WKUserScript {
        WKUserScript(
            source: scriptSource,
            injectionTime: .atDocumentEnd,
            forMainFrameOnly: true
        )
    }

    /// Ask the live page to re-run its restore pass (e.g. after
    /// the web view is re-shown). No-op when the script is not
    /// installed in that page.
    @MainActor
    static func restoreNow(in webView: WKWebView) {
        webView.evaluateJavaScript(
            "window.__mlReadingPosition"
                + " && window.__mlReadingPosition.restore()",
            completionHandler: nil
        )
    }

    /// Forget the current page's saved position.
    @MainActor
    static func clearCurrent(in webView: WKWebView) {
        webView.evaluateJavaScript(
            "window.__mlReadingPosition"
                + " && window.__mlReadingPosition.clear()",
            completionHandler: nil
        )
    }

    // The script is deliberately dependency-free and defensive:
    // every storage/DOM access is guarded, because it runs on
    // every muse.ai document including error pages.
    static let scriptSource = """
    (function() {
      if (window.__mlReadingPosition) { return; }
      var PREFIX = 'ml.readingPos.v1:';
      var MAX_AGE_MS = 7 * 24 * 3600 * 1000;
      var currentKey = keyFor();
      var lastScroller = null;
      var saveTimer = null;
      var restoreTimers = [];
      var restoreUntil = 0;
      var restoreCancelled = false;

      function isMuse() {
        return location.protocol === 'https:' &&
          (location.hostname === 'muse.ai' ||
           location.hostname.slice(-8) === '.muse.ai');
      }
      function keyFor() {
        return PREFIX + location.pathname + location.search;
      }
      function selectorFor(el) {
        if (!el || el === document.body ||
            el === document.documentElement) { return ''; }
        var parts = [];
        var node = el;
        while (node && node !== document.body && parts.length < 8) {
          var part = node.tagName.toLowerCase();
          if (node.id && window.CSS && CSS.escape) {
            parts.unshift(part + '#' + CSS.escape(node.id));
            break;
          }
          var parent = node.parentElement;
          if (parent) {
            var idx = 1;
            var sib = node;
            while ((sib = sib.previousElementSibling) !== null) {
              if (sib.tagName === node.tagName) { idx += 1; }
            }
            part += ':nth-of-type(' + idx + ')';
          }
          parts.unshift(part);
          node = node.parentElement;
        }
        return parts.join(' > ');
      }
      function snapshot() {
        var doc = document.scrollingElement || document.documentElement;
        var inner = (lastScroller && document.contains(lastScroller))
          ? lastScroller : null;
        var y = window.scrollY || (doc ? doc.scrollTop : 0) || 0;
        var innerY = inner ? inner.scrollTop : 0;
        var innerRange = inner
          ? Math.max(1, inner.scrollHeight - inner.clientHeight) : 1;
        var docRange = doc
          ? Math.max(1, doc.scrollHeight - doc.clientHeight) : 1;
        var useInner = inner && innerY > 0;
        return {
          y: Math.round(y),
          innerY: Math.round(innerY),
          innerSel: inner ? selectorFor(inner) : '',
          ratio: useInner ? innerY / innerRange : y / docRange,
          atBottom: useInner
            ? (innerRange - innerY) < 80
            : (docRange - y) < 80,
          ts: Date.now()
        };
      }
      function writeSaved(key, data) {
        try {
          if (data.y < 40 && data.innerY < 40) {
            localStorage.removeItem(key);
          } else {
            localStorage.setItem(key, JSON.stringify(data));
          }
        } catch (e) { /* storage unavailable: best-effort */ }
      }
      function saveNow(key) {
        // Never snapshot the current page under another
        // route's key.
        if (!isMuse() || key !== keyFor()) { return; }
        writeSaved(key, snapshot());
      }
      // Pending save captures key+snapshot at scroll time, so a
      // route change before the timer fires cannot write the
      // new page's position under the old (or new) key.
      var pendingKey = null;
      var pendingData = null;
      function flushPending() {
        if (pendingKey !== null && pendingData) {
          writeSaved(pendingKey, pendingData);
        }
        pendingKey = null;
        pendingData = null;
      }
      function scheduleSave() {
        if (!isMuse()) { return; }
        pendingKey = currentKey;
        pendingData = snapshot();
        if (saveTimer !== null) { return; }
        saveTimer = setTimeout(function() {
          saveTimer = null;
          flushPending();
        }, 800);
      }
      function readSaved(key) {
        try {
          var raw = localStorage.getItem(key);
          if (!raw) { return null; }
          var data = JSON.parse(raw);
          if (!data || typeof data.ts !== 'number' ||
              Date.now() - data.ts > MAX_AGE_MS) {
            localStorage.removeItem(key);
            return null;
          }
          return data;
        } catch (e) { return null; }
      }
      function applyRestore(data) {
        if (data.innerSel && data.innerY > 40) {
          var el = null;
          try { el = document.querySelector(data.innerSel); }
          catch (e) { el = null; }
          if (el && el.scrollHeight > el.clientHeight + 200) {
            var range = el.scrollHeight - el.clientHeight;
            el.scrollTop = data.innerY <= range
              ? data.innerY
              : Math.round(data.ratio * range);
            lastScroller = el;
          }
        }
        if (data.y > 40) {
          var doc = document.scrollingElement || document.documentElement;
          var docRange = doc
            ? Math.max(0, doc.scrollHeight - doc.clientHeight) : 0;
          window.scrollTo(0, data.y <= docRange
            ? data.y
            : Math.round(data.ratio * docRange));
        }
      }
      function scheduleRestore() {
        restoreTimers.forEach(function(t) { clearTimeout(t); });
        restoreTimers = [];
        if (!isMuse() || location.hash) { return; }
        var data = readSaved(currentKey);
        if (!data || data.atBottom) { return; }
        if (!(data.y > 40) && !(data.innerY > 40)) { return; }
        restoreCancelled = false;
        restoreUntil = Date.now() + 5500;
        // The SPA renders messages asynchronously; retry while
        // content grows, but never fight the user: any wheel /
        // touch / key input cancels the remaining attempts.
        [0, 250, 700, 1500, 3000, 5000].forEach(function(delay) {
          restoreTimers.push(setTimeout(function() {
            if (restoreCancelled || keyFor() !== currentKey) { return; }
            applyRestore(data);
          }, delay));
        });
      }
      function checkRoute() {
        var key = keyFor();
        if (key !== currentKey) {
          flushPending();
          currentKey = key;
          lastScroller = null;
          scheduleRestore();
        }
      }
      function prune() {
        try {
          var now = Date.now();
          var stale = [];
          var live = [];
          var scanned = 0;
          for (var i = 0; i < localStorage.length && scanned < 5000; i += 1) {
            scanned += 1;
            var k = localStorage.key(i);
            if (!k || k.indexOf(PREFIX) !== 0) { continue; }
            try {
              var data = JSON.parse(localStorage.getItem(k));
              if (!data || typeof data.ts !== 'number' ||
                  now - data.ts > MAX_AGE_MS) {
                stale.push(k);
              } else {
                live.push({ k: k, ts: data.ts });
              }
            } catch (e) { stale.push(k); }
          }
          // Entry-count cap: keep the 100 most recent routes.
          live.sort(function(a, b) { return b.ts - a.ts; });
          live.slice(100).forEach(function(e) { stale.push(e.k); });
          stale.forEach(function(k) { localStorage.removeItem(k); });
        } catch (e) { /* ignore */ }
      }

      // Capture phase: inner scrollers do not bubble scroll to
      // window, but capture on document sees every scroller.
      document.addEventListener('scroll', function(event) {
        var target = event.target;
        if (target && target !== document && target.nodeType === 1 &&
            target.scrollHeight - target.clientHeight > 200) {
          lastScroller = target;
        }
        scheduleSave();
      }, true);
      ['wheel', 'touchstart', 'keydown'].forEach(function(name) {
        document.addEventListener(name, function() {
          if (Date.now() < restoreUntil) { restoreCancelled = true; }
        }, { capture: true, passive: true });
      });
      document.addEventListener('visibilitychange', function() {
        if (document.visibilityState === 'hidden') { saveNow(currentKey); }
      });
      window.addEventListener('pagehide', function() { saveNow(currentKey); });
      window.addEventListener('popstate', checkRoute);
      ['pushState', 'replaceState'].forEach(function(name) {
        var original = history[name];
        if (typeof original !== 'function') { return; }
        history[name] = function() {
          var result = original.apply(this, arguments);
          setTimeout(checkRoute, 0);
          return result;
        };
      });
      // No polling timer: the History hooks + popstate above
      // catch SPA route changes event-driven. A resident
      // setInterval in every live page is a permanent wakeup
      // for a backstop the hooks already cover.

      window.__mlReadingPosition = {
        version: 1,
        save: function() { saveNow(currentKey); },
        restore: scheduleRestore,
        clear: function() {
          try { localStorage.removeItem(currentKey); } catch (e) {}
        }
      };
      // Deferred + capped (see prune): scanning all of
      // localStorage at documentEnd competed with first paint
      // on every navigation.
      setTimeout(prune, 3000);
      scheduleRestore();
    })();
    """
}

// MARK: - C1 Find in page

/// Native find-in-page (UIFindInteraction, iOS 16+; the app
/// targets iOS 17, so this is always available on device, but
/// the availability guard keeps the component honest if the
/// deployment target ever drops).
///
/// Integration: FindInPage.enable(on:) in makeWebView next to
/// allowsBackForwardNavigationGestures, and a toolbar button
/// calling FindInPage.present(on:) with the selected account's
/// web view. The navigator attaches to the web view, so the
/// web view must be the visible one when presented.
enum FindInPage {
    static var isSupported: Bool {
        if #available(iOS 16, *) { return true }
        return false
    }

    @MainActor
    static func enable(on webView: WKWebView) {
        if #available(iOS 16, *) {
            webView.isFindInteractionEnabled = true
        }
    }

    /// Enables (idempotent) and presents the find navigator.
    /// Returns false only on an OS without find interaction.
    @MainActor
    @discardableResult
    static func present(on webView: WKWebView) -> Bool {
        guard #available(iOS 16, *) else { return false }
        webView.isFindInteractionEnabled = true
        webView.findInteraction?.presentFindNavigator(showingReplace: false)
        return true
    }

    @MainActor
    static func dismiss(on webView: WKWebView) {
        if #available(iOS 16, *) {
            webView.findInteraction?.dismissFindNavigator()
        }
    }
}

/// Toolbar-ready find button; the action supplies the web view
/// because ContentView owns which account is selected.
struct FindInPageButton: View {
    var language: LanguageMode
    var action: () -> Void

    var body: some View {
        Button(action: action) {
            Image(systemName: "magnifyingglass")
                .frame(width: 20, height: 20)
        }
        .accessibilityLabel(FeatureWebL10n.text(
            "feature_find_in_page", language: language
        ))
    }
}

// MARK: - C2 Full-content download (WKDownload)

/// Standalone WKDownload handler: saves to Documents/Downloads
/// (via the existing DownloadFileStore, so filename sanitising,
/// uniquifying and the cross-account destination reservation
/// are shared with BrowserWebViewDelegate) and then offers the
/// file through the system share sheet.
///
/// Scope note: account pages already download through
/// BrowserWebViewDelegate with the same destination, caps and
/// failure reporting. Adopting this handler for those pages
/// too would double-handle every download. Use it where no
/// delegate exists yet (a popup/login web view), or swap it in
/// wholesale if the share sheet is preferred over the existing
/// export-picker completion dialog.
///
/// The handler self-retains while downloads are in flight
/// (WKDownload.delegate is weak), mirroring the existing
/// delegate, so the owner may drop its reference after adopt.
final class FeatureDownloadHandler: NSObject, ObservableObject,
    WKDownloadDelegate {
    /// In-flight download count, for a progress/badge UI.
    @Published private(set) var activeCount = 0
    /// Most recent successfully saved file.
    @Published private(set) var lastSavedURL: URL?

    var languageMode: LanguageMode
    /// Present the share sheet when a download finishes.
    /// Turn off when onFinish drives custom UI instead.
    var shareOnFinish: Bool
    var onFinish: ((URL) -> Void)?
    var onFailure: ((String) -> Void)?

    /// Same cap as BrowserWebViewDelegate's server downloads:
    /// generous for real files, bounded against a hostile or
    /// runaway response filling the device.
    static let maxDownloadSize: Int64 = 512 * 1024 * 1024

    private struct ActiveDownload {
        let download: WKDownload
        var destinationURL: URL?
        var destinationFailed = false
        var exceededSizeCap = false
        var httpStatusCode: Int?
        var progressObservation: NSKeyValueObservation?
    }

    private var activeDownloads: [ObjectIdentifier: ActiveDownload] = [:]
    private var selfRetain: FeatureDownloadHandler?

    init(
        languageMode: LanguageMode = .system,
        shareOnFinish: Bool = true,
        onFinish: ((URL) -> Void)? = nil,
        onFailure: ((String) -> Void)? = nil
    ) {
        self.languageMode = languageMode
        self.shareOnFinish = shareOnFinish
        self.onFinish = onFinish
        self.onFailure = onFailure
        super.init()
    }

    deinit {
        for active in activeDownloads.values {
            active.progressObservation?.invalidate()
        }
    }

    private func t(_ key: String) -> String {
        FeatureWebL10n.text(key, language: languageMode)
    }

    /// Take ownership of a download handed over by a navigation
    /// delegate (didBecome download) or startDownload.
    func adopt(_ download: WKDownload) {
        download.delegate = self
        selfRetain = self
        var active = ActiveDownload(download: download)
        // Streaming cap for chunked responses that declare no
        // length: cancel as soon as received bytes pass it.
        active.progressObservation = download.progress.observe(
            \.completedUnitCount, options: [.new]
        ) { [weak self, weak download] progress, _ in
            guard progress.completedUnitCount > Self.maxDownloadSize
            else { return }
            DispatchQueue.main.async { [weak self, weak download] in
                guard let self, let download,
                      var current = self.activeDownloads[
                          ObjectIdentifier(download)
                      ],
                      !current.exceededSizeCap else { return }
                current.exceededSizeCap = true
                self.activeDownloads[ObjectIdentifier(download)] = current
                download.cancel { _ in }
            }
        }
        activeDownloads[ObjectIdentifier(download)] = active
        publishActiveCount()
    }

    /// Start a download in the web view's own data store (so
    /// the account's cookies apply) and adopt it.
    @MainActor
    func startDownload(from webView: WKWebView, request: URLRequest) {
        webView.startDownload(using: request) { [weak self] download in
            self?.adopt(download)
        }
    }

    private func publishActiveCount() {
        let count = activeDownloads.count
        DispatchQueue.main.async { [weak self] in
            self?.activeCount = count
        }
    }

    private func releaseSelfRetainIfIdle() {
        publishActiveCount()
        if activeDownloads.isEmpty {
            selfRetain = nil
        }
    }

    // MARK: WKDownloadDelegate

    func download(
        _ download: WKDownload,
        decideDestinationUsing response: URLResponse,
        suggestedFilename: String,
        completionHandler: @escaping (URL?) -> Void
    ) {
        if activeDownloads[ObjectIdentifier(download)] == nil {
            adopt(download)
        }
        // An error body is not a file: never save a 4xx/5xx
        // page under the target name.
        if let http = response as? HTTPURLResponse,
           http.statusCode >= 400 {
            activeDownloads[ObjectIdentifier(download)]?.httpStatusCode =
                http.statusCode
            completionHandler(nil)
            return
        }
        if response.expectedContentLength > Self.maxDownloadSize {
            activeDownloads[ObjectIdentifier(download)]?.exceededSizeCap =
                true
            completionHandler(nil)
            return
        }
        // Atomically reserved, sanitised, uniquified destination
        // in Documents/Downloads (shared with the account-page
        // download path, so concurrent same-name downloads from
        // different accounts cannot collide).
        let destination = DownloadFileStore.reserveUniqueDestination(
            suggestedFilename: suggestedFilename,
            mimeType: response.mimeType
        )
        if let destination {
            activeDownloads[ObjectIdentifier(download)]?.destinationURL =
                destination
        } else {
            activeDownloads[ObjectIdentifier(download)]?.destinationFailed =
                true
        }
        completionHandler(destination)
    }

    func downloadDidFinish(_ download: WKDownload) {
        let context = activeDownloads.removeValue(
            forKey: ObjectIdentifier(download)
        )
        context?.progressObservation?.invalidate()
        releaseSelfRetainIfIdle()
        guard let destination = context?.destinationURL else {
            reportFailure(t("download_missing"))
            return
        }
        DownloadFileStore.releaseReservedDestination(destination)
        guard FileManager.default.fileExists(atPath: destination.path)
        else {
            reportFailure(t("download_missing"))
            return
        }
        // Final cap backstop in case progress KVO coalesced.
        let size = (try? FileManager.default.attributesOfItem(
            atPath: destination.path
        )[.size] as? NSNumber)?.int64Value ?? 0
        if size > Self.maxDownloadSize {
            try? FileManager.default.removeItem(at: destination)
            reportFailure(t("feature_download_too_large"))
            return
        }
        DispatchQueue.main.async { [weak self] in
            self?.lastSavedURL = destination
        }
        onFinish?(destination)
        if shareOnFinish {
            presentShareSheet(for: destination)
        }
    }

    func download(
        _ download: WKDownload,
        didFailWithError error: Error,
        resumeData: Data?
    ) {
        let context = activeDownloads.removeValue(
            forKey: ObjectIdentifier(download)
        )
        context?.progressObservation?.invalidate()
        releaseSelfRetainIfIdle()
        var fileName = download.originalRequest?.url?.lastPathComponent ?? ""
        if let destination = context?.destinationURL {
            DownloadFileStore.releaseReservedDestination(destination)
            fileName = destination.lastPathComponent
            // No resume UI: a partial file is just corrupt.
            try? FileManager.default.removeItem(at: destination)
        }
        // Cancellations we initiated for a reportable reason
        // arrive as NSURLErrorCancelled too; surface those
        // explicitly instead of swallowing them as superseded.
        if context?.exceededSizeCap == true {
            reportFailure(t("feature_download_too_large"))
            return
        }
        if let status = context?.httpStatusCode {
            let isChinese = L10n.resolvedLanguage(languageMode) == .zh
            reportFailure(isChinese
                ? "服务器返回 HTTP \(status)，未保存错误页面。请重新登录或稍后重试。"
                : "The server returned HTTP \(status); the error page was not saved. Sign in again or retry later.")
            return
        }
        if context?.destinationFailed == true {
            reportFailure(t("download_missing"))
            return
        }
        if (error as NSError).code == NSURLErrorCancelled {
            let isChinese = L10n.resolvedLanguage(languageMode) == .zh
            reportFailure(isChinese
                ? "下载已中断，未保存完整文件。请重新点击下载。"
                : "The download was interrupted and no complete file was saved. Tap download again.")
            return
        }
        reportFailure(fileName.isEmpty
            ? error.localizedDescription
            : "\(fileName)\n\(error.localizedDescription)")
    }

    // MARK: Presentation

    private func reportFailure(_ message: String) {
        if let onFailure {
            DispatchQueue.main.async { onFailure(message) }
            return
        }
        presentAlert(title: t("download_failed"), message: message)
    }

    /// Share sheet for a saved file, with the same presenter
    /// rules as BrowserWebViewDelegate: never stack onto an
    /// alert/picker or a controller mid-transition; retry
    /// briefly, then give up silently (the Downloads copy
    /// still stands).
    func presentShareSheet(for url: URL, attempt: Int = 0) {
        DispatchQueue.main.async { [self] in
            guard let presenter = Self.presenter() else {
                if attempt < 20 {
                    DispatchQueue.main.asyncAfter(deadline: .now() + 0.5) {
                        [self] in
                        presentShareSheet(for: url, attempt: attempt + 1)
                    }
                }
                return
            }
            let sheet = UIActivityViewController(
                activityItems: [url],
                applicationActivities: nil
            )
            sheet.title = t("feature_download_share")
            if let popover = sheet.popoverPresentationController {
                popover.sourceView = presenter.view
                popover.sourceRect = CGRect(
                    x: presenter.view.bounds.midX,
                    y: presenter.view.bounds.midY,
                    width: 1,
                    height: 1
                )
                popover.permittedArrowDirections = []
            }
            presenter.present(sheet, animated: true)
        }
    }

    private func presentAlert(
        title: String,
        message: String,
        attempt: Int = 0
    ) {
        DispatchQueue.main.async { [self] in
            guard let presenter = Self.presenter() else {
                if attempt < 20 {
                    DispatchQueue.main.asyncAfter(deadline: .now() + 0.5) {
                        [self] in
                        presentAlert(
                            title: title,
                            message: message,
                            attempt: attempt + 1
                        )
                    }
                }
                return
            }
            let alert = UIAlertController(
                title: title,
                message: message,
                preferredStyle: .alert
            )
            alert.addAction(UIAlertAction(
                title: L10n.text("ok", language: languageMode),
                style: .default
            ))
            presenter.present(alert, animated: true)
        }
    }

    private static func presenter() -> UIViewController? {
        let keyWindow = UIApplication.shared.connectedScenes
            .compactMap { $0 as? UIWindowScene }
            .flatMap { $0.windows }
            .first { $0.isKeyWindow }
        guard var top = keyWindow?.rootViewController else { return nil }
        while let presented = top.presentedViewController {
            top = presented
        }
        guard !(top is UIAlertController),
              !(top is UIDocumentPickerViewController),
              !top.isBeingPresented, !top.isBeingDismissed else {
            return nil
        }
        return top
    }
}

// MARK: - A8 Login prompt overlay

/// Full-screen login prompt shown over the web view when the
/// selected account is known to be signed out. Purely a
/// container: the caller owns the trigger (login state), the
/// dismissal memory (per account/session) and what "continue"
/// does (typically dismiss and load the muse.ai home/login
/// page in that account's web view, revealing the real sign-in
/// flow underneath). Show it only for LoginState.loggedOut,
/// never .unknown, or it will flash on every cold start before
/// the cookie check lands.
struct LoginPromptOverlay: View {
    var language: LanguageMode
    /// Display name of the account, when known.
    var accountName: String?
    /// Tapping the dimmed backdrop dismisses. Off by default:
    /// an accidental tap should not lose the prompt.
    var dismissOnBackgroundTap: Bool = false
    var onContinue: () -> Void
    var onDismiss: () -> Void

    var body: some View {
        ZStack {
            Color.black.opacity(0.35)
                .ignoresSafeArea()
                .onTapGesture {
                    if dismissOnBackgroundTap { onDismiss() }
                }
                .accessibilityHidden(true)

            VStack(spacing: 16) {
                Image(systemName: "lock.shield")
                    .font(.system(size: 44))
                    .foregroundColor(.accentColor)
                    .accessibilityHidden(true)

                VStack(spacing: 8) {
                    Text(FeatureWebL10n.text(
                        "feature_login_title", language: language
                    ))
                    .font(.title3.weight(.semibold))
                    .multilineTextAlignment(.center)

                    if let accountName, !accountName.isEmpty {
                        Text("\(FeatureWebL10n.text("feature_login_account", language: language)): \(accountName)")
                            .font(.subheadline)
                            .foregroundColor(.secondary)
                            .lineLimit(1)
                    }

                    Text(FeatureWebL10n.text(
                        "feature_login_message", language: language
                    ))
                    .font(.subheadline)
                    .foregroundColor(.secondary)
                    .multilineTextAlignment(.center)
                }

                VStack(spacing: 10) {
                    Button {
                        onContinue()
                    } label: {
                        Text(FeatureWebL10n.text(
                            "feature_login_continue", language: language
                        ))
                        .frame(maxWidth: .infinity)
                    }
                    .buttonStyle(.borderedProminent)

                    Button {
                        onDismiss()
                    } label: {
                        Text(FeatureWebL10n.text(
                            "feature_login_dismiss", language: language
                        ))
                        .frame(maxWidth: .infinity)
                    }
                    .buttonStyle(.bordered)
                }
            }
            .padding(24)
            .frame(maxWidth: 420)
            .glassSurface(cornerRadius: 24)
            .padding(.horizontal, 24)
            .accessibilityElement(children: .contain)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }
}

extension View {
    /// Convenience: attach the login prompt as a full-screen
    /// overlay driven by a Bool binding. Dismissing through
    /// the overlay (button or backdrop) flips the binding;
    /// onContinue is responsible for hiding it too if the
    /// sign-in page should be revealed.
    func loginPromptOverlay(
        isPresented: Binding<Bool>,
        language: LanguageMode,
        accountName: String?,
        onContinue: @escaping () -> Void
    ) -> some View {
        overlay {
            if isPresented.wrappedValue {
                LoginPromptOverlay(
                    language: language,
                    accountName: accountName,
                    onContinue: onContinue,
                    onDismiss: { isPresented.wrappedValue = false }
                )
                .transition(.opacity)
            }
        }
        .animation(.easeInOut(duration: 0.2), value: isPresented.wrappedValue)
    }
}

// MARK: - One-call web view configuration

enum FeatureWeb {
    /// A1 + C1 for a freshly created web view. Call from
    /// WebViewStore.makeWebView before the first navigation
    /// (reload: false there, since nothing is loaded yet).
    /// B2 is installed separately in installUserScripts and
    /// A9/C2/A8 have their own hooks; see the file header.
    @MainActor
    static func configure(webView: WKWebView, reloadForUA: Bool = false) {
        DesktopUserAgent.apply(to: webView, reload: reloadForUA)
        FindInPage.enable(on: webView)
    }
}
