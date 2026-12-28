import Foundation
import SwiftUI
import UIKit
import WebKit

// FeatureWeb.swift — desktop UA, last-chat URL, reading position, find-in-page, login prompt.

/// Thin wrapper over the central L10n table; the former
/// in-file fallback duplicate was removed in 1.5.7 (50).
enum FeatureWebL10n {
    static func text(_ key: String, language: LanguageMode) -> String {
        L10n.text(key, language: language)
    }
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
        Toggle(isOn: $desktopUAEnabled) {
            SettingsRowLabel(
                title: FeatureWebL10n.text(
                    "feature_desktop_ua", language: language
                ),
                subtitle: FeatureWebL10n.text(
                    "feature_desktop_ua_note", language: language
                ),
                systemImage: "desktopcomputer",
                color: .gray
            )
        }
        .onChange(of: desktopUAEnabled) { _, newValue in
            onChange?(newValue)
        }
    }
}

// MARK: - A9 Last chat URL persistence

/// Per-account last CHAT URL, persisted across launches.
/// WebViewStore.resumeURLs already covers eviction within one
/// launch; this is the on-disk counterpart used to seed it.
///
/// 1.5.7 (60) root-cause fix: validation used to accept ANY
/// non-root, non-auth muse.ai path as a "chat" URL, so leaving
/// an account on the feed （动态） or spaces （空间） page recorded
/// that route and cold start / account switch restored straight
/// back onto it instead of the chat (message-box) page -- the
/// exact regression ke reported. Only chat routes are now
/// storable/restorable (allowlist below); anything else falls
/// back to the chat home. A legacy stored feed/spaces URL
/// fails validation on load and is purged, so upgrading fixes
/// existing installs with no migration.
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

    /// First path segments that ARE chat routes: the
    /// conversation list/new-chat composer and a conversation
    /// (/chat, /chat/<id>, /new). Everything else on muse.ai
    /// (feed, spaces, goals, settings, ...) is not a page cold
    /// start or an account switch may land on. Unknown future
    /// chat routes simply fall back to the chat home, which is
    /// still the message-box page -- fail-safe direction.
    private static let chatPathSegments: Set<String> = [
        "chat", "new"
    ]

    /// True for a muse.ai page that is neither chat, root nor
    /// auth -- i.e. feed/spaces-style routes an account entry
    /// must not land on. External and auth pages return false:
    /// entry never yanks a sign-in flow or an external page
    /// the user deliberately opened.
    static func isNonChatMusePage(_ url: URL?) -> Bool {
        guard let url, URLPolicy.isMuseHost(url.host) else {
            return false
        }
        let segments = url.path
            .lowercased()
            .split(separator: "/")
            .map(String.init)
        guard let first = segments.first else { return false }
        if chatPathSegments.contains(first) { return false }
        if segments.contains(
            where: { authPathSegments.contains($0) }
        ) {
            return false
        }
        return true
    }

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
        // home is the fallback initial URL anyway. Non-chat
        // routes (feed/spaces/...) are rejected by the
        // allowlist -- see the type comment (60).
        guard let first = segments.first,
              chatPathSegments.contains(first),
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
    /// One shared instance: WKUserScript is immutable, and
    /// installUserScripts re-adds it on every web-view
    /// creation and theme change.
    private static let cachedUserScript = WKUserScript(
        source: scriptSource,
        injectionTime: .atDocumentEnd,
        forMainFrameOnly: true
    )

    static func userScript() -> WKUserScript {
        cachedUserScript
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
      var selectorCache = new WeakMap();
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
        // Cached per element: the nth-of-type sibling walk is
        // the priciest part of a snapshot, and the scroller's
        // place in the tree does not move within a route.
        // The cache is dropped on every route change.
        var cached = selectorCache.get(el);
        if (cached !== undefined) { return cached; }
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
        var selector = parts.join(' > ');
        selectorCache.set(el, selector);
        return selector;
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
        var useInner = inner && innerY > 0 && innerRange > 200;
        return {
          y: Math.round(y),
          innerY: Math.round(innerY),
          innerSel: inner ? selectorFor(inner) : '',
          // Doc and inner scrollers keep separate ratios:
          // applyRestore must never scale one scroller by
          // the other's ratio. `ratio` stays for entries
          // written by older builds (and downgrade reads).
          docRatio: y / docRange,
          innerRatio: inner ? innerY / innerRange : 0,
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
      // Pending save records only the key at scroll time; the
      // snapshot itself (scrollHeight/clientHeight reads that
      // force layout, plus the selector walk) runs once in
      // the 800ms trailing timer, not on every scroll event.
      // Scroll events fire per frame while the user is
      // scrolling/typing -- snapshotting there was layout work
      // on the input path. A route change before the timer
      // fires flushes first: pushState/replaceState wrappers
      // below flush BEFORE the URL changes, while popstate
      // arrives after it -- checkRoute therefore passes
      // fromRouteChange so the pending position is written
      // under the OLD pendingKey (still === currentKey at
      // that point) instead of being dropped for no longer
      // matching keyFor(). Other callers still refuse to
      // snapshot under a key that is no longer current.
      var pendingKey = null;
      var lastScrollAt = 0;
      function flushPending(fromRouteChange) {
        if (saveTimer !== null) {
          clearTimeout(saveTimer);
          saveTimer = null;
        }
        if (pendingKey !== null && isMuse()
            && (pendingKey === keyFor()
                || (fromRouteChange
                    && pendingKey === currentKey))) {
          writeSaved(pendingKey, snapshot());
        }
        pendingKey = null;
      }
      function scheduleSave() {
        if (!isMuse()) { return; }
        pendingKey = currentKey;
        lastScrollAt = Date.now();
        // One live timer, never churned: scroll events fire
        // per frame, and clearTimeout+setTimeout on each was
        // timer-queue work on the scroll path. The timer
        // re-arms itself once if scrolling continued past
        // the first 800ms window, so the snapshot still
        // lands ~800ms after scrolling stops.
        if (saveTimer !== null) { return; }
        saveTimer = setTimeout(function fire() {
          var quietFor = Date.now() - lastScrollAt;
          if (quietFor < 800) {
            saveTimer = setTimeout(fire, 800 - quietFor);
            return;
          }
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
            var innerRatio = typeof data.innerRatio === 'number'
              ? data.innerRatio : data.ratio;
            el.scrollTop = data.innerY <= range
              ? data.innerY
              : Math.round(innerRatio * range);
            lastScroller = el;
          }
        }
        if (data.y > 40) {
          var doc = document.scrollingElement || document.documentElement;
          var docRange = doc
            ? Math.max(0, doc.scrollHeight - doc.clientHeight) : 0;
          var docRatio = typeof data.docRatio === 'number'
            ? data.docRatio : data.ratio;
          window.scrollTo(0, data.y <= docRange
            ? data.y
            : Math.round(docRatio * docRange));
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
          // popstate: URL is already the new route, so flush
          // under the old pendingKey before currentKey moves.
          flushPending(true);
          currentKey = key;
          lastScroller = null;
          selectorCache = new WeakMap();
          scheduleRestore();
        }
      }
      function prune() {
        try {
          // Once per account per day (68 audit P2): the
          // marker lives in the same per-account
          // localStorage, so each account prunes at most
          // once daily instead of on every document.
          var markerKey = PREFIX + '__prunedAt';
          var lastPrune = Number(
            localStorage.getItem(markerKey) || 0);
          if (Date.now() - lastPrune < 24 * 3600 * 1000) {
            return;
          }
          localStorage.setItem(markerKey, String(Date.now()));
          var now = Date.now();
          var stale = [];
          var live = [];
          var scanned = 0;
          for (var i = 0; i < localStorage.length && scanned < 5000; i += 1) {
            scanned += 1;
            var k = localStorage.key(i);
            if (!k || k.indexOf(PREFIX) !== 0
                || k === markerKey) { continue; }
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
      // passive: this handler never preventDefaults, and a
      // non-passive scroll listener forces the compositor to
      // wait on JS before scrolling -- direct scroll jank.
      document.addEventListener('scroll', function(event) {
        // No layout reads here: scrollHeight/clientHeight
        // on every scroll event forced layout on the input
        // path. Record the candidate only; snapshot()
        // validates its range once in the trailing timer.
        var target = event.target;
        if (target && target !== document && target.nodeType === 1) {
          lastScroller = target;
        }
        scheduleSave();
      }, { capture: true, passive: true });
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
          // Flush the pending position while the old route
          // (and its scroll offsets) is still current; after
          // pushState the snapshot would read the new page.
          flushPending();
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
      // Idle + once-per-account (see prune): scanning all
      // of localStorage at documentEnd competed with first
      // paint on every navigation.
      if (window.requestIdleCallback) {
        requestIdleCallback(prune, { timeout: 10000 });
      } else {
        setTimeout(prune, 8000);
      }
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
            .surfaceCard(cornerRadius: 24)
            .padding(.horizontal, 24)
            .accessibilityElement(children: .contain)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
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
