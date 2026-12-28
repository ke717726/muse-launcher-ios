import Foundation

/// Clean-room injected scripts, written from the behaviour spec in
/// FEATURES.md (theme sync section 1.9, auto-approve section 1.8).
enum InjectedScripts {
    /// Tracks IME composition state from documentStart (self-written;
    /// patch referenced it without defining it).
    static let imeTrackerScript = """
    (function () {
      if (window.__mlIME) return;
      var ime = { composing: false, lastCompositionEndAt: 0 };
      window.__mlIME = ime;
      try {
        document.addEventListener("compositionstart", function () { ime.composing = true; }, true);
        document.addEventListener("compositionend", function () {
          ime.composing = false;
          ime.lastCompositionEndAt = Date.now();
        }, true);
      } catch (e) {}
    })();
    """

    /// Intercepts a[download] clicks whose href is blob: or
    /// data: and streams the bytes to native code in base64
    /// chunks (WKDownload cannot reliably save those URLs).
    /// https download links are left alone so they go through
    /// WKDownload with the account cookies; cleartext
    /// http is upgraded to https by the navigation delegate
    /// (ATS grants no exception -- see URLPolicy).
    ///
    /// Host boundary: muse.ai keeps the original behaviour,
    /// including programmatic anchor.click() (the app itself
    /// generates the blob after a tap elsewhere). External
    /// https main frames are now covered too, but only for a
    /// download the user actually asked for: a trusted click
    /// on the anchor, or a programmatic click within 15 s of
    /// a trusted pointer/key gesture (the common
    /// tap-export -> generate-blob -> anchor.click() flow).
    /// One external download consumes the gesture, so a page
    /// cannot turn one tap into a stream of downloads; an
    /// untrusted click with no recent gesture is blocked
    /// outright instead of falling through to a native
    /// WKDownload attempt. Subframes never install the hook
    /// (forMainFrameOnly at injection, re-checked here), and
    /// blob: URLs must belong to this page's own origin.
    /// Native side enforces the same 32 MiB cap, accepts
    /// messages only from an https main frame, and allows a
    /// single concurrent external transfer.
    ///
    /// Failure handling: fetch() resolving is not success --
    /// a revoked blob: URL answers !response.ok, and saving
    /// that error body as the file would be silent
    /// corruption, so !ok (and any fetch rejection) is
    /// retried once, then reported to native code, which
    /// shows a failure alert with a Retry button. The whole
    /// read (both attempts, body included) is bounded by a
    /// 120 s AbortController deadline (67, was 30 s: on slow
    /// cellular a large blob read could still be making
    /// progress at 30 s and was aborted as if hung): a fetch
    /// that never settles otherwise left the page spinner
    /// turning with
    /// no native alert ever. Retry
    /// re-runs the retained href/name exactly once via
    /// window.__mlRetryFailedDownload (cleared on use and
    /// after 2 minutes); it is the same user-initiated
    /// download, so it needs no fresh page gesture.
    static let downloadHookScript = """
    (function () {
      if (window.__mlDownloadHook) return;
      if (window.top !== window.self) return;
      var isMuseHost = /(^|\\.)muse\\.ai$/i.test(location.hostname);
      if (!isMuseHost && location.protocol !== "https:") return;
      window.__mlDownloadHook = true;
      var MAX_SIZE = 32 * 1024 * 1024;
      var CHUNK_SIZE = 384 * 1024;
      var GESTURE_WINDOW_MS = 15 * 1000;
      var RETRY_TTL_MS = 2 * 60 * 1000;
      var lastTrustedGestureAt = 0;
      var pendingRetry = null;
      function handler() {
        try { return window.webkit.messageHandlers.mlDownload; }
        catch (e) { return null; }
      }
      function post(message) {
        var h = handler();
        if (h) h.postMessage(message);
      }
      function noteGesture(event) {
        if (event && event.isTrusted) {
          lastTrustedGestureAt = Date.now();
        }
      }
      // Capture on document, registered at documentStart
      // before page script: a tap/keypress is recorded even
      // if the page later stops the event propagating.
      document.addEventListener("pointerdown", noteGesture, true);
      document.addEventListener("keydown", noteGesture, true);
      document.addEventListener("click", noteGesture, true);
      function hasRecentGesture() {
        return lastTrustedGestureAt > 0
          && Date.now() - lastTrustedGestureAt <= GESTURE_WINDOW_MS;
      }
      function toBase64(bytes) {
        // Slice size must be a multiple of 3, or btoa pads each
        // slice and the concatenated base64 is undecodable.
        var out = "";
        for (var i = 0; i < bytes.length; i += 32766) {
          out += btoa(String.fromCharCode.apply(
            null, bytes.subarray(i, i + 32766)));
        }
        return out;
      }
      function tooLargeError() {
        var error = new Error("tooLarge");
        error.code = "tooLarge";
        return error;
      }
      async function fetchBlob(href) {
        var lastError = null;
        // 120 s total deadline across both attempts, body
        // read included (67, was 30 s): blob:/data: reads are
        // local, but a multi-MB blob on a busy page / slow
        // cellular device can legitimately take far longer
        // than 30 s to materialise, and aborting it looked
        // like "downloads fail off Wi-Fi". A fetch still
        // pending at 120 s is hung, not slow; aborting turns
        // the infinite spinner into the native failure alert
        // (code "timeout", with Retry).
        var deadline = Date.now() + 120 * 1000;
        // Initial attempt plus one retry: a transient read
        // failure should not lose the download, but a revoked
        // blob / bad data: URL fails deterministically and
        // must surface instead of looping.
        for (var attempt = 0; attempt < 2; attempt++) {
          var remaining = deadline - Date.now();
          if (remaining <= 0) break;
          var controller = null;
          var timer = null;
          try {
            var options = {};
            if (typeof AbortController !== "undefined") {
              controller = new AbortController();
              options.signal = controller.signal;
              timer = setTimeout(function () {
                try { controller.abort(); } catch (e) {}
              }, remaining);
            }
            var response = await fetch(href, options);
            if (!response.ok) {
              var httpError = new Error(
                "HTTP " + response.status);
              httpError.code = "http" + response.status;
              httpError.status = response.status;
              throw httpError;
            }
            var declared = Number(
              response.headers.get("content-length"));
            if (declared > MAX_SIZE) throw tooLargeError();
            var blob = await response.blob();
            if (blob.size > MAX_SIZE) throw tooLargeError();
            return blob;
          } catch (e) {
            if (e && e.code === "tooLarge") throw e;
            if (controller && controller.signal.aborted) {
              var timeoutError = new Error("timeout");
              timeoutError.code = "timeout";
              throw timeoutError;
            }
            lastError = e;
            if (attempt === 0 && Date.now() < deadline) {
              await new Promise(function (resolve) {
                setTimeout(resolve, 600);
              });
            }
          } finally {
            if (timer !== null) clearTimeout(timer);
          }
        }
        if (Date.now() >= deadline && !lastError) {
          var deadlineError = new Error("timeout");
          deadlineError.code = "timeout";
          throw deadlineError;
        }
        throw lastError || new Error("fetchFailed");
      }
      async function send(href, name) {
        var id = Date.now().toString(36) + "-"
          + Math.random().toString(36).slice(2, 10);
        var blob;
        try {
          blob = await fetchBlob(href);
        } catch (e) {
          if (e && e.code === "tooLarge") {
            post({ type: "error", id: id, code: "tooLarge" });
          } else {
            pendingRetry = {
              href: href, name: name || "",
              expiresAt: Date.now() + RETRY_TTL_MS
            };
            post({
              type: "error", id: id,
              code: (e && e.code) || "fetchFailed",
              status: (e && e.status) || 0
            });
          }
          return;
        }
        pendingRetry = null;
        try {
          post({
            type: "begin", id: id, name: name || "",
            mime: blob.type || "", size: blob.size
          });
          var seq = 0;
          for (var offset = 0; offset < blob.size; offset += CHUNK_SIZE) {
            var buffer = await blob
              .slice(offset, offset + CHUNK_SIZE).arrayBuffer();
            post({
              type: "chunk", id: id, seq: seq,
              data: toBase64(new Uint8Array(buffer))
            });
            seq += 1;
          }
          post({ type: "end", id: id });
        } catch (e) {
          // Begin may already have reached native code; the
          // error aborts that partial transfer, and the
          // retained retry starts a fresh one.
          pendingRetry = {
            href: href, name: name || "",
            expiresAt: Date.now() + RETRY_TTL_MS
          };
          post({ type: "error", id: id, code: "fetchFailed" });
        }
      }
      window.__mlRetryFailedDownload = function () {
        var pending = pendingRetry;
        pendingRetry = null;
        if (!pending || Date.now() > pending.expiresAt) {
          return false;
        }
        send(pending.href, pending.name);
        return true;
      };
      // Returns "handled" (we took it), "blocked" (blob/data
      // download with no user gesture behind it on an
      // external host -- swallow it, do not fall through to
      // native download), or "ignore" (not ours).
      function maybeHandle(anchor, trustedDirectClick) {
        if (!anchor || !anchor.hasAttribute
            || !anchor.hasAttribute("download")) return "ignore";
        var href = anchor.href || "";
        var isBlob = href.indexOf("blob:") === 0;
        var isData = href.indexOf("data:") === 0;
        if (!isBlob && !isData) return "ignore";
        if (isBlob && href.indexOf(
              "blob:" + location.origin + "/") !== 0) {
          // Another frame/origin's blob cannot be read from
          // here; leave it to the native WKDownload attempt.
          return "ignore";
        }
        if (!handler()) return "ignore";
        if (!isMuseHost && !trustedDirectClick
            && !hasRecentGesture()) {
          // Report instead of silently swallowing: exports
          // that generate for >15 s land here, and the user
          // otherwise sees a click that does nothing. Native
          // throttles the alert, so a page spamming blocked
          // clicks cannot stack dialogs.
          post({
            type: "error",
            id: Date.now().toString(36) + "-"
              + Math.random().toString(36).slice(2, 10),
            code: "blockedGesture"
          });
          return "blocked";
        }
        if (isBlob && href.length > 8192) return "blocked";
        // One external download per gesture.
        if (!isMuseHost) lastTrustedGestureAt = 0;
        // Base64 data: expands 4/3; percent-encoded data:
        // expands up to 3x, so its href may legitimately be
        // longer for the same decoded size.
        var dataLimit = /;base64,/i.test(href.substring(0, 128))
          ? Math.ceil(MAX_SIZE * 4 / 3) + 1024
          : MAX_SIZE * 3 + 1024;
        if (isData && href.length > dataLimit) {
          // Reject before fetch() materialises an oversized
          // data: URL in memory.
          post({
            type: "error",
            id: Date.now().toString(36) + "-"
              + Math.random().toString(36).slice(2, 10),
            code: "tooLarge"
          });
          return "handled";
        }
        send(href, anchor.getAttribute("download") || "");
        return "handled";
      }
      document.addEventListener("click", function (event) {
        var target = event.target;
        var anchor = target && target.closest
          ? target.closest("a[download]") : null;
        if (!anchor) return;
        var result = maybeHandle(
          anchor, event.isTrusted === true);
        if (result !== "ignore") {
          event.preventDefault();
        }
      }, true);
      var originalClick = HTMLAnchorElement.prototype.click;
      HTMLAnchorElement.prototype.click = function () {
        if (maybeHandle(this, false) !== "ignore") return;
        return originalClick.apply(this, arguments);
      };
    })();
    """

    /// Sets the page theme: updates the `theme` cookie on .muse.ai
    /// (preserving other JSON fields, changing only `mode`), toggles the
    /// dark/light class on <html> and sets CSS color-scheme. No reload.
    static func themeScript(dark: Bool) -> String {
        let mode = dark ? "dark" : "light"
        return """
        (function () {
          var mode = "\(mode)";
          try {
            var root = document.documentElement;
            root.classList.toggle("dark", mode === "dark");
            root.classList.toggle("light", mode === "light");
            root.style.colorScheme = mode;
          } catch (e) {}
          try {
            if (/(^|\\.)muse\\.ai$/i.test(location.hostname)) {
              var raw = null;
              var parts = document.cookie ? document.cookie.split(";") : [];
              for (var i = 0; i < parts.length; i++) {
                var pair = parts[i].trim();
                if (pair.indexOf("theme=") === 0) { raw = pair.substring(6); break; }
              }
              var value = {};
              if (raw) {
                try { value = JSON.parse(decodeURIComponent(raw)) || {}; } catch (e) { value = {}; }
                if (typeof value !== "object" || value === null) value = {};
              }
              value.mode = mode;
              var encoded = encodeURIComponent(JSON.stringify(value));
              document.cookie = "theme=" + encoded +
                "; domain=.muse.ai; path=/; max-age=31536000; SameSite=Lax; Secure";
            }
          } catch (e) {}
        })();
        """
    }

    /// Repairs the centred header avatar on muse.ai when it
    /// renders as a blank white disc (seen on iPhone 15 /
    /// iOS 17.1.2: the ~60pt circle above the name plate stays
    /// empty while the rest of the page, including the native
    /// account-bar avatar, is fine). The frame is the FIRST
    /// (original, 61) style ke chose: an opaque page-coloured
    /// pill backdrop (border-radius 999, 12px side padding
    /// when floating and not full-width), floating avatar
    /// capped at 56px -- NOT the transparent frame tried
    /// earlier in 68. Only a strictly identified header
    /// avatar (top of page, horizontally centred, square,
    /// labelled muse/avatar, inside header/nav/banner, or
    /// with a short name label directly underneath) is
    /// touched. A loaded image is NEVER hidden, faded or
    /// pixel-judged (68 avatar fix: a mostly-white/light
    /// real avatar sampled as "blank", was retried through
    /// a mutated signed URL, then faded/hidden -- a white
    /// disc is a better outcome than a missing avatar).
    /// Loaded-but-invisible (a fade-in that never
    /// completed) is forced visible; a genuinely failed
    /// load (naturalWidth 0) is retried once, keeping any
    /// existing query string byte-for-byte (signed CDN
    /// URLs) and cache-busting only a query-less URL; a
    /// still-broken avatar is left as-is and latched,
    /// never display:none'd. A healthy avatar does NOT
    /// latch inside the scan window (68 white-disc
    /// follow-up): React re-renders replaced the wrapper
    /// after the old healthy latch and the white disc
    /// returned, so fixed scans + header class/style
    /// mutations re-apply the original pill frame until
    /// the window ends or the route re-arms it. The
    /// ancestor chain is recoloured to the page
    /// background up to 10 levels (the white disc
    /// container sat beyond the old 3-level cap when no
    /// plate wrapper was recognised, which is why the
    /// disc survived), a disc carrying only an
    /// SVG/initials placeholder keeps its glyph on the
    /// page-coloured disc, and the name plate keeps its
    /// font untouched on the same pill.
    /// Only frame backgrounds are recoloured: the avatar
    /// picture itself is never erased (its picture may
    /// be a CSS background-image on the IMG/div, which
    /// background-image:none would erase), so the real
    /// avatar displays inside the original frame, and
    /// the name plate text below it is never hidden --
    /// its opacity/visibility/display/color are restored
    /// if a fade-in left them invisible.
    /// A rendered size beyond any plausible header avatar
    /// (>180px, i.e. unconstrained natural size) is capped.
    /// Scans are debounced off DOM mutations, bounded to
    /// header images plus the first images in DOM order, and
    /// skipped while IME composition is active, so typing
    /// and streaming never pay for layout reads. The direct
    /// load/error repair path defers the same way and lets a
    /// later scan pick the avatar up once editing ends.
    /// The repair latches off for the document's lifetime
    /// once the avatar is healthy or terminally repaired
    /// (forced visible, placeholder hidden), disconnecting
    /// the mutation observer and load/error listeners, and
    /// scans are confined to a 30s window after injection
    /// (re-armed once per SPA route change, 62)
    /// either way: a header avatar settles at page load, so
    /// nothing here may keep waking on streaming mutations.
    static let headerAvatarRepairScript = """
    (function () {
      if (!/(^|\\.)muse\\.ai$/i.test(location.hostname)) return;
      if (window.__mlHeaderAvatarRepair) return;
      window.__mlHeaderAvatarRepair = true;
      var retried = new Set();
      var watched = new Set();
      var debounce = null;
      var lastScanAt = 0;
      var observer = null;
      var settled = false;
      var dirty = false;
      var injectedAt = Date.now();
      var scanWindowMs = 30000;
      var lastRearmAt = 0;
      var rearmTimer = null;
      var latchToken = 0;
      function armLatchTimer() {
        var token = ++latchToken;
        setTimeout(function () {
          if (token === latchToken) latch();
        }, scanWindowMs);
      }
      var lastRearmURL = location.pathname + location.search;

      // Terminal state reached (healthy, forced visible,
      // or broken-and-retried) or the 30s scan window expired:
      // disconnect everything so streaming mutations and
      // image loads never wake this script again. A fresh
      // document re-injects it via the user script.
      function latch() {
        if (settled) return;
        settled = true;
        dirty = false;
        retried.clear();
        watched.clear();
        if (debounce) { clearTimeout(debounce); debounce = null; }
        if (observer) { observer.disconnect(); observer = null; }
        document.removeEventListener("load", onLoad, true);
        document.removeEventListener("error", onError, true);
      }

      function onLoad(event) {
        if (event.target && event.target.tagName === "IMG") {
          repair(event.target);
        }
      }

      function onError(event) {
        if (event.target && event.target.tagName === "IMG") {
          repair(event.target);
        }
      }

      function ownLabel(img) {
        return ((img.getAttribute("alt") || "") + " "
          + (img.getAttribute("aria-label") || "") + " "
          + (img.getAttribute("title") || "")).toLowerCase();
      }

      function nameLabelBelow(img, rect) {
        var host = img;
        for (var up = 0; up < 4 && host.parentElement; up++) {
          var siblings = host.parentElement.children || [];
          for (var i = 0; i < siblings.length && i < 12; i++) {
            var sib = siblings[i];
            if (sib === host || sib === img) continue;
            if (sib.contains && sib.contains(img)) continue;
            var sibRect = sib.getBoundingClientRect();
            if (sibRect.width > 260 || sibRect.height > 80) {
              continue;
            }
            var text = (sib.textContent || "").trim();
            // Name plates may contain spaces ("Muse
            // Spark"); the old single-token rule never
            // recognised them, so neither the disc nor
            // the plate frame was ever applied.
            if (!text || text.length > 40) continue;
            var centerX = rect.left + rect.width / 2;
            var sibCenterX = sibRect.left + sibRect.width / 2;
            if (sibRect.top >= rect.bottom - 12
                && sibRect.top <= rect.bottom + 64
                && Math.abs(sibCenterX - centerX)
                  <= Math.max(56, rect.width)) {
              return sib;
            }
          }
          host = host.parentElement;
        }
        return null;
      }

      function hasNameLabelBelow(img, rect) {
        return !!nameLabelBelow(img, rect);
      }

      // Strict identity: geometry alone could match a message
      // image scrolled to the top, so a muse/avatar label, a
      // header/banner ancestor, or the name plate underneath
      // must also agree.
      function isHeaderAvatar(img) {
        if (!img || img.tagName !== "IMG" || !img.isConnected) {
          return false;
        }
        var rect = img.getBoundingClientRect();
        var width = rect.width, height = rect.height;
        // 62: small header avatars (20-35pt) also float over
        // messages; below 36pt the
        // identity check below must be strong (label or
        // header ancestor), never geometry/name-plate alone.
        if (width < 20 || height < 20) return false;
        if (Math.max(width, height) / Math.min(width, height) > 1.4) {
          return false;
        }
        if (rect.top < -20 || rect.top > 140) return false;
        var viewportWidth = window.innerWidth || 0;
        if (!viewportWidth) return false;
        var centerX = rect.left + width / 2;
        if (Math.abs(centerX - viewportWidth / 2)
            > viewportWidth * 0.18) return false;
        var label = ownLabel(img);
        if (/(^|[^a-z])(muse|avatar)([^a-z]|$)/
              .test(label)) return true;
        if (img.closest("header, nav, [role='banner']")) return true;
        if (width < 36 || height < 36) return false;
        return hasNameLabelBelow(img, rect);
      }

      // Original (first) frame style, restored at ke's
      // request: opaque page-coloured pill backdrop,
      // floating avatar capped at 56px, 12px side
      // padding -- the 61 design, not a transparent
      // frame. Floating is judged on every ancestor,
      // not just the header host: a static header can
      // still contain a fixed/absolute avatar overlay
      // (the 68 screenshot: ~60px white disc + name
      // plate over the bubble, cap and backdrop both
      // missed). The white disc itself is recoloured
      // to the page background through the whole
      // ancestor chain so the real avatar picture --
      // never erased -- displays inside the pill.
      function pageBackground() {
        var vars = ["--background", "--bg",
                    "--color-background", "--surface"];
        var rootStyle = window.getComputedStyle(
          document.documentElement);
        for (var i = 0; i < vars.length; i++) {
          var value = rootStyle.getPropertyValue(vars[i]).trim();
          if (!value) continue;
          if (/^-?[\\d.]+(deg)?\\s+[\\d.]+%\\s+[\\d.]+%(\\s*\\/\\s*[\\d.%]+)?$/
                .test(value)) {
            return "hsl(var(" + vars[i] + "))";
          }
          if (/^[\\d.]+\\s+[\\d.]+\\s+[\\d.]+(\\s*\\/\\s*[\\d.%]+)?$/
                .test(value)) {
            var first = parseFloat(value);
            return (first <= 1 ? "oklch(var(" : "rgb(var(")
              + vars[i] + "))";
          }
          return "var(" + vars[i] + ")";
        }
        var nodes = [document.body, document.documentElement];
        for (var j = 0; j < nodes.length; j++) {
          if (!nodes[j]) continue;
          var bg = window.getComputedStyle(nodes[j])
            .backgroundColor;
          if (bg && bg !== "transparent"
              && bg !== "rgba(0, 0, 0, 0)") return bg;
        }
        return window.matchMedia
          && window.matchMedia(
               "(prefers-color-scheme: dark)").matches
          ? "#111114" : "#ffffff";
      }
      function plateWrapper(el) {
        var candidate = null;
        var node = el.parentElement;
        for (var d = 0; node && d < 6; d++) {
          var r = node.getBoundingClientRect();
          if (r.width <= 340 && r.height <= 280) {
            var text = (node.textContent || "").trim();
            if (text.length > 0 && text.length <= 48) {
              candidate = node;
            }
          }
          node = node.parentElement;
        }
        return candidate;
      }

      // Pseudo-element backdrops cannot be styled inline;
      // one shared class rule covers ::before/::after.
      function ensurePseudoStyle() {
        var style = document.getElementById(
          "ml-header-frame-style");
        if (!style) {
          style = document.createElement("style");
          style.id = "ml-header-frame-style";
          (document.head || document.documentElement)
            .appendChild(style);
        }
        // Rewritten each apply so a light/dark switch
        // recolours pseudo backdrops with the page.
        style.textContent =
          ".ml-header-frame::before,"
          + ".ml-header-frame::after{"
          + "background:" + pageBackground() + " !important;"
          + "box-shadow:none !important;"
          + "border-color:transparent !important;}";
      }

      // Frame backgrounds only: never color, opacity,
      // display or visibility, so avatar/name-plate
      // content cannot be hidden by this helper.
      // keepPseudo spares ::before/::after (they may carry
      // the avatar glyph or the name text itself).
      function makeFrameBackground(node, keepPseudo, keepImage) {
        if (!node || !node.style) return;
        if (!keepPseudo && node.classList) {
          node.classList.add("ml-header-frame");
        }
        node.style.setProperty(
          "background-color", pageBackground(), "important");
        // keepImage: the picture itself is a CSS
        // background-image; only the disc colour behind
        // it is recoloured, the image is never removed.
        if (!keepImage) {
          node.style.setProperty(
            "background-image", "none", "important");
        }
        node.style.setProperty(
          "box-shadow", "none", "important");
        node.style.setProperty(
          "border-color", "transparent", "important");
        node.style.setProperty(
          "backdrop-filter", "none", "important");
        node.style.setProperty(
          "-webkit-backdrop-filter", "none", "important");
      }

      function pseudoHasContent(node) {
        try {
          var parts = ["::before", "::after"];
          for (var i = 0; i < parts.length; i++) {
            var ps = window.getComputedStyle(node, parts[i]);
            if (!ps) continue;
            var content = ps.content || "";
            if (content && content !== "none"
                && content !== "normal"
                && content !== '""' && content !== "''") {
              return true;
            }
            if (ps.backgroundImage
                && ps.backgroundImage !== "none") return true;
          }
        } catch (e) {}
        return false;
      }

      // discMode: false for a real IMG avatar (only its
      // disc colour/border/shadow are recoloured; a
      // picture in its own background-image is never
      // removed), "full" for a placeholder disc whose
      // glyph/text/SVG stays on the page-coloured disc,
      // "color" for a CSS background-image avatar disc
      // (colour recoloured, image stays).
      function applyHeaderFrame(el, discMode) {
        try {
          ensurePseudoStyle();
          var host = el.closest(
            "header, nav, [role='banner']");
          makeFrameBackground(host, host && pseudoHasContent(host));
          var wrapper = plateWrapper(el);
          makeFrameBackground(
            wrapper, wrapper && pseudoHasContent(wrapper));
          // Chain from the avatar up to the wrapper: any
          // white disc container in between takes the
          // page colour, but never recolour a large
          // container and never erase the avatar picture
          // itself.
          var node = el;
          for (var d = 0; node && d < 10; d++) {
            if (node === el) {
              if (discMode === "full") {
                makeFrameBackground(node);
              } else if (discMode === "color") {
                makeFrameBackground(node, false, true);
              } else if (el.tagName === "IMG") {
                // Only the disc colour behind a (possibly
                // transparent-PNG) IMG is recoloured; its
                // background-image, if that is where the
                // picture lives, is never removed. Border
                // and shadow are disc chrome, not picture.
                el.style.setProperty(
                  "background-color", pageBackground(),
                  "important");
                el.style.setProperty(
                  "border-color", "transparent",
                  "important");
                el.style.setProperty(
                  "box-shadow", "none", "important");
                el.style.setProperty(
                  "outline", "none", "important");
                // Loaded-but-blank hardening (ke:真头像
                // 必须显示不空白）: a stuck fade-in, a
                // whitening filter, or a backdrop sibling
                // painting over the IMG all leave a white
                // disc with a perfectly loaded picture
                // underneath. Force the picture visible
                // and above the frame backdrop; position
                // relative with no offsets does not move
                // it in layout.
                el.style.setProperty(
                  "opacity", "1", "important");
                el.style.setProperty(
                  "visibility", "visible", "important");
                el.style.setProperty(
                  "filter", "none", "important");
                // Only a static IMG gains relative (an
                // absolutely centred avatar must keep
                // its positioning); z-index then lifts
                // it over any backdrop sibling.
                if (window.getComputedStyle(el).position
                    === "static") {
                  el.style.setProperty(
                    "position", "relative", "important");
                }
                el.style.setProperty(
                  "z-index", "2", "important");
              }
            } else if (node === wrapper) {
              makeFrameBackground(node, pseudoHasContent(node));
            } else {
              if (node === document.body
                  || node === document.documentElement
                  || node.tagName === "MAIN") break;
              var nr = node.getBoundingClientRect();
              var npos = window.getComputedStyle(node).position;
              var floatingHost = (npos === "fixed"
                  || npos === "sticky" || npos === "absolute")
                && nr.top < 220;
              // A fade-in stuck on an ancestor hides the
              // whole avatar+plate while a sibling disc
              // stays white; restore chain visibility.
              var chainStyle = window.getComputedStyle(node);
              if (parseFloat(chainStyle.opacity) < 0.99) {
                node.style.setProperty(
                  "opacity", "1", "important");
              }
              if (chainStyle.visibility === "hidden") {
                node.style.setProperty(
                  "visibility", "visible", "important");
              }
              if ((nr.width <= 440 && nr.height <= 360)
                  || floatingHost) {
                // An ancestor carrying a background-image
                // may be the avatar layer itself: clear
                // its colour only, keep the image.
                var nstyle = window.getComputedStyle(node);
                makeFrameBackground(node, pseudoHasContent(node),
                  !!(nstyle.backgroundImage
                     && nstyle.backgroundImage !== "none"));
              }
            }
            if (node === wrapper) break;
            node = node.parentElement;
          }
          var rect = el.getBoundingClientRect();
          // Name plate (ke): page-coloured pill background,
          // font untouched, text always visible -- restore
          // a stuck fade-in and
          // a transparent text colour (inherit keeps the
          // page's light/dark colour), never hide it.
          var plate = nameLabelBelow(el, rect);
          if (plate) {
            makeFrameBackground(plate, pseudoHasContent(plate));
            var plateStyle = window.getComputedStyle(plate);
            if (parseFloat(plateStyle.opacity) < 0.99) {
              plate.style.setProperty(
                "opacity", "1", "important");
            }
            if (plateStyle.visibility === "hidden") {
              plate.style.setProperty(
                "visibility", "visible", "important");
            }
            if (plateStyle.display === "none") {
              plate.style.setProperty(
                "display", "block", "important");
            }
            if (plateStyle.color === "transparent"
                || plateStyle.color === "rgba(0, 0, 0, 0)") {
              plate.style.setProperty(
                "color", "inherit", "important");
            }
          }
          // Sibling backdrop discs/pills overlapping the
          // avatar (empty, no media) join the pill colour.
          [el.parentElement,
           wrapper ? wrapper.parentElement : null
          ].forEach(function (parent) {
            if (!parent) return;
            var kids = parent.children || [];
            for (var k = 0; k < kids.length && k < 12; k++) {
              var kid = kids[k];
              if (kid === el || kid === wrapper) continue;
              if (kid.contains && kid.contains(el)) continue;
              var kr = kid.getBoundingClientRect();
              if (kr.width > 320 || kr.height > 260) continue;
              if (kr.right < rect.left - 24
                  || kr.left > rect.right + 24
                  || kr.bottom < rect.top - 24
                  || kr.top > rect.bottom + 80) continue;
              if ((kid.textContent || "").trim()) continue;
              if (kid.querySelector
                  && kid.querySelector(
                       "img, canvas, video")) continue;
              // A sibling carrying a background-image may
              // BE the avatar layer: clear its disc colour
              // only. An SVG-only sibling keeps its glyph
              // and loses its opaque disc background.
              var kidStyle = window.getComputedStyle(kid);
              if (pseudoHasContent(kid)) continue;
              makeFrameBackground(kid, false,
                !!(kidStyle.backgroundImage
                   && kidStyle.backgroundImage !== "none"));
            }
          });
          var floating = false;
          var up = el;
          for (var f = 0; up && f < 8; f++) {
            var pos = window.getComputedStyle(up).position;
            if (pos === "fixed" || pos === "sticky") {
              floating = true;
              break;
            }
            if (pos === "absolute") {
              var ur = up.getBoundingClientRect();
              if (ur.top < 160 && ur.width <= 320) {
                floating = true;
                break;
              }
            }
            up = up.parentElement;
          }
          // Original pill: floating, not full-width ->
          // capsule radius + 12px side padding on the
          // plate wrapper (or header host).
          var pill = wrapper || host;
          if (floating && pill) {
            var pillRect = pill.getBoundingClientRect();
            if (pillRect.width < window.innerWidth * 0.92) {
              pill.style.setProperty(
                "border-radius", "999px", "important");
              pill.style.setProperty(
                "padding-left", "12px", "important");
              pill.style.setProperty(
                "padding-right", "12px", "important");
            }
          }
          if (floating && el.tagName === "IMG"
              && rect.width > 56) {
            el.style.setProperty(
              "width", "56px", "important");
            el.style.setProperty(
              "height", "56px", "important");
            el.style.setProperty(
              "object-fit", "cover", "important");
          }
        } catch (e) {}
      }

      function retryLoad(img) {
        applyHeaderFrame(img);
        retried.add(img);
        var src = img.currentSrc || img.src || "";
        if (src.indexOf("https:") !== 0) {
          // blob:/data: cannot be re-fetched. Leave the
          // element exactly as-is (never hide an avatar
          // we could not prove empty) and latch.
          latch();
          return;
        }
        try {
          img.removeAttribute("srcset");
          if (img.parentElement
              && img.parentElement.tagName === "PICTURE") {
            var sources = img.parentElement
              .querySelectorAll("source[srcset]");
            for (var i = 0; i < sources.length && i < 500; i++) {
              sources[i].removeAttribute("srcset");
            }
          }
          var url = new URL(src, location.href);
          // Signed/versioned CDN URLs: keep the query
          // byte-for-byte -- appending a parameter can
          // invalidate the signature and turn a working
          // avatar into a 403. Cache-bust only a
          // query-less URL, and only here, where the
          // load has already genuinely failed.
          if (!url.search) {
            url.searchParams.set(
              "ml_avatar_retry", String(Date.now()));
          }
          img.src = url.href;
        } catch (e) {
          latch();
          return;
        }
        setTimeout(function () { repair(img); }, 8000);
      }

      // Same editing guard scan() uses: IME composition, or a
      // focused editable element (composer), means layout reads
      // would stall the input session.
      function editingActive() {
        var ae = document.activeElement;
        return !!((window.__mlIME && window.__mlIME.composing)
            || (ae && (ae.isContentEditable
                       || ae.tagName === "TEXTAREA"
                       || ae.tagName === "INPUT")));
      }

      function repair(img) {
        if (settled) return false;
        // Load/error events (and the retry/watch timers) call
        // repair() directly, bypassing scan()'s guard: each call
        // does several getBoundingClientRect reads, and a page
        // streaming images while the user types fired them
        // synchronously under the keyboard. Defer instead:
        // schedule() re-runs scan(), which re-checks the guard
        // and, once editing ends, collects header images first,
        // so a deferred header avatar is still repaired.
        if (editingActive()) {
          schedule(4000);
          return false;
        }
        try {
          if (!isHeaderAvatar(img)) return false;
          applyHeaderFrame(img);
          // Lazy-load placeholder patterns leave a blank
          // disc with the real picture never requested:
          // data-src/data-original not yet swapped in, or
          // a 1x1 transparent placeholder pixel in src
          // while srcset carries the real candidate.
          // Point the IMG at the real URL once; a loaded
          // real avatar (natural size > 2px) is never
          // pixel-judged or re-sourced.
          var lazySrc = img.getAttribute("data-src")
            || img.getAttribute("data-original") || "";
          var placeholderPixel = img.complete
            && img.naturalWidth > 0 && img.naturalWidth <= 2
            && img.naturalHeight <= 2;
          if ((!img.src && lazySrc)
              || (placeholderPixel && lazySrc)) {
            img.src = lazySrc;
            return true;
          }
          if (placeholderPixel && !retried.has(img)) {
            var srcset = img.getAttribute("srcset") || "";
            var candidates = srcset.split(",");
            var best = "";
            for (var ci = 0; ci < candidates.length; ci++) {
              var urlPart = candidates[ci].trim()
                .split(/\\s+/)[0];
              if (urlPart) best = urlPart;
            }
            if (best && best !== img.src) {
              retried.add(img);
              img.removeAttribute("srcset");
              img.src = best;
              return true;
            }
          }
          var rect = img.getBoundingClientRect();
          if (rect.width > 180 || rect.height > 180) {
            // Unconstrained natural size, not header design.
            img.style.setProperty("max-width", "128px", "important");
            img.style.setProperty("max-height", "128px", "important");
            img.style.setProperty("object-fit", "cover", "important");
          }
          // No pixel/blank judgement here, ever: a real
          // light/white avatar must not be retried through
          // a mutated URL or faded out for looking blank.
          if (img.complete && img.naturalWidth > 0) {
            // Loaded but invisible: the page's fade-in never
            // completed (onLoad raced hydration/cache).
            var style = window.getComputedStyle(img);
            if (parseFloat(style.opacity) < 0.99) {
              img.style.setProperty("opacity", "1", "important");
            }
            if (style.visibility === "hidden") {
              img.style.setProperty(
                "visibility", "visible", "important");
            }
            if (style.display === "none") {
              img.style.setProperty(
                "display", "block", "important");
            }
            applyHeaderFrame(img);
            // Healthy (or just forced visible): do NOT
            // latch inside the scan window. A React
            // re-render replacing the wrapper after the
            // old healthy latch brought the white disc
            // back for the rest of the document; the
            // fixed scans and header class/style
            // mutations re-apply the frame until the
            // window ends (latch timer) or a route
            // change re-arms it.
            return true;
          }
          if (img.complete && img.naturalWidth === 0
              && (img.currentSrc || img.src)) {
            // Broken avatar: retry once; if it stays
            // broken leave it in place (alt/placeholder)
            // and latch -- never hide it.
            applyHeaderFrame(img);
            if (retried.has(img)) latch();
            else retryLoad(img);
            return true;
          }
          // Still loading: give a slow network time, then treat
          // a never-completing load like a failed one.
          if (!watched.has(img)) {
            watched.add(img);
            setTimeout(function () {
              if (settled || !img.isConnected) return;
              if (img.complete) {
                repair(img);
              }
              // Still incomplete after 15s: a slow load is
              // left alone -- restarting or hiding it is
              // how a real avatar disappears on 4G. The
              // load listener / scan window settle it.
            }, 15000);
          }
          return true;
        } catch (e) {}
        return false;
      }

      function scan() {
        dirty = false;
        if (settled) return;
        // Scans are confined to 30s after injection: past
        // that the avatar has settled one way or another,
        // and the observer/listeners come down with the latch.
        if (Date.now() - injectedAt > scanWindowMs) {
          latch();
          return;
        }
        if (document.hidden) return;
        // Min interval: streaming mutations used to re-run the
        // layout-reading scan every 900ms for the page's whole
        // life. The header avatar cannot change that fast; the
        // load/error listeners still repair a late avatar at once.
        var now = Date.now();
        if (now - lastScanAt < 4000) {
          schedule(4000 - (now - lastScanAt));
          return;
        }
        if (editingActive()) {
          schedule(4000);
          return;
        }
        lastScanAt = now;
        var seen = new Set();
        var candidates = [];
        function collect(list, cap) {
          for (var i = 0; i < list.length && i < 2000
               && candidates.length < cap; i++) {
            if (!seen.has(list[i])) {
              seen.add(list[i]);
              candidates.push(list[i]);
            }
          }
        }
        collect(document.querySelectorAll(
          "header img, nav img, [role='banner'] img"), 24);
        // The header avatar is not always among the
        // first 24 images in DOM order (message media
        // can precede it); geometry in isHeaderAvatar
        // rejects the rest.
        collect(document.images || [], 60);
        var identified = false;
        for (var i = 0; i < candidates.length && i < 500; i++) {
          if (settled) break;
          if (repair(candidates[i])) identified = true;
        }
        if (!settled && !identified) scanPlaceholderDiscs();
      }

      // Non-IMG placeholder: the blank disc may be an
      // empty rounded div/span/button with no image at
      // all, which the IMG scan can never see. Strict
      // identity (centred, top, square 36-96px, fully
      // rounded, opaque background, no text, no media
      // child, name plate directly below) and only
      // after 8s, so a slow-mounting real avatar on 4G
      // is not hidden before its image arrives. Roots
      // are header/nav/banner plus fixed/sticky/absolute
      // top-level overlays, all bounded.
      function scanPlaceholderDiscs() {
        // 2.5s: recolouring a disc background cannot hide
        // a late-mounting real avatar (IMG/SVG/text/
        // background-image all stay), so the old 8s
        // wait only left the white disc up longer.
        if (Date.now() - injectedAt < 2500) return;
        try {
          var roots = [];
          var headerRoots = document.querySelectorAll(
            "header, nav, [role='banner']");
          for (var h = 0; h < headerRoots.length && h < 8; h++) {
            roots.push(headerRoots[h]);
          }
          var bodyChildren = document.body
            ? document.body.children : [];
          for (var b = 0; b < bodyChildren.length && b < 50; b++) {
            var child = bodyChildren[b];
            var pos = window.getComputedStyle(child).position;
            if (pos === "fixed" || pos === "sticky"
                || pos === "absolute") {
              if (child.getBoundingClientRect().top <= 220) {
                roots.push(child);
              }
            }
            // The floating overlay is often nested one
            // level below a static body child; the old
            // direct-children-only roots never saw it.
            var grand = child.children || [];
            for (var g = 0; g < grand.length && g < 24; g++) {
              var gpos = window.getComputedStyle(grand[g])
                .position;
              if (gpos !== "fixed" && gpos !== "sticky"
                  && gpos !== "absolute") continue;
              if (grand[g].getBoundingClientRect().top > 220) {
                continue;
              }
              roots.push(grand[g]);
            }
          }
          var seenRoots = new Set();
          var checked = 0;
          for (var r = 0; r < roots.length; r++) {
            if (seenRoots.has(roots[r])) continue;
            seenRoots.add(roots[r]);
            if (roots[r].getElementsByTagName
                && roots[r].getElementsByTagName("*").length
                   > 800
                && !roots[r].closest(
                     "header, nav, [role='banner']")) {
              continue;
            }
            var found = roots[r].querySelectorAll(
              "div, span, button, a");
            var nodes = [roots[r]];
            for (var q = 0; q < found.length && q < 400; q++) {
              nodes.push(found[q]);
            }
            for (var i = 0; i < nodes.length && checked < 300;
                 i++, checked++) {
              var el = nodes[i];
              var elText = (el.textContent || "").trim();
              if (elText.length > 2) continue;
              if (el.querySelector(
                    "img, canvas, video")) continue;
              var hasSVG = !!el.querySelector("svg");
              var rect = el.getBoundingClientRect();
              if (rect.width < 24 || rect.width > 120
                  || rect.height < 24 || rect.height > 120) {
                continue;
              }
              if (Math.max(rect.width, rect.height)
                  / Math.min(rect.width, rect.height) > 1.25) {
                continue;
              }
              if (rect.top < -20 || rect.top > 140) continue;
              var viewportWidth = window.innerWidth || 0;
              if (!viewportWidth) return;
              if (Math.abs(rect.left + rect.width / 2
                    - viewportWidth / 2)
                  > viewportWidth * 0.18) continue;
              var style = window.getComputedStyle(el);
              var radiusRaw = style.borderTopLeftRadius || "";
              var radius = parseFloat(radiusRaw) || 0;
              var radiusOK = radiusRaw.indexOf("%") !== -1
                ? radius >= 35
                : radius >= Math.min(rect.width, rect.height)
                    * 0.35;
              if (!radiusOK) continue;
              // No opaque-background requirement: a disc
              // already recoloured by an earlier scan must
              // still recolour a wrapper a re-render
              // restored around it.
              if (!hasNameLabelBelow(el, rect)) continue;
              // A background-image disc IS the avatar:
              // recolour behind it only. Every other disc
              // (empty, initials, SVG placeholder glyph)
              // takes the page-coloured pill background
              // while its glyph/text stays -- the old
              // ownVisual rule kept the white disc behind
              // exactly those placeholders. No latch:
              // re-renders inside the window get recoloured.
              var hasImage = !!(style.backgroundImage
                && style.backgroundImage !== "none");
              applyHeaderFrame(
                el, hasImage ? "color" : "full");
              return;
            }
          }
        } catch (e) {}
      }

      function schedule(delay) {
        if (settled) return;
        // Never arm a scan past the 30s window: cap the
        // delay at the window's end, where scan() latches.
        var remaining = injectedAt + scanWindowMs - Date.now();
        if (remaining <= 0) { latch(); return; }
        if (debounce) clearTimeout(debounce);
        debounce = setTimeout(
          scan, Math.min(delay || 900, remaining));
      }

      // A load finishing after a scan (slow avatar CDN) gets
      // the loaded-but-invisible check immediately. Named
      // handlers so latch() can remove them.
      document.addEventListener("load", onLoad, true);
      document.addEventListener("error", onError, true);
      // Narrow + dirty-flagged: streaming text/class
      // mutations must not wake this script or churn its
      // timer. Only an added IMG/header/nav subtree (or
      // an img src swap) marks dirty, and only the first
      // dirty mark schedules a scan. Factored into
      // makeObserver (63): latch() nulls `observer`, so
      // rearm() must be able to build a fresh one instead
      // of re-observing through a dead reference.
      function makeObserver() {
        return new MutationObserver(function (records) {
          if (settled || dirty) return;
          // Record budget (57 P1-15): a streaming reply can
          // deliver thousands of records per batch; scanning
          // them all for a header avatar is pure burn. The
          // first 200 decide; a real header change re-fires.
          var recordCap = Math.min(records.length, 200);
          for (var i = 0; i < recordCap; i++) {
            var record = records[i];
            if (record.type === "attributes") {
              // A re-render restoring the white disc
              // changes class/style inside the header;
              // our own inline writes also land here,
              // but scan() is rate-limited and the
              // re-apply is idempotent, so it settles.
              if (record.target && (record.target.tagName === "IMG"
                  || (record.target.closest
                      && record.target.closest(
                           "header, nav, [role='banner']")))) {
                dirty = true;
                break;
              }
              continue;
            }
            if (record.target && record.target.closest
                && record.target.closest(
                  "header, nav, [role='banner']")) {
              dirty = true;
              break;
            }
            var added = record.addedNodes || [];
            for (var j = 0; j < added.length; j++) {
              var node = added[j];
              if (!node || node.nodeType !== 1) continue;
              if (node.tagName === "IMG"
                  || node.tagName === "HEADER"
                  || node.tagName === "NAV"
                  || (node.querySelector
                      && node.querySelector(
                        "header img, nav img, [role='banner'] img"))) {
                dirty = true;
                break;
              }
            }
            if (dirty) break;
          }
          if (dirty) {
            narrowObserverIfHeaderAppeared();
            schedule(4000);
          }
        });
      }
      // Narrowed observation (57 P1-15): src-attribute
      // watching on the whole document woke this observer
      // for every streamed image swap. Attributes are
      // watched only inside header/nav/banner roots;
      // childList on the document still catches a header
      // that mounts late.
      var observingDocumentFallback = false;
      function observeHeaderRoots() {
        // Narrowed to header roots (68 audit P2): the whole
        // document subtree woke this observer on every
        // streamed message mutation. Only while NO header
        // root exists yet do we watch the document, and the
        // first header sighting (scan/rearm) re-observes
        // roots only.
        var roots = document.querySelectorAll(
          "header, nav, [role='banner']");
        if (!roots.length) {
          observingDocumentFallback = true;
          observer.observe(document.documentElement, {
            childList: true, subtree: true
          });
          return;
        }
        observingDocumentFallback = false;
        for (var r = 0; r < roots.length && r < 8; r++) {
          observer.observe(roots[r], {
            childList: true, subtree: true,
            attributes: true,
            attributeFilter: ["src", "class", "style"]
          });
        }
      }
      function narrowObserverIfHeaderAppeared() {
        if (!observingDocumentFallback || !observer) return;
        if (!document.querySelector(
              "header, nav, [role='banner']")) return;
        observer.disconnect();
        observeHeaderRoots();
      }
      try {
        observer = makeObserver();
        observeHeaderRoots();
      } catch (e) {}
      // SPA remount after the latch (62): the scan window /
      // healthy latch used to disconnect for the document's
      // life, so a header remounted by a later in-app
      // navigation floated unrepaired again. A route
      // change re-arms one fresh 30s window (rate-limited,
      // URL-change only); streaming on one route never does.
      function rearm() {
        var url = location.pathname + location.search;
        if (url === lastRearmURL) return;
        var waitMs = 2000 - (Date.now() - lastRearmAt);
        if (waitMs > 0) {
          // Rate-limited (63): do not swallow this
          // navigation -- schedule one retry just past
          // the window; it re-reads the then-current URL,
          // so rapid A->B->C hops still re-arm for C.
          if (!rearmTimer) {
            rearmTimer = setTimeout(function () {
              rearmTimer = null;
              rearm();
            }, waitMs + 50);
          }
          return;
        }
        if (rearmTimer) { clearTimeout(rearmTimer); rearmTimer = null; }
        lastRearmURL = url;
        lastRearmAt = Date.now();
        retried.clear();
        watched.clear();
        settled = false;
        dirty = false;
        injectedAt = Date.now();
        lastScanAt = 0;
        document.removeEventListener("load", onLoad, true);
        document.removeEventListener("error", onError, true);
        document.addEventListener("load", onLoad, true);
        document.addEventListener("error", onError, true);
        try {
          // latch() nulled the observer; rebuild it (63).
          if (!observer) observer = makeObserver();
          observeHeaderRoots();
        } catch (e) {}
        schedule(900);
        setTimeout(scan, 4100);
        setTimeout(scan, 9000);
        setTimeout(scan, 16000);
        setTimeout(scan, 26000);
        armLatchTimer();
      }
      window.addEventListener("popstate", function () {
        setTimeout(rearm, 0);
      });
      ["pushState", "replaceState"].forEach(function (name) {
        var original = history[name];
        history[name] = function () {
          var result = original.apply(this, arguments);
          setTimeout(rearm, 0);
          return result;
        };
      });
      // Late mounts on slow networks (4G screenshot):
      // fixed scans across the 30s window, no observer
      // wake-ups in between; min-interval + editing
      // guards inside scan() keep typing/streaming free.
      scan();
      setTimeout(scan, 4100);
      setTimeout(scan, 9000);
      setTimeout(scan, 16000);
      setTimeout(scan, 26000);
      // Hard stop at the window's end even if no further
      // mutation or scan ever arrives to notice the expiry.
      // Token-guarded so a stale timer cannot latch a
      // re-armed (SPA) window early.
      armLatchTimer();
    })();
    """


    /// Settings/general page narrow-viewport fix (1.5.7
    /// (61)): scoped CSS, settings-like routes only, removed
    /// on SPA navigation away. See the script body.
    static let generalPageFixScript = """
    (function () {
      if (!/(^|\\.)muse\\.ai$/i.test(location.hostname)) return;
      if (window.__mlGeneralPageFix) return;
      window.__mlGeneralPageFix = true;
      function apply() {
        var path = location.pathname || "";
        var onSettings = /\\/(settings|account|profile)(\\/|$)/
          .test(path);
        var existing = document.getElementById(
          "ml-general-page-fix");
        if (!onSettings) {
          if (existing) existing.remove();
          return;
        }
        if (existing || !document.head) return;
        var style = document.createElement("style");
        style.id = "ml-general-page-fix";
        // 1.5.7 (61): the settings/general page lays rows out
        // for a wider viewport; at 393pt the label column kept
        // its desktop min-width, so text truncated and painted
        // over the control beside it. Let flex children shrink,
        // wrap long labels instead of truncating them, and cap
        // controls at the row width. Scoped to settings-like
        // routes and narrow viewports only.
        // 62: narrowed from main/main-* universals -- only the
        // layout containers and text elements that actually
        // truncate on this page are touched, so unrelated
        // widgets (menus, toggles, avatars) keep their sizing.
        style.textContent =
          "@media (max-width: 560px) {"
          + "body { overflow-x: hidden !important; }"
          + "main, main div, main section, main form,"
          + " main li, main label { min-width: 0 !important;"
          + " box-sizing: border-box; }"
          + "main p, main label, main li, main h1, main h2,"
          + " main h3 { overflow-wrap: anywhere;"
          + " white-space: normal; }"
          + "main select, main input, main textarea,"
          + " main button { max-width: 100% !important; }"
          + "main p[class*='truncate' i],"
          + " main span[class*='truncate' i],"
          + " main label[class*='truncate' i],"
          + " main li[class*='truncate' i] {"
          + " white-space: normal !important;"
          + " text-overflow: clip !important;"
          + " overflow: visible !important; }"
          + "}";
        document.head.appendChild(style);
      }
      apply();
      // SPA navigation into/out of settings re-evaluates the
      // scope; no polling timer.
      window.addEventListener("popstate", apply);
      ["pushState", "replaceState"].forEach(function (name) {
        var original = history[name];
        history[name] = function () {
          var result = original.apply(this, arguments);
          setTimeout(apply, 0);
          return result;
        };
      });
    })();
    """

    /// Composer attachment image preview repair (68, ke:
    /// selecting an image in the message box showed no
    /// preview). The page renders the chosen file as a
    /// blob:/data: thumbnail above the composer; in this
    /// WKWebView that thumbnail can arrive broken
    /// (complete with naturalWidth 0), invisible (a fade-in
    /// that never completed) or not at all, leaving the
    /// user unable to see what they attached. This script
    /// only wakes on a file-input change carrying image
    /// files: it remembers the chosen File objects, then
    /// for a bounded 30s window checks the composer zone
    /// for the page's own preview. A healthy page preview
    /// is left completely alone. A broken/invisible one
    /// is re-sourced once from the remembered File (fresh
    /// object URL) and forced visible. If no page preview
    /// appears at all, a small preview strip built from
    /// the same Files is inserted above the composer so
    /// the attachment is always visible before sending;
    /// its close button hides only the strip, never the
    /// page's attachment state. Sending (send-button tap
    /// or Enter in the composer), a route change, or a
    /// new selection clears the strip. No resident
    /// observer: the mutation watch exists only while a
    /// selection is unconfirmed, records are capped, and
    /// checks are timed, not per-keystroke.
    static let attachmentPreviewRepairScript = """
    (function () {
      if (!/(^|\\.)muse\\.ai$/i.test(location.hostname)) return;
      if (window.__mlAttachmentPreview) return;
      window.__mlAttachmentPreview = true;
      var pendingFiles = [];
      var baselineImgs = new Set();
      var repairedImgs = new WeakSet();
      var repairedURLs = [];
      var generation = 0;
      var selectedAt = 0;
      var stripEl = null;
      var stripURLs = [];
      var observer = null;
      var checkTimer = null;
      var hardTimer = null;
      var lastCheckAt = 0;
      function isImageFile(file) {
        if (!file) return false;
        if (file.type && file.type.indexOf("image/") === 0) {
          return true;
        }
        return /\\.(png|jpe?g|gif|webp|heic|heif|bmp|avif)$/i
          .test(file.name || "");
      }
      function composerEl() {
        var nodes = document.querySelectorAll(
          'textarea, [contenteditable="true"], [role="textbox"]');
        var best = null;
        var bestBottom = -1;
        for (var i = 0; i < nodes.length && i < 50; i++) {
          var rect = nodes[i].getBoundingClientRect();
          if (rect.width < 80 || rect.height < 16) continue;
          if (rect.bottom > bestBottom) {
            bestBottom = rect.bottom;
            best = nodes[i];
          }
        }
        return best;
      }
      function composerRoot(composer) {
        var node = composer;
        for (var up = 0; up < 6 && node.parentElement; up++) {
          node = node.parentElement;
          var rect = node.getBoundingClientRect();
          if (rect.height > 340) break;
          if (node.tagName === "FORM") return node;
          if (rect.width >= window.innerWidth * 0.8
              && node.querySelector("button")) {
            return node;
          }
        }
        return composer.parentElement || composer;
      }
      // Only previews created by THIS selection count:
      // images already on the page at change time (sent
      // message media) are baselined out in the change
      // handler (capture phase, before the page renders
      // its preview), and candidates must sit in the
      // composer zone, so an old healthy image can never
      // mask a missing attachment preview and an old
      // broken image is never re-sourced.
      function pagePreviewImgs() {
        var result = [];
        var composer = composerEl();
        if (!composer) return result;
        var cRect = composer.getBoundingClientRect();
        var root = composerRoot(composer);
        var imgs = document.images || [];
        for (var i = 0; i < imgs.length && i < 400; i++) {
          var img = imgs[i];
          if (baselineImgs.has(img)) continue;
          if (stripEl && stripEl.contains(img)) continue;
          var src = img.currentSrc || img.src || "";
          if (src.indexOf("blob:") !== 0
              && src.indexOf("data:image/") !== 0) continue;
          var rect = img.getBoundingClientRect();
          var inRoot = root.contains && root.contains(img);
          var nearComposer = rect.bottom >= cRect.top - 280
            && rect.top <= cRect.bottom + 40;
          if (!inRoot && !nearComposer) continue;
          var style = window.getComputedStyle(img);
          var invisible = style.display === "none"
            || style.visibility === "hidden"
            || parseFloat(style.opacity) < 0.05;
          var tooSmall = rect.width < 24 || rect.height < 24;
          var broken = img.complete && img.naturalWidth === 0;
          var healthy = img.complete && img.naturalWidth > 0
            && !invisible && !tooSmall;
          result.push({
            img: img, rect: rect, healthy: healthy,
            broken: broken || invisible || tooSmall
          });
        }
        return result;
      }
      function removeStrip() {
        if (stripEl && stripEl.parentElement) {
          stripEl.parentElement.removeChild(stripEl);
        }
        stripEl = null;
        for (var i = 0; i < stripURLs.length; i++) {
          try { URL.revokeObjectURL(stripURLs[i]); } catch (e) {}
        }
        stripURLs = [];
      }
      function stopWatch() {
        if (observer) { observer.disconnect(); observer = null; }
        if (checkTimer) {
          clearTimeout(checkTimer);
          checkTimer = null;
        }
        if (hardTimer) {
          clearTimeout(hardTimer);
          hardTimer = null;
        }
      }
      function clearAll() {
        generation += 1;
        pendingFiles = [];
        baselineImgs = new Set();
        removeStrip();
        stopWatch();
        for (var i = 0; i < repairedURLs.length; i++) {
          try { URL.revokeObjectURL(repairedURLs[i]); } catch (e) {}
        }
        repairedURLs = [];
      }
      function showStrip() {
        if (stripEl && stripEl.isConnected) return;
        stripEl = null;
        if (!pendingFiles.length) return;
        var composer = composerEl();
        if (!composer) return;
        var root = composerRoot(composer);
        var strip = document.createElement("div");
        strip.id = "ml-attachment-preview-strip";
        strip.style.cssText = "display:flex;gap:8px;"
          + "align-items:center;overflow-x:auto;"
          + "padding:8px;margin:4px 8px;border-radius:12px;"
          + "background:rgba(127,127,127,0.14);";
        pendingFiles.forEach(function (file) {
          var url = URL.createObjectURL(file);
          stripURLs.push(url);
          var img = document.createElement("img");
          img.src = url;
          img.alt = file.name || "";
          img.title = file.name || "";
          img.style.cssText = "width:64px;height:64px;"
            + "object-fit:cover;border-radius:10px;"
            + "flex:0 0 auto;opacity:1;visibility:visible;";
          img.addEventListener("click", function () {
            window.open(url, "_blank");
          });
          strip.appendChild(img);
        });
        var close = document.createElement("button");
        close.type = "button";
        close.textContent = "\\u00d7";
        close.setAttribute("aria-label", "Hide preview");
        close.style.cssText = "flex:0 0 auto;width:28px;"
          + "height:28px;border-radius:14px;border:none;"
          + "background:rgba(127,127,127,0.25);"
          + "font-size:16px;line-height:1;";
        close.addEventListener("click", function (event) {
          event.preventDefault();
          event.stopPropagation();
          clearAll();
        });
        strip.appendChild(close);
        if (root.firstChild) {
          root.insertBefore(strip, root.firstChild);
        } else {
          root.appendChild(strip);
        }
        stripEl = strip;
      }
      function check(gen) {
        if (gen !== generation || !pendingFiles.length) return;
        lastCheckAt = Date.now();
        var previews = pagePreviewImgs();
        var healthy = previews.filter(function (item) {
          return item.healthy;
        });
        if (healthy.length >= pendingFiles.length) {
          clearAll();
          return;
        }
        var repaired = false;
        var brokenIndex = 0;
        previews.forEach(function (item) {
          if (!item.broken || item.healthy) return;
          var img = item.img;
          var file = pendingFiles[Math.min(
            healthy.length + brokenIndex,
            pendingFiles.length - 1)];
          brokenIndex += 1;
          if (!file || repairedImgs.has(img)) return;
          repairedImgs.add(img);
          try {
            var url = URL.createObjectURL(file);
            repairedURLs.push(url);
            img.removeAttribute("srcset");
            img.src = url;
          } catch (e) {}
          img.style.setProperty("opacity", "1", "important");
          img.style.setProperty(
            "visibility", "visible", "important");
          if (item.rect.width < 24 || item.rect.height < 24) {
            img.style.setProperty("width", "64px", "important");
            img.style.setProperty("height", "64px", "important");
            img.style.setProperty(
              "object-fit", "cover", "important");
          }
          repaired = true;
        });
        if (repaired) {
          schedule(gen, 900);
          return;
        }
        var elapsed = Date.now() - selectedAt;
        // No page preview at all, or still short of the
        // selected count after a grace window: show the
        // strip (all selected files) and KEEP watching
        // inside the 30s bound so a late page preview
        // removes it instead of duplicating.
        if ((!previews.length && elapsed > 1500)
            || (healthy.length < pendingFiles.length
                && elapsed > 6000)) {
          showStrip();
        }
        schedule(gen, 1200);
      }
      function schedule(gen, delay) {
        if (checkTimer) return;
        checkTimer = setTimeout(function () {
          checkTimer = null;
          check(gen);
        }, delay);
      }
      document.addEventListener("change", function (event) {
        var target = event.target;
        if (!target || target.tagName !== "INPUT"
            || target.type !== "file" || !target.files) return;
        var files = [];
        for (var i = 0; i < target.files.length && i < 10; i++) {
          if (isImageFile(target.files[i])) {
            files.push(target.files[i]);
          }
        }
        if (!files.length) {
          if (target.files.length) clearAll();
          return;
        }
        clearAll();
        var gen = generation;
        pendingFiles = files;
        selectedAt = Date.now();
        baselineImgs = new Set(document.images || []);
        try {
          observer = new MutationObserver(function () {
            if (Date.now() - lastCheckAt < 350) return;
            schedule(gen, 350);
          });
          observer.observe(document.body, {
            childList: true, subtree: true
          });
        } catch (e) {}
        hardTimer = setTimeout(function () {
          if (gen !== generation) return;
          pendingFiles = [];
          baselineImgs = new Set();
          stopWatch();
        }, 30000);
        schedule(gen, 600);
        setTimeout(function () { check(gen); }, 2000);
        setTimeout(function () { check(gen); }, 6500);
      }, true);
      function clearAfterSend() {
        setTimeout(clearAll, 800);
      }
      document.addEventListener("click", function (event) {
        if (!stripEl && !pendingFiles.length) return;
        var target = event.target;
        var button = target && target.closest
          ? target.closest('button, [role="button"]') : null;
        if (!button) return;
        if (stripEl && stripEl.contains(button)) return;
        var label = ((button.getAttribute("aria-label") || "")
          + " " + (button.textContent || "")).trim();
        if (/send|submit|\\u53d1\\u9001/i.test(label)
            || /remove|delete|\\u79fb\\u9664|\\u5220\\u9664/i
                 .test(label)) {
          clearAfterSend();
        }
      }, true);
      document.addEventListener("keydown", function (event) {
        if (!stripEl && !pendingFiles.length) return;
        if (event.key !== "Enter" || event.shiftKey
            || event.isComposing) return;
        var composer = composerEl();
        var active = document.activeElement;
        if (composer && (active === composer
            || composer.contains(active))) {
          clearAfterSend();
        }
      }, true);
      var lastPath = location.pathname;
      function clearOnRouteChange() {
        if (location.pathname === lastPath) return;
        lastPath = location.pathname;
        clearAll();
      }
      window.addEventListener(
        "popstate", clearOnRouteChange);
      ["pushState", "replaceState"].forEach(function (name) {
        var original = history[name];
        history[name] = function () {
          var result = original.apply(this, arguments);
          setTimeout(clearOnRouteChange, 0);
          return result;
        };
      });
    })();
    """

    /// Undelivered-message resend guard (1.5.7 (62)).
    ///
    /// Captures each manual send (enabled send-button click
    /// or Enter with an enabled send control, IME-safe,
    /// workflow sends excluded) with the exact composer text
    /// and a baseline of the user/assistant-node identities,
    /// running generation activity and alert markers already
    /// on the page.
    ///
    /// 68 false-positive fix (ke screenshot: message
    /// delivered, assistant replying, yet the undelivered
    /// button showed): the button now appears ONLY on
    /// confirmed failure -- a NEW explicit failure marker
    /// (not one already on the page at capture, not one
    /// inside a message node) that delivery evidence does
    /// not contradict, or the page restoring the exact
    /// draft into an emptied composer with no delivery
    /// evidence (manual-only). A confirmation TIMEOUT
    /// never raises the button any more: slow networks,
    /// queued sends behind a running generation, markdown
    /// rendering that defeats exact-text matching, a
    /// disabled composer during generation, a reused stop
    /// button element and a user node pushed out of the
    /// tail window by tool/assistant nodes all read as
    /// "unconfirmed" for a delivered message, and the old
    /// 15s timeout turned each into a false alarm. The
    /// watch instead runs 45s (extended while generation
    /// is running, capped 5min) and expires silently.
    /// Delivery evidence is correspondingly wider:
    /// composer cleared + a baseline-new user node carrying
    /// the text (equal/prefix/containment, markdown-stripped
    /// variant, last-40 window), composer emptied +
    /// generation activity that started after capture
    /// (including an off->on transition of a reused stop
    /// element), or a baseline-new/growing assistant node
    /// (the assistant replying proves acceptance and
    /// overrides even an explicit marker). Evidence must
    /// persist ~1.4s with no failure marker. After a
    /// confirmed failure the watch keeps running at low
    /// cadence: late delivery evidence clears the button
    /// and cancels any auto-retry instead of leaving a
    /// false alarm over a delivered message.
    /// Count growth is not used (virtualised lists unmount
    /// old identical messages; optimistic echoes grow the
    /// count before acceptance). A first send from a
    /// new-conversation route may rebind once to the created
    /// conversation URL instead of dropping the watch; a
    /// query-only URL change on the same conversation keeps
    /// the watch. The scan pauses while hidden and
    /// throttles while typing.
    /// Anti-duplicate rules, all enforced in the script:
    /// delivered messages are re-checked at the last moment
    /// before any retry and never resent; auto-retry only
    /// on an explicit failure marker, at most 2 auto / 3
    /// total retries, 5s/15s backoff and an 8s minimum
    /// interval, parked while the page is hidden and run on
    /// return to visible; the retry waits for the send
    /// button to enable after filling; a non-empty
    /// different draft is never overwritten; state is
    /// memory-only per document and keyed to the
    /// conversation URL, so switching accounts (a different
    /// web view/document) or threads can never resend into
    /// the wrong place. Labels are the central L10n table's
    /// zh/en strings, picked by page language at display
    /// time.
    static func undeliveredResendScript(
        zhLabels: [String], enLabels: [String]
    ) -> String {
        func literal(_ labels: [String]) -> String {
            "[" + labels.map(jsStringLiteral)
                .joined(separator: ", ") + "]"
        }
        let zhLiteral = literal(zhLabels)
        let enLiteral = literal(enLabels)
        return """
        (function () {
          if (!/(^|\\.)muse\\.ai$/i.test(location.hostname)) return;
          if (window.__mlResendGuard) return;
          window.__mlResendGuard = true;
          var ZH = \(zhLiteral);
          var EN = \(enLiteral);
          // labels: [undelivered, resend, waitBeforeRetry, draftPresent, failedFinal]
          var MAX_RETRIES = 3;
          var AUTO_MAX = 2;
          var CONFIRM_MS = 45000;
          var MIN_INTERVAL_MS = 8000;
          var pending = null;
          var suppressCaptureUntil = 0;
          // Capture budget (68): cached composer/send elements
          // so a send capture never rescans the whole DOM.
          var cachedComposer = null;
          var cachedSendButton = null;

          function labels() {
            var lang = (document.documentElement.lang
              || navigator.language || "").toLowerCase();
            return lang.indexOf("zh") === 0 ? ZH : EN;
          }
          function norm(text) {
            return (text || "").replace(/\\u00a0/g, " ")
              .replace(/\\s+/g, " ").trim();
          }
          function isVisible(el) {
            if (!el || !el.isConnected) return false;
            var rects = el.getClientRects();
            if (!rects || rects.length === 0) return false;
            var style = window.getComputedStyle(el);
            return style.display !== "none"
              && style.visibility !== "hidden" && style.opacity !== "0";
          }
          function labelOf(el) {
            var text = (el.getAttribute
              && el.getAttribute("aria-label") || "").trim();
            if (!text) {
              text = (el.getAttribute
                && el.getAttribute("title") || "").trim();
            }
            if (!text) text = (el.textContent || "").trim();
            return text.replace(/\\s+/g, " ");
          }
          // allowDisabled (68 false-positive fix): during
          // generation the page may disable/read-only the
          // composer; the old read path then found no
          // composer at all, composerCleared/Emptied never
          // latched, and a delivered message could never
          // confirm. Reads (flags/draft) allow a disabled
          // composer; capture/fill still require enabled.
          function composerEl(allowDisabled) {
            if (cachedComposer && cachedComposer.isConnected
                && (allowDisabled
                    || (!cachedComposer.disabled
                        && !cachedComposer.readOnly))
                && isVisible(cachedComposer)) {
              return cachedComposer;
            }
            var candidates = document.querySelectorAll(
              'textarea, [contenteditable="true"], [role="textbox"]');
            // Budget: only the last 50 editables are examined;
            // the composer is the last visible one in practice.
            var floor = Math.max(0, candidates.length - 50);
            for (var i = candidates.length - 1; i >= floor; i--) {
              var el = candidates[i];
              if (!allowDisabled
                  && (el.disabled || el.readOnly)) continue;
              if (!isVisible(el)) continue;
              if (!el.disabled && !el.readOnly) {
                cachedComposer = el;
              }
              return el;
            }
            if (!allowDisabled) cachedComposer = null;
            return null;
          }
          function composerText(el) {
            if (!el) return "";
            return el.tagName === "TEXTAREA" || el.tagName === "INPUT"
              ? (el.value || "")
              : (el.innerText || el.textContent || "");
          }
          function inComposerArea(el) {
            var node = el;
            while (node && node !== document.body) {
              var hint = ((node.className
                && node.className.baseVal !== undefined
                ? node.className.baseVal : node.className) || "")
                + " " + (node.getAttribute
                  && node.getAttribute("data-testid") || "");
              if (/(composer|input-area)/i.test(hint)) return true;
              node = node.parentElement;
            }
            return false;
          }
          // User-message nodes. Prefer author-scoped selectors; the
          // generic message-item selector is only a fallback when the
          // page exposes no author marking at all.
          function userNodes() {
            var scoped = document.querySelectorAll(
              '[data-role="user"], [data-author="user"], '
              + '[data-message-author-role="user"], '
              + '[data-testid*="user-message" i], '
              + '[data-testid*="message-user" i]');
            if (scoped.length) return scoped;
            return document.querySelectorAll(
              '[data-message-item="true"], '
              + '[data-testid*="message" i]');
          }
          function nodeKey(el) {
            if (!el || !el.getAttribute) return "";
            return el.getAttribute("data-message-id")
              || el.getAttribute("data-id") || el.id || "";
          }
          // Baseline = identity of the user nodes (and their stable
          // keys) that already existed before this send. A delivered
          // message is a node that is NOT in that baseline -- count
          // growth is not used: a virtualised list unmounts old
          // identical messages (count flat, delivered message read as
          // undelivered -> duplicate resend) and an optimistic echo
          // grows the count before the server has accepted anything.
          function snapshotBaseline() {
            var nodes = new Set();
            var keys = new Set();
            var items = userNodes();
            // Budget: baseline is only the last 40 user
            // nodes; a delivered message lands at the end, and
            // matchingNewNodes scans the same tail window so
            // an older identical message can never confirm.
            // 40, not 20: with the generic message fallback,
            // assistant/tool nodes after the user message
            // pushed it out of a 20-node tail (68 screenshot)
            // and a delivered message never matched.
            var start = Math.max(0, items.length - 40);
            for (var i = start; i < items.length; i++) {
              nodes.add(items[i]);
              var key = nodeKey(items[i]);
              if (key) keys.add(key);
            }
            return { nodes: nodes, keys: keys };
          }
          function isNewNode(el) {
            var key = nodeKey(el);
            // A stable key decides even when the virtual list recycles
            // the same element for the new message, and a remounted
            // old message (new element, old key) is not new.
            if (key) return !pending.baselineKeys.has(key);
            return !pending.baselineNodes.has(el);
          }
          // Markdown-stripped variant: the rendered node
          // drops **bold**/code fences/link syntax/list
          // markers the composer text still carries, so an
          // exact/prefix match alone read delivered
          // formatted messages as undelivered.
          function bareText(text) {
            return norm((text || "")
              .replace(/\\[([^\\]]*)\\]\\([^)]*\\)/g, "$1")
              .replace(/[*_`~#>]/g, " ")
              .replace(/(^|\\s)[-+•]\\s+/g, "$1"));
          }
          function textMatches(nodeText) {
            if (!nodeText) return false;
            if (nodeText === pending.norm) return true;
            // Node carries extra chrome around the message
            // (author label before it, time/edited marker
            // after it): containment with NO length window.
            // Baseline exclusion already rules out an older
            // identical message, so containment on a
            // baseline-new user node is delivery.
            if (nodeText.indexOf(pending.norm) !== -1) {
              return true;
            }
            var nodeBare = bareText(nodeText);
            if (pending.normBare
                && nodeBare.indexOf(pending.normBare) !== -1) {
              return true;
            }
            // Long message, node chrome interleaved: the
            // first 60 chars surviving rendering is enough.
            var core = pending.normBare
              ? pending.normBare.slice(0, 60) : "";
            if (core.length >= 20
                && nodeBare.indexOf(core) !== -1) return true;
            // Truncated rendering of a long message.
            var bare = nodeText.replace(/(…|\\.\\.\\.)$/, "").trim();
            return bare.length >= 40
              && (pending.norm.indexOf(bare) === 0
                  || (pending.normBare
                      && pending.normBare.indexOf(
                           bareText(bare)) === 0));
          }
          function matchingNewNodes() {
            var found = [];
            var items = userNodes();
            var start = Math.max(0, items.length - 40);
            for (var i = start; i < items.length; i++) {
              var el = items[i];
              if (inComposerArea(el)) continue;
              if (!isNewNode(el)) continue;
              if (textMatches(norm(el.textContent || ""))) {
                found.push(el);
              }
            }
            return found;
          }
          function newUserNodeVisible() {
            return matchingNewNodes().length > 0;
          }
          // Explicit-failure latch release (68 audit P1-3):
          // the optimistic echo present when failure was marked
          // is snapshotted; a DIFFERENT baseline-new matching
          // node appearing before the retry means the send
          // actually landed late -- clear the failure and
          // cancel the retry instead of duplicating it.
          function snapshotFailureEcho() {
            if (!pending) return;
            pending.failureEchoNodes = new Set(
              matchingNewNodes());
            pending.failureEchoKeys = new Set();
            pending.failureEchoNodes.forEach(function (el) {
              var key = nodeKey(el);
              if (key) pending.failureEchoKeys.add(key);
            });
          }
          function deliveredAfterFailure() {
            if (!pending) return false;
            // Assistant replying/generating for this send
            // proves the server accepted it, whatever the
            // failure marker said (stale/other-send toast).
            if (pending.composerCleared
                && assistantEvidence()) return true;
            if (activityNew() && newUserNodeVisible()) {
              return true;
            }
            if (!pending.explicitFailure) return false;
            var nodes = matchingNewNodes();
            for (var i = 0; i < nodes.length; i++) {
              var key = nodeKey(nodes[i]);
              if (key && pending.failureEchoKeys
                  && pending.failureEchoKeys.has(key)) continue;
              if (pending.failureEchoNodes
                  && pending.failureEchoNodes.has(nodes[i])) {
                continue;
              }
              return true;
            }
            return false;
          }
          // Assistant-activity elements (stop button / aria-busy).
          // Aria-label coarse screen first: no innerText/layout read
          // for the hundreds of unrelated buttons on the page.
          function activityElements() {
            var found = [];
            var busy = document.querySelectorAll(
              'main [aria-busy="true"]');
            for (var i = 0; i < busy.length && i < 50; i++) {
              found.push(busy[i]);
            }
            var labelled = document.querySelectorAll(
              'button[aria-label], [role="button"][aria-label], '
              + 'button[title], [role="button"][title]');
            // Budget (68): last 50 labelled buttons only; the
            // stop control sits by the composer at the end.
            var labelledFloor = Math.max(0, labelled.length - 50);
            for (var j = labelled.length - 1;
                 j >= labelledFloor; j--) {
              var hint = (labelled[j].getAttribute("aria-label")
                || labelled[j].getAttribute("title") || "").trim();
              if (/^(stop|stop generating|stop response|停止|停止生成|停止回复)/i
                    .test(hint)) found.push(labelled[j]);
            }
            if (!found.length) {
              var buttons = document.querySelectorAll(
                'button, [role="button"]');
              var buttonFloor = Math.max(0, buttons.length - 50);
              for (var k = buttons.length - 1;
                   k >= buttonFloor; k--) {
                var text = (buttons[k].textContent || "")
                  .replace(/\\s+/g, " ").trim();
                if (text.length <= 24
                    && /^(stop|stop generating|stop response|停止|停止生成|停止回复)/i
                         .test(text)) found.push(buttons[k]);
              }
            }
            return found;
          }
          function snapshotActivity() {
            var set = new Set();
            var els = activityElements();
            for (var i = 0; i < els.length; i++) set.add(els[i]);
            return set;
          }
          function activityPresent() {
            var els = activityElements();
            for (var i = 0; i < els.length; i++) {
              if (isVisible(els[i])) return true;
            }
            return false;
          }
          // Only activity that started after capture counts:
          // a previous reply still generating says nothing
          // about this send. But the stop element is often
          // the SAME DOM node reused across generations, so
          // element identity alone missed the new
          // generation entirely (68 false positive): an
          // off->on transition after capture also counts.
          function activityNew() {
            if (!pending) return false;
            if (!activityPresent()) {
              if (pending.baselineActivityPresent) {
                pending.activityWentOff = true;
              }
              return false;
            }
            if (!pending.baselineActivityPresent) return true;
            if (pending.activityWentOff) return true;
            var els = activityElements();
            for (var i = 0; i < els.length; i++) {
              if (!pending.baselineActivity.has(els[i])
                  && isVisible(els[i])) return true;
            }
            return false;
          }
          // Assistant nodes: a baseline-new assistant node
          // with text, or the baseline-last assistant node
          // growing, means the assistant is replying to
          // this send -- acceptance proof no optimistic
          // echo or stale toast can fake. Scoped selectors
          // only; pages without author marking simply
          // never produce this evidence.
          function assistantNodes() {
            return document.querySelectorAll(
              '[data-role="assistant"], '
              + '[data-author="assistant"], '
              + '[data-message-author-role="assistant"], '
              + '[data-testid*="assistant-message" i], '
              + '[data-testid*="message-assistant" i]');
          }
          function snapshotAssistant() {
            var nodes = new Set();
            var keys = new Set();
            var items = assistantNodes();
            var start = Math.max(0, items.length - 40);
            for (var i = start; i < items.length; i++) {
              nodes.add(items[i]);
              var key = nodeKey(items[i]);
              if (key) keys.add(key);
            }
            var last = items.length
              ? items[items.length - 1] : null;
            return {
              nodes: nodes, keys: keys, last: last,
              lastKey: last ? nodeKey(last) : "",
              lastTextLen: last
                ? norm(last.textContent || "").length : 0
            };
          }
          function assistantEvidence() {
            if (!pending || !pending.baselineAssistant) {
              return false;
            }
            var base = pending.baselineAssistant;
            var items = assistantNodes();
            var start = Math.max(0, items.length - 40);
            for (var i = start; i < items.length; i++) {
              var el = items[i];
              var key = nodeKey(el);
              var isBase = key ? base.keys.has(key)
                : base.nodes.has(el);
              if (!isBase) {
                if (norm(el.textContent || "").length > 0) {
                  return true;
                }
                continue;
              }
              if ((key && key === base.lastKey)
                  || el === base.last) {
                if (norm(el.textContent || "").length
                    > base.lastTextLen + 20) return true;
              }
            }
            return false;
          }
          // Alerts already on the page at capture (a stale
          // toast from an earlier send) are baselined by
          // element identity and can never fail this send;
          // only a NEW alert element counts.
          function snapshotAlerts() {
            var set = new Set();
            var nodes = document.querySelectorAll(
              '[role="alert"]');
            var start = Math.max(0, nodes.length - 20);
            for (var i = start; i < nodes.length; i++) {
              set.add(nodes[i]);
            }
            return set;
          }
          function failureVisible() {
            // Budget (68): [role=alert] only, last 20. The old
            // toast/banner/error class sweep matched hundreds
            // of streaming nodes per tick.
            var nodes = document.querySelectorAll(
              '[role="alert"]');
            var start = Math.max(0, nodes.length - 20);
            for (var i = start; i < nodes.length; i++) {
              if (pending && pending.baselineAlerts
                  && pending.baselineAlerts.has(nodes[i])) {
                continue;
              }
              // An alert inside a message node is message
              // content quoting a failure, not a send
              // failure marker for this attempt.
              if (nodes[i].closest
                  && nodes[i].closest(
                    '[data-role="user"], '
                    + '[data-role="assistant"], '
                    + '[data-message-author-role], '
                    + '[data-message-item="true"]')) {
                continue;
              }
              var text = norm(nodes[i].textContent || "");
              if (!text || text.length > 300) continue;
              if (!/(未确认送达|未送达|发送失败|未能发送|消息发送失败|not delivered|failed to send|message failed|couldn'?t send|could not send|send failed)/i
                    .test(text)) continue;
              if (isVisible(nodes[i])) return true;
            }
            return false;
          }
          // Strong delivery signal only: the composer cleared (or was
          // replaced by a new draft) AND a baseline-new user node
          // carries the text; or the composer was seen empty AND
          // generation activity started that was not running at
          // capture. An explicit failure marker for this attempt
          // overrides both -- the optimistic echo of a failed send
          // must not read as delivered.
          function isDelivered() {
            if (!pending) return false;
            // An explicit marker overrides the optimistic
            // echo, but not proof of acceptance: the
            // assistant replying, or generation running
            // with the user node present.
            if (pending.explicitFailure) {
              return deliveredAfterFailure();
            }
            if (pending.composerCleared
                && assistantEvidence()) return true;
            if (pending.composerCleared && newUserNodeVisible()) {
              return true;
            }
            return pending.composerEmptied && activityNew();
          }
          function currentURL() {
            return location.pathname + location.search;
          }
          // A first send from a new-conversation route navigates to
          // the created conversation (/new or / -> /chat/<id>); that
          // jump must not drop the confirmation watch. A provisional
          // (id-less) capture URL may rebind ONCE per attempt, within
          // 30s, to the conversation URL it lands on. A capture on a
          // real conversation URL never rebinds, so switching threads
          // still drops the record.
          function isProvisionalURL(url) {
            var path = url.split("?")[0];
            return path === "/" || path === "/new"
              || path === "/chat" || path === "/chat/"
              || path === "/chat/new";
          }
          function urlBound() {
            if (!pending) return false;
            var url = currentURL();
            if (url === pending.url) return true;
            // Query-only change on the same conversation
            // (SPA params) keeps the watch; a different
            // pathname is a different thread and drops it.
            if (url.split("?")[0]
                === pending.url.split("?")[0]
                && !isProvisionalURL(url)) {
              pending.url = url;
              return true;
            }
            if (pending.provisional && !pending.rebound
                && Date.now() - pending.capturedAt < 30000
                && !isProvisionalURL(url)) {
              pending.url = url;
              pending.rebound = true;
              pending.provisional = false;
              return true;
            }
            return false;
          }
          function clearPending() {
            if (!pending) return;
            if (pending.timer) clearInterval(pending.timer);
            if (pending.autoTimer) clearTimeout(pending.autoTimer);
            if (pending.buttonHost
                && pending.buttonHost.parentElement) {
              pending.buttonHost.remove();
            }
            pending = null;
          }
          function showButton(noteIndex) {
            if (!pending) return;
            hideButton();
            var text = labels();
            var host = document.createElement("div");
            host.id = "ml-resend-host";
            host.style.cssText = "position:fixed;left:50%;"
              + "transform:translateX(-50%);"
              + "bottom:calc(104px + env(safe-area-inset-bottom,0px));"
              + "z-index:2147483647;display:flex;align-items:center;"
              + "gap:8px;background:rgba(28,28,30,0.94);color:#fff;"
              + "border-radius:999px;padding:8px 8px 8px 16px;"
              + "font-size:14px;line-height:1.3;"
              + "box-shadow:0 6px 24px rgba(0,0,0,0.35);"
              + "max-width:92vw;";
            var label = document.createElement("span");
            label.textContent = noteIndex != null
              ? text[noteIndex] : text[0];
            host.appendChild(label);
            var exhausted = pending.attempts >= MAX_RETRIES;
            var button = document.createElement("button");
            button.type = "button";
            button.textContent = exhausted
              ? text[4]
              : text[1] + " (" + pending.attempts + "/"
                + MAX_RETRIES + ")";
            button.disabled = exhausted;
            button.style.cssText = "background:#fff;color:#111;"
              + "border:0;border-radius:999px;padding:7px 14px;"
              + "font-size:14px;font-weight:600;"
              + (exhausted ? "opacity:0.55;" : "");
            button.addEventListener("click", function () {
              retry(false);
            });
            host.appendChild(button);
            var dismiss = document.createElement("button");
            dismiss.type = "button";
            dismiss.textContent = "×";
            dismiss.setAttribute("aria-label", "Dismiss");
            dismiss.style.cssText = "background:transparent;"
              + "color:#fff;border:0;font-size:18px;"
              + "padding:2px 8px 2px 2px;";
            dismiss.addEventListener("click", function () {
              clearPending();
            });
            host.appendChild(dismiss);
            document.body.appendChild(host);
            pending.buttonHost = host;
          }
          function hideButton() {
            if (pending && pending.buttonHost
                && pending.buttonHost.parentElement) {
              pending.buttonHost.remove();
            }
            if (pending) pending.buttonHost = null;
            var stale = document.getElementById("ml-resend-host");
            if (stale) stale.remove();
          }
          function scheduleAutoRetry() {
            if (!pending) return;
            if (pending.autoAttempts >= AUTO_MAX) return;
            if (pending.attempts >= MAX_RETRIES) return;
            if (pending.autoTimer) clearTimeout(pending.autoTimer);
            // Backoff: first auto retry after 5s, second after 15s,
            // and never sooner than MIN_INTERVAL after the last try.
            var backoff = pending.autoAttempts === 0 ? 5000 : 15000;
            var wait = Math.max(backoff,
              pending.lastAttemptAt + MIN_INTERVAL_MS - Date.now());
            pending.autoTimer = setTimeout(function () {
              if (!pending) return;
              pending.autoTimer = null;
              // Page hidden when the retry comes due: do not drop it
              // silently -- park it and run on return to visible
              // (visibilitychange handler below).
              if (document.visibilityState !== "visible") {
                pending.autoRetryDue = true;
                return;
              }
              retry(true);
            }, wait);
          }
          function markFailed(explicit) {
            if (!pending || pending.state === "failed") return;
            // Last-moment contradiction check: proof of
            // acceptance beats any failure marker.
            updateComposerFlags();
            if (deliveredAfterFailure()) {
              clearPending();
              return;
            }
            pending.state = "failed";
            pending.failedAt = Date.now();
            if (explicit) {
              pending.explicitFailure = true;
              snapshotFailureEcho();
            }
            // Keep the watch running at low cadence (the
            // tick throttles itself in failed state): late
            // delivery evidence clears the button and
            // cancels auto-retry. Stopping the scan here
            // is what left the 68 false alarm sitting over
            // a delivered, answered message.
            if (!pending.timer) startConfirmWatch();
            showButton(null);
            // Auto-retry only on an explicit failure marker.
            // A restored-draft failure is manual-only: the
            // text is already back in front of the user.
            if (explicit) scheduleAutoRetry();
          }
          function updateComposerFlags(preReadDraft) {
            var composer = composerEl(true);
            if (!composer) return;
            // preReadDraft (66): the confirm tick already read
            // the composer once; innerText forces layout, so no
            // caller may read it again in the same tick.
            var draft = preReadDraft != null
              ? preReadDraft : norm(composerText(composer));
            if (!draft) {
              if (!pending.composerEmptied) {
                pending.emptiedAt = Date.now();
              }
              pending.composerEmptied = true;
              pending.composerCleared = true;
            } else if (draft !== pending.norm) {
              // A different draft means the sent text left the
              // composer; only the new-node half of the strong
              // signal may confirm from here, never activity alone.
              pending.composerCleared = true;
            }
          }
          function startConfirmWatch() {
            if (!pending) return;
            if (pending.timer) clearInterval(pending.timer);
            var deadline = Date.now() + CONFIRM_MS;
            var tick = 0;
            pending.timer = setInterval(function () {
              if (!pending) return;
              tick++;
              if (!urlBound()) {
                // Conversation switched: this record belongs to the
                // old thread (and, across accounts, to another web
                // view's document entirely -- state is memory-only,
                // never persisted or shared).
                clearPending();
                return;
              }
              // Hidden page: no DOM scans at all. The wall-clock
              // deadline is re-evaluated on the first visible tick.
              // Expired while hidden (66): a waiting record five
              // minutes past its deadline is stale -- the send
              // long since resolved one way or the other -- so
              // clean it up instead of waking every 700ms in a
              // hidden page forever. A failed record (button /
              // parked auto-retry) is never expired here.
              if (document.visibilityState !== "visible") {
                if (pending.state === "waiting"
                    && Date.now() > deadline + 300000) {
                  clearPending();
                }
                return;
              }
              // Typing the next draft (or IME composition): scan at
              // most every ~2.8s instead of every 700ms, so the
              // confirm watch never janks the keyboard. The
              // throttle decision reads NO text (66): a focused
              // editable is enough to throttle; the old check read
              // innerText twice per tick just to decide to skip.
              // Delivery/failure detection still runs on every
              // fourth tick, well inside the confirm deadline.
              var ime = window.__mlIME;
              if (ime && ime.composing) return;
              var active = document.activeElement;
              if (active && (active.isContentEditable
                    || active.tagName === "TEXTAREA"
                    || active.tagName === "INPUT")
                  && tick % 4 !== 0) return;
              // Failed state / late watch: scan at most
              // every ~2.8s. The failed watch exists only
              // to catch late delivery evidence and clear
              // a false alarm; it must not jank typing.
              if ((pending.state === "failed"
                    || Date.now() - pending.capturedAt > 15000)
                  && tick % 4 !== 0) return;
              // One composer read per scan tick, reused for the
              // flags and the exact-text check below (66).
              // Disabled-tolerant: generation may disable it.
              var tickComposer = composerEl(true);
              var tickDraft = tickComposer
                ? norm(composerText(tickComposer)) : null;
              updateComposerFlags(tickDraft);
              // Failure marker FIRST, before any delivered check: an
              // optimistic echo + spinner render ahead of the failure
              // toast, and confirming on them dropped the resend.
              // A marker already showing at capture (stale toast from
              // an earlier send, or the previous attempt's) is not
              // armed until it has cleared once.
              var failed = failureVisible();
              if (!failed) pending.failureArmed = true;
              if (pending.state === "failed") {
                // Late delivery after a confirmed failure:
                // clear the button, cancel auto-retry
                // (clearPending clears both timers).
                if (deliveredAfterFailure()) {
                  clearPending();
                }
                return;
              }
              if (failed && pending.failureArmed) {
                // Proof of acceptance contradicts the
                // marker (stale/other-send toast): the
                // message landed, drop the guard.
                if (deliveredAfterFailure()) {
                  clearPending();
                  return;
                }
                markFailed(true);
                return;
              }
              // Tick budget (68): composer checked first --
              // while it still holds the exact sent text the
              // send has not left it, so no user-node/activity
              // scan runs this tick at all.
              var composerStillExact = !pending.composerCleared
                && tickDraft === pending.norm;
              if (!composerStillExact && isDelivered()) {
                // Require the strong signal to persist across two
                // ticks (~1.4s) with no failure marker, so a marker
                // landing a beat after the optimistic echo still wins.
                if (!pending.candidateSince) {
                  pending.candidateSince = Date.now();
                } else if (Date.now() - pending.candidateSince
                           >= 1400) {
                  clearPending();
                  return;
                }
              } else {
                pending.candidateSince = 0;
                // Composer still holds the exact text seconds after
                // capture: the Enter/click never actually sent (Enter
                // inserted a newline, send was blocked). The text is
                // still in front of the user; drop the guard quietly
                // instead of raising a false undelivered button.
                if (!pending.composerCleared && tickComposer
                    && tickDraft === pending.norm
                    && Date.now() - pending.capturedAt > 4000) {
                  clearPending();
                  return;
                }
              }
              // Restored draft = confirmed silent failure:
              // the composer was seen emptied, then the
              // exact text came back and stayed, with no
              // user node, generation or assistant reply.
              // Manual-only button (markFailed(false)).
              if (pending.composerEmptied
                  && tickDraft === pending.norm
                  && Date.now() - pending.capturedAt > 6000
                  && !newUserNodeVisible()
                  && !activityNew()
                  && !assistantEvidence()) {
                if (!pending.restoredSince) {
                  pending.restoredSince = Date.now();
                } else if (Date.now() - pending.restoredSince
                           >= 2100) {
                  markFailed(false);
                  return;
                }
              } else {
                pending.restoredSince = 0;
              }
              // Queued behind a running generation: keep
              // the watch alive while activity runs (cap
              // 5min from capture) so a later real failure
              // marker is still caught.
              if (activityPresent()
                  && deadline - Date.now() < 10000
                  && Date.now() - pending.capturedAt
                     < 300000) {
                deadline = Date.now() + 10000;
              }
              if (Date.now() > deadline) {
                // Timeout is NOT failure (68 false-positive
                // fix): slow network, queued send, markdown
                // rendering, disabled composer and reused
                // stop elements all leave a delivered
                // message merely unconfirmed. Expire
                // silently; only a confirmed failure above
                // may raise the resend button.
                clearPending();
              }
            }, 700);
          }
          function findSendButton(composer) {
            if (cachedSendButton
                && cachedSendButton.isConnected
                && !cachedSendButton.disabled
                && cachedSendButton.getAttribute("aria-disabled")
                     !== "true"
                && /^(send|send message|submit|发送|发送消息)$/i
                     .test(labelOf(cachedSendButton))
                && isVisible(cachedSendButton)) {
              return cachedSendButton;
            }
            cachedSendButton = null;
            var scope = composer;
            var budget = 50;
            for (var up = 0; up < 8 && scope.parentElement
                 && budget > 0; up++) {
              scope = scope.parentElement;
              var buttons = scope.querySelectorAll(
                'button, [role="button"]');
              for (var i = buttons.length - 1;
                   i >= 0 && budget > 0; i--) {
                budget -= 1;
                var button = buttons[i];
                if (!/^(send|send message|submit|发送|发送消息)$/i
                      .test(labelOf(button))) continue;
                if (!isVisible(button)) continue;
                if (button.disabled
                    || button.getAttribute("aria-disabled")
                      === "true") continue;
                cachedSendButton = button;
                return button;
              }
            }
            return null;
          }
          function fillComposer(composer, text) {
            composer.focus();
            if (composer.tagName === "TEXTAREA"
                || composer.tagName === "INPUT") {
              var prototype = composer.tagName === "TEXTAREA"
                ? window.HTMLTextAreaElement.prototype
                : window.HTMLInputElement.prototype;
              var descriptor = Object.getOwnPropertyDescriptor(
                prototype, "value");
              if (descriptor && descriptor.set) {
                descriptor.set.call(composer, text);
              } else {
                composer.value = text;
              }
              composer.dispatchEvent(
                new Event("input", { bubbles: true }));
              composer.dispatchEvent(
                new Event("change", { bubbles: true }));
            } else {
              var selection = window.getSelection();
              if (selection) {
                var range = document.createRange();
                range.selectNodeContents(composer);
                range.collapse(false);
                selection.removeAllRanges();
                selection.addRange(range);
              }
              if (!document.execCommand("insertText", false, text)) {
                composer.textContent = text;
              }
              composer.dispatchEvent(
                new InputEvent("input", { bubbles: true }));
            }
            return norm(composerText(composer)) === norm(text);
          }
          function retry(isAuto) {
            if (!pending || pending.retrying) return;
            if (!urlBound()) {
              clearPending();
              return;
            }
            if (pending.attempts >= MAX_RETRIES) {
              showButton(null);
              return;
            }
            var wait = pending.lastAttemptAt + MIN_INTERVAL_MS
              - Date.now();
            if (wait > 0) {
              if (isAuto) {
                // Defer, never drop, an auto-retry that came due
                // inside the minimum interval.
                if (pending.autoTimer) {
                  clearTimeout(pending.autoTimer);
                }
                pending.autoTimer = setTimeout(function () {
                  if (!pending) return;
                  pending.autoTimer = null;
                  if (document.visibilityState !== "visible") {
                    pending.autoRetryDue = true;
                    return;
                  }
                  retry(true);
                }, wait);
              } else {
                // Label index 2 is the wait wording ("please wait
                // before retrying"), not "resending" -- nothing has
                // been resent yet at this point.
                showButton(2);
                setTimeout(function () {
                  if (pending && pending.state === "failed") {
                    showButton(null);
                  }
                }, wait);
              }
              return;
            }
            // Final anti-duplicate gate, checked at the last moment:
            // if the message has landed since the failure marker,
            // never send it again. (An explicit failure for this
            // attempt overrides the optimistic echo inside
            // isDelivered, so a genuinely failed send can resend.)
            updateComposerFlags();
            if (!pending.explicitFailure && failureVisible()) {
              pending.explicitFailure = true;
              snapshotFailureEcho();
            }
            // Late landing after an explicit failure (68
            // P1-3): a new matching node beyond the failure
            // echo clears the latch and cancels this retry.
            if (deliveredAfterFailure() || isDelivered()) {
              clearPending();
              return;
            }
            var composer = composerEl();
            if (!composer) {
              if (!isAuto) showButton(null);
              return;
            }
            var draft = norm(composerText(composer));
            // (composerEl() above is the enabled/fillable
            // composer; a disabled one cannot be resent
            // into, so the button simply stays.)
            if (draft && draft !== pending.norm) {
              // Never overwrite or piggyback on a new draft.
              showButton(3);
              return;
            }
            pending.retrying = true;
            var record = pending;
            var filled = draft === pending.norm
              || fillComposer(composer, pending.text);
            if (!filled) {
              pending.retrying = false;
              showButton(null);
              return;
            }
            // The send button often stays disabled for a beat after
            // a programmatic fill (framework state catching up);
            // clicking immediately -- or giving up -- lost the
            // retry. Poll briefly for an enabled button, re-checking
            // the draft and delivery before the actual click.
            var waitDeadline = Date.now() + 3000;
            (function awaitSendButton() {
              if (pending !== record) return;
              var current = composerEl();
              var sendButton = current
                ? findSendButton(current) : null;
              if (!sendButton && Date.now() < waitDeadline) {
                setTimeout(awaitSendButton, 250);
                return;
              }
              record.retrying = false;
              if (!current || !sendButton) {
                showButton(null);
                return;
              }
              if (norm(composerText(current)) !== record.norm) {
                showButton(3);
                return;
              }
              if (deliveredAfterFailure() || isDelivered()) {
                clearPending();
                return;
              }
              if (isAuto) record.autoAttempts++;
              record.attempts++;
              record.lastAttemptAt = Date.now();
              record.capturedAt = Date.now();
              record.state = "waiting";
              record.explicitFailure = false;
              record.autoRetryDue = false;
              record.candidateSince = 0;
              record.composerCleared = false;
              record.composerEmptied = false;
              record.emptiedAt = 0;
              record.restoredSince = 0;
              record.failedAt = 0;
              record.activityWentOff = false;
              record.rebound = false;
              record.provisional = isProvisionalURL(record.url);
              // Fresh baseline for this attempt: the failed attempt's
              // optimistic node is already in the DOM and must not
              // confirm (or block) the retry.
              var baseline = snapshotBaseline();
              record.baselineNodes = baseline.nodes;
              record.baselineKeys = baseline.keys;
              record.baselineActivity = snapshotActivity();
              record.baselineActivityPresent =
                activityPresent();
              record.baselineAssistant = snapshotAssistant();
              record.baselineAlerts = snapshotAlerts();
              record.failureArmed = !failureVisible();
              hideButton();
              // Our own click must not be captured as a fresh send.
              suppressCaptureUntil = Date.now() + 1500;
              sendButton.click();
              startConfirmWatch();
            })();
          }
          function captureSend(sendButton) {
            if (sendButton) cachedSendButton = sendButton;
            if (Date.now() < suppressCaptureUntil) return;
            var ime = window.__mlIME;
            if (ime && ime.composing) return;
            var composer = composerEl();
            if (!composer) return;
            var text = composerText(composer);
            var normText = norm(text);
            if (!normText || normText.length > 50000) return;
            // Workflow sends verify/retry in the native engine;
            // never double-manage them here.
            if (normText.indexOf("[ML-WORKFLOW]") > -1) return;
            clearPending();
            var baseline = snapshotBaseline();
            pending = {
              text: text,
              norm: normText,
              normBare: bareText(normText),
              baselineNodes: baseline.nodes,
              baselineKeys: baseline.keys,
              baselineActivity: snapshotActivity(),
              baselineActivityPresent: activityPresent(),
              baselineAssistant: snapshotAssistant(),
              baselineAlerts: snapshotAlerts(),
              activityWentOff: false,
              emptiedAt: 0,
              restoredSince: 0,
              failedAt: 0,
              url: currentURL(),
              provisional: isProvisionalURL(currentURL()),
              rebound: false,
              attempts: 0,
              autoAttempts: 0,
              lastAttemptAt: Date.now(),
              capturedAt: Date.now(),
              state: "waiting",
              explicitFailure: false,
              failureEchoNodes: null,
              failureEchoKeys: null,
              failureArmed: !failureVisible(),
              composerCleared: false,
              composerEmptied: false,
              candidateSince: 0,
              autoRetryDue: false,
              retrying: false,
              timer: null,
              autoTimer: null,
              buttonHost: null
            };
            startConfirmWatch();
          }
          // An auto-retry that came due while the page was hidden
          // runs as soon as the page is visible again.
          document.addEventListener("visibilitychange", function () {
            if (document.visibilityState !== "visible") return;
            if (pending && pending.autoRetryDue
                && pending.state === "failed") {
              pending.autoRetryDue = false;
              retry(true);
            }
          });
          document.addEventListener("click", function (event) {
            var target = event.target;
            if (!target || !target.closest) return;
            if (target.closest("#ml-resend-host")) return;
            var button = target.closest('button, [role="button"]');
            if (!button) return;
            // A disabled send button sends nothing; capturing it
            // would raise a false undelivered button.
            if (button.disabled
                || button.getAttribute("aria-disabled") === "true") {
              return;
            }
            if (!/^(send|send message|submit|发送|发送消息)$/i
                  .test(labelOf(button))) return;
            captureSend(button);
          }, true);
          document.addEventListener("keydown", function (event) {
            if (event.key !== "Enter" || event.shiftKey
                || event.isComposing) return;
            var composer = composerEl();
            if (!composer) return;
            var active = document.activeElement;
            if (active !== composer
                && !(active && composer.contains(active))) return;
            // Enter only sends when a send control is actually
            // enabled; with a disabled send button it is a newline
            // or a no-op, not a send to guard. (No send button found
            // at all keeps the capture: some layouts send on Enter
            // without rendering one. The watch also drops the record
            // if the composer never clears.)
            var scope = composer;
            var sawSend = false;
            var sawEnabled = false;
            var budget = 50;
            for (var up = 0; up < 8 && scope.parentElement
                 && !sawEnabled && budget > 0; up++) {
              scope = scope.parentElement;
              var buttons = scope.querySelectorAll(
                'button, [role="button"]');
              for (var i = buttons.length - 1;
                   i >= 0 && budget > 0; i--) {
                budget -= 1;
                if (!/^(send|send message|submit|发送|发送消息)$/i
                      .test(labelOf(buttons[i]))) continue;
                sawSend = true;
                if (!buttons[i].disabled
                    && buttons[i].getAttribute("aria-disabled")
                      !== "true") sawEnabled = true;
              }
            }
            if (sawSend && !sawEnabled) return;
            captureSend();
          }, true);
        })();
        """
    }

    /// Auto-approve: watches the current page for Muse permission
    /// approval cards and taps allow-type buttons, risk-tiered by
    /// the card's own copy (not just the button label). Only a
    /// card that explicitly describes a low-risk read-only action
    /// (read / view / list / search) is auto-granted; high-risk
    /// cards (run a command, delete, send, write, network,
    /// permanent/session grants, credentials, ...) and cards
    /// whose risk cannot be determined from their text are left
    /// for the user, however the button is labelled. Behaviour
    /// rules: priority allow-once > allow-with-menu > direct
    /// allow > banner review entry (review only opens details and
    /// grants nothing, so it may be tapped on any card; the risk
    /// tier recorded then governs the menu it opens); permanent /
    /// always / session-wide grants are NEVER auto-tapped (a
    /// standing permission is the user's own decision, not an
    /// automation default);
    /// deny/negation-type buttons (Disallow, Don't allow, 不允许)
    /// are never tapped and take priority over allow patterns;
    /// allow/approve/review labels are only tapped inside a
    /// permission-approval card, banner or dialog context, never
    /// as arbitrary page buttons; record/history areas are
    /// untouched; every candidate is re-checked right before tapping;
    /// at most one tap per second and three attempts per element;
    /// paused while the document is hidden, while IME composition
    /// is active, and for a short window after each input event
    /// (scanning mid-keystroke stalls the iOS 17 keyboard); a
    /// merely-focused composer only throttles scans. Candidates
    /// are filtered by label first — visibility (layout) and
    /// approval-context checks run only for label matches.
    static let autoApproveStartScript = """
    (function () {
      if (!/(^|\\.)muse\\.ai$/i.test(location.hostname)) return;
      if (window.__mlAutoApprove && window.__mlAutoApprove.running) {
        // Re-start of a keyboard-paused instance resumes it
        // instead of leaving it paused forever.
        if (window.__mlAutoApprove.resume) {
          window.__mlAutoApprove.resume();
        } else {
          window.__mlAutoApprove.paused = false;
        }
        return;
      }

      var state = {
        running: true,
        // Set synchronously by the tiny pause script the
        // moment the keyboard shows (see WebViewStore):
        // scan/schedule/mutation all bail out while paused,
        // so no DOM work competes with the keyboard
        // animation or typing. The full stop still lands
        // after the animation; resume() below covers a
        // keyboard that hides before that stop fires.
        paused: false,
        observing: false,
        observer: null,
        timer: null,
        debounce: null,
        lastTapAt: 0,
        allowMenuUntil: 0,
        // Risk tier of the card whose review/menu button we last
        // tapped; a portal menu loses the card text, so its items
        // inherit this tier instead of qualifying on label alone.
        menuRisk: "unknown",
        attempts: new WeakMap(),
        firstSeen: new WeakMap(),
        composing: false,
        lastScanAt: 0,
        lastEditingScanAt: 0,
        lastInputAt: 0,
        labelCache: null,
        contextCache: null,
        compositionStart: null,
        compositionEnd: null,
        inputHandler: null
      };
      window.__mlAutoApprove = state;

      // Word-boundary patterns only: substring matching made
      // "Disallow" an allow button and "Preview" a review button.
      // DENY is checked first, so negation always wins.
      var DENY = /(\\bdisallow\\w*\\b|\\bdisapprove\\w*\\b|\\bdeny\\b|\\bdenies\\b|\\breject\\w*\\b|\\bdecline\\w*\\b|\\brefuse\\w*\\b|\\bblock\\b|\\bcancel\\b|\\bdon'?t\\b|\\bdo not\\b|\\bnever allow\\b|\\bnot now\\b|\\bno thanks\\b|^no\\b|^否$|^不$|拒绝|不允许|不要允许|暂不允许|禁止|否决|驳回|取消|不同意|不批准|不授权|不要|暂不)/i;
      var STRONG_DENY = /(\\bdisallow\\w*\\b|\\bdisapprove\\w*\\b|\\bdeny\\b|\\breject\\w*\\b|\\bdecline\\w*\\b|\\brefuse\\w*\\b|\\bdon'?t allow\\b|\\bdo not allow\\b|\\bnever allow\\b|拒绝|不允许|不要允许|不同意|不批准|驳回)/i;
      var PERMANENT = /(^.{0,16}?\\b(always allow|allow always|always approve|approve always|allow permanently|permanently allow|permanent allow|allow all|approve all|allow for (this|the) (session|conversation|chat)|for (this|the) (session|conversation|chat)|don'?t ask again|do not ask again|never ask|remember (this|my choice|my decision|and allow))\\b|永久允许|始终允许|总是允许|一直允许|以后都允许|全部允许|允许全部|本次会话|本会话|不要再问|不再询问|记住选择|记住并允许)/i;
      var ALLOW_ONCE = /(^.{0,12}?\\b(allow once|only once|just once|allow this time|this time only|allow for now)\\b|允许一次|只允许一次|只允许本次|仅一次|仅本次|本次允许)/i;
      var ALLOW = /(^.{0,12}?\\b(allow|approve|grant)\\b|^.{0,6}(确认允许|允许|批准|同意|授权))/i;
      var REVIEW = /(^.{0,12}?\\breview\\b|^.{0,6}(审核|查看请求|查看权限|查看申请|查看审批))/i;
      // Labels granting something other than a Muse tool permission
      // are never auto-tapped, whatever context they sit in.
      var EXCLUDE_LABEL = /(\\b(notifications?|cookies?|location|camera|microphone|tracking|marketing|newsletter|subscribe|subscription|analytics|advertis\\w*)\\b|通知|定位|摄像头|麦克风|订阅)/i;
      // Permission-approval copy in an ancestor. Deliberately noun
      // forms only (permission/approval/authorization, 权限/审批),
      // never the button verbs themselves, so a button cannot
      // supply its own context.
      // Note: "wants to run/execute/send/delete/write/..." is
      // deliberately NOT qualifying context. Those verbs describe
      // the risky action itself; treating them as approval copy
      // auto-granted exactly the cards that needed a human. Such
      // a card can still qualify via permission nouns or a deny
      // counterpart, and then the risk tier below blocks the tap.
      var CONTEXT_TEXT = /(\\bpermissions?\\b|\\bauthori[sz]ation\\b|\\bapproval\\b|\\brequesting (permission|approval|access|authorization)\\b|\\brequests? (permission|approval|access|authorization)\\b|\\basking for (permission|approval|access)\\b|\\bwants to (access|use|open|read|view|list|search)\\b|\\bneeds your (approval|permission)\\b|\\bawaiting (review|approval)\\b|\\bpending (approval|review)\\b|\\bapprove this\\b|权限|审批|批准请求|请求批准|需要批准|等待批准|待批准|授权请求|请求授权|申请授权|请求访问|申请访问)/i;
      // Risk tier from the card's own text (button labels already
      // stripped by contextText). High risk wins over low: a card
      // that mentions both reading and writing is a writing card.
      // Anything not explicitly read-only is "unknown" and is
      // never auto-granted either.
      var HIGH_RISK = /(\\b(run|running|execute|executing|execution|command|shell|bash|terminal|delete|deleting|remove|removing|erase|destroy|send|sending|post|posting|publish|share|sharing|upload|download|write|writing|edit|editing|modify|create|creating|move|rename|install|connect|network|https?|api|pay|payment|purchase|password|credentials?|token|secret|permanent|permanently|always|session)\\b|执行|命令|终端|删除|移除|发送|发布|分享|上传|下载|写入|编辑|修改|创建|移动|重命名|安装|连接|网络|支付|购买|密码|凭据|令牌|密钥|永久|始终|会话)/i;
      var LOW_RISK = /(\\b(read|reading|view|viewing|list|listing|search|searching|look up|lookup)\\b|只读|读取|查看|列出|搜索|检索)/i;
      function riskOf(text) {
        if (!text) return "unknown";
        if (HIGH_RISK.test(text)) return "high";
        if (LOW_RISK.test(text)) return "low";
        return "unknown";
      }
      // Cookie/notification/settings contexts never qualify, even
      // with an Allow/Deny pair or dialog semantics.
      var EXCLUDE_CONTEXT = /(\\bcookies?\\b|\\bnotifications?\\b|\\bsettings\\b|\\bpreferences\\b|\\bconsent\\b|\\bcamera\\b|\\bmicrophone\\b|\\blocation\\b|\\bcontacts\\b|\\bphotos\\b|\\banalytics\\b|\\btracking\\b|通知|设置|偏好|摄像头|麦克风|定位|通讯录|相册)/i;

      // Label first, layout last: textContent (never innerText,
      // which forces reflow on a dirty streaming page) is the
      // cheap filter every button goes through; getClientRects /
      // getComputedStyle / ancestor innerText run only for the
      // few label matches. Cached per scan (reset in scan()) —
      // the DOM cannot change mid-scan on a single thread, and
      // the same labels are re-read by context stripping, the
      // deny-counterpart check and the pre-tap re-check.
      function labelOf(el) {
        if (state.labelCache && state.labelCache.has(el)) {
          return state.labelCache.get(el);
        }
        var text = (el.textContent || "").trim();
        if (!text) text = (el.getAttribute("aria-label") || "").trim();
        // Normalize curly apostrophes ("Don’t allow") and
        // hyphen/underscore separators ("allow-once") for matching.
        text = text.replace(/[’‘`]/g, "'").replace(/[-_]+/g, " ")
                   .replace(/\\s+/g, " ");
        if (state.labelCache) state.labelCache.set(el, text);
        return text;
      }

      function isVisible(el) {
        if (!el.isConnected) return false;
        var rects = el.getClientRects();
        if (!rects || rects.length === 0) return false;
        var style = window.getComputedStyle(el);
        return style.display !== "none" && style.visibility !== "hidden" && style.opacity !== "0";
      }

      function inRecordArea(el) {
        return !!el.closest('[data-testid*="history" i],[class*="history" i],[data-testid*="record" i]');
      }

      function attrContext(node) {
        if (!node.getAttribute) return false;
        var attrs = [node.getAttribute("id"), node.getAttribute("class"),
                     node.getAttribute("data-testid"),
                     node.getAttribute("data-test"),
                     node.getAttribute("aria-label")].join(" ");
        return /(permission|approval|authori[sz]ation)/i.test(attrs);
      }

      // Ancestor text with every button label removed, so a button
      // can never supply its own approval context ("Review
      // permissions" must not qualify itself). Null when the
      // ancestor is too large to be a single card/banner.
      function contextText(node) {
        // Per-scan cache: sibling candidates share ancestors, and
        // ancestor innerText is the priciest read in the scan.
        if (state.contextCache && state.contextCache.has(node)) {
          return state.contextCache.get(node);
        }
        var result = null;
        if ((node.textContent || "").length <= 6000) {
          var text = (node.innerText || "").replace(/\\s+/g, " ").trim();
          var buttons = node.querySelectorAll('button, [role="button"], [role="menuitem"]');
          for (var i = 0; i < buttons.length && i < 500; i++) {
            var label = labelOf(buttons[i]);
            if (label) text = text.split(label).join(" ");
          }
          text = text.replace(/\\s+/g, " ").trim();
          result = text.length > 2000 ? null : text;
        }
        if (state.contextCache) state.contextCache.set(node, result);
        return result;
      }

      function hasStrongDenyCounterpart(node, el) {
        var buttons = node.querySelectorAll('button, [role="button"], [role="menuitem"]');
        for (var i = 0; i < buttons.length && i < 500; i++) {
          if (buttons[i] === el) continue;
          // Label before visibility, same as candidates().
          if (STRONG_DENY.test(labelOf(buttons[i])) &&
              isVisible(buttons[i])) {
            return true;
          }
        }
        return false;
      }

      // Allow/approve/review labels are only tapped inside a real
      // permission-approval card/banner/dialog: a bounded ancestor
      // (never body/main/nav/header/footer/aside) must carry
      // permission/approval copy or attributes, dialog semantics,
      // or a strong deny counterpart beside explanatory text. A
      // menu opened by our own context-verified tap also qualifies
      // briefly, since portal menus lose the card context, but it
      // inherits that card's risk tier. Cookie/notification/
      // settings contexts never qualify.
      // Returns { text, risk, viaMenu } or null. The text is the
      // widest qualifying ancestor copy (bounded), because the
      // first qualifying ancestor may be only a header ("Permission
      // request") while the action description sits outside it;
      // ancestor text is a superset, so widening can only add risk
      // signals, and high risk wins in riskOf.
      function approvalCard(el) {
        if (Date.now() < state.allowMenuUntil &&
            el.closest('[role="menu"], [data-radix-popper-content-wrapper]')) {
          return { text: "", risk: state.menuRisk || "unknown", viaMenu: true };
        }
        // The button's own attributes never qualify it: an
        // aria-label like "Allow permission" would otherwise
        // supply its own approval context anywhere on the page.
        var node = el.parentElement;
        var best = null;
        for (var depth = 0; node && depth < 10; depth++) {
          var tag = node.tagName;
          if (tag === "BODY" || tag === "HTML" || tag === "MAIN" ||
              tag === "NAV" || tag === "HEADER" || tag === "FOOTER" ||
              tag === "ASIDE") break;
          var text = contextText(node);
          if (text === null) {
            // Too large to be one card: only explicit permission
            // attributes plus permission copy in its head can
            // still qualify it. Dialog semantics alone never
            // qualify (any payment/settings dialog has them).
            if (best !== null) break;
            if (attrContext(node)) {
              var head = (node.textContent || "").substring(0, 2500);
              if (CONTEXT_TEXT.test(head) &&
                  !EXCLUDE_CONTEXT.test(head)) {
                return { text: head, risk: riskOf(head), viaMenu: false };
              }
            }
          } else {
            var excluded = EXCLUDE_CONTEXT.test(text);
            var hasContext = CONTEXT_TEXT.test(text);
            var hasPair = text.length >= 10 &&
                          hasStrongDenyCounterpart(node, el);
            var qualifies = hasContext || hasPair ||
                            (attrContext(node) && (hasContext || hasPair));
            if (excluded && qualifies) {
              // An excluded wider ancestor does not undo a card
              // already found inside it; with no card yet, the
              // excluded context wins outright.
              if (best !== null) break;
              return null;
            }
            if (qualifies) {
              best = text;
              if (text.length > 1000) break;
            }
          }
          node = node.parentElement;
        }
        if (best === null) return null;
        return { text: best, risk: riskOf(best), viaMenu: false };
      }

      // Label-only category: no layout, no ancestor reads. This
      // is the filter every button on the page goes through.
      function labelCategoryOf(el) {
        var label = labelOf(el);
        if (!label || label.length > 80) return 0;
        // Negation first: "Disallow" / "Don't allow" / "不允许"
        // must never fall through to the allow patterns below.
        if (DENY.test(label)) return 0;
        if (EXCLUDE_LABEL.test(label)) return 0;
        // Permanent/session-wide grants are never auto-tapped.
        if (PERMANENT.test(label)) return 0;
        // 56 P2-11: only an explicit Allow-once is ever
        // tapped. Plain Allow/Approve (standing grant),
        // menu-opening Allow and Review are left to the
        // user -- heuristic context/risk matching is not
        // proof enough for a standing grant, and unknown
        // verbs already fail the low-risk gate below.
        if (ALLOW_ONCE.test(label)) return 1;
        return 0;
      }

      function isEditing() {
        var ae = document.activeElement;
        if (!ae) return false;
        if (ae.isContentEditable) return true;
        if (ae.tagName === "TEXTAREA" || ae.tagName === "INPUT") return true;
        try { if (ae.closest('[contenteditable="true"], [role="textbox"]')) return true; } catch (e) {}
        return false;
      }
      // Active-input pause: composition in progress, or an input
      // event within the last 1.5s, means the user is mid-
      // keystroke and a DOM scan would compete with the keyboard.
      // A merely-focused composer (waiting on a reply, approval
      // card on screen) is not input — it only throttles scans
      // in scan(), so approval still happens with keyboard up.
      // The input handler only stamps a timestamp; no keydown
      // listener (capture-phase key handling stalls IME).
      function inputPaused() {
        if (state.composing) return true;
        if (window.__mlIME && window.__mlIME.composing) return true;
        return Date.now() - state.lastInputAt < 1500;
      }
      state.compositionStart = function () { state.composing = true; };
      state.compositionEnd = function () {
        state.composing = false;
        state.lastInputAt = Date.now();
      };
      state.inputHandler = function () { state.lastInputAt = Date.now(); };
      try {
        document.addEventListener("compositionstart", state.compositionStart, true);
        document.addEventListener("compositionend", state.compositionEnd, true);
        document.addEventListener("input", state.inputHandler, true);
      } catch (e) {}

      function candidates() {
        var nodes = document.querySelectorAll('button, [role="button"], [role="menuitem"]');
        var result = [];
        for (var i = 0; i < nodes.length && i < 2000; i++) {
          var el = nodes[i];
          if (el.disabled || el.getAttribute("aria-disabled") === "true") continue;
          // Cheapest first: label, then record area, then
          // visibility (layout), then approval context
          // (ancestor innerText). Most buttons die at the label.
          var category = labelCategoryOf(el);
          if (category === 0) continue;
          if (inRecordArea(el)) continue;
          if (!isVisible(el)) continue;
          // A matching label alone is not enough: arbitrary page
          // Allow/Review buttons are never tapped, and a grant
          // (categories 1-3) additionally requires the card text
          // to describe an explicitly low-risk read-only action.
          // High-risk and unknown-risk cards are left for the
          // user. Review (4) grants nothing by itself, so it may
          // open any card's details; the recorded tier then
          // governs whatever menu it opens.
          var card = approvalCard(el);
          if (!card) continue;
          if (category !== 4 && card.risk !== "low") continue;
          result.push({ el: el, category: category, risk: card.risk });
        }
        result.sort(function (a, b) { return a.category - b.category; });
        // Allow-once wins outright: when a one-time grant is on
        // offer, a plain (standing) Allow beside it is not a
        // fallback if the one-time tap fails.
        var hasOnce = result.some(function (item) {
          return item.category === 1;
        });
        if (hasOnce) {
          result = result.filter(function (item) {
            return item.category === 1;
          });
        }
        return result;
      }

      function tap(el) {
        var now = Date.now();
        if (now - state.lastTapAt < 1000) return false;
        var attempts = state.attempts.get(el) || 0;
        if (attempts >= 3) return false;
        // Re-check right before tapping, same cheap-to-expensive
        // order as candidates(): negation/permanent labels first
        // (labelCategoryOf), then the card's risk tier, so a card
        // whose copy changed since the scan cannot slip a grant.
        var category = labelCategoryOf(el);
        if (category === 0) return false;
        if (inRecordArea(el)) return false;
        if (!isVisible(el)) return false;
        var card = approvalCard(el);
        if (!card) return false;
        if (category !== 4 && card.risk !== "low") return false;
        state.attempts.set(el, attempts + 1);
        state.lastTapAt = now;
        // A menu this verified tap opens may render in a portal
        // without the card context; let its items qualify briefly,
        // inheriting this card's risk tier (a high/unknown card's
        // menu items still cannot auto-grant).
        if (category === 4 ||
            el.getAttribute("aria-haspopup") === "menu" ||
            el.getAttribute("aria-haspopup") === "true") {
          state.allowMenuUntil = now + 6000;
          state.menuRisk = card.risk;
        }
        el.click();
        return true;
      }

      function scan() {
        if (!state.running || state.paused || document.hidden) return;
        // Global min interval coalesces the mutation debounce,
        // the interval tick and the post-tap rescan, which could
        // otherwise stack three full button scans back to back.
        var scanNow = Date.now();
        if (scanNow - state.lastScanAt < 700) return;
        state.lastScanAt = scanNow;
        // Fully paused while the user is actively typing /
        // composing; the 15s interval (and the next mutation
        // debounce) retries once input settles, so an approval
        // card that appears mid-typing is picked up right after.
        if (inputPaused()) return;
        if (isEditing()) {
          var editNow = Date.now();
          if (editNow - state.lastEditingScanAt < 4000) return;
          state.lastEditingScanAt = editNow;
        }
        state.labelCache = new WeakMap();
        state.contextCache = new WeakMap();
        var list = candidates();
        var now = Date.now();
        for (var i = 0; i < list.length && i < 2000; i++) {
          var item = list[i];
          if (tap(item.el)) {
            // After opening a menu, rescan shortly for its items
            // (past the 700ms scan throttle above).
            setTimeout(scan, 750);
            return;
          }
        }
      }

      function schedule() {
        if (state.paused) return;
        if (state.debounce) clearTimeout(state.debounce);
        // Typing mutations land past the input-pause window
        // instead of waking a scan that would only bounce off it.
        state.debounce = setTimeout(scan, inputPaused() ? 2000 : 1500);
      }

      // Cheap keyword gate in front of schedule(): streaming
      // and typing mutations used to arm a full button scan
      // (debounced, but still for the page's whole life) even
      // though no approval card was anywhere in the added
      // nodes. Only added nodes carrying approval vocabulary
      // — a card's copy or its allow/approve/review label —
      // arm a scan now. This is a wake-up filter, not a
      // decision: scan() re-checks label, context and risk
      // exactly as before, and the interval backstop below
      // still catches a card this gate somehow misses (e.g.
      // one revealed by an attribute change, which childList
      // observation never saw anyway).
      var MUTATION_KEYWORDS = /(\\b(allow|approve|grant|review|permissions?|approvals?|authori[sz]ation)\\b|允许|批准|同意|授权|审核|权限|审批)/i;
      // Bounded text head WITHOUT materialising textContent:
      // reading .textContent of a huge added subtree (a
      // streamed message) allocates its entire text just to
      // test a 4000-char slice. Walk text nodes instead,
      // accumulating at most `cap` chars from at most 200
      // nodes -- the scale check happens before any large
      // string exists. A card-sized subtree carries its copy
      // and label well within the head.
      function textHead(node, cap) {
        if (node.nodeType === 3) {
          return (node.nodeValue || "").substring(0, cap);
        }
        var out = "";
        var walker = document.createTreeWalker(
          node, NodeFilter.SHOW_TEXT
        );
        var visited = 0;
        var current;
        while ((current = walker.nextNode()) !== null
               && visited < 50 && out.length < cap) {
          visited += 1;
          out += (current.nodeValue || "")
            .substring(0, cap - out.length);
        }
        return out;
      }
      function mutationRelevant(records) {
        // Total budget across the whole batch (57 P1-14):
        // per-record caps alone allowed 1000 records x 1000
        // added nodes, each with a 4000-char text walk, in
        // one mutation callback during streaming. 600 nodes
        // examined total; an approval card re-fires on its
        // own mutations and the 30s interval backstops.
        // Narrowed gate (68 audit P2): 150 nodes, and only
        // an approval LABEL (button/aria) or card copy in a
        // short head arms a scan -- streamed prose mentioning
        // "permission/review" no longer wakes it.
        var budget = 150;
        for (var i = 0; i < records.length && budget > 0; i++) {
          var added = records[i].addedNodes;
          if (!added) continue;
          for (var j = 0; j < added.length && budget > 0; j++) {
            budget -= 1;
            var node = added[j];
            if (node.nodeType === 1) {
              var label = node.getAttribute
                ? node.getAttribute("aria-label") : null;
              if (label && MUTATION_KEYWORDS.test(label)) {
                return true;
              }
              // A real approval card carries a button whose
              // label is allow/approve/review vocabulary.
              if (node.querySelectorAll) {
                var btns = node.querySelectorAll(
                  'button, [role="button"]');
                for (var b = 0;
                     b < btns.length && b < 20; b++) {
                  var bl = (btns[b].getAttribute
                      && btns[b].getAttribute("aria-label")
                      || btns[b].textContent || "")
                    .replace(/\\s+/g, " ").trim();
                  if (bl.length <= 40
                      && MUTATION_KEYWORDS.test(bl)) {
                    return true;
                  }
                }
              }
              var role = node.getAttribute
                && node.getAttribute("role");
              if (role !== "dialog" && role !== "alertdialog") {
                continue;
              }
            } else if (node.nodeType !== 3) {
              continue;
            }
            var text = textHead(node, 800);
            if (text && MUTATION_KEYWORDS.test(text)) {
              return true;
            }
          }
        }
        return false;
      }

      state.observer = new MutationObserver(function (records) {
        if (state.paused) return;
        if (mutationRelevant(records)) schedule();
      });
      // Pause is a real disconnect, not just a flag: while the
      // keyboard is up the observer must not even receive
      // mutation records (streaming replies mutate constantly,
      // and record delivery + the paused check still cost
      // main-thread turns through typing), and the backstop
      // interval must not wake scan() at all. Resume
      // reconnects both; attempt counts/menu state survive.
      state.pause = function () {
        state.paused = true;
        if (state.observer) state.observer.disconnect();
        state.observing = false;
        if (state.timer) { clearInterval(state.timer); state.timer = null; }
        if (state.debounce) { clearTimeout(state.debounce); state.debounce = null; }
      };
      state.resume = function () {
        state.paused = false;
        if (state.observer && !state.observing) {
          state.observer.observe(
            document.body || document.documentElement,
            { childList: true, subtree: true }
          );
          state.observing = true;
        }
        // Mutation debounce is the primary trigger; the interval
        // is only a backstop for cards that appear without a DOM
        // mutation we observe (or that the keyword gate above
        // misses), so it runs at 30s (57 P1-14) instead of
        // waking a full scan for the page's whole life.
        if (!state.timer) state.timer = setInterval(scan, 30000);
        schedule();
      };
      state.resume();
      // First scan is deferred, not immediate: injection happens
      // on selection/page-finish, exactly when the page (and
      // possibly the keyboard) is busiest. A card already on
      // screen is still picked up within ~1s. (Replace the
      // debounce resume() just scheduled, don't stack a second.)
      if (state.debounce) clearTimeout(state.debounce);
      state.debounce = setTimeout(scan, 900);
    })();
    """

    /// Tiny synchronous pause evaluated in the willShow turn
    /// itself: the full stop script is deferred past the
    /// keyboard animation, and without this the scanner's
    /// mutation observer / interval kept doing DOM work
    /// through the animation and early typing. pause() truly
    /// disconnects the observer and clears the interval (the
    /// old flag-only pause still received every mutation
    /// record); no DOM reads. The fallback covers a scanner
    /// injected by an older build without pause().
    static let autoApprovePauseScript =
        "if(window.__mlAutoApprove){"
        + "if(window.__mlAutoApprove.pause)"
        + "window.__mlAutoApprove.pause();"
        + "else{window.__mlAutoApprove.paused=true;"
        + "if(window.__mlAutoApprove.debounce)"
        + "clearTimeout(window.__mlAutoApprove.debounce);}}"

    /// Resume for a keyboard that hid before the deferred
    /// stop fired (the instance was paused, never stopped,
    /// so no restart is owed -- it just unpauses and scans).
    static let autoApproveResumeScript =
        "if(window.__mlAutoApprove"
        + "&&window.__mlAutoApprove.resume)"
        + "window.__mlAutoApprove.resume();"

    static let autoApproveStopScript = """
    (function () {
      var state = window.__mlAutoApprove;
      if (!state) return;
      state.running = false;
      if (state.observer) state.observer.disconnect();
      state.observing = false;
      if (state.timer) clearInterval(state.timer);
      if (state.debounce) clearTimeout(state.debounce);
      try { if (state.compositionStart) document.removeEventListener("compositionstart", state.compositionStart, true); } catch (e) {}
      try { if (state.compositionEnd) document.removeEventListener("compositionend", state.compositionEnd, true); } catch (e) {}
      try { if (state.inputHandler) document.removeEventListener("input", state.inputHandler, true); } catch (e) {}
      window.__mlAutoApprove = null;
    })();
    """

    // MARK: - Task probe (foreground only, clean-room)

    /// Installs a lightweight page probe: counts in-flight fetch /
    /// EventSource activity, notices send actions, and exposes a snapshot
    /// function the native task board polls while the app is foreground.
    /// It never blocks or alters requests; every hook is fail-open.
    static let taskProbeStartScript = """
    (function () {
      if (!/(^|\\.)muse\\.ai$/i.test(location.hostname)) return;
      if (window.__mlTaskProbe && window.__mlTaskProbe.running) return;
      var state = {
        running: true,
        inFlight: 0,
        eventSources: 0,
        lastActivityAt: Date.now(),
        lastSendAt: 0,
        observer: null,
        debounce: null,
        originalFetch: window.fetch,
        originalEventSource: window.EventSource
      };
      window.__mlTaskProbe = state;
      function touch() { state.lastActivityAt = Date.now(); }
      try {
        if (typeof state.originalFetch === "function") {
          window.fetch = function () {
            state.inFlight += 1;
            touch();
            var result;
            try {
              result = state.originalFetch.apply(this, arguments);
            } catch (e) {
              state.inFlight = Math.max(0, state.inFlight - 1);
              throw e;
            }
            if (result && typeof result.then === "function") {
              return result.then(function (value) {
                state.inFlight = Math.max(0, state.inFlight - 1);
                touch();
                return value;
              }, function (error) {
                state.inFlight = Math.max(0, state.inFlight - 1);
                touch();
                throw error;
              });
            }
            state.inFlight = Math.max(0, state.inFlight - 1);
            return result;
          };
        }
      } catch (e) {}
      try {
        if (typeof state.originalEventSource === "function") {
          var OriginalEventSource = state.originalEventSource;
          var WrappedEventSource = function (url, options) {
            var source = new OriginalEventSource(url, options);
            state.eventSources += 1;
            touch();
            var closed = false;
            function done() {
              if (closed) return;
              closed = true;
              state.eventSources = Math.max(0, state.eventSources - 1);
              touch();
            }
            try {
              source.addEventListener("message", touch);
              source.addEventListener("error", done);
              var originalClose = source.close.bind(source);
              source.close = function () { done(); return originalClose(); };
            } catch (e) {}
            return source;
          };
          WrappedEventSource.prototype = OriginalEventSource.prototype;
          WrappedEventSource.CONNECTING = OriginalEventSource.CONNECTING;
          WrappedEventSource.OPEN = OriginalEventSource.OPEN;
          WrappedEventSource.CLOSED = OriginalEventSource.CLOSED;
          window.EventSource = WrappedEventSource;
        }
      } catch (e) {}
      function labelOf(el) {
        if (!el) return "";
        // textContent, not innerText: this runs for every button
        // on every task-board poll and must not force reflow.
        var text = (el.textContent || "").trim();
        if (!text) text = (el.getAttribute && el.getAttribute("aria-label") || "").trim();
        return text.replace(/\\s+/g, " ");
      }
      function isVisible(el) {
        if (!el || !el.isConnected) return false;
        var rects = el.getClientRects();
        if (!rects || rects.length === 0) return false;
        var style = window.getComputedStyle(el);
        return style.display !== "none" && style.visibility !== "hidden" && style.opacity !== "0";
      }
      state.clickHandler = function (event) {
        try {
          var el = event.target && event.target.closest
            ? event.target.closest('button, [role="button"]') : null;
          if (el && /(send|发送)/i.test(labelOf(el))) {
            state.lastSendAt = Date.now();
            touch();
          }
        } catch (e) {}
      };
      // No keydown listener: capture-phase JS keyboard listener makes
      // every keystroke a synchronous round trip (IME stutter, iOS 17).
      document.addEventListener("click", state.clickHandler, true);
      // No MutationObserver: it fired on every streaming DOM
      // batch on every probed account just to stamp
      // lastActivityAt, which no native consumer reads. Fetch /
      // EventSource / send-click touches remain.
      window.__mlTaskProbeSnapshot = function () {
        try {
          var buttons = document.querySelectorAll('button, [role="button"]');
          var waiting = false;
          var runningMarker = false;
          for (var i = 0; i < buttons.length && i < 500; i++) {
            if (waiting && runningMarker) break;
            var button = buttons[i];
            var label = labelOf(button);
            if (!label || label.length > 80) continue;
            var isPermission = /(allow|approve|deny|reject|review|允许|批准|拒绝|审核)/i.test(label);
            var isStop = /^(stop|停止|停止生成|stop generating)$/i.test(label);
            if (!isPermission && !isStop) continue;
            if (!isVisible(button)) continue;
            if (isPermission) waiting = true;
            if (isStop) runningMarker = true;
          }
          if (!runningMarker) {
            var busy = document.querySelector('[aria-busy="true"], [role="progressbar"]');
            if (busy && isVisible(busy)) runningMarker = true;
          }
          var composer = document.querySelector('textarea, [contenteditable="true"], [role="textbox"]');
          var status = "unknown";
          if (waiting) status = "waitingApproval";
          else if (runningMarker || state.inFlight > 0 || state.eventSources > 0) status = "running";
          else if (composer && isVisible(composer)) status = "idle";
          var summary = "";
          try {
            var messages = document.querySelectorAll('[data-message-item="true"], [data-testid*="message" i]');
            if (messages.length > 0) {
              // Bounded before normalizing: a huge last message
              // must not be copied/whitespace-collapsed whole on
              // every poll just to keep 160 characters.
              // First 400 chars via text-node walk (57 P2):
              // textContent materialised the whole (possibly
              // huge) last message just to keep 400 chars.
              var head = "";
              var walker = document.createTreeWalker(
                messages[messages.length - 1],
                NodeFilter.SHOW_TEXT);
              var textNode;
              var visitedNodes = 0;
              while (head.length < 400
                     && visitedNodes < 200
                     && (textNode = walker.nextNode()) !== null) {
                visitedNodes += 1;
                head += (textNode.nodeValue || "")
                  .substring(0, 400 - head.length);
              }
              summary = head.trim().replace(/\\s+/g, " ")
                .substring(0, 160);
            }
          } catch (e) {}
          // Length-capped in the page, before crossing to native:
          // title/url are display strings, never worth an
          // unbounded payload per account per poll.
          return JSON.stringify({
            status: status,
            title: (document.title || "").substring(0, 160),
            url: (location.href || "").substring(0, 2048),
            summary: summary,
            lastActivityAt: state.lastActivityAt,
            lastSendAt: state.lastSendAt
          });
        } catch (e) {
          return JSON.stringify({
            status: "unknown",
            title: (document.title || "").substring(0, 160),
            url: (location.href || "").substring(0, 2048),
            summary: ""
          });
        }
      };
    })();
    """

    static let taskProbeStopScript = """
    (function () {
      var state = window.__mlTaskProbe;
      if (!state) return;
      state.running = false;
      try { if (state.observer) state.observer.disconnect(); } catch (e) {}
      try { if (state.debounce) clearTimeout(state.debounce); } catch (e) {}
      try { document.removeEventListener("click", state.clickHandler, true); } catch (e) {}
      try { if (state.originalFetch) window.fetch = state.originalFetch; } catch (e) {}
      try { if (state.originalEventSource) window.EventSource = state.originalEventSource; } catch (e) {}
      window.__mlTaskProbe = null;
      window.__mlTaskProbeSnapshot = null;
    })();
    """

    static let taskProbeSnapshotScript = """
    (function () {
      try {
        if (typeof window.__mlTaskProbeSnapshot === "function") {
          return window.__mlTaskProbeSnapshot();
        }
      } catch (e) {}
      return null;
    })();
    """

    // MARK: - Conversation list scan (clean-room)

    /// Harvests conversation links visible in the page (sidebar/history)
    /// plus the current conversation, if any. Returns a JSON string.
    static let conversationScanScript = """
    (function () {
      var result = { threads: [], pageNotFound: false };
      try {
        // Bounded text head via TreeWalker: body.innerText
        // forced a full-page layout and materialised the
        // whole document text just to test a 4000-char head.
        var bodyText = "";
        if (document.body) {
          var walker = document.createTreeWalker(
            document.body, NodeFilter.SHOW_TEXT
          );
          var node;
          var visited = 0;
          while ((node = walker.nextNode()) !== null
                 && visited < 300 && bodyText.length < 4000) {
            visited += 1;
            bodyText += (node.nodeValue || "")
              .substring(0, 4000 - bodyText.length) + " ";
          }
        }
        result.pageNotFound = /(404|page not found|conversation not found|找不到|不存在|已删除)/i.test(bodyText);
        var pattern = /^\\/(thread|chat|conversation|c)\\/([A-Za-z0-9_-]{4,})/;
        var seen = {};
        function cleanTitle(text) {
          return (text || "").trim().replace(/\\s+/g, " ").substring(0, 120);
        }
        function addThread(url, title) {
          try {
            var parsed = new URL(url, location.href);
            if (!/(^|\\.)muse\\.ai$/i.test(parsed.hostname)) return;
            var match = parsed.pathname.match(pattern);
            if (!match) return;
            if (/^(new|create)$/i.test(match[2])) return;
            var key = parsed.origin + parsed.pathname;
            if (seen[key]) return;
            seen[key] = true;
            result.threads.push({
              title: cleanTitle(title) || match[2],
              url: parsed.origin + parsed.pathname
            });
          } catch (e) {}
        }
        addThread(location.href, document.title || "");
        var anchors = document.querySelectorAll("a[href]");
        for (var i = 0; i < anchors.length && i < 5000 && result.threads.length < 25; i++) {
          var anchor = anchors[i];
          // href first, text last: pathname/hostname are
          // cheap parsed-URL reads, while innerText forces
          // layout per anchor. Only anchors that already
          // look like conversation links pay for title text
          // (textContent, never innerText, capped before
          // cleanTitle's own cap).
          if (!pattern.test(anchor.pathname || "")) continue;
          if (!/(^|\\.)muse\\.ai$/i.test(anchor.hostname || "")) {
            continue;
          }
          var title = anchor.getAttribute("aria-label") ||
                      anchor.getAttribute("title") ||
                      (anchor.textContent || "").substring(0, 200);
          addThread(anchor.href, title);
        }
      } catch (e) {}
      return JSON.stringify(result);
    })();
    """

    // MARK: - Muse assistant avatar probe (clean-room)

    /// Finds the Muse assistant avatar shown beside replies / in
    /// the page header of the account's own muse.ai page, so the
    /// account bar can use it instead of a letter tile. Every
    /// visible-ish <img> is scored from its own alt/aria/title,
    /// ancestor attributes and short nearby text (a "Muse" label),
    /// header/message placement, rendered/natural size and shape,
    /// source-URL hints, and how often the same source repeats
    /// (the assistant avatar repeats per reply). Account/settings/
    /// user-profile context, logos/icons and banner-shaped images
    /// are penalised so the user's own profile picture is not
    /// adopted; promo/invite artwork (the gift-box entry on a
    /// fresh account's welcome page) and top-right toolbar icons
    /// are disqualified, while the centred header avatar with
    /// its "Muse" name label underneath scores highest. Returns a JSON string with the top candidates
    /// ({src, score, reasons, width, height, naturalWidth}); the
    /// native side applies the adoption threshold and downloads.
    static let assistantAvatarProbeScript = """
    (function () {
      var result = { candidates: [] };
      try {
        var host = (location.hostname || "").toLowerCase();
        if (host !== "muse.ai" && !host.endsWith(".muse.ai")) {
          return JSON.stringify(result);
        }
        function clean(value) {
          return (value || "").toString()
            .replace(/[\\t\\n\\r ]+/g, " ").trim();
        }
        function lower(value) { return clean(value).toLowerCase(); }
        function hasWord(text, word) {
          return (" " + text + " ").indexOf(" " + word + " ") !== -1
            || (" " + text + " ").indexOf(" " + word + "-") !== -1
            || (" " + text + " ").indexOf("-" + word + " ") !== -1
            || (" " + text + " ").indexOf("_" + word + "_") !== -1
            || (" " + text + " ").indexOf("_" + word + " ") !== -1
            || (" " + text + " ").indexOf(" " + word + "_") !== -1;
        }
        function attrsOf(el) {
          if (!el || !el.getAttribute) return "";
          var parts = [];
          var names = [
            "alt", "aria-label", "title", "role", "id", "class",
            "data-testid", "data-test", "data-role", "data-type"
          ];
          for (var i = 0; i < names.length && i < 1000; i++) {
            var value = el.getAttribute(names[i]);
            if (value) parts.push(value);
          }
          return clean(parts.join(" "));
        }
        function shortText(el) {
          if (!el) return "";
          // Bounded head, never innerText/textContent of a
          // whole ancestor subtree (layout + full-string
          // allocation per image per ancestor). Anything
          // longer than the cap cannot clean down to a
          // <=60-char label worth matching, except through
          // extreme whitespace, which the 240-char raw budget
          // already absorbs.
          var raw = "";
          var walker = document.createTreeWalker(
            el, NodeFilter.SHOW_TEXT
          );
          var node;
          var visited = 0;
          while ((node = walker.nextNode()) !== null
                 && visited < 50 && raw.length < 240) {
            visited += 1;
            raw += (node.nodeValue || "")
              .substring(0, 240 - raw.length) + " ";
          }
          var text = clean(raw);
          return text.length <= 60 ? text : "";
        }
        function bestSrc(img) {
          var src = img.currentSrc || img.src
            || img.getAttribute("src") || "";
          if (!src) {
            var srcset = img.getAttribute("srcset") || "";
            if (!srcset && img.parentElement
                && img.parentElement.tagName === "PICTURE") {
              var source = img.parentElement.querySelector("source[srcset]");
              if (source) srcset = source.getAttribute("srcset") || "";
            }
            if (srcset) {
              var entries = srcset.split(",");
              var chosen = "";
              var chosenWidth = 0;
              var largest = "";
              var largestWidth = -1;
              for (var i = 0; i < entries.length && i < 1000; i++) {
                var bits = clean(entries[i]).split(" ");
                if (!bits[0]) continue;
                var width = 0;
                if (bits.length > 1 && bits[bits.length - 1].endsWith("w")) {
                  width = parseInt(bits[bits.length - 1], 10) || 0;
                }
                if (width > largestWidth) {
                  largestWidth = width;
                  largest = bits[0];
                }
                if (width >= 128
                    && (chosenWidth === 0 || width < chosenWidth)) {
                  chosenWidth = width;
                  chosen = bits[0];
                }
              }
              src = chosen || largest;
            }
          }
          if (!src) return "";
          // data: sources can be megabytes; URL-parsing one
          // copies it whole. The prefix is the whole check.
          if (src.indexOf("data:image/") === 0) return src;
          try {
            var parsed = new URL(src, location.href);
            if (parsed.protocol === "https:"
                || parsed.protocol === "blob:") {
              return parsed.href;
            }
            if (parsed.protocol === "data:"
                && parsed.href.indexOf("data:image/") === 0) {
              return parsed.href;
            }
          } catch (e) {}
          return "";
        }
        function sourceKey(src) {
          try {
            var parsed = new URL(src, location.href);
            if (parsed.protocol === "https:") {
              return parsed.origin + parsed.pathname;
            }
          } catch (e) {}
          return src.substring(0, 256);
        }
        var images = document.images || [];
        var prepared = [];
        var frequency = {};
        for (var i = 0; i < images.length && i < 600; i++) {
          var img = images[i];
          var src = bestSrc(img);
          if (!src || src.length > 4000000) continue;
          var key = sourceKey(src);
          frequency[key] = (frequency[key] || 0) + 1;
          prepared.push({ img: img, src: src, key: key });
        }
        var scored = [];
        for (var p = 0; p < prepared.length && p < 500; p++) {
          var item = prepared[p];
          var el = item.img;
          var rect = el.getBoundingClientRect();
          var width = rect.width || el.clientWidth || 0;
          var height = rect.height || el.clientHeight || 0;
          var naturalWidth = el.naturalWidth || 0;
          var naturalHeight = el.naturalHeight || 0;
          var own = lower(attrsOf(el));
          var ownText = lower(
            el.getAttribute("alt") || el.getAttribute("aria-label")
              || el.getAttribute("title") || ""
          );
          var contextParts = [own];
          var nearbyParts = [];
          var ancestor = el.parentElement;
          for (var depth = 0; ancestor && depth < 6; depth++) {
            contextParts.push(lower(attrsOf(ancestor)));
            var text = shortText(ancestor);
            if (text) nearbyParts.push(lower(text));
            ancestor = ancestor.parentElement;
          }
          var parent = el.parentElement;
          if (parent) {
            var siblings = parent.children || [];
            for (var s = 0; s < siblings.length && s < 8; s++) {
              if (siblings[s] === el) continue;
              var siblingText = shortText(siblings[s]);
              if (siblingText) nearbyParts.push(lower(siblingText));
              contextParts.push(lower(attrsOf(siblings[s])));
            }
          }
          var context = contextParts.join(" ");
          var nearby = nearbyParts.join(" | ");
          // Hint checks only ever look for short keywords;
          // lowercasing a multi-MB data: src per candidate
          // was pure waste. 512 chars covers scheme/host/path
          // hints for real URLs.
          var srcLower = item.src.substring(0, 512).toLowerCase();
          var score = 0;
          var reasons = [];
          function add(points, reason) {
            score += points;
            reasons.push(reason + (points >= 0 ? "+" : "") + points);
          }
          if (ownText === "muse" || ownText.indexOf("muse avatar") !== -1
              || ownText.indexOf("muse profile") !== -1
              || ownText.indexOf("avatar of muse") !== -1) {
            add(100, "alt-muse");
          } else if (hasWord(own, "muse")
              && !hasWord(own, "logo") && !hasWord(own, "icon")) {
            add(70, "own-muse");
          }
          if (hasWord(context, "assistant")) add(45, "assistant-context");
          else if (hasWord(context, "muse")) add(35, "muse-context");
          if (nearby === "muse" || nearby.indexOf("muse |") === 0
              || nearby.indexOf("| muse") !== -1) {
            add(45, "nearby-muse-label");
          }
          // Onboarding/header layout: big avatar near the top,
          // horizontally centred, with the assistant name label
          // directly underneath it. That geometry is the single
          // strongest signal on a fresh account's welcome page.
          var viewportWidth = window.innerWidth || 0;
          var centerX = rect.left + width / 2;
          var centered = viewportWidth > 0
            && Math.abs(centerX - viewportWidth / 2)
              <= viewportWidth * 0.18;
          if (centered && rect.top >= -20 && rect.top < 280
              && Math.max(width, height) >= 52) {
            add(50, "top-centered-large");
          }
          var labelBelow = "";
          var labelHost = el;
          for (var up = 0; up < 3 && labelHost.parentElement; up++) {
            var hostSiblings = labelHost.parentElement.children || [];
            for (var hs = 0; hs < hostSiblings.length && hs < 10; hs++) {
              var sib = hostSiblings[hs];
              if (sib === labelHost || sib === el) continue;
              var sibText = lower(shortText(sib));
              if (!sibText || sibText.length > 24) continue;
              var sibRect = sib.getBoundingClientRect();
              var sibCenterX = sibRect.left + sibRect.width / 2;
              if (sibRect.top >= rect.bottom - 12
                  && sibRect.top <= rect.bottom + 64
                  && Math.abs(sibCenterX - centerX)
                    <= Math.max(56, width)) {
                labelBelow = sibText;
                break;
              }
            }
            if (labelBelow) break;
            labelHost = labelHost.parentElement;
          }
          if (labelBelow === "muse") {
            add(85, "muse-label-below");
          } else if (labelBelow && centered
              && labelBelow.indexOf(" ") === -1) {
            add(35, "name-label-below");
          }
          var inHeader = !!el.closest(
            "header, nav, [role='banner']"
          );
          var inMessage = !!el.closest(
            "article, [role='article'], li, "
              + "[data-testid*='message' i], [class*='message' i]"
          );
          if (inHeader) add(30, "header");
          if (inMessage) add(35, "message");
          if (rect.top >= -20 && rect.top < 200) add(18, "top-of-page");
          if (srcLower.indexOf("avatar") !== -1) add(28, "src-avatar");
          if (srcLower.indexOf("assistant") !== -1
              || srcLower.indexOf("muse") !== -1
              || srcLower.indexOf("hatch") !== -1) {
            add(22, "src-muse-hint");
          } else if (srcLower.indexOf("profile") !== -1) {
            add(8, "src-profile");
          }
          var maxSide = Math.max(width, height);
          var minSide = Math.min(width, height);
          var ratio = minSide > 0 ? maxSide / minSide : 99;
          if (ratio <= 1.34) add(16, "square");
          else if (ratio > 1.8) add(-45, "not-square");
          if (maxSide >= 24 && maxSide <= 110) add(16, "avatar-size");
          else if (maxSide > 110 && maxSide <= 170) add(6, "large-size");
          else add(-60, "wrong-size");
          if (naturalWidth >= 96 && naturalHeight >= 96) {
            add(10, "natural-size");
          } else if (naturalWidth > 0 && naturalWidth < 32) {
            add(-25, "tiny-natural");
          }
          var style = window.getComputedStyle(el);
          var visible = width > 0 && height > 0
            && style.display !== "none"
            && style.visibility !== "hidden"
            && style.opacity !== "0";
          if (visible) add(10, "visible");
          else add(-35, "hidden");
          var repeats = frequency[item.key] || 1;
          if (repeats > 1) {
            add(Math.min(42, (repeats - 1) * 14), "repeats-" + repeats);
            if (inMessage) add(20, "message-repeats");
          }
          var control = el.closest("a, button, [role='button']");
          var controlText = control
            ? lower(attrsOf(control) + " " + shortText(control)) : "";
          var userContext = hasWord(own, "account")
            || own.indexOf("profile picture") !== -1
            || own.indexOf("your avatar") !== -1
            || own.indexOf("user avatar") !== -1
            || controlText.indexOf("account") !== -1
            || controlText.indexOf("settings") !== -1
            || controlText.indexOf("sign out") !== -1
            || controlText.indexOf("log out") !== -1
            || controlText.indexOf("manage account") !== -1;
          if (userContext && !hasWord(own, "muse")) {
            add(-90, "user-account-context");
          }
          // Promo / invite artwork (the gift-box entry at the top
          // right of a fresh account's welcome page) is never the
          // assistant avatar, however avatar-shaped it looks.
          var promoText = own + " " + context + " " + controlText;
          var promoWords = [
            "gift", "gifts", "invite", "invites", "referral",
            "reward", "rewards", "present", "presents"
          ];
          var isPromo = promoText.indexOf("礼物") !== -1
            || promoText.indexOf("邀请") !== -1
            || promoText.indexOf("奖励") !== -1;
          for (var pw = 0; pw < promoWords.length && !isPromo; pw++) {
            var word = promoWords[pw];
            // Word-boundary match on text/attrs (so role=
            // "presentation" is safe); delimited match on the
            // source path (so a random hash substring is safe).
            if (hasWord(promoText, word)
                || srcLower.indexOf("/" + word) !== -1
                || srcLower.indexOf("-" + word) !== -1
                || srcLower.indexOf("_" + word) !== -1
                || srcLower.indexOf(word + "-") !== -1
                || srcLower.indexOf(word + "_") !== -1
                || srcLower.indexOf(word + ".") !== -1) {
              isPromo = true;
            }
          }
          if (isPromo) add(-220, "promo-gift");
          // Small tappable icons in the top-right toolbar corner
          // are chrome, not the avatar, unless explicitly labelled.
          if (control && viewportWidth > 0
              && rect.top >= -20 && rect.top < 220
              && rect.left > viewportWidth * 0.7
              && maxSide <= 64
              && ownText !== "muse") {
            add(-90, "top-right-toolbar-icon");
          }
          if (hasWord(own, "logo") || hasWord(own, "icon")
              || srcLower.indexOf("favicon") !== -1
              || srcLower.indexOf("/logo") !== -1
              || srcLower.indexOf("sprite") !== -1
              || srcLower.indexOf("emoji") !== -1) {
            add(-95, "logo-icon");
          }
          if ((srcLower.indexOf("user-avatar") !== -1
               || srcLower.indexOf("profile-photo") !== -1
               || srcLower.indexOf("profile_picture") !== -1)
              && !hasWord(own, "muse")
              && !hasWord(context, "assistant")) {
            add(-45, "src-user-profile");
          }
          var pathOnly = srcLower.split("?")[0];
          if (pathOnly.endsWith(".svg")) add(-70, "svg");
          scored.push({
            src: item.src,
            score: score,
            reasons: reasons.join(","),
            width: Math.round(width),
            height: Math.round(height),
            naturalWidth: naturalWidth,
            naturalHeight: naturalHeight
          });
        }
        scored.sort(function (a, b) { return b.score - a.score; });
        var seenKeys = {};
        for (var c = 0; c < scored.length && c < 500
             && result.candidates.length < 5; c++) {
          var candidateKey = sourceKey(scored[c].src);
          if (seenKeys[candidateKey]) continue;
          seenKeys[candidateKey] = true;
          result.candidates.push(scored[c]);
        }
      } catch (e) {}
      return JSON.stringify(result);
    })();
    """

    /// Page-context fetch of one avatar URL (account cookies
    /// ride along), used only after native download
    /// without and with cookies has failed — e.g. blob: sources or
    /// CDN URLs that need the page session. Async body for
    /// callAsyncJavaScript; returns a JSON string with base64 data
    /// (capped) or "{}" on any failure.
    static func assistantAvatarFetchScript(urlString: String) -> String {
        """
        var host = (location.hostname || "").toLowerCase();
        if (host !== "muse.ai" && !host.endsWith(".muse.ai")) return "{}";
        try {
          var controller = new AbortController();
          var timer = setTimeout(function () { controller.abort(); }, 10000);
          var response = await fetch(\(jsStringLiteral(urlString)), {
            method: "GET",
            credentials: "include",
            headers: { "Accept": "image/*" },
            signal: controller.signal
          });
          clearTimeout(timer);
          if (!response.ok) return "{}";
          var blob = await response.blob();
          if (!blob || blob.size === 0 || blob.size > 5000000) return "{}";
          if (blob.type && blob.type.indexOf("image/") !== 0) return "{}";
          var buffer = await blob.arrayBuffer();
          var bytes = new Uint8Array(buffer);
          var binary = "";
          var chunk = 32768;
          for (var i = 0; i < bytes.length; i += chunk) {
            binary += String.fromCharCode.apply(
              null, bytes.subarray(i, Math.min(i + chunk, bytes.length))
            );
          }
          return JSON.stringify({
            base64: btoa(binary),
            contentType: blob.type || ""
          });
        } catch (err) {
          return "{}";
        }
        """
    }

    // MARK: - Identity probe (clean-room)

    /// Shared identity-cleaning fragment (63): the one copy of
    /// cleanEmail / cleanPhone / identityFromValue plus the
    /// bounded JSON walk, interpolated into every identity
    /// script below (the diagnostic gets it via
    /// identityExtendedProbeHelperScript). walkJSON takes the
    /// caller's key predicate: each probe keeps its own
    /// KEY_HINT / KEY_SKIP, deliberately not unified -- the
    /// anchored embedded-JSON hint and the loose API hint
    /// (with its skip list and "sub") are different policies.
    private static let identityCleanHelperScript = """
    var cleanEmail = (function () {
      var EMAIL_FULL = /^[A-Za-z0-9._%+-]+@[A-Za-z0-9.-]+\\.[A-Za-z]{2,}$/;
      var BAD_LOCAL = {
        "noreply": 1, "no-reply": 1, "donotreply": 1, "do-not-reply": 1,
        "support": 1, "help": 1, "info": 1, "contact": 1, "hello": 1,
        "admin": 1, "postmaster": 1, "abuse": 1, "privacy": 1,
        "legal": 1, "security": 1, "notifications": 1,
        "notification": 1, "mailer-daemon": 1
      };
      var BAD_DOMAIN = /(^|\\.)(anthropic\\.com|meta\\.com|facebook\\.com|instagram\\.com|muse\\.ai|example\\.(com|org|net))$/i;
      return function (value) {
        if (typeof value !== "string") return null;
        var text = value.trim();
        if (text.length < 5 || text.length > 128) return null;
        if (!EMAIL_FULL.test(text)) return null;
        var at = text.lastIndexOf("@");
        var local = text.substring(0, at);
        var domain = text.substring(at + 1).toLowerCase();
        if (BAD_LOCAL[local.toLowerCase()]) return null;
        if (BAD_DOMAIN.test(domain)) return null;
        if (domain.indexOf("example") !== -1) return null;
        return local + "@" + domain;
      };
    })();
    function cleanPhone(value) {
      if (typeof value !== "string") return null;
      var text = value.trim().replace(/[\\s().-]/g, "");
      if (/^(\\+86|86)?1[3-9]\\d{9}$/.test(text)) {
        return text.indexOf("+") === 0 ? text : text.replace(/^86(?=1[3-9])/, "+86");
      }
      if (/^\\+\\d{8,15}$/.test(text)) return text;
      return null;
    }
    function identityFromValue(value) {
      var email = cleanEmail(value);
      if (email) return { identity: email, kind: "email" };
      var phone = cleanPhone(value);
      if (phone) return { identity: phone, kind: "phone" };
      return null;
    }
    function walkJSON(root, acceptKey) {
      var budget = 20000;
      var stack = [{ value: root, depth: 0 }];
      while (stack.length > 0 && budget > 0) {
        var item = stack.pop();
        budget -= 1;
        var value = item.value;
        if (!value || typeof value !== "object" || item.depth > 12) continue;
        if (Array.isArray(value)) {
          for (var i = value.length - 1; i >= 0; i--) {
            stack.push({ value: value[i], depth: item.depth + 1 });
          }
          continue;
        }
        var keys = Object.keys(value);
        for (var k = 0; k < keys.length && k < 1000; k++) {
          var key = keys[k];
          var child = value[key];
          if (typeof child === "string" && acceptKey(key)) {
            var found = identityFromValue(child);
            if (found) return found;
          }
          if (child && typeof child === "object") {
            stack.push({ value: child, depth: item.depth + 1 });
          }
        }
      }
      return null;
    }
    """

    /// Detects the signed-in account's registered email / phone number
    /// so the UI can show it instead of the default account name.
    /// Page-side sources in priority order (native cookie scan and
    /// session-endpoint fetch run before this in WebViewStore):
    /// embedded page JSON (`__NEXT_DATA__` and other
    /// application/json scripts, identity-shaped keys only), full
    /// web-storage scan (conversation/draft keys excluded), visible
    /// text inside account-ish page areas, then a unique identity
    /// value in full-page visible text outside message containers.
    /// Returns a JSON string: {"identity": "...", "kind": "email|phone",
    /// "source": "..."} or "{}" when nothing trustworthy was found.
    /// Every step is bounded and fail-open.
    static let identityProbeScript = """
    (function () {
      function done(identity, kind, source) {
        return JSON.stringify({ identity: identity, kind: kind, source: source });
      }
      try {
        if (!/(^|\\.)muse\\.ai$/i.test(location.hostname)) return "{}";

        var EMAIL_SCAN = /[A-Za-z0-9._%+-]+@[A-Za-z0-9.-]+\\.[A-Za-z]{2,}/g;
        \(identityCleanHelperScript)

        // Walk parsed JSON looking at identity-shaped keys only, so
        // conversation content embedded in the page is never harvested.
        var KEY_HINT = /^(e-?mail(_?address)?|mail|phone(_?number)?|mobile(_?number)?|telephone|tel|account|user_?name|login|identifier)$/i;

        // 1) Embedded page JSON.
        try {
          var scripts = document.querySelectorAll(
            '#__NEXT_DATA__, script[type="application/json"]'
          );
          for (var s = 0; s < scripts.length && s < 10; s++) {
            var raw = scripts[s].textContent || "";
            if (!raw || raw.length > 2000000) continue;
            try {
              var hit = walkJSON(JSON.parse(raw), function (key) {
                return KEY_HINT.test(key);
              });
              if (hit) return done(hit.identity, hit.kind, "embedded");
            } catch (e) {}
          }
        } catch (e) {}

        // 2) Web storage, full scan. Conversation/draft-shaped keys
        // are excluded so an email typed in chat is never harvested;
        // a whole-value email is distinctive enough on any other key,
        // a bare phone only on identity-hinted keys.
        var stores = [];
        try { stores.push(window.localStorage); } catch (e) {}
        try { stores.push(window.sessionStorage); } catch (e) {}
        var BAD_KEY = /(chat|thread|message|draft|compose|conversation|prompt|history|search|cache|analytics|telemetry|transcript)/i;
        var HINT_KEY = /(user|account|profile|auth|session|identity|viewer|current|email|phone|mobile|login)/i;
        for (var t = 0; t < stores.length && t < 10; t++) {
          try {
            var store = stores[t];
            if (!store) continue;
            var count = Math.min(store.length || 0, 300);
            for (var i = 0; i < Math.min(count, 500); i++) {
              var key = store.key(i);
              if (!key || BAD_KEY.test(key)) continue;
              var value = store.getItem(key);
              if (!value || value.length > 200000) continue;
              var directEmail = cleanEmail(value);
              if (directEmail) return done(directEmail, "email", "storage");
              if (HINT_KEY.test(key)) {
                var directPhone = cleanPhone(value);
                if (directPhone) return done(directPhone, "phone", "storage");
              }
              try {
                var hit2 = walkJSON(JSON.parse(value), function (key) {
                  return KEY_HINT.test(key);
                });
                if (hit2) return done(hit2.identity, hit2.kind, "storage");
              } catch (e) {}
            }
          } catch (e) {}
        }

        // 3) Visible text in account-ish areas only (header, nav,
        // menus, dialogs, profile/settings regions). The conversation
        // body is never scanned, so an email mentioned in chat cannot
        // be mistaken for the account identity.
        var areas = [];
        try {
          var nodes = document.querySelectorAll(
            'header, nav, aside, [role="navigation"], [role="menu"], ' +
            '[role="dialog"], [role="banner"], ' +
            '[data-testid*="account" i], [data-testid*="profile" i], ' +
            '[data-testid*="user" i], [data-testid*="settings" i], ' +
            '[class*="account" i], [class*="profile" i], ' +
            '[class*="user-menu" i], [class*="usermenu" i], ' +
            '[class*="sidebar" i], [class*="drawer" i]'
          );
          var seenAreas = new Set();
          for (var a = 0; a < nodes.length && areas.length < 60; a++) {
            var node = nodes[a];
            if (seenAreas.has(node)) continue;
            seenAreas.add(node);
            if (node.closest('[data-message-item], [data-testid*="message" i]')) continue;
            areas.push(node);
          }
        } catch (e) {}

        var emailCounts = {};
        var emailOrder = [];
        var phoneCounts = {};
        var phoneOrder = [];
        var scanned = 0;
        function tally(map, order, value) {
          if (!map[value]) { map[value] = 0; order.push(value); }
          map[value] += 1;
        }
        function scanText(text) {
          if (!text || scanned > 30000) return;
          scanned += text.length;
          var emails = text.match(EMAIL_SCAN) || [];
          for (var i = 0; i < emails.length && i < 200; i++) {
            var email = cleanEmail(emails[i]);
            if (email) tally(emailCounts, emailOrder, email);
          }
          var phonePattern = /(?:\\+86[\\s-]?|86[\\s-]?)?1[3-9]\\d(?:[\\s-]?\\d){8}|\\+\\d{1,3}[\\s-]?\\(?\\d{2,4}\\)?(?:[\\s-]?\\d{3,4}){2,3}/g;
          var match;
          while ((match = phonePattern.exec(text)) !== null) {
            var before = match.index > 0 ? text.charAt(match.index - 1) : "";
            var after = text.charAt(match.index + match[0].length) || "";
            if (/\\d/.test(before) || /\\d/.test(after)) continue;
            var phone = cleanPhone(match[0]);
            if (phone) tally(phoneCounts, phoneOrder, phone);
          }
        }
        for (var b = 0; b < areas.length && b < 500; b++) {
          try {
            var area = areas[b];
            scanText((area.innerText || "").substring(0, 8000));
            var labelled = area.querySelectorAll("[aria-label], [title], a[href^='mailto:']");
            for (var c = 0; c < labelled.length && c < 80; c++) {
              var el = labelled[c];
              scanText(el.getAttribute("aria-label") || "");
              scanText(el.getAttribute("title") || "");
              var href = el.getAttribute("href") || "";
              if (href.indexOf("mailto:") === 0) {
                scanText(decodeURIComponent(href.substring(7).split("?")[0]));
              }
            }
          } catch (e) {}
        }
        function mostFrequent(map, order) {
          var best = null;
          for (var i = 0; i < order.length && i < 500; i++) {
            if (!best || map[order[i]] > map[best]) best = order[i];
          }
          return best;
        }
        var bestEmail = mostFrequent(emailCounts, emailOrder);
        if (bestEmail) return done(bestEmail, "email", "dom");
        var bestPhone = mostFrequent(phoneCounts, phoneOrder);
        if (bestPhone) return done(bestPhone, "phone", "dom");

        // 4) Full-page visible text, last resort. Message containers,
        // editors and form fields are skipped; an identity is only
        // adopted when exactly one distinct value exists outside
        // those areas, so chat content cannot win by frequency.
        try {
          var fullEmails = {};
          var fullEmailOrder = [];
          var fullPhones = {};
          var fullPhoneOrder = [];
          var walker = document.createTreeWalker(
            document.body, NodeFilter.SHOW_TEXT, null
          );
          var nodeCount = 0;
          var charCount = 0;
          var textNode;
          while ((textNode = walker.nextNode()) !== null) {
            nodeCount += 1;
            if (nodeCount > 4000 || charCount > 60000) break;
            var parent = textNode.parentElement;
            if (!parent) continue;
            var tag = parent.tagName;
            if (tag === "SCRIPT" || tag === "STYLE" || tag === "TEXTAREA"
                || tag === "INPUT" || tag === "NOSCRIPT") continue;
            if (parent.closest(
              '[data-message-item], [data-testid*="message" i], ' +
              '[contenteditable="true"], [role="log"], article'
            )) continue;
            var text = textNode.nodeValue || "";
            if (!text.trim()) continue;
            charCount += text.length;
            var found = text.match(EMAIL_SCAN) || [];
            for (var f = 0; f < found.length && f < 500; f++) {
              var cleaned = cleanEmail(found[f]);
              if (cleaned) tally(fullEmails, fullEmailOrder, cleaned);
            }
            var phoneScan = /(?:\\+86[\\s-]?|86[\\s-]?)?1[3-9]\\d(?:[\\s-]?\\d){8}/g;
            var pm;
            while ((pm = phoneScan.exec(text)) !== null) {
              var b = pm.index > 0 ? text.charAt(pm.index - 1) : "";
              var a = text.charAt(pm.index + pm[0].length) || "";
              if (/\\d/.test(b) || /\\d/.test(a)) continue;
              var cleanedPhone = cleanPhone(pm[0]);
              if (cleanedPhone) tally(fullPhones, fullPhoneOrder, cleanedPhone);
            }
          }
          if (fullEmailOrder.length === 1) {
            return done(fullEmailOrder[0], "email", "dom-full");
          }
          if (fullPhoneOrder.length === 1) {
            return done(fullPhoneOrder[0], "phone", "dom-full");
          }
        } catch (e) {}
      } catch (e) {}
      return "{}";
    })();
    """

    /// Shared page-side helpers for the settings-page fetch route,
    /// the IndexedDB route, and diagnostics. Kept as one clean-room
    /// script fragment so the probe and the diagnostic report scan
    /// exactly the same way. The `ml`-prefixed names alias the
    /// shared identityCleanHelperScript cleaners (63); the
    /// diagnostic script takes cleanEmail / cleanPhone /
    /// identityFromValue / walkJSON from this same fragment
    /// instead of carrying a second copy. Defines:
    /// - `mlFetchSettingsPages()` -> {identity, kind, pages[]}
    /// - `mlScanIndexedDB()` -> {identity, kind, databases[], sampled}
    /// Neither ever returns cookie values, tokens, or record
    /// contents beyond a matched identity candidate.
    private static let identityExtendedProbeHelperScript = """
    \(identityCleanHelperScript)
    var mlCleanEmail = cleanEmail;
    var mlCleanPhone = cleanPhone;
    var mlIdentityFromValue = identityFromValue;
    function mlNewTextSink() {
      return {
        emailHits: 0, phoneHits: 0, hints: [],
        candidates: [], byValue: {}
      };
    }
    function mlRecordTextCandidate(sink, identity, kind, score, hint, strong) {
      var entry = sink.byValue[identity];
      if (!entry) {
        entry = {
          v: identity, kind: kind, score: 0, count: 0,
          hint: false, strong: false
        };
        sink.byValue[identity] = entry;
        sink.candidates.push(entry);
      }
      entry.count += 1;
      if (score > entry.score) entry.score = score;
      if (hint) entry.hint = true;
      if (strong) entry.strong = true;
    }
    // Same adoption rule as the RSC scan: an identity key hint in
    // the ±120 characters around the match is mandatory, a key-like
    // prefix ("email": / \\"email\\":) scores highest.
    function mlScanIdentityText(text, baseScore, sink) {
      if (!text) return;
      var contextHint = /(e-?mail|phone|mobile|telephone|user|account|profile|viewer|identity|login)/i;
      var strongKey = /\\\\?"(e-?mail(_?address)?|phone(_?number)?|mobile(_?number)?|telephone|user_?name|login|account|identifier)\\\\?"\\s*[:=]\\s*\\\\?"?\\s*$/i;
      var emailPattern = /[A-Za-z0-9._%+-]+@[A-Za-z0-9.-]+\\.[A-Za-z]{2,}/g;
      var phoneScan = /(?:\\+86[\\s-]?|86[\\s-]?)?1[3-9]\\d(?:[\\s-]?\\d){8}|\\+\\d{8,15}/g;
      var match;
      var guard = 0;
      // Scan windows around "@" instead of running the email regex
      // over the whole blob: a 370KB SPA shell full of long
      // alphanumeric runs would otherwise backtrack badly.
      var atIndex = text.indexOf("@");
      while (atIndex !== -1) {
        guard += 1;
        if (guard > 3000) break;
        var windowStart = Math.max(0, atIndex - 128);
        var windowText = text.substring(
          windowStart, Math.min(text.length, atIndex + 128)
        );
        var currentAt = atIndex;
        atIndex = text.indexOf("@", atIndex + 1);
        // Pick the match that contains this "@", not a neighbour's.
        match = null;
        var matchIndex = -1;
        emailPattern.lastIndex = 0;
        var windowMatch;
        while ((windowMatch = emailPattern.exec(windowText)) !== null) {
          var candidateIndex = windowStart + windowMatch.index;
          if (currentAt >= candidateIndex
              && currentAt < candidateIndex + windowMatch[0].length) {
            match = windowMatch;
            matchIndex = candidateIndex;
            break;
          }
        }
        if (!match) continue;
        var email = mlCleanEmail(match[0]);
        if (!email) continue;
        sink.emailHits += 1;
        var from = Math.max(0, matchIndex - 120);
        var to = Math.min(text.length, matchIndex + match[0].length + 120);
        var hintMatch = contextHint.exec(text.substring(from, to));
        if (!hintMatch) continue;
        var word = hintMatch[1].toLowerCase();
        if (sink.hints.indexOf(word) === -1 && sink.hints.length < 12) {
          sink.hints.push(word);
        }
        var prefix = text.substring(Math.max(0, matchIndex - 64), matchIndex);
        var strong = strongKey.test(prefix);
        mlRecordTextCandidate(
          sink, email, "email",
          baseScore + 2 + (strong ? 4 : 0), true, strong
        );
      }
      guard = 0;
      while (/\\d/.test(text) && (match = phoneScan.exec(text)) !== null) {
        guard += 1;
        if (guard > 3000) break;
        var before = match.index > 0 ? text.charAt(match.index - 1) : "";
        var after = text.charAt(match.index + match[0].length) || "";
        if (/\\d/.test(before) || /\\d/.test(after)) continue;
        var phone = mlCleanPhone(match[0]);
        if (!phone) continue;
        sink.phoneHits += 1;
        var pFrom = Math.max(0, match.index - 120);
        var pTo = Math.min(text.length, match.index + match[0].length + 120);
        if (!contextHint.test(text.substring(pFrom, pTo))) continue;
        var pPrefix = text.substring(Math.max(0, match.index - 64), match.index);
        var pStrong = strongKey.test(pPrefix);
        mlRecordTextCandidate(
          sink, phone, "phone",
          baseScore + 2 + (pStrong ? 4 : 0), true, pStrong
        );
      }
    }
    function mlBestTextCandidate(sink) {
      var best = null;
      var runnerUpScore = -1;
      for (var i = 0; i < sink.candidates.length && i < 500; i++) {
        var entry = sink.candidates[i];
        if (!best || entry.score > best.score
            || (entry.score === best.score && entry.count > best.count)) {
          if (best && best.score > runnerUpScore) runnerUpScore = best.score;
          best = entry;
        } else if (entry.score > runnerUpScore) {
          runnerUpScore = entry.score;
        }
      }
      // Strong-key hits win outright; hint-only hits must be
      // unambiguous, mirroring the RSC route.
      if (best && (best.score >= 8 || runnerUpScore < best.score)) {
        return { identity: best.v, kind: best.kind };
      }
      return null;
    }
    // Settings/account pages fetched in page context. The home page
    // exposes no identity anywhere, but a settings document (or its
    // embedded payload) usually names the account email. SPA shells
    // are scanned too and simply miss. Login redirects and non-OK
    // responses are skipped silently.
    async function mlFetchSettingsPages() {
      var paths = [
        "/settings", "/settings/account", "/settings/profile",
        "/account", "/profile", "/settings/general"
      ];
      var sink = mlNewTextSink();
      var pages = [];
      for (var p = 0; p < paths.length && p < 200; p++) {
        var entry = {
          path: paths[p], status: 0, size: 0, type: "none",
          finalPath: "", emailHits: 0, phoneHits: 0,
          hints: [], candidates: [], skipped: ""
        };
        var timer = null;
        try {
          var controller = new AbortController();
          timer = setTimeout(function () { controller.abort(); }, 2500);
          var response = await fetch(paths[p], {
            method: "GET",
            credentials: "include",
            headers: { "Accept": "text/html,application/xhtml+xml" },
            signal: controller.signal
          });
          entry.status = response.status;
          var contentType = "";
          try {
            contentType = String(
              response.headers.get("content-type") || ""
            ).toLowerCase();
          } catch (err) {}
          if (contentType.indexOf("html") !== -1) entry.type = "html";
          else if (contentType.indexOf("json") !== -1) entry.type = "json";
          else if (contentType.indexOf("text") !== -1) entry.type = "text";
          else if (contentType) entry.type = "other";
          try {
            entry.finalPath = new URL(response.url).pathname || "";
          } catch (err) {}
          if (!response.ok) {
            entry.skipped = "http-" + response.status;
          } else if (/(^|\\/)(login|log-in|signin|sign-in|auth)(\\/|$)/i.test(entry.finalPath)) {
            entry.skipped = "login-redirect";
          } else if (entry.type === "other") {
            entry.skipped = "non-text";
          } else {
            var body = await response.text();
            entry.size = body ? body.length : 0;
            var pageSink = mlNewTextSink();
            mlScanIdentityText(
              body ? body.substring(0, 1200000) : "", 2, pageSink
            );
            entry.emailHits = pageSink.emailHits;
            entry.phoneHits = pageSink.phoneHits;
            entry.hints = pageSink.hints;
            entry.candidates = pageSink.candidates;
            for (var c = 0; c < pageSink.candidates.length && c < 500; c++) {
              var candidate = pageSink.candidates[c];
              mlRecordTextCandidate(
                sink, candidate.v, candidate.kind,
                candidate.score, candidate.hint, candidate.strong
              );
              sink.byValue[candidate.v].count += candidate.count - 1;
            }
            sink.emailHits += pageSink.emailHits;
            sink.phoneHits += pageSink.phoneHits;
          }
        } catch (err) {
          entry.skipped = entry.skipped || "error";
        }
        if (timer !== null) clearTimeout(timer);
        pages.push(entry);
      }
      var best = mlBestTextCandidate(sink);
      return {
        identity: best ? best.identity : null,
        kind: best ? best.kind : null,
        pages: pages
      };
    }
    function mlWithTimeout(promise, ms, fallback) {
      return Promise.race([
        Promise.resolve(promise).catch(function () { return fallback; }),
        new Promise(function (resolve) {
          setTimeout(function () { resolve(fallback); }, ms);
        })
      ]);
    }
    // Bounded walk of one IndexedDB record. Only identity-shaped
    // keys are read, so conversation records that happen to be
    // sampled never leak chat content into the result.
    function mlIdentityInRecord(root) {
      var strictKey = /^(e-?mail(_?address)?|mail|phone(_?number)?|mobile(_?number)?|telephone|tel|account|user_?name|login|identifier)$/i;
      var broadKey = /(user|account|profile|auth|session|identity|viewer|current|settings)/i;
      var skipKey = /(verified|count|token|password|secret|uuid|_id$|^id$)/i;
      var budget = 20000;
      var seen = (typeof WeakSet === "function") ? new WeakSet() : null;
      var stack = [{ value: root, depth: 0, key: "" }];
      while (stack.length > 0 && budget > 0) {
        var item = stack.pop();
        budget -= 1;
        var value = item.value;
        if (typeof value === "string") {
          if (item.key && strictKey.test(item.key) && !skipKey.test(item.key)) {
            var direct = mlIdentityFromValue(value);
            if (direct) return direct;
          }
          var trimmed = value.trim();
          if (trimmed.length > 1 && trimmed.length <= 200000
              && (trimmed.charAt(0) === "{" || trimmed.charAt(0) === "[")
              && (!item.key || broadKey.test(item.key))) {
            try {
              stack.push({
                value: JSON.parse(trimmed), depth: item.depth + 1, key: ""
              });
            } catch (err) {}
          }
          continue;
        }
        if (!value || typeof value !== "object" || item.depth > 10) continue;
        var tag = Object.prototype.toString.call(value);
        if (tag === "[object Date]" || tag === "[object Blob]"
            || tag === "[object ArrayBuffer]"
            || tag === "[object Uint8Array]") continue;
        if (seen) {
          if (seen.has(value)) continue;
          seen.add(value);
        }
        if (Array.isArray(value)) {
          var limit = Math.min(value.length, 200);
          for (var i = limit - 1; i >= 0; i--) {
            stack.push({ value: value[i], depth: item.depth + 1, key: item.key });
          }
          continue;
        }
        var keys;
        try { keys = Object.keys(value).slice(0, 300); } catch (err) { continue; }
        for (var k = Math.min(keys.length, 1000) - 1; k >= 0; k--) {
          var key = keys[k];
          var child;
          try { child = value[key]; } catch (err) { continue; }
          if (typeof child === "string" && strictKey.test(key)
              && !skipKey.test(key)) {
            var found = mlIdentityFromValue(child);
            if (found) return found;
          }
          if (child && (typeof child === "object" || typeof child === "string")) {
            stack.push({ value: child, depth: item.depth + 1, key: key });
          }
        }
      }
      return null;
    }
    function mlOpenIndexedDB(name) {
      return new Promise(function (resolve) {
        var settled = false;
        function finish(db) {
          if (settled) {
            if (db) { try { db.close(); } catch (err) {} }
            return;
          }
          settled = true;
          resolve(db || null);
        }
        try {
          var request = indexedDB.open(name);
          // The database came from databases(), so an upgrade means
          // it vanished in between; abort instead of creating one.
          request.onupgradeneeded = function (event) {
            try { event.target.transaction.abort(); } catch (err) {}
            finish(null);
          };
          request.onsuccess = function () { finish(request.result); };
          request.onerror = function () { finish(null); };
          request.onblocked = function () { finish(null); };
        } catch (err) {
          finish(null);
        }
        setTimeout(function () { finish(null); }, 1200);
      });
    }
    function mlSampleIndexedDBStore(db, storeName, deadline) {
      return new Promise(function (resolve) {
        var sampled = 0;
        var settled = false;
        function finish(identity) {
          if (settled) return;
          settled = true;
          resolve({ sampled: sampled, identity: identity || null });
        }
        try {
          var transaction = db.transaction(storeName, "readonly");
          var store = transaction.objectStore(storeName);
          var request = store.openCursor();
          request.onsuccess = function () {
            if (settled) return;
            try {
              var cursor = request.result;
              if (!cursor || sampled >= 20 || Date.now() > deadline) {
                finish(null);
                return;
              }
              sampled += 1;
              var hit = mlIdentityInRecord(cursor.value);
              if (hit) {
                finish(hit);
                return;
              }
              cursor.continue();
            } catch (err) {
              finish(null);
            }
          };
          request.onerror = function () { finish(null); };
        } catch (err) {
          finish(null);
        }
        setTimeout(function () { finish(null); }, 900);
      });
    }
    // IndexedDB: list databases, sample up to 20 records per object
    // store (conversation-shaped stores are listed but not sampled),
    // identity-shaped keys only. Fully bounded and fail-silent.
    async function mlScanIndexedDB() {
      var result = {
        available: false, identity: null, kind: null,
        sampled: 0, databases: []
      };
      try {
        if (!window.indexedDB
            || typeof indexedDB.databases !== "function") {
          return result;
        }
        result.available = true;
        var deadline = Date.now() + 4500;
        var infos = [];
        try {
          infos = await mlWithTimeout(indexedDB.databases(), 1200, []);
        } catch (err) {
          infos = [];
        }
        if (!Array.isArray(infos)) infos = [];
        var badStore = /(chat|thread|message|draft|compose|conversation|prompt|history|search|cache|analytics|telemetry|transcript)/i;
        var count = Math.min(infos.length, 20);
        for (var d = 0; d < count; d++) {
          if (Date.now() > deadline) break;
          var name = infos[d] && infos[d].name;
          if (typeof name !== "string" || !name) continue;
          var entry = {
            name: name.substring(0, 120), stores: [],
            skippedStores: [], sampled: 0, identity: null
          };
          var db = await mlOpenIndexedDB(name);
          if (!db) {
            result.databases.push(entry);
            continue;
          }
          try {
            var storeNames = [];
            try {
              storeNames = Array.prototype.slice.call(
                db.objectStoreNames || []
              ).slice(0, 30);
            } catch (err) {}
            entry.stores = storeNames.map(function (storeName) {
              return String(storeName).substring(0, 120);
            });
            for (var s = 0; s < storeNames.length && s < 100; s++) {
              if (Date.now() > deadline || result.sampled >= 400) break;
              var storeName = String(storeNames[s]);
              if (badStore.test(storeName)) {
                entry.skippedStores.push(storeName.substring(0, 120));
                continue;
              }
              var sample = await mlSampleIndexedDBStore(
                db, storeName, deadline
              );
              entry.sampled += sample.sampled;
              result.sampled += sample.sampled;
              if (sample.identity) {
                entry.identity = sample.identity.identity;
                result.identity = sample.identity.identity;
                result.kind = sample.identity.kind;
                break;
              }
            }
          } catch (err) {}
          try { db.close(); } catch (err) {}
          result.databases.push(entry);
          if (result.identity) break;
        }
      } catch (err) {}
      return result;
    }
    """

    /// Same-origin session/account endpoints, tried in page context
    /// (cookies ride along) when cookie/embedded/storage/DOM probes
    /// miss. GET only, one round, short per-request timeout, silent
    /// failure. Async body for callAsyncJavaScript; returns the same
    /// JSON string shape as identityProbeScript.
    static let identityFetchProbeScript = """
    if (!/(^|\\.)muse\\.ai$/i.test(location.hostname)) return "{}";
    \(identityCleanHelperScript)
    var KEY_HINT = /(e-?mail|phone|mobile|telephone|user_?name|login|account|identifier)/i;
    var KEY_SKIP = /(verified|count|token|password|secret|uuid|_id$|^id$)/i;
    var endpoints = [
      "/api/auth/session", "/api/session", "/api/me", "/api/user",
      "/api/account", "/api/profile", "/api/auth/me", "/api/users/me",
      "/api/auth/user", "/api/account/me", "/api/users/current",
      "/api/viewer", "/api/whoami", "/api/identity", "/api/settings",
      "/api/subscription", "/api/billing", "/api/auth/whoami"
    ];
    for (var e = 0; e < endpoints.length && e < 50; e++) {
      try {
        var controller = new AbortController();
        var timer = setTimeout(function () { controller.abort(); }, 1500);
        var response = await fetch(endpoints[e], {
          method: "GET",
          credentials: "include",
          headers: { "Accept": "application/json" },
          signal: controller.signal
        });
        clearTimeout(timer);
        if (!response.ok) continue;
        // SPA fallbacks answer unknown /api paths with the HTML
        // shell and HTTP 200; only a JSON content type can carry an
        // account object, everything else is not a hit.
        var contentType = "";
        try {
          contentType = String(
            response.headers.get("content-type") || ""
          ).toLowerCase();
        } catch (err) {}
        if (contentType.indexOf("json") === -1) continue;
        var text = await response.text();
        if (!text || text.length > 200000) continue;
        var hit = walkJSON(JSON.parse(text), function (key) {
        return !KEY_SKIP.test(key)
          && (KEY_HINT.test(key) || key === "sub");
      });
        if (hit) {
          return JSON.stringify({
            identity: hit.identity, kind: hit.kind, source: "api"
          });
        }
      } catch (err) {}
    }
    return "{}";
    """

    /// Settings/account pages fetched in page context (see
    /// `mlFetchSettingsPages`): the home page exposes no identity,
    /// but a settings document usually names the account email.
    /// Async body for callAsyncJavaScript; same return shape as
    /// identityProbeScript, source "settings".
    static let identitySettingsProbeScript =
        identityExtendedProbeHelperScript + """
        if (!/(^|\\.)muse\\.ai$/i.test(location.hostname)) return "{}";
        try {
          var settings = await mlFetchSettingsPages();
          if (settings.identity) {
            return JSON.stringify({
              identity: settings.identity, kind: settings.kind,
              source: "settings"
            });
          }
        } catch (err) {}
        return "{}";
        """

    /// IndexedDB sampling (see `mlScanIndexedDB`): identity-shaped
    /// keys in sampled records only, conversation-shaped stores
    /// skipped. Async body for callAsyncJavaScript; same return
    /// shape as identityProbeScript, source "indexeddb".
    static let identityIndexedDBProbeScript =
        identityExtendedProbeHelperScript + """
        if (!/(^|\\.)muse\\.ai$/i.test(location.hostname)) return "{}";
        try {
          var idb = await mlScanIndexedDB();
          if (idb.identity) {
            return JSON.stringify({
              identity: idb.identity, kind: idb.kind,
              source: "indexeddb"
            });
          }
        } catch (err) {}
        return "{}";
        """

    /// Deep Meta page scan for the visible page and hidden fallback web
    /// view. On device the visible-DOM scan missed on
    /// www.meta.com/accountscenter (locale-redirected to
    /// /sg/accountscenter) even though the email is displayed on
    /// the Meta Account page — hydration likely lagged the scan,
    /// or the email rides in page JSON/scripts before it reaches
    /// visible DOM. So this scan also covers script-tag text and
    /// the whole HTML source, with the RSC route's context-hint /
    /// strong-key scoring; on an account-center page adoption is
    /// relaxed: a single distinct cleaned email anywhere wins.
    /// Runs on any *.meta.com subdomain (incl. auth.meta.com)
    /// plus the facebook/instagram accounts-center hosts.
    /// Always returns stats (htmlSize / emailHits / phoneHits /
    /// candidate count + values) alongside any identity, for
    /// diagnostics.
    static let identityMetaAccountDeepProbeScript = """
    (function () {
      var stats = {
        htmlSize: 0, emailHits: 0, phoneHits: 0, candidates: 0,
        candidateValues: []
      };
      function done(identity, kind) {
        return JSON.stringify({
          identity: identity, kind: kind, source: "meta-account-deep",
          htmlSize: stats.htmlSize, emailHits: stats.emailHits,
          phoneHits: stats.phoneHits, candidates: stats.candidates,
          candidateValues: stats.candidateValues
        });
      }
      function miss() {
        return JSON.stringify({
          source: "meta-account-deep",
          htmlSize: stats.htmlSize, emailHits: stats.emailHits,
          phoneHits: stats.phoneHits, candidates: stats.candidates,
          candidateValues: stats.candidateValues
        });
      }
      try {
        var host = (location.hostname || "").toLowerCase();
        var isAccountCenter = /(^|\\.)meta\\.com$/i.test(host)
          || /(^|\\.)accountscenter\\.(facebook|instagram)\\.com$/i.test(host);
        if (!isAccountCenter) return miss();

        var EMAIL_SCAN = /[A-Za-z0-9._%+-]+@[A-Za-z0-9.-]+\\.[A-Za-z]{2,}/g;
        var PHONE_SCAN = /(?:\\+86[\\s-]?|86[\\s-]?)?1[3-9]\\d(?:[\\s-]?\\d){8}|\\+\\d{8,15}/g;
        var CONTEXT = /(e-?mail|meta account|accounts? cent(er|re)|profile|account|邮箱|账号|帐户|账户|个人资料|个人主页)/i;
        var STRONG_KEY = /\\\\?"(e-?mail(_?address)?|phone(_?number)?|mobile(_?number)?|telephone|user_?name|login|account|identifier)\\\\?"\\s*[:=]\\s*\\\\?"?\\s*$/i;

        \(identityCleanHelperScript)

        var candidates = {};
        var candidateOrder = [];
        var emailOrder = [];
        function consider(identity, kind, score) {
          var entry = candidates[identity];
          if (!entry) {
            entry = { identity: identity, kind: kind, score: 0, count: 0 };
            candidates[identity] = entry;
            candidateOrder.push(identity);
            if (kind === "email") emailOrder.push(identity);
          }
          entry.count += 1;
          if (score > entry.score) entry.score = score;
        }

        // Visible-DOM text (areas / body / labels), as in the
        // plain Meta DOM probe: context nearby raises the score.
        function scanVisible(text, baseScore) {
          if (!text) return;
          var capped = text.substring(0, 100000);
          var hasContext = CONTEXT.test(capped);
          var match;
          var guard = 0;
          EMAIL_SCAN.lastIndex = 0;
          while ((match = EMAIL_SCAN.exec(capped)) !== null) {
            guard += 1;
            if (guard > 500) break;
            var email = cleanEmail(match[0]);
            if (!email) continue;
            var from = Math.max(0, match.index - 160);
            var to = Math.min(capped.length, match.index + match[0].length + 160);
            var nearContext = CONTEXT.test(capped.substring(from, to));
            consider(
              email, "email",
              baseScore + (nearContext ? 4 : (hasContext ? 1 : 0))
            );
          }
          guard = 0;
          PHONE_SCAN.lastIndex = 0;
          while ((match = PHONE_SCAN.exec(capped)) !== null) {
            guard += 1;
            if (guard > 500) break;
            var before = match.index > 0 ? capped.charAt(match.index - 1) : "";
            var after = capped.charAt(match.index + match[0].length) || "";
            if (/\\d/.test(before) || /\\d/.test(after)) continue;
            var phone = cleanPhone(match[0]);
            if (!phone) continue;
            var pFrom = Math.max(0, match.index - 160);
            var pTo = Math.min(capped.length, match.index + match[0].length + 160);
            if (!CONTEXT.test(capped.substring(pFrom, pTo))) continue;
            consider(phone, "phone", baseScore + 4);
          }
        }

        // Page-source text (script tags / whole HTML): every
        // cleaned email is recorded (the unique-email rule below
        // decides), context hints and key-like prefixes score.
        // Phones still require a context hint — bare digit runs in
        // source are usually IDs.
        function scanSource(text, baseScore) {
          if (!text) return;
          var match;
          var guard = 0;
          EMAIL_SCAN.lastIndex = 0;
          while ((match = EMAIL_SCAN.exec(text)) !== null) {
            guard += 1;
            if (guard > 3000) break;
            var email = cleanEmail(match[0]);
            if (!email) continue;
            stats.emailHits += 1;
            var from = Math.max(0, match.index - 120);
            var to = Math.min(text.length, match.index + match[0].length + 120);
            var score = 0;
            if (CONTEXT.test(text.substring(from, to))) {
              score = baseScore + 2;
              var prefix = text.substring(
                Math.max(0, match.index - 64), match.index
              );
              if (STRONG_KEY.test(prefix)) score += 4;
            }
            consider(email, "email", score);
          }
          guard = 0;
          PHONE_SCAN.lastIndex = 0;
          while ((match = PHONE_SCAN.exec(text)) !== null) {
            guard += 1;
            if (guard > 3000) break;
            var before = match.index > 0 ? text.charAt(match.index - 1) : "";
            var after = text.charAt(match.index + match[0].length) || "";
            if (/\\d/.test(before) || /\\d/.test(after)) continue;
            var phone = cleanPhone(match[0]);
            if (!phone) continue;
            var pFrom = Math.max(0, match.index - 120);
            var pTo = Math.min(text.length, match.index + match[0].length + 120);
            if (!CONTEXT.test(text.substring(pFrom, pTo))) continue;
            stats.phoneHits += 1;
            var pScore = baseScore + 2;
            var pPrefix = text.substring(
              Math.max(0, match.index - 64), match.index
            );
            if (STRONG_KEY.test(pPrefix)) pScore += 4;
            consider(phone, "phone", pScore);
          }
        }

        try {
          var areas = document.querySelectorAll(
            'header, nav, aside, main, [role="main"], [role="dialog"], ' +
            '[data-testid*="account" i], [data-testid*="profile" i], ' +
            '[class*="account" i], [class*="profile" i]'
          );
          for (var a = 0; a < areas.length && a < 40; a++) {
            scanVisible(areas[a].innerText || "", 3);
          }
        } catch (e) {}
        try {
          scanVisible(document.body ? (document.body.innerText || "") : "", 1);
        } catch (e) {}
        try {
          var labelled = document.querySelectorAll(
            "[aria-label], [title], a[href^='mailto:'], input"
          );
          for (var i = 0; i < labelled.length && i < 300; i++) {
            var el = labelled[i];
            scanVisible(el.getAttribute("aria-label") || "", 3);
            scanVisible(el.getAttribute("title") || "", 3);
            var href = el.getAttribute("href") || "";
            if (href.indexOf("mailto:") === 0) {
              try {
                scanVisible(decodeURIComponent(href.substring(7).split("?")[0]), 5);
              } catch (e) {}
            }
            if (el.tagName === "INPUT") {
              scanVisible(el.value || "", 5);
              scanVisible(el.getAttribute("placeholder") || "", 2);
            }
          }
        } catch (e) {}

        try {
          var scriptNodes = document.querySelectorAll("script");
          var totalBudget = 1500000;
          var collected = 0;
          for (var s = 0; s < scriptNodes.length && s < 200 && collected < totalBudget; s++) {
            var raw = scriptNodes[s].textContent || "";
            if (!raw) continue;
            var capped = raw.length > 1000000 ? raw.substring(0, 1000000) : raw;
            if (collected + capped.length > totalBudget) {
              capped = capped.substring(0, totalBudget - collected);
            }
            collected += capped.length;
            scanSource(capped, 2);
          }
        } catch (e) {}
        try {
          var html = document.documentElement
            ? (document.documentElement.outerHTML || "") : "";
          stats.htmlSize = html.length;
          if (html.length > 1500000) html = html.substring(0, 1500000);
          scanSource(html, 1);
        } catch (e) {}

        stats.candidates = candidateOrder.length;
        stats.candidateValues = candidateOrder.slice(0, 12);
        // Relaxed account-center adoption: one distinct cleaned
        // email on the page is the account email.
        if (emailOrder.length === 1) {
          return done(emailOrder[0], "email");
        }
        var best = null;
        var runnerUpScore = -1;
        for (var j = 0; j < candidateOrder.length && j < 500; j++) {
          var entry = candidates[candidateOrder[j]];
          if (!best || entry.score > best.score
              || (entry.score === best.score && entry.count > best.count)) {
            if (best && best.score > runnerUpScore) runnerUpScore = best.score;
            best = entry;
          } else if (entry.score > runnerUpScore) {
            runnerUpScore = entry.score;
          }
        }
        if (best && (best.score >= 7
            || (best.score >= 5 && runnerUpScore < best.score))) {
          return done(best.identity, best.kind);
        }
      } catch (e) {}
      return miss();
    })();
    """

    /// One cautious entry click inside the hidden Meta fallback
    /// page: if the accounts-center landing page is only entry
    /// cards, open the obvious account/profile entry once, then
    /// the caller keeps polling the deep scan. Only visible
    /// links/buttons whose text or label names account/profile/
    /// email are eligible; anything destructive or session-ending
    /// (delete / remove / log out / deactivate / ...) is excluded,
    /// as are links leaving Meta hosts. Returns
    /// {"clicked":bool,"path":"/..."|""} — no page text.
    static let identityMetaAccountEntryClickScript = """
    (function () {
      function result(clicked, path) {
        return JSON.stringify({ clicked: clicked, path: path || "" });
      }
      try {
        var host = (location.hostname || "").toLowerCase();
        var isAccountCenter = /(^|\\.)meta\\.com$/i.test(host)
          || /(^|\\.)accountscenter\\.(facebook|instagram)\\.com$/i.test(host);
        if (!isAccountCenter) return result(false, "");

        var WANTED = /(meta account|accounts? cent(er|re)|view account|manage account|profile|account|e-?mail|个人资料|个人主页|账号中心|查看账号|账户|账号|邮箱)/i;
        var DANGER = /(delete|remove|log ?out|sign ?out|deactivate|disable|close account|删除|移除|退出|注销|停用|关闭账号|解除)/i;
        var nodes = document.querySelectorAll(
          'a[href], button, [role="button"], [role="link"]'
        );
        var best = null;
        var bestScore = -1;
        var bestPath = "";
        for (var i = 0; i < nodes.length && i < 600; i++) {
          var el = nodes[i];
          var text = (
            (el.innerText || "") + " " +
            (el.getAttribute("aria-label") || "") + " " +
            (el.getAttribute("title") || "")
          ).replace(/\\s+/g, " ").trim();
          if (!text || text.length > 160) continue;
          if (DANGER.test(text)) continue;
          if (!WANTED.test(text)) continue;
          var rect = el.getBoundingClientRect
            ? el.getBoundingClientRect() : null;
          if (!rect || rect.width < 8 || rect.height < 8) continue;
          var href = el.getAttribute("href") || "";
          var path = "";
          var score = 0;
          if (href && href.indexOf("javascript:") !== 0) {
            try {
              var url = new URL(href, location.href);
              var linkHost = (url.hostname || "").toLowerCase();
              var staysOnMeta = /(^|\\.)meta\\.com$/i.test(linkHost)
                || /(^|\\.)accountscenter\\.(facebook|instagram)\\.com$/i.test(linkHost);
              if (!staysOnMeta) continue;
              path = url.pathname || "";
              if (/accountscent(er|re)/i.test(path)) score += 3;
              if (/profile/i.test(path)) score += 2;
              if (/account/i.test(path)) score += 2;
            } catch (e) { continue; }
          }
          if (/meta account|accounts? cent(er|re)|账号中心/i.test(text)) score += 3;
          if (/view account|manage account|查看账号/i.test(text)) score += 2;
          if (/profile|个人资料|个人主页/i.test(text)) score += 2;
          if (/e-?mail|邮箱/i.test(text)) score += 1;
          if (text.length <= 40) score += 1;
          if (score > bestScore) {
            best = el;
            bestScore = score;
            bestPath = path;
          }
        }
        if (!best) return result(false, "");
        best.click();
        return result(true, bestPath);
      } catch (e) {}
      return result(false, "");
    })();
    """

    /// RSC / page-source scan: muse.ai is a Next.js App Router
    /// app, so the signed-in user object often rides in the React
    /// Server Components flight payload (`self.__next_f.push(...)`
    /// script tags) or elsewhere in the HTML source even when it
    /// never reaches storage or visible DOM. Scans script-tag text
    /// (3 MB total budget, per-script cap, `__next_f` scripts first)
    /// then the document HTML (capped), looking for email / phone
    /// patterns — including escaped-JSON forms like
    /// `\"email\":\"a@b.com\"`. A hit is only adopted when the
    /// ±120 characters around it contain an identity key hint
    /// (email/phone/user/account/profile/...), so addresses quoted
    /// inside conversation content embedded in the payload are not
    /// harvested. Same return shape as identityProbeScript.
    static let identityRSCProbeScript = """
    (function () {
      function done(identity, kind) {
        return JSON.stringify({ identity: identity, kind: kind, source: "rsc" });
      }
      try {
        if (!/(^|\\.)muse\\.ai$/i.test(location.hostname)) return "{}";

        var EMAIL_SCAN = /[A-Za-z0-9._%+-]+@[A-Za-z0-9.-]+\\.[A-Za-z]{2,}/g;
        var PHONE_SCAN = /(?:\\+86[\\s-]?|86[\\s-]?)?1[3-9]\\d(?:[\\s-]?\\d){8}|\\+\\d{8,15}/g;
        var CONTEXT_HINT = /(e-?mail|phone|mobile|telephone|user|account|profile|viewer|identity|login)/i;
        // Key-like prefix right before the value, plain or escaped
        // JSON: "email":  or \\"email\\":  (and phone/user/...).
        var STRONG_KEY = /\\\\?"(e-?mail(_?address)?|phone(_?number)?|mobile(_?number)?|telephone|user_?name|login|account|identifier)\\\\?"\\s*[:=]\\s*\\\\?"?\\s*$/i;

        \(identityCleanHelperScript)

        var candidates = {};
        var candidateOrder = [];
        function consider(identity, kind, score) {
          var entry = candidates[identity];
          if (!entry) {
            entry = { identity: identity, kind: kind, score: 0, count: 0 };
            candidates[identity] = entry;
            candidateOrder.push(identity);
          }
          entry.count += 1;
          if (score > entry.score) entry.score = score;
        }

        // Score one text blob. baseScore distinguishes script text
        // (2) from raw HTML (1); a context hint is mandatory, a
        // key-like prefix adds the most. Returns nothing; results
        // accumulate in `candidates`.
        function scanText(text, baseScore) {
          if (!text) return;
          var match;
          var guard = 0;
          EMAIL_SCAN.lastIndex = 0;
          while ((match = EMAIL_SCAN.exec(text)) !== null) {
            guard += 1;
            if (guard > 3000) break;
            var email = cleanEmail(match[0]);
            if (!email) continue;
            var from = Math.max(0, match.index - 120);
            var to = Math.min(text.length, match.index + match[0].length + 120);
            if (!CONTEXT_HINT.test(text.substring(from, to))) continue;
            var score = baseScore + 2;
            var prefix = text.substring(Math.max(0, match.index - 64), match.index);
            if (STRONG_KEY.test(prefix)) score += 4;
            consider(email, "email", score);
          }
          guard = 0;
          PHONE_SCAN.lastIndex = 0;
          while ((match = PHONE_SCAN.exec(text)) !== null) {
            guard += 1;
            if (guard > 3000) break;
            var before = match.index > 0 ? text.charAt(match.index - 1) : "";
            var after = text.charAt(match.index + match[0].length) || "";
            if (/\\d/.test(before) || /\\d/.test(after)) continue;
            var phone = cleanPhone(match[0]);
            if (!phone) continue;
            var pFrom = Math.max(0, match.index - 120);
            var pTo = Math.min(text.length, match.index + match[0].length + 120);
            if (!CONTEXT_HINT.test(text.substring(pFrom, pTo))) continue;
            var pScore = baseScore + 2;
            var pPrefix = text.substring(Math.max(0, match.index - 64), match.index);
            if (STRONG_KEY.test(pPrefix)) pScore += 4;
            consider(phone, "phone", pScore);
          }
        }

        // 1) Script tags, __next_f flight chunks first. Budgets keep
        // a huge page from stalling the probe.
        try {
          var scriptNodes = document.querySelectorAll("script");
          var flightTexts = [];
          var otherTexts = [];
          var totalBudget = 3000000;
          var collected = 0;
          for (var s = 0; s < scriptNodes.length && s < 200 && collected < totalBudget; s++) {
            var raw = scriptNodes[s].textContent || "";
            if (!raw) continue;
            var capped = raw.length > 1000000 ? raw.substring(0, 1000000) : raw;
            if (collected + capped.length > totalBudget) {
              capped = capped.substring(0, totalBudget - collected);
            }
            collected += capped.length;
            if (capped.indexOf("__next_f") !== -1) {
              flightTexts.push(capped);
            } else {
              otherTexts.push(capped);
            }
          }
          for (var f = 0; f < flightTexts.length && f < 100; f++) scanText(flightTexts[f], 2);
          for (var o = 0; o < otherTexts.length && o < 100; o++) scanText(otherTexts[o], 2);
        } catch (e) {}

        // 2) Whole-document HTML (attributes, meta tags, anything
        // outside script tags), capped.
        try {
          var html = document.documentElement
            ? (document.documentElement.outerHTML || "") : "";
          if (html.length > 4000000) html = html.substring(0, 4000000);
          scanText(html, 1);
        } catch (e) {}

        var best = null;
        var runnerUpScore = -1;
        for (var i = 0; i < candidateOrder.length && i < 500; i++) {
          var entry = candidates[candidateOrder[i]];
          if (!best || entry.score > best.score
              || (entry.score === best.score && entry.count > best.count)) {
            if (best && best.score > runnerUpScore) runnerUpScore = best.score;
            best = entry;
          } else if (entry.score > runnerUpScore) {
            runnerUpScore = entry.score;
          }
        }
        // Hint-only hits (no key-like prefix, score < 7) are adopted
        // only when unambiguous: two different addresses with the
        // same top score look like conversation content, not the
        // signed-in user object.
        if (best && (best.score >= 7 || runnerUpScore < best.score)) {
          return done(best.identity, best.kind);
        }
      } catch (e) {}
      return "{}";
    })();
    """

    /// Identity diagnostics: structural facts only, for the user to
    /// copy back when detection still fails. Collects page path,
    /// storage key names + value lengths, candidate-endpoint status
    /// codes + content types + top-level JSON field names,
    /// settings-page fetch status/size/hit counts, IndexedDB
    /// database/store names + sampled counts, script-tag statistics
    /// (count / total size / __next_f presence / identity-pattern
    /// hit counts with nearby key hints), HTML hit counts, and DOM
    /// email candidates with their area tag/class summary. Email /
    /// phone candidates themselves are included (they are the
    /// user's own, and confirming them is the point); cookie
    /// values, tokens, passwords and conversation text never are.
    /// Async body for callAsyncJavaScript; returns a JSON string.
    static let identityDiagnosticScript = """
    var report = {
      host: location.hostname || "",
      path: location.pathname || "",
      isMetaAccountCenter: false,
      storageLocal: [],
      storageSession: [],
      storageIdentity: null,
      storageCandidates: [],
      embeddedIdentity: null,
      endpoints: [],
      settingsPages: [],
      settingsIdentity: null,
      indexedDB: {
        available: false, identity: null, sampled: 0, databases: []
      },
      scripts: {
        count: 0, total: 0, hasNextF: false,
        emailHits: 0, phoneHits: 0, hints: [], candidates: []
      },
      html: { size: 0, emailHits: 0, phoneHits: 0, candidates: [] },
      dom: { candidates: [] }
    };
    var isMuseHost = /(^|\\.)muse\\.ai$/i.test(location.hostname);
    var diagHost = (location.hostname || "").toLowerCase();
    report.isMetaAccountCenter = /(^|\\.)meta\\.com$/i.test(diagHost)
      || /(^|\\.)accountscenter\\.(facebook|instagram)\\.com$/i.test(diagHost);
    if (!isMuseHost && !report.isMetaAccountCenter) {
      return JSON.stringify(report);
    }

    \(identityExtendedProbeHelperScript)

    var EMAIL_SCAN = /[A-Za-z0-9._%+-]+@[A-Za-z0-9.-]+\\.[A-Za-z]{2,}/g;
    var PHONE_SCAN = /(?:\\+86[\\s-]?|86[\\s-]?)?1[3-9]\\d(?:[\\s-]?\\d){8}|\\+\\d{8,15}/g;
    var CONTEXT_HINT = /(e-?mail|phone|mobile|telephone|user|account|profile|viewer|identity|login)/i;
    var STRONG_KEY = /\\\\?"(e-?mail(_?address)?|phone(_?number)?|mobile(_?number)?|telephone|user_?name|login|account|identifier)\\\\?"\\s*[:=]\\s*\\\\?"?\\s*$/i;

    // cleanEmail / cleanPhone / identityFromValue / walkJSON
    // come from identityExtendedProbeHelperScript above (63:
    // the diagnostic's duplicate copies are deleted).
    var KEY_HINT = /^(e-?mail(_?address)?|mail|phone(_?number)?|mobile(_?number)?|telephone|tel|account|user_?name|login|identifier)$/i;

    // Scan one text blob for identity patterns, recording hit
    // counts, nearby hint words and deduped candidates into `sink`.
    function scanBlob(text, sink) {
      if (!text) return;
      var match;
      var guard = 0;
      EMAIL_SCAN.lastIndex = 0;
      while ((match = EMAIL_SCAN.exec(text)) !== null) {
        guard += 1;
        if (guard > 3000) break;
        var email = cleanEmail(match[0]);
        if (!email) continue;
        sink.emailHits += 1;
        recordCandidate(text, match, email, "email", sink);
      }
      guard = 0;
      PHONE_SCAN.lastIndex = 0;
      while ((match = PHONE_SCAN.exec(text)) !== null) {
        guard += 1;
        if (guard > 3000) break;
        var before = match.index > 0 ? text.charAt(match.index - 1) : "";
        var after = text.charAt(match.index + match[0].length) || "";
        if (/\\d/.test(before) || /\\d/.test(after)) continue;
        var phone = cleanPhone(match[0]);
        if (!phone) continue;
        sink.phoneHits += 1;
        recordCandidate(text, match, phone, "phone", sink);
      }
    }
    function recordCandidate(text, match, identity, kind, sink) {
      var from = Math.max(0, match.index - 120);
      var to = Math.min(text.length, match.index + match[0].length + 120);
      var context = text.substring(from, to);
      var hintMatch = CONTEXT_HINT.exec(context);
      var prefix = text.substring(Math.max(0, match.index - 64), match.index);
      var strong = STRONG_KEY.test(prefix);
      if (hintMatch && sink.hints) {
        var word = hintMatch[1].toLowerCase();
        if (sink.hints.indexOf(word) === -1 && sink.hints.length < 12) {
          sink.hints.push(word);
        }
      }
      for (var i = 0; i < sink.candidates.length && i < 500; i++) {
        if (sink.candidates[i].v === identity) {
          if (hintMatch) sink.candidates[i].hint = true;
          if (strong) sink.candidates[i].strong = true;
          return;
        }
      }
      if (sink.candidates.length < 12) {
        sink.candidates.push({
          v: identity, kind: kind,
          hint: !!hintMatch, strong: strong
        });
      }
    }

    // Storage: key names + value lengths only, plus identity
    // candidates under the same rules as the probe.
    function describeStorage(storage, out) {
      var BAD_KEY = /(chat|thread|message|draft|compose|conversation|prompt|history|search|cache|analytics|telemetry|transcript)/i;
      var HINT_KEY = /(user|account|profile|auth|session|identity|viewer|current|email|phone|mobile|login)/i;
      try {
        if (!storage) return;
        var count = Math.min(storage.length || 0, 100);
        for (var i = 0; i < Math.min(count, 500); i++) {
          var key = storage.key(i);
          if (!key) continue;
          var value = "";
          try { value = storage.getItem(key) || ""; } catch (e) {}
          out.push({ k: key.substring(0, 80), len: value.length });
          if (BAD_KEY.test(key) || !value || value.length > 200000) continue;
          if (!report.storageIdentity) {
            var direct = cleanEmail(value);
            if (direct) report.storageIdentity = direct;
            else if (HINT_KEY.test(key)) {
              var directPhone = cleanPhone(value);
              if (directPhone) report.storageIdentity = directPhone;
            }
          }
          if (!report.storageIdentity) {
            try {
              var hit = walkJSON(JSON.parse(value), function (key) {
            return KEY_HINT.test(key);
          });
              if (hit) report.storageIdentity = hit.identity;
            } catch (e) {}
          }
          var found = value.match(EMAIL_SCAN) || [];
          for (var f = 0; f < found.length && f < 500; f++) {
            var cleaned = cleanEmail(found[f]);
            if (cleaned
                && report.storageCandidates.indexOf(cleaned) === -1
                && report.storageCandidates.length < 12) {
              report.storageCandidates.push(cleaned);
            }
          }
        }
      } catch (e) {}
    }
    try { describeStorage(window.localStorage, report.storageLocal); } catch (e) {}
    try { describeStorage(window.sessionStorage, report.storageSession); } catch (e) {}

    // Embedded JSON identity (same rule as the probe).
    try {
      var jsonScripts = document.querySelectorAll(
        '#__NEXT_DATA__, script[type="application/json"]'
      );
      for (var s = 0; s < jsonScripts.length && s < 10; s++) {
        var rawJson = jsonScripts[s].textContent || "";
        if (!rawJson || rawJson.length > 2000000) continue;
        try {
          var embeddedHit = walkJSON(JSON.parse(rawJson), function (key) {
            return KEY_HINT.test(key);
          });
          if (embeddedHit) {
            report.embeddedIdentity = embeddedHit.identity;
            break;
          }
        } catch (e) {}
      }
    } catch (e) {}

    // Script tags + RSC flight payload statistics and candidates.
    try {
      var scriptNodes = document.querySelectorAll("script");
      report.scripts.count = scriptNodes.length;
      var totalBudget = 3000000;
      var collected = 0;
      for (var n = 0; n < scriptNodes.length && n < 200; n++) {
        var raw = scriptNodes[n].textContent || "";
        report.scripts.total += raw.length;
        if (raw.indexOf("__next_f") !== -1) report.scripts.hasNextF = true;
        if (!raw || collected >= totalBudget) continue;
        var capped = raw.length > 1000000 ? raw.substring(0, 1000000) : raw;
        if (collected + capped.length > totalBudget) {
          capped = capped.substring(0, totalBudget - collected);
        }
        collected += capped.length;
        scanBlob(capped, report.scripts);
      }
    } catch (e) {}

    // Whole-document HTML statistics and candidates.
    try {
      var html = document.documentElement
        ? (document.documentElement.outerHTML || "") : "";
      report.html.size = html.length;
      if (html.length > 4000000) html = html.substring(0, 4000000);
      scanBlob(html, report.html);
    } catch (e) {}

    // DOM account-area candidates with area tag/class summary. On
    // a Meta account page the email sits in the main region, so
    // main/body are included there (never on muse.ai, where main
    // holds conversation text).
    try {
      var domSelector =
        'header, nav, aside, [role="navigation"], [role="menu"], ' +
        '[role="dialog"], [role="banner"], ' +
        '[data-testid*="account" i], [data-testid*="profile" i], ' +
        '[data-testid*="user" i], [data-testid*="settings" i], ' +
        '[class*="account" i], [class*="profile" i], ' +
        '[class*="user-menu" i], [class*="usermenu" i], ' +
        '[class*="sidebar" i], [class*="drawer" i]';
      if (report.isMetaAccountCenter) {
        domSelector += ', main, [role="main"], body';
      }
      var nodes = document.querySelectorAll(domSelector);
      var seenDom = {};
      for (var a = 0; a < nodes.length && a < 60; a++) {
        var node = nodes[a];
        if (node.closest('[data-message-item], [data-testid*="message" i]')) continue;
        var text = (node.innerText || "").substring(
          0, report.isMetaAccountCenter ? 30000 : 8000
        );
        var emails = text.match(EMAIL_SCAN) || [];
        for (var m = 0; m < emails.length && m < 200; m++) {
          var cleanedDom = cleanEmail(emails[m]);
          if (!cleanedDom || seenDom[cleanedDom]) continue;
          seenDom[cleanedDom] = 1;
          var cls = "";
          try {
            cls = String(node.className || "").split(/\\s+/).slice(0, 2).join(".");
          } catch (e) {}
          var area = (node.tagName || "?").toLowerCase()
            + (cls ? "." + cls.substring(0, 60) : "");
          if (report.dom.candidates.length < 12) {
            report.dom.candidates.push({ v: cleanedDom, area: area });
          }
        }
      }
    } catch (e) {}

    // Candidate endpoints: status + content type + top-level field
    // names only. A non-JSON response (typically the SPA HTML
    // shell answering an unknown /api path with 200) is marked by
    // type and never counts as an identity hit. Relative fetches
    // only make sense on muse.ai; on a Meta account page they
    // would hit the wrong origin.
    var endpoints = isMuseHost ? [
      "/api/auth/session", "/api/session", "/api/me", "/api/user",
      "/api/account", "/api/profile", "/api/auth/me", "/api/users/me",
      "/api/auth/user", "/api/account/me", "/api/users/current",
      "/api/viewer", "/api/whoami", "/api/identity", "/api/settings",
      "/api/subscription", "/api/billing", "/api/auth/whoami"
    ] : [];
    for (var e = 0; e < endpoints.length && e < 50; e++) {
      var entry = {
        path: endpoints[e], status: 0, type: "none",
        keys: [], identity: null
      };
      try {
        var controller = new AbortController();
        var timer = setTimeout(function () { controller.abort(); }, 1500);
        var response = await fetch(endpoints[e], {
          method: "GET",
          credentials: "include",
          headers: { "Accept": "application/json" },
          signal: controller.signal
        });
        entry.status = response.status;
        var contentType = "";
        try {
          contentType = String(
            response.headers.get("content-type") || ""
          ).toLowerCase();
        } catch (err) {}
        if (contentType.indexOf("json") !== -1) entry.type = "json";
        else if (contentType.indexOf("html") !== -1) entry.type = "html";
        else if (contentType.indexOf("text") !== -1) entry.type = "text";
        else if (contentType) entry.type = "other";
        if (response.ok && entry.type === "json") {
          var body = await response.text();
          if (body && body.length <= 200000) {
            try {
              var parsed = JSON.parse(body);
              if (parsed && typeof parsed === "object"
                  && !Array.isArray(parsed)) {
                entry.keys = Object.keys(parsed).slice(0, 40);
              }
              var apiHit = walkJSON(parsed, function (key) {
                return KEY_HINT.test(key);
              });
              if (apiHit) entry.identity = apiHit.identity;
            } catch (err) {}
          }
        }
        clearTimeout(timer);
      } catch (err) {
        if (!entry.status) entry.status = 0;
      }
      report.endpoints.push(entry);
    }

    // Settings/account pages: per-path status, size, hit counts and
    // candidates, using the exact probe scan. muse.ai only.
    if (isMuseHost) {
      try {
        var settingsResult = await mlFetchSettingsPages();
        report.settingsPages = settingsResult.pages;
        report.settingsIdentity = settingsResult.identity;
      } catch (err) {}
    }

    // IndexedDB structure (database/store names, sampled counts)
    // plus any identity found in sampled records. muse.ai only;
    // a Meta page's databases are not the account record sought.
    if (isMuseHost) {
      try {
        report.indexedDB = await mlScanIndexedDB();
      } catch (err) {}
    }

    return JSON.stringify(report);
    """


    static let currentPageInfoScript = """
    (function () {
      var selected = "";
      try { selected = String(window.getSelection ? window.getSelection().toString() : ""); } catch (e) {}
      return JSON.stringify({
        title: document.title || "",
        url: location.href,
        selectedText: selected.substring(0, 8000)
      });
    })();
    """

    /// Fills the composer with text without sending. Appends to any
    /// existing draft instead of destroying it. Returns "filled" or
    /// "notfound".
    static func fillComposerScript(text: String) -> String {
        let literal = jsStringLiteral(text)
        return """
        (function () {
          var text = \(literal);
          try {
            var ime = window.__mlIME;
            if (ime && (ime.composing || Date.now() - ime.lastCompositionEndAt < 250)) return "busy";
            var candidates = document.querySelectorAll(
              'textarea, [contenteditable="true"], [role="textbox"]'
            );
            var target = null;
            for (var i = Math.min(candidates.length, 500) - 1; i >= 0; i--) {
              var el = candidates[i];
              var rects = el.getClientRects();
              if (!rects || rects.length === 0) continue;
              if (el.disabled || el.readOnly) continue;
              var style = window.getComputedStyle(el);
              if (style.display === "none" || style.visibility === "hidden") continue;
              target = el;
              break;
            }
            if (!target) return "notfound";
            target.focus();
            if (target.tagName === "TEXTAREA" || target.tagName === "INPUT") {
              var existing = target.value || "";
              var next = existing ? existing + "\\n\\n" + text : text;
              var prototype = target.tagName === "TEXTAREA"
                ? window.HTMLTextAreaElement.prototype
                : window.HTMLInputElement.prototype;
              var descriptor = Object.getOwnPropertyDescriptor(prototype, "value");
              if (descriptor && descriptor.set) {
                descriptor.set.call(target, next);
              } else {
                target.value = next;
              }
              target.dispatchEvent(new Event("input", { bubbles: true }));
              target.dispatchEvent(new Event("change", { bubbles: true }));
              try { target.setSelectionRange(next.length, next.length); } catch (e) {}
              return "filled";
            }
            var selection = window.getSelection();
            if (selection) {
              var range = document.createRange();
              range.selectNodeContents(target);
              range.collapse(false);
              selection.removeAllRanges();
              selection.addRange(range);
            }
            var existingText = (target.innerText || "").trim();
            var insert = existingText ? "\\n\\n" + text : text;
            if (!document.execCommand("insertText", false, insert)) {
              target.textContent = existingText ? existingText + "\\n\\n" + text : text;
            }
            target.dispatchEvent(new InputEvent("input", { bubbles: true }));
            return "filled";
          } catch (e) {
            return "notfound";
          }
        })();
        """
    }

    // MARK: - Shared-space file feeding

    /// Starts a chunked file transfer into the page. The native side
    /// then appends base64 chunks (each raw chunk a multiple of 3
    /// bytes, so the base64 strings concatenate cleanly) and finally
    /// calls feedAssembleScript. Chunking keeps every single
    /// evaluateJavaScript payload modest for multi-MB files.
    static let feedBeginScript = """
    (function () {
      if (!/(^|\\.)muse\\.ai$/i.test(location.hostname)) return "lost";
      window.__museFeedChunks = [];
      return "ready";
    })();
    """

    static func feedAppendScript(base64Chunk: String) -> String {
        // Base64 alphabet needs no escaping inside a JS string.
        return """
        (function () {
          if (!/(^|\\.)muse\\.ai$/i.test(location.hostname)) return "lost";
          if (!window.__museFeedChunks) return "lost";
          window.__museFeedChunks.push("\(base64Chunk)");
          return "ok";
        })();
        """
    }

    /// Rebuilds the File from the transferred chunks and tries, in
    /// order: (1) assigning it to a page file input via DataTransfer
    /// plus input/change events, (2) a synthetic drop on the composer
    /// area, (3) a synthetic paste on the composer. Returns "input",
    /// "drop", "paste" or "notfound". Attachment only — nothing here
    /// ever presses send.
    static func feedAssembleScript(fileName: String, mimeType: String) -> String {
        let nameLiteral = jsStringLiteral(fileName)
        let mimeLiteral = jsStringLiteral(mimeType)
        return """
        (function () {
          var fileName = \(nameLiteral);
          var mimeType = \(mimeLiteral);
          if (!/(^|\\.)muse\\.ai$/i.test(location.hostname)) return "notfound";
          try {
            var chunks = window.__museFeedChunks;
            if (!chunks || chunks.length === 0) return "notfound";
            var binary = atob(chunks.join(""));
            var bytes = new Uint8Array(binary.length);
            for (var i = 0; i < binary.length; i++) {
              bytes[i] = binary.charCodeAt(i);
            }
            var file = new File([bytes], fileName, {
              type: mimeType || "application/octet-stream",
              lastModified: Date.now()
            });
            function makeTransfer() {
              var transfer = new DataTransfer();
              transfer.items.add(file);
              return transfer;
            }
            function visible(el) {
              if (!el || el.disabled) return false;
              var style = window.getComputedStyle(el);
              return style.display !== "none" && style.visibility !== "hidden";
            }
            // 1) File input assignment (the reliable path when the
            //    upload control exists in the DOM, even if hidden).
            var inputs = document.querySelectorAll('input[type="file"]');
            var ordered = [];
            for (var a = 0; a < inputs.length && a < 200; a++) {
              if (visible(inputs[a])) ordered.push(inputs[a]);
            }
            for (var b = 0; b < inputs.length && b < 200; b++) {
              if (!visible(inputs[b])) ordered.push(inputs[b]);
            }
            for (var c = 0; c < ordered.length && c < 500; c++) {
              var input = ordered[c];
              try {
                input.files = makeTransfer().files;
                if (input.files && input.files.length > 0) {
                  input.dispatchEvent(new Event("input", { bubbles: true }));
                  input.dispatchEvent(new Event("change", { bubbles: true }));
                  window.__museFeedChunks = null;
                  return "input";
                }
              } catch (e) {}
            }
            // Locate the composer for drop/paste attempts.
            var candidates = document.querySelectorAll(
              'textarea, [contenteditable="true"], [role="textbox"]'
            );
            var composer = null;
            for (var d = Math.min(candidates.length, 500) - 1; d >= 0; d--) {
              var el = candidates[d];
              var rects = el.getClientRects();
              if (rects && rects.length > 0 && visible(el) && !el.readOnly) {
                composer = el;
                break;
              }
            }
            var dropTarget = composer || document.body;
            // 2) Synthetic drag & drop.
            try {
              var transfer = makeTransfer();
              var rect = dropTarget.getBoundingClientRect
                ? dropTarget.getBoundingClientRect()
                : { left: 0, top: 0, width: 0, height: 0 };
              var init = {
                bubbles: true,
                cancelable: true,
                clientX: rect.left + rect.width / 2,
                clientY: rect.top + rect.height / 2,
                dataTransfer: transfer
              };
              dropTarget.dispatchEvent(new DragEvent("dragenter", init));
              dropTarget.dispatchEvent(new DragEvent("dragover", init));
              var dropped = dropTarget.dispatchEvent(new DragEvent("drop", init));
              if (!dropped) {
                // A handler called preventDefault: it took the drop.
                window.__museFeedChunks = null;
                return "drop";
              }
            } catch (e) {}
            // 3) Synthetic paste into the composer.
            if (composer) {
              try {
                composer.focus();
                var pasteTransfer = makeTransfer();
                var pasteEvent = new ClipboardEvent("paste", {
                  bubbles: true,
                  cancelable: true,
                  clipboardData: pasteTransfer
                });
                var pasted = composer.dispatchEvent(pasteEvent);
                if (!pasted) {
                  window.__museFeedChunks = null;
                  return "paste";
                }
              } catch (e) {}
            }
            return "notfound";
          } catch (e) {
            return "notfound";
          }
        })();
        """
    }

    static let feedCleanupScript = """
    (function () {
      if (!/(^|\\.)muse\\.ai$/i.test(location.hostname)) return "lost";
      window.__museFeedChunks = null;
      return "cleaned";
    })();
    """

    // MARK: - Workflow dispatch (clean-room)

    /// Fills the composer with exactly `text`, replacing only an empty
    /// composer or our own previous workflow draft (recognised by the
    /// marker line). An unrelated user draft is never destroyed:
    /// returns "draft" so the engine can stop and ask. Other returns:
    /// "filled" / "notfound".
    static func workflowFillScript(text: String) -> String {
        let literal = jsStringLiteral(text)
        let marker = jsStringLiteral(WorkflowPrompts.marker)
        return """
        (function () {
          var text = \(literal);
          var marker = \(marker);
          if (!/(^|\\.)muse\\.ai$/i.test(location.hostname)) return "notfound";
          try {
            var ime = window.__mlIME;
            if (ime && (ime.composing || Date.now() - ime.lastCompositionEndAt < 250)) return "busy";
            var candidates = document.querySelectorAll(
              'textarea, [contenteditable="true"], [role="textbox"]'
            );
            var target = null;
            for (var i = Math.min(candidates.length, 500) - 1; i >= 0; i--) {
              var el = candidates[i];
              var rects = el.getClientRects();
              if (!rects || rects.length === 0) continue;
              if (el.disabled || el.readOnly) continue;
              var style = window.getComputedStyle(el);
              if (style.display === "none" || style.visibility === "hidden") continue;
              target = el;
              break;
            }
            if (!target) return "notfound";
            var existing = target.tagName === "TEXTAREA" || target.tagName === "INPUT"
              ? (target.value || "")
              : (target.innerText || "");
            var existingTrimmed = existing.trim();
            if (existingTrimmed && existingTrimmed.indexOf(marker) !== 0) {
              return "draft";
            }
            // Bind this dispatch to this exact composer element;
            // the send script only clicks a send button in the
            // same container while this composer still holds
            // the workflow marker text.
            try {
              var tagged = document.querySelectorAll(
                '[data-ml-workflow-composer="1"]');
              for (var t = 0; t < tagged.length && t < 500; t++) {
                tagged[t].removeAttribute("data-ml-workflow-composer");
              }
              target.setAttribute("data-ml-workflow-composer", "1");
            } catch (e) {}
            target.focus();
            if (target.tagName === "TEXTAREA" || target.tagName === "INPUT") {
              var prototype = target.tagName === "TEXTAREA"
                ? window.HTMLTextAreaElement.prototype
                : window.HTMLInputElement.prototype;
              var descriptor = Object.getOwnPropertyDescriptor(prototype, "value");
              if (descriptor && descriptor.set) {
                descriptor.set.call(target, text);
              } else {
                target.value = text;
              }
              target.dispatchEvent(new Event("input", { bubbles: true }));
              target.dispatchEvent(new Event("change", { bubbles: true }));
              try { target.setSelectionRange(text.length, text.length); } catch (e) {}
              return "filled";
            }
            var selection = window.getSelection();
            if (selection) {
              var range = document.createRange();
              range.selectNodeContents(target);
              selection.removeAllRanges();
              selection.addRange(range);
            }
            if (!document.execCommand("insertText", false, text)) {
              target.textContent = text;
            }
            target.dispatchEvent(new InputEvent("input", { bubbles: true }));
            return "filled";
          } catch (e) {
            return "notfound";
          }
        })();
        """
    }

    /// Clicks the composer's send button. Only a visible, enabled
    /// button whose label is a send label qualifies; stop/approve
    /// buttons never match. Returns "clicked" / "disabled" /
    /// "notfound".
    static func workflowSendScript(boundPath: String) -> String {
        let boundLiteral = jsStringLiteral(boundPath)
        return """
    (function () {
      if (!/(^|\\.)muse\\.ai$/i.test(location.hostname)) return "notfound";
      var boundPath = \(boundLiteral);
      // Click-time page re-check (68 audit P1-5): the native
      // stillBoundPage check ran before this evaluation; the
      // page may have navigated since. A root/new binding
      // accepts only root/new or the created /chat/<id>;
      // any other binding must still be on its exact path.
      function pageStillBound() {
        var path = location.pathname || "";
        var rootLike = boundPath === "" || boundPath === "/"
          || boundPath === "/chat" || boundPath === "/new";
        if (!rootLike) return path === boundPath;
        if (path === "" || path === "/" || path === "/chat"
            || path === "/new") return true;
        return /^\\/chat\\/[^\\/]+\\/?$/.test(path);
      }
      if (!pageStillBound()) return "notfound";
      try {
        var ime = window.__mlIME;
        if (ime && (ime.composing || Date.now() - ime.lastCompositionEndAt < 250)) return "busy";
        function labelOf(el) {
          var text = (el.innerText || el.textContent || "").trim();
          if (!text) text = (el.getAttribute && el.getAttribute("aria-label") || "").trim();
          if (!text) text = (el.getAttribute && el.getAttribute("title") || "").trim();
          return text.replace(/\\s+/g, " ");
        }
        function isVisible(el) {
          if (!el || !el.isConnected) return false;
          var rects = el.getClientRects();
          if (!rects || rects.length === 0) return false;
          var style = window.getComputedStyle(el);
          return style.display !== "none" && style.visibility !== "hidden" && style.opacity !== "0";
        }
        // Only the composer the fill step tagged, still holding
        // the workflow marker, may be sent from; only send
        // buttons inside its container qualify. A global
        // last-send-button search could submit a different
        // composer/dialog than the one that was filled.
        var composer = document.querySelector(
          '[data-ml-workflow-composer="1"]');
        if (!composer || !composer.isConnected) return "notfound";
        var composerText = composer.tagName === "TEXTAREA" ||
              composer.tagName === "INPUT"
            ? (composer.value || "")
            : (composer.innerText || composer.textContent || "");
        if (composerText.indexOf("[ML-WORKFLOW]") === -1) {
          return "notfound";
        }
        var scope = composer;
        var buttons = [];
        for (var up = 0; up < 8 && scope.parentElement; up++) {
          scope = scope.parentElement;
          buttons = scope.querySelectorAll('button, [role="button"]');
          var hasSend = false;
          for (var q = 0; q < buttons.length && q < 500; q++) {
            if (/^(send|send message|submit|发送|发送消息)$/i
                  .test(labelOf(buttons[q]))) { hasSend = true; break; }
          }
          if (hasSend) break;
          buttons = [];
        }
        if (!buttons.length) return "notfound";
        var disabledMatch = false;
        // Last matching button wins: the composer send control sits
        // after message-level action buttons in DOM order.
        for (var i = Math.min(buttons.length, 500) - 1; i >= 0; i--) {
          var button = buttons[i];
          if (!isVisible(button)) continue;
          var label = labelOf(button);
          if (!/^(send|send message|submit|发送|发送消息)$/i.test(label)) continue;
          if (button.disabled || button.getAttribute("aria-disabled") === "true") {
            disabledMatch = true;
            continue;
          }
          // Last-moment re-checks before the click itself:
          // page still bound, composer still connected and
          // still holding the workflow marker.
          if (!pageStillBound() || !composer.isConnected) {
            return "notfound";
          }
          var liveText = composer.tagName === "TEXTAREA" ||
                composer.tagName === "INPUT"
              ? (composer.value || "")
              : (composer.innerText || composer.textContent || "");
          if (liveText.indexOf("[ML-WORKFLOW]") === -1) {
            return "notfound";
          }
          button.click();
          return "clicked";
        }
        return disabledMatch ? "disabled" : "notfound";
      } catch (e) {
        return "notfound";
      }
    })();
    """
    }

    /// Snapshot for workflow step tracking: task-probe status plus the
    /// latest assistant message text. Assistant candidates come from
    /// role/testid-marked nodes first; the fallback is the last
    /// substantial block inside the conversation log region. Sidebar,
    /// header, nav and composer content are excluded. Bounded;
    /// returns a JSON string. A failed read is marked
    /// `ok: false` / `error: "snapshot_failed"` instead of
    /// masquerading as a genuinely empty page (fresh chat), so
    /// callers must treat it as unknown, never as evidence that
    /// nothing was sent or that no reply exists.
    static let workflowSnapshotScript = """
    (function () {
      var result = {
        ok: true,
        status: "unknown", probeInstalled: false,
        assistantText: "", assistantCount: 0,
        lastCodeText: "", composerLength: 0,
        title: (document.title || "").substring(0, 160),
        url: (location.href || "").substring(0, 2048)
      };
      try {
        try {
          if (typeof window.__mlTaskProbeSnapshot === "function") {
            result.probeInstalled = true;
            var probe = JSON.parse(window.__mlTaskProbeSnapshot());
            if (probe && probe.status) result.status = probe.status;
          }
        } catch (e) {}
        function clean(text, cap) {
          var value = text || "";
          // Slice before replace/trim (66): a huge node
          // used to be copied twice at full length just to
          // keep a capped head. Slack covers leading
          // whitespace the trim then removes.
          if (value.length > cap + 8192) {
            value = value.substring(0, cap + 8192);
          }
          return value.replace(/\\u00a0/g, " ").trim().substring(0, cap);
        }
        // Bounded text walk (66, textHead pattern): reading
        // textContent materialises a node's whole subtree
        // text; this snapshot runs every ~3s over every
        // candidate. Walk text nodes instead, accumulating
        // at most `cap` chars from at most `maxNodes`
        // nodes. Node values are existing strings, sliced
        // before any concatenation.
        function textWalk(el, cap, maxNodes) {
          var out = "";
          var walker = document.createTreeWalker(
            el, NodeFilter.SHOW_TEXT
          );
          var visited = 0;
          var current;
          while ((current = walker.nextNode()) !== null
                 && visited < maxNodes && out.length < cap) {
            visited += 1;
            out += (current.nodeValue || "")
              .substring(0, cap - out.length);
          }
          return out;
        }
        // Candidate判空 without trim-copying full text:
        // stop at the second non-whitespace character.
        function hasSubstantialText(el) {
          var walker = document.createTreeWalker(
            el, NodeFilter.SHOW_TEXT
          );
          var found = 0;
          var visited = 0;
          var current;
          while ((current = walker.nextNode()) !== null
                 && visited < 1000) {
            visited += 1;
            var chunk = (current.nodeValue || "")
              .substring(0, 8192);
            var matches = chunk.match(/\\S/g);
            if (matches) {
              found += matches.length;
              if (found >= 2) return true;
            }
          }
          return false;
        }
        // Marker search without materialising textContent:
        // indexOf on each existing node string, plus a
        // 12-char tail overlap for a marker split across
        // text nodes.
        function containsMarker(el) {
          var marker = "[ML-WORKFLOW]";
          var walker = document.createTreeWalker(
            el, NodeFilter.SHOW_TEXT
          );
          var tail = "";
          var visited = 0;
          var current;
          while ((current = walker.nextNode()) !== null
                 && visited < 20000) {
            visited += 1;
            var chunk = current.nodeValue || "";
            if (chunk.indexOf(marker) > -1) return true;
            if (tail
                && (tail + chunk.substring(0, 12))
                     .indexOf(marker) > -1) {
              return true;
            }
            tail = chunk.length >= 12
              ? chunk.substring(chunk.length - 12)
              : (tail + chunk).slice(-12);
          }
          return false;
        }
        // Trimmed length without a trimmed copy: scan the
        // existing string's ends for non-whitespace.
        function trimmedLength(value) {
          var start = 0;
          var end = value.length;
          while (start < end && /\\s/.test(value[start])) {
            start += 1;
          }
          while (end > start && /\\s/.test(value[end - 1])) {
            end -= 1;
          }
          return end - start;
        }
        function inExcludedArea(el) {
          var node = el;
          while (node && node !== document.body) {
            var tag = (node.tagName || "").toLowerCase();
            if (tag === "header" || tag === "nav" || tag === "aside" || tag === "footer") return true;
            var hint = ((node.className && node.className.baseVal !== undefined
              ? node.className.baseVal : node.className) || "") + " " +
              (node.getAttribute && (node.getAttribute("data-testid") || "") || "");
            if (/(sidebar|drawer|composer|input-area|toolbar)/i.test(hint)) return true;
            node = node.parentElement;
          }
          return false;
        }
        // Candidate elements only, no text reads: this runs every
        // ~3s while a workflow waits, and the old version read
        // innerText (forced layout) of EVERY message node, capped
        // at 80k chars each, just to keep the last one. Only the
        // last candidate's text is read below; counting and the
        // marker search use bounded text-node walks (66, no
        // full textContent materialisation) and stop at
        // the marker, which sits near the end of the thread.
        function candidates(nodes) {
          var nodeSet = new Set();
          for (var i = 0; i < nodes.length && i < 2000; i++) nodeSet.add(nodes[i]);
          // Containers that merely wrap another candidate are
          // dropped by marking candidate ancestors, O(n x depth)
          // instead of the old O(n^2) contains() cross-check.
          var wraps = new Set();
          for (var i = 0; i < nodes.length && i < 2000; i++) {
            var parent = nodes[i].parentElement;
            while (parent) {
              if (nodeSet.has(parent)) wraps.add(parent);
              parent = parent.parentElement;
            }
          }
          var out = [];
          for (var i = 0; i < nodes.length && i < 2000; i++) {
            var el = nodes[i];
            if (wraps.has(el) || inExcludedArea(el)) continue;
            if (!hasSubstantialText(el)) continue;
            out.push(el);
          }
          return out;
        }
        // Index of the last candidate carrying the workflow
        // prompt marker, scanning backwards so the common case
        // (marker in the latest user turn) reads one or two
        // nodes, not the whole thread.
        function markerIndex(els) {
          for (var m = Math.min(els.length, 2000) - 1; m >= 0; m--) {
            if (containsMarker(els[m])) {
              return m;
            }
          }
          return -1;
        }
        var els = candidates(document.querySelectorAll(
          '[data-role="assistant"], [data-author="assistant"], ' +
          '[data-testid*="assistant" i], [class*="assistant-message" i]'
        ));
        if (els.length > 0) {
          // Assistant-only nodes never contain the user-turn
          // marker, so slice by document order instead: replies
          // at/before the last workflow prompt (e.g. a skipped
          // node's late reply) are history, not this step's.
          var markerEls = document.querySelectorAll(
            '[data-message-item="true"], [data-testid*="message" i]');
          var lastMarker = null;
          for (var k = Math.min(markerEls.length, 500) - 1; k >= 0; k--) {
            if (containsMarker(markerEls[k])) {
              lastMarker = markerEls[k];
              break;
            }
          }
          if (lastMarker) {
            els = els.filter(function (el) {
              return !!(lastMarker.compareDocumentPosition(el) &
                        Node.DOCUMENT_POSITION_FOLLOWING);
            });
          }
        }
        if (els.length === 0) {
          els = candidates(document.querySelectorAll(
            '[data-message-item="true"], [data-testid*="message" i]'
          ));
          // Message items include the user's own turns; when the
          // workflow prompt marker is visible, everything up to and
          // including it is history, the reply is after it.
          var mi = markerIndex(els);
          if (mi >= 0) els = els.slice(mi + 1);
        }
        if (els.length === 0) {
          var log = document.querySelector('[role="log"], main');
          if (log) {
            els = candidates(
              log.querySelectorAll('article, [class*="message" i]')
            );
            var fm = markerIndex(els);
            if (fm >= 0) els = els.slice(fm + 1);
          }
        }
        result.assistantCount = els.length;
        if (els.length > 0) {
          // The one innerText read: line breaks matter for the
          // reply the engine parses, and it is a single node.
          var last = els[els.length - 1];
          result.assistantText = clean(
            last.innerText || last.textContent || "", 80000
          );
        }
        var codes = document.querySelectorAll('pre code, pre');
        for (var c = Math.min(codes.length, 200) - 1; c >= 0; c--) {
          if (inExcludedArea(codes[c])) continue;
          // Bounded walk, not textContent (66): a huge
          // code block was materialised whole per snapshot
          // just to cap at 80k. Walk order is textContent
          // order; <pre> formatting is preserved either way.
          var codeText = clean(
            textWalk(codes[c], 88000, 20000), 80000
          );
          if (codeText.indexOf("{") > -1 || codeText.indexOf("[") > -1) {
            result.lastCodeText = codeText;
            break;
          }
        }
        var composer = document.querySelector(
          'textarea, [contenteditable="true"], [role="textbox"]'
        );
        if (composer) {
          // No full-text materialisation / trim copy (66):
          // textarea value is scanned in place; a
          // contenteditable is walked with a cap (the
          // native side only distinguishes empty vs not).
          result.composerLength =
            composer.tagName === "TEXTAREA"
              || composer.tagName === "INPUT"
              ? trimmedLength(composer.value || "")
              : trimmedLength(
                  textWalk(composer, 100000, 20000)
                );
        }
      } catch (e) {
        // Distinguishable failure, not an empty page: discard any
        // partial reads so no caller can mistake this for a fresh
        // chat / no-reply snapshot.
        return JSON.stringify({
          ok: false, error: "snapshot_failed",
          status: "unknown", probeInstalled: result.probeInstalled,
          assistantText: "", assistantCount: 0,
          lastCodeText: "", composerLength: 0,
          title: result.title, url: result.url
        });
      }
      return JSON.stringify(result);
    })();
    """

    private static func jsStringLiteral(_ value: String) -> String {
        guard let data = try? JSONSerialization.data(withJSONObject: [value]),
              let encoded = String(data: data, encoding: .utf8),
              encoded.count >= 2 else {
            return "\"\""
        }
        return String(encoded.dropFirst().dropLast())
    }

}
