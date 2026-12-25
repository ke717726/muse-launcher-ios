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
      // A compositionstart whose compositionend never arrives
      // (focus stolen mid-composition, page re-render replacing
      // the editor, WebContent hiccup) used to leave composing
      // true for the life of the document: header-avatar repair,
      // auto-approve and the fill scripts then deferred forever.
      // Reset on blur/focusout of the composing element, on
      // page hide, and after 20s without a compositionupdate
      // (an actively composing user emits updates; 20s of
      // silence is a stuck state, not a long composition).
      var target = null;
      var timer = null;
      function reset() {
        if (timer) { clearTimeout(timer); timer = null; }
        target = null;
        if (ime.composing) {
          ime.composing = false;
          ime.lastCompositionEndAt = Date.now();
        }
      }
      function armTimer() {
        if (timer) clearTimeout(timer);
        timer = setTimeout(reset, 20000);
      }
      try {
        document.addEventListener("compositionstart", function (event) {
          ime.composing = true;
          target = event.target || null;
          armTimer();
        }, true);
        document.addEventListener("compositionupdate", function () {
          if (ime.composing) armTimer();
        }, true);
        document.addEventListener("compositionend", reset, true);
        document.addEventListener("focusout", function (event) {
          if (ime.composing && target && event.target === target) reset();
        }, true);
        document.addEventListener("blur", function (event) {
          if (ime.composing && (!target || event.target === target)) reset();
        }, true);
        document.addEventListener("visibilitychange", function () {
          if (document.hidden) reset();
        }, true);
        window.addEventListener("pagehide", reset, true);
        window.addEventListener("blur", reset, true);
      } catch (e) {}
    })();
    """

    /// Intercepts a[download] clicks whose href is blob: or
    /// data: and streams the bytes to native code in base64
    /// chunks (WKDownload cannot reliably save those URLs).
    /// https download links are left alone so they go through
    /// WKDownload with the account proxy/cookies; cleartext
    /// http is upgraded to https by the navigation delegate
    /// (ATS grants no exception -- see URLPolicy).
    ///
    /// Host boundary: every host, muse.ai included, needs a
    /// download the user actually asked for: a trusted click
    /// on the anchor, or a programmatic click shortly after a
    /// trusted pointer gesture (the common tap-export ->
    /// generate-blob -> anchor.click() flow; 60 s on muse.ai
    /// where generation can be slow, 15 s external). Muse
    /// programmatic clicks used to be unlimited, so page
    /// script could stream 32 MiB blob downloads with no
    /// gesture at all. One external download consumes the
    /// gesture; muse.ai allows up to 3 per gesture (download
    /// -all flows). On top of the gesture gate: at most one
    /// send per second, 5 per minute, and the same href+name
    /// is deduped for 10 s, so even a gestured page cannot
    /// turn one tap into a download stream. An untrusted
    /// click with no recent gesture is blocked outright
    /// instead of falling through to a native WKDownload
    /// attempt. Subframes never install the hook
    /// (forMainFrameOnly at injection, re-checked here), and
    /// blob: URLs must belong to this page's own origin.
    /// Native side enforces the same 32 MiB cap, a begin rate
    /// limit, messages only from an https main frame, and a
    /// single concurrent external transfer.
    ///
    /// Failure handling: fetch() resolving is not success --
    /// a revoked blob: URL answers !response.ok, and saving
    /// that error body as the file would be silent
    /// corruption, so !ok (and any fetch rejection) is
    /// retried once, then reported to native code, which
    /// shows a failure alert with a Retry button. Retry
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
      var MUSE_GESTURE_WINDOW_MS = 60 * 1000;
      var MAX_SENDS_PER_MINUTE = 5;
      var MIN_SEND_INTERVAL_MS = 1000;
      var DEDUPE_WINDOW_MS = 10 * 1000;
      var RETRY_TTL_MS = 2 * 60 * 1000;
      var lastTrustedGestureAt = 0;
      var lastPointerDownAt = 0;
      var gestureDownloadCount = 0;
      var sendTimestamps = [];
      var recentSendKeys = {};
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
        if (!event || !event.isTrusted) return;
        var now = Date.now();
        if (event.type === "pointerdown") {
          // A genuinely new gesture refills the per-gesture
          // download budget. The click that completes the
          // same tap must not refill it again (a long press
          // over 1s used to) nor restart the gesture window:
          // pointerdown starts the one budget/window pair
          // that every download from this tap draws from.
          if (now - lastTrustedGestureAt > 1000) {
            gestureDownloadCount = 0;
          }
          lastPointerDownAt = now;
          lastTrustedGestureAt = now;
        } else if (event.type === "click"
            && now - lastPointerDownAt > 1000) {
          // Keyboard-activated click (no pointerdown): it is
          // its own gesture, with its own budget/window.
          gestureDownloadCount = 0;
          lastTrustedGestureAt = now;
        }
      }
      // Capture on document, registered at documentStart
      // before page script: a tap is recorded even if the
      // page later stops the event propagating. No keydown
      // listener: capture-phase key handling stalls IME
      // composition on iOS 17, and a keyboard-activated
      // download link still produces a trusted click.
      document.addEventListener("pointerdown", noteGesture, true);
      document.addEventListener("click", noteGesture, true);
      function hasRecentGesture(windowMs) {
        return lastTrustedGestureAt > 0
          && Date.now() - lastTrustedGestureAt <= windowMs;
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
        // Initial attempt plus one retry: a transient read
        // failure should not lose the download, but a revoked
        // blob / bad data: URL fails deterministically and
        // must surface instead of looping.
        for (var attempt = 0; attempt < 2; attempt++) {
          try {
            var response = await fetch(href);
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
            lastError = e;
            if (attempt === 0) {
              await new Promise(function (resolve) {
                setTimeout(resolve, 600);
              });
            }
          }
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
            // First failure wins the retry slot: a second
            // concurrent failure must not overwrite (or a
            // concurrent success below clear) the download
            // the native alert is about to offer to retry.
            if (!pendingRetry
                || Date.now() > pendingRetry.expiresAt) {
              pendingRetry = {
                id: id, href: href, name: name || "",
                expiresAt: Date.now() + RETRY_TTL_MS
              };
              if (href.length > 8 * 1024 * 1024) pendingRetry = null;
            }
            post({
              type: "error", id: id,
              code: (e && e.code) || "fetchFailed",
              status: (e && e.status) || 0
            });
          }
          return;
        }
        if (pendingRetry && pendingRetry.id === id) {
          pendingRetry = null;
        }
        try {
          post({
            type: "begin", id: id,
            // Page-supplied download name: strip any path,
            // control and bidi-override characters before it
            // reaches native file handling.
            name: (name || "")
              .replace(/^.*[\\/]/, "")
              .replace(/[\\u0000-\\u001f\\u007f\\u202a-\\u202e\\u2066-\\u2069]/g, "")
              .substring(0, 255),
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
            if (seq > 10000) throw new Error("tooManyChunks");
          }
          post({ type: "end", id: id });
        } catch (e) {
          // Begin may already have reached native code; the
          // error aborts that partial transfer, and the
          // retained retry starts a fresh one.
          if ((!pendingRetry
              || Date.now() > pendingRetry.expiresAt)
              && href.length <= 8 * 1024 * 1024) {
            pendingRetry = {
              id: id, href: href, name: name || "",
              expiresAt: Date.now() + RETRY_TTL_MS
            };
          }
          post({ type: "error", id: id, code: "fetchFailed" });
        }
      }
      window.__mlRetryFailedDownload = function () {
        var pending = pendingRetry;
        if (!pending || Date.now() > pending.expiresAt) {
          pendingRetry = null;
          return false;
        }
        // Same rate budget as a fresh send: the retry entry
        // point is page-visible, so it must not become a
        // budget-free second channel. A rate-limited retry
        // keeps its slot for a later native-alert tap.
        var now = Date.now();
        sendTimestamps = sendTimestamps.filter(function (at) {
          return now - at < 60000;
        });
        if (sendTimestamps.length >= MAX_SENDS_PER_MINUTE
            || (sendTimestamps.length > 0
                && now - sendTimestamps[sendTimestamps.length - 1]
                    < MIN_SEND_INTERVAL_MS)) {
          return false;
        }
        sendTimestamps.push(now);
        pendingRetry = null;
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
        if (!trustedDirectClick) {
          if (isMuseHost) {
            if (!hasRecentGesture(MUSE_GESTURE_WINDOW_MS)
                || gestureDownloadCount >= 3) {
              return "blocked";
            }
          } else if (!hasRecentGesture(GESTURE_WINDOW_MS)) {
            return "blocked";
          }
        }
        if (isBlob && href.length > 8192) return "blocked";
        var name = anchor.getAttribute("download") || "";
        var now = Date.now();
        // Same-URL dedupe: identical href+name within the
        // window is a repeat (double-fired click handler, or
        // a loop), not a second user request. The key uses
        // length + head/tail so a multi-MB data: href is
        // never copied whole into the map.
        var dedupeKey = href.length + ":"
          + href.substring(0, 64) + ":"
          + href.substring(Math.max(0, href.length - 64))
          + ":" + name;
        if (recentSendKeys[dedupeKey]
            && now - recentSendKeys[dedupeKey] < DEDUPE_WINDOW_MS) {
          return "blocked";
        }
        // Rate limit across all hosts, gestured or not.
        sendTimestamps = sendTimestamps.filter(function (at) {
          return now - at < 60000;
        });
        if (sendTimestamps.length >= MAX_SENDS_PER_MINUTE
            || (sendTimestamps.length > 0
                && now - sendTimestamps[sendTimestamps.length - 1]
                    < MIN_SEND_INTERVAL_MS)) {
          return "blocked";
        }
        // Consume/record before the size check below so an
        // oversized-data error loop is deduped/rate-limited
        // too, not just successful sends:
        // one external download per gesture, up to three
        // muse.ai downloads per gesture.
        // A trusted direct click draws from the same budget
        // as a programmatic one: exempting it let one tap
        // yield 1 direct + 3 programmatic muse.ai downloads
        // (or 1 direct + 1 programmatic external) against a
        // stated budget of 3 (or 1) per gesture.
        if (isMuseHost) gestureDownloadCount += 1;
        else lastTrustedGestureAt = 0;
        sendTimestamps.push(now);
        recentSendKeys[dedupeKey] = now;
        var keys = Object.keys(recentSendKeys);
        if (keys.length > 50) {
          for (var i = 0; i < keys.length; i++) {
            if (now - recentSendKeys[keys[i]] >= DEDUPE_WINDOW_MS) {
              delete recentSendKeys[keys[i]];
            }
          }
        }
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
        send(href, name);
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
                if (typeof value !== "object" || value === null
                    || Array.isArray(value)) value = {};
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
    /// account-bar avatar, is fine). The size/position are the
    /// page's own header design — nothing here shrinks a
    /// healthy avatar. Only a strictly identified header
    /// avatar (top of page, horizontally centred, square,
    /// labelled muse/avatar, inside header/nav/banner, or
    /// with a short name label directly underneath) is
    /// touched, and only when it is actually broken:
    /// loaded-but-invisible (a fade-in that never completed)
    /// is forced visible; a failed load is retried once with
    /// a cache-busting URL (srcset cleared so the retry is
    /// not overridden); a still-broken avatar's empty
    /// placeholder container is hidden so no white disc
    /// covers the header, leaving the name plate alone.
    /// A rendered size beyond any plausible header avatar
    /// (>180px, i.e. unconstrained natural size) is capped.
    /// Scans are debounced off DOM mutations, bounded to
    /// header images plus the first images in DOM order, and
    /// skipped while IME composition is active, so typing
    /// and streaming never pay for layout reads. The direct
    /// load/error repair path defers the same way and lets a
    /// later scan pick the avatar up once editing ends.
    static let headerAvatarRepairScript = """
    (function () {
      if (!/(^|\\.)muse\\.ai$/i.test(location.hostname)) return;
      if (window.__mlHeaderAvatarRepair) return;
      window.__mlHeaderAvatarRepair = true;
      var retried = new WeakSet();
      var watched = new WeakSet();
      var debounce = null;
      var lastScanAt = 0;

      function ownLabel(img) {
        return ((img.getAttribute("alt") || "") + " "
          + (img.getAttribute("aria-label") || "") + " "
          + (img.getAttribute("title") || "")).toLowerCase();
      }

      function hasNameLabelBelow(img, rect) {
        var host = img;
        for (var up = 0; up < 3 && host.parentElement; up++) {
          var siblings = host.parentElement.children || [];
          for (var i = 0; i < siblings.length && i < 10; i++) {
            var sib = siblings[i];
            if (sib === host || sib === img) continue;
            var text = (sib.textContent || "").trim();
            if (!text || text.length > 24 || /\\s/.test(text)) continue;
            var sibRect = sib.getBoundingClientRect();
            var centerX = rect.left + rect.width / 2;
            var sibCenterX = sibRect.left + sibRect.width / 2;
            if (sibRect.top >= rect.bottom - 12
                && sibRect.top <= rect.bottom + 64
                && Math.abs(sibCenterX - centerX)
                  <= Math.max(56, rect.width)) {
              return true;
            }
          }
          host = host.parentElement;
        }
        return false;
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
        if (width < 36 || height < 36) return false;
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
        if (label.indexOf("muse") !== -1
            || label.indexOf("avatar") !== -1) return true;
        if (img.closest("header, nav, [role='banner']")) return true;
        return hasNameLabelBelow(img, rect);
      }

      function hidePlaceholder(img) {
        // Hide the highest empty, avatar-sized ancestor (the
        // white disc), never an ancestor carrying text such
        // as the name plate.
        var rect = img.getBoundingClientRect();
        var target = img;
        var node = img.parentElement;
        for (var depth = 0; node && depth < 4; depth++) {
          var nodeRect = node.getBoundingClientRect();
          var text = (node.textContent || "").trim();
          if (text.length > 0) break;
          if (nodeRect.width > rect.width * 1.7 + 16
              || nodeRect.height > rect.height * 1.7 + 16) break;
          target = node;
          node = node.parentElement;
        }
        try {
          target.style.setProperty("display", "none", "important");
        } catch (e) {}
      }

      function retryLoad(img) {
        retried.add(img);
        var src = img.currentSrc || img.src || "";
        if (src.indexOf("https:") !== 0) {
          // blob:/data: cannot be re-fetched; a broken one
          // stays broken, so drop the placeholder.
          hidePlaceholder(img);
          return;
        }
        try {
          img.removeAttribute("srcset");
          if (img.parentElement
              && img.parentElement.tagName === "PICTURE") {
            var sources = img.parentElement
              .querySelectorAll("source[srcset]");
            for (var i = 0; i < sources.length; i++) {
              sources[i].removeAttribute("srcset");
            }
          }
          var url = new URL(src, location.href);
          url.searchParams.set("ml_avatar_retry", String(Date.now()));
          img.src = url.href;
        } catch (e) {
          hidePlaceholder(img);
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
        // Load/error events (and the retry/watch timers) call
        // repair() directly, bypassing scan()'s guard: each call
        // does several getBoundingClientRect reads, and a page
        // streaming images while the user types fired them
        // synchronously under the keyboard. Defer instead:
        // schedule() re-runs scan(), which re-checks the guard
        // and, once editing ends, collects header images first,
        // so a deferred header avatar is still repaired.
        if (editingActive()) {
          schedule(2500);
          return;
        }
        try {
          if (!isHeaderAvatar(img)) return;
          var rect = img.getBoundingClientRect();
          if (rect.width > 180 || rect.height > 180) {
            // Unconstrained natural size, not header design.
            img.style.setProperty("max-width", "128px", "important");
            img.style.setProperty("max-height", "128px", "important");
            img.style.setProperty("object-fit", "cover", "important");
          }
          if (img.complete && img.naturalWidth > 0) {
            // Loaded but blank: the page's fade-in never
            // completed (onLoad raced hydration/cache).
            var style = window.getComputedStyle(img);
            if (parseFloat(style.opacity) < 0.99
                || style.visibility === "hidden") {
              img.style.setProperty("opacity", "1", "important");
              img.style.setProperty(
                "visibility", "visible", "important");
            }
            return;
          }
          if (img.complete && img.naturalWidth === 0
              && (img.currentSrc || img.src)) {
            if (retried.has(img)) hidePlaceholder(img);
            else retryLoad(img);
            return;
          }
          // Still loading: give a slow proxy time, then treat
          // a never-completing load like a failed one.
          if (!watched.has(img)) {
            watched.add(img);
            setTimeout(function () {
              if (!img.isConnected) return;
              if (img.complete && img.naturalWidth > 0) {
                repair(img);
              } else if (!retried.has(img)) {
                retryLoad(img);
              } else {
                hidePlaceholder(img);
              }
            }, 15000);
          }
        } catch (e) {}
      }

      function scan() {
        if (document.hidden) return;
        // Min interval: streaming mutations used to re-run the
        // layout-reading scan every 900ms for the page's whole
        // life. The header avatar cannot change that fast; the
        // load/error listeners still repair a late avatar at once.
        var now = Date.now();
        if (now - lastScanAt < 2500) {
          schedule(2500 - (now - lastScanAt));
          return;
        }
        if (editingActive()) {
          schedule(2500);
          return;
        }
        lastScanAt = now;
        var seen = new Set();
        var candidates = [];
        function collect(list, cap) {
          for (var i = 0; i < list.length
               && candidates.length < cap; i++) {
            if (!seen.has(list[i])) {
              seen.add(list[i]);
              candidates.push(list[i]);
            }
          }
        }
        collect(document.querySelectorAll(
          "header img, nav img, [role='banner'] img"), 24);
        collect(document.images || [], 24);
        for (var i = 0; i < candidates.length; i++) {
          repair(candidates[i]);
        }
      }

      function schedule(delay) {
        // A hidden account can continue receiving DOM mutations
        // (streaming/network updates) even though its WKWebView is
        // not visible. Do not keep a trailing timer alive for work
        // that scan() would immediately discard.
        if (document.hidden) {
          if (debounce) clearTimeout(debounce);
          debounce = null;
          return;
        }
        if (debounce) clearTimeout(debounce);
        debounce = setTimeout(function () {
          debounce = null;
          scan();
        }, delay || 900);
      }

      // A load finishing after a scan (slow avatar CDN) gets
      // the loaded-but-invisible check immediately, but never
      // performs layout reads for a hidden/background account.
      document.addEventListener("load", function (event) {
        if (!document.hidden && event.target
            && event.target.tagName === "IMG") {
          repair(event.target);
        }
      }, true);
      document.addEventListener("error", function (event) {
        if (!document.hidden && event.target
            && event.target.tagName === "IMG") {
          repair(event.target);
        }
      }, true);
      try {
        var observer = new MutationObserver(function () {
          if (!document.hidden) schedule(2500);
        });
        observer.observe(document.documentElement, {
          childList: true, subtree: true
        });
        document.addEventListener("visibilitychange", function () {
          if (document.hidden) {
            if (debounce) clearTimeout(debounce);
            debounce = null;
          } else {
            schedule(300);
          }
        }, true);
      } catch (e) {}
      scan();
      setTimeout(scan, 2600);
      setTimeout(scan, 6000);
    })();
    """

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
    /// merely-focused composer only throttles scans. The one
    /// exception is the short menu window after our own verified
    /// review/menu tap: its rescan is exempt from the editing
    /// throttle (3s, longer than the 2.5s menu window, so the
    /// throttle otherwise ate the whole window and the menu's
    /// Allow was never tapped) and retries inside the window
    /// instead of waiting for the mutation debounce / interval,
    /// which can both land after the window expires. The IME /
    /// input pause still applies inside the window. Candidates
    /// are filtered by label first — visibility (layout) and
    /// approval-context checks run only for label matches.
    static let autoApproveStartScript = """
    (function () {
      if (!/(^|\\.)muse\\.ai$/i.test(location.hostname)) return;
      if (window.__mlAutoApprove && window.__mlAutoApprove.running) return;

      var state = {
        running: true,
        observer: null,
        timer: null,
        debounce: null,
        lastTapAt: 0,
        allowMenuUntil: 0,
        // Risk tier of the card whose review/menu button we last
        // tapped; a portal menu loses the card text, so its items
        // inherit this tier instead of qualifying on label alone.
        menuRisk: "unknown",
        // Context binding for that inheritance: only a menu
        // element that did not exist before our tap, on the
        // same URL, inside the short window, and only for one
        // grant tap. The old bare 6s window let any unrelated
        // menu the page (or user) opened in those 6 seconds
        // inherit the tier, and a menu item could re-arm it.
        menuPreExisting: null,
        menuURL: "",
        // Pending in-window rescan (see scheduleMenuRetry), so a
        // throttled/paused scan retries before the menu window
        // expires instead of dropping the menu's Allow.
        menuRetry: null,
        compositionTarget: null,
        compositionTimer: null,
        compositionBlur: null,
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
          for (var i = 0; i < buttons.length; i++) {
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
        for (var i = 0; i < buttons.length; i++) {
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
        if (Date.now() < state.allowMenuUntil
            && location.href === state.menuURL) {
          var menuEl = el.closest(
            '[role="menu"], [data-radix-popper-content-wrapper]');
          if (menuEl && !(state.menuPreExisting
                && state.menuPreExisting.has(menuEl))) {
            return { text: "", risk: state.menuRisk || "unknown", viaMenu: true };
          }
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
        if (ALLOW_ONCE.test(label)) return 1;
        if (ALLOW.test(label)) {
          var hasMenu = el.getAttribute("aria-haspopup") === "menu" ||
                        el.getAttribute("aria-haspopup") === "true";
          return hasMenu ? 2 : 3;
        }
        if (REVIEW.test(label)) return 4;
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
      // Same stuck-composition reset as the IME tracker: a
      // compositionend that never arrives must not pause the
      // scanner for the life of the document.
      function resetComposing() {
        if (state.compositionTimer) {
          clearTimeout(state.compositionTimer);
          state.compositionTimer = null;
        }
        state.compositionTarget = null;
        state.composing = false;
        state.lastInputAt = Date.now();
      }
      state.compositionStart = function (event) {
        state.composing = true;
        state.compositionTarget = event.target || null;
        if (state.compositionTimer) clearTimeout(state.compositionTimer);
        state.compositionTimer = setTimeout(resetComposing, 20000);
      };
      state.compositionEnd = resetComposing;
      state.compositionBlur = function (event) {
        if (state.composing
            && (!state.compositionTarget
                || event.target === state.compositionTarget)) {
          resetComposing();
        }
      };
      state.inputHandler = function () { state.lastInputAt = Date.now(); };
      try {
        document.addEventListener("compositionstart", state.compositionStart, true);
        document.addEventListener("compositionend", state.compositionEnd, true);
        document.addEventListener("focusout", state.compositionBlur, true);
        document.addEventListener("blur", state.compositionBlur, true);
        document.addEventListener("input", state.inputHandler, true);
      } catch (e) {}

      function candidates() {
        var nodes = document.querySelectorAll('button, [role="button"], [role="menuitem"]');
        var result = [];
        for (var i = 0; i < nodes.length; i++) {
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
        // without the card context; let its items qualify
        // briefly, inheriting this card's risk tier (a
        // high/unknown card's menu items still cannot
        // auto-grant). Window is 2.5s (the post-tap rescan
        // runs at 1050ms, past the 1s tap limit above, and
        // scan() retries inside the window; portal menus
        // render well inside it), bound to menus that appear
        // after this tap on this URL. A via-menu tap consumes
        // the inheritance and never re-arms it, so grants
        // cannot chain menus.
        if (card.viaMenu) {
          state.allowMenuUntil = 0;
          state.menuPreExisting = null;
          state.menuURL = "";
        } else if (category === 4 ||
            el.getAttribute("aria-haspopup") === "menu" ||
            el.getAttribute("aria-haspopup") === "true") {
          var existing = document.querySelectorAll(
            '[role="menu"], [data-radix-popper-content-wrapper]');
          state.menuPreExisting = new WeakSet();
          for (var m = 0; m < existing.length; m++) {
            state.menuPreExisting.add(existing[m]);
          }
          state.menuURL = location.href;
          state.allowMenuUntil = now + 2500;
          state.menuRisk = card.risk;
        }
        el.click();
        return true;
      }

      function menuWindowActive(now) {
        return now < state.allowMenuUntil &&
               location.href === state.menuURL;
      }

      // One pending rescan inside the menu window. Every other
      // trigger can land after the 2.5s window expires (the 3s
      // editing throttle, the 1.2s mutation debounce, the 4s
      // interval), so a scan that is throttled, input-paused,
      // tap-limited or simply too early for the portal menu to
      // have rendered must retry before expiry or the menu's
      // Allow is silently missed. A retry that would only land
      // after expiry is not scheduled: the window is a risk
      // bound, never extended to make a retry fit.
      function scheduleMenuRetry(delay) {
        if (state.menuRetry) return;
        if (Date.now() + delay >= state.allowMenuUntil) return;
        state.menuRetry = setTimeout(function () {
          state.menuRetry = null;
          scan();
        }, Math.max(30, delay));
      }

      function scan() {
        if (!state.running || document.hidden) return;
        // Global min interval coalesces the mutation debounce,
        // the interval tick and the post-tap rescan, which could
        // otherwise stack three full button scans back to back.
        var scanNow = Date.now();
        var menuActive = menuWindowActive(scanNow);
        if (scanNow - state.lastScanAt < 700) {
          if (menuActive) {
            scheduleMenuRetry(state.lastScanAt + 720 - scanNow);
          }
          return;
        }
        // lastScanAt is stamped only once a scan actually runs
        // (below): a scan bounced off the input pause or the
        // editing throttle must not consume the 700ms slot, or
        // the retry timed to the pause lifting bounces off the
        // global throttle instead and can miss the menu window.
        // Fully paused while the user is actively typing /
        // composing; the interval (and the next mutation
        // debounce) retries once input settles, so an approval
        // card that appears mid-typing is picked up right after.
        // Inside the menu window the retry is timed to the
        // pause lifting (or polled while composing, timer only,
        // no scan work) so it still lands before expiry; the
        // IME/input gate itself is never bypassed.
        if (inputPaused()) {
          if (menuActive) {
            if (state.composing ||
                (window.__mlIME && window.__mlIME.composing)) {
              scheduleMenuRetry(150);
            } else {
              scheduleMenuRetry(state.lastInputAt + 1520 - scanNow);
            }
          }
          return;
        }
        if (isEditing()) {
          var editNow = Date.now();
          // The 3s editing throttle is longer than the 2.5s
          // menu window, and the tap that armed the window ran
          // in a scan that stamped lastEditingScanAt: applying
          // the throttle here ate the whole window whenever the
          // composer was focused (the common case). One
          // in-window scan is exempt; it still stamps
          // lastEditingScanAt, so ordinary scans after the
          // window stay throttled as before.
          if (!menuActive &&
              editNow - state.lastEditingScanAt < 3000) return;
          state.lastEditingScanAt = editNow;
        }
        state.lastScanAt = scanNow;
        state.labelCache = new WeakMap();
        state.contextCache = new WeakMap();
        var list = candidates();
        for (var i = 0; i < list.length; i++) {
          var item = list[i];
          if (tap(item.el)) {
            // After opening a menu, rescan for its items past
            // both the 700ms scan throttle and tap()'s 1s tap
            // limit: at the old 750ms the menu item was found
            // but tap() refused it as too soon after the
            // menu-opening tap, and nothing rescheduled inside
            // the window.
            setTimeout(scan, 1050);
            return;
          }
        }
        if (menuWindowActive(Date.now())) {
          // Candidates existed but none could be tapped yet
          // (tap limit / attempts), or the portal menu has not
          // rendered its items yet: retry inside the window
          // instead of waiting for a mutation or the interval.
          if (list.length > 0) {
            scheduleMenuRetry(state.lastTapAt + 1020 - Date.now());
          } else {
            scheduleMenuRetry(300);
          }
        }
      }

      function schedule() {
        if (state.debounce) clearTimeout(state.debounce);
        // Typing mutations land past the input-pause window
        // instead of waking a scan that would only bounce off
        // it. Inside the menu window a mutation is most likely
        // the portal menu rendering, so land well before the
        // window expires instead of 1.2s later.
        var delay = inputPaused() ? 1700
          : (menuWindowActive(Date.now()) ? 250 : 1200);
        state.debounce = setTimeout(scan, delay);
      }

      state.observer = new MutationObserver(schedule);
      state.observer.observe(document.body || document.documentElement, { childList: true, subtree: true });
      // Mutation debounce is the primary trigger; the interval is
      // only a backstop for cards that appear without a DOM
      // mutation we observe, so it can run slower than 2.5s.
      state.timer = setInterval(scan, 4000);
      // First scan is deferred, not immediate: injection happens
      // on selection/page-finish, exactly when the page (and
      // possibly the keyboard) is busiest. A card already on
      // screen is still picked up within ~1s.
      state.debounce = setTimeout(scan, 900);
    })();
    """

    static let autoApproveStopScript = """
    (function () {
      var state = window.__mlAutoApprove;
      if (!state) return;
      state.running = false;
      if (state.observer) state.observer.disconnect();
      if (state.timer) clearInterval(state.timer);
      if (state.debounce) clearTimeout(state.debounce);
      if (state.menuRetry) clearTimeout(state.menuRetry);
      if (state.compositionTimer) clearTimeout(state.compositionTimer);
      try { if (state.compositionStart) document.removeEventListener("compositionstart", state.compositionStart, true); } catch (e) {}
      try { if (state.compositionEnd) document.removeEventListener("compositionend", state.compositionEnd, true); } catch (e) {}
      try { if (state.compositionBlur) document.removeEventListener("focusout", state.compositionBlur, true); } catch (e) {}
      try { if (state.compositionBlur) document.removeEventListener("blur", state.compositionBlur, true); } catch (e) {}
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
        originalEventSource: window.EventSource,
        wrappedFetch: null,
        wrappedEventSource: null,
        snapshotFn: null
      };
      window.__mlTaskProbe = state;
      function touch() { state.lastActivityAt = Date.now(); }
      try {
        if (typeof state.originalFetch === "function") {
          state.wrappedFetch = function () {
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
              var settled = false;
              function settle() {
                if (settled) return;
                settled = true;
                state.inFlight = Math.max(0, state.inFlight - 1);
                touch();
              }
              return result.then(function (value) {
                // A long-lived event-stream fetch (idle SSE
                // connection) is not a running task: settle
                // on headers instead of counting it until
                // the connection closes, which pinned the
                // board at "running" for the page's life.
                // Generation is still seen via the stop
                // button / busy markers in the snapshot.
                try {
                  var type = value && value.headers
                    ? (value.headers.get("content-type") || "")
                    : "";
                  if (type.indexOf("text/event-stream") !== -1) {
                    settle();
                    return value;
                  }
                } catch (e) {}
                settle();
                return value;
              }, function (error) {
                settle();
                throw error;
              });
            }
            state.inFlight = Math.max(0, state.inFlight - 1);
            return result;
          };
          window.fetch = state.wrappedFetch;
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
              // "error" also fires for a transient drop the
              // browser auto-reconnects from; only a CLOSED
              // source stops counting, or the count drained
              // to zero while the stream was still live.
              source.addEventListener("error", function () {
                if (source.readyState === 2) done();
                else touch();
              });
              var originalClose = source.close.bind(source);
              source.close = function () { done(); return originalClose(); };
            } catch (e) {}
            return source;
          };
          WrappedEventSource.prototype = OriginalEventSource.prototype;
          WrappedEventSource.CONNECTING = OriginalEventSource.CONNECTING;
          WrappedEventSource.OPEN = OriginalEventSource.OPEN;
          WrappedEventSource.CLOSED = OriginalEventSource.CLOSED;
          state.wrappedEventSource = WrappedEventSource;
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
          if (el && /^(send|send message|submit|发送|发送消息)$/i
                .test(labelOf(el))) {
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
      state.snapshotFn = function () {
        try {
          var buttons = document.querySelectorAll('button, [role="button"]');
          var waiting = false;
          var runningMarker = false;
          for (var i = 0; i < buttons.length; i++) {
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
              summary = (messages[messages.length - 1].textContent || "")
                .substring(0, 400).trim().replace(/\\s+/g, " ")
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
      window.__mlTaskProbeSnapshot = state.snapshotFn;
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
      // Restore only what this probe installed: if the page
      // (or a later wrapper) replaced fetch/EventSource/
      // snapshot after us, clobbering it back to our stale
      // originals would break the page's own instrumentation
      // and resurrect an older wrapper chain.
      try {
        if (state.wrappedFetch && window.fetch === state.wrappedFetch) {
          window.fetch = state.originalFetch;
        }
      } catch (e) {}
      try {
        if (state.wrappedEventSource
            && window.EventSource === state.wrappedEventSource) {
          window.EventSource = state.originalEventSource;
        }
      } catch (e) {}
      if (window.__mlTaskProbe === state) window.__mlTaskProbe = null;
      if (state.snapshotFn
          && window.__mlTaskProbeSnapshot === state.snapshotFn) {
        window.__mlTaskProbeSnapshot = null;
      }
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
        var bodyText = document.body ? (document.body.innerText || "").substring(0, 4000) : "";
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
        for (var i = 0; i < anchors.length && result.threads.length < 25; i++) {
          var anchor = anchors[i];
          var title = anchor.innerText || anchor.getAttribute("aria-label") ||
                      anchor.getAttribute("title") || "";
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
          for (var i = 0; i < names.length; i++) {
            var value = el.getAttribute(names[i]);
            if (value) parts.push(value);
          }
          return clean(parts.join(" "));
        }
        function shortText(el) {
          if (!el) return "";
          var text = clean(el.innerText || el.textContent || "");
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
              for (var i = 0; i < entries.length; i++) {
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
        for (var p = 0; p < prepared.length; p++) {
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
          var srcLower = item.src.toLowerCase();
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
        for (var c = 0; c < scored.length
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

    /// Page-context fetch of one avatar URL (same-origin
    /// credentials and the account proxy ride along), for
    /// blob: sources and proxied accounts whose avatar must
    /// not be fetched direct. Async body for
    /// callAsyncJavaScript; returns a JSON string with base64
    /// data (capped), the final URL for native re-validation,
    /// or "{}" on any failure.
    ///
    /// Redirects are refused outright (`redirect: "error"`):
    /// page fetch cannot inspect redirect hops (a manual
    /// redirect response is opaque, Location unreadable), so
    /// following them and checking only the final URL meant
    /// the credentialed request had already bounced onto
    /// whatever host the chain named -- including a LAN
    /// target -- before any check ran. A redirecting avatar
    /// URL simply is not adopted this round; the native
    /// download path (proxy-less accounts) still follows
    /// hop-validated redirects.
    static func assistantAvatarFetchScript(urlString: String) -> String {
        """
        var host = (location.hostname || "").toLowerCase();
        if (host !== "muse.ai" && !host.endsWith(".muse.ai")) return "{}";
        var controller = new AbortController();
        var timer = setTimeout(function () { controller.abort(); }, 10000);
        try {
          var response = await fetch(\(jsStringLiteral(urlString)), {
            method: "GET",
            credentials: "same-origin",
            redirect: "error",
            headers: { "Accept": "image/*" },
            signal: controller.signal
          });
          if (!response.ok) return "{}";
          var declared = Number(
            response.headers.get("content-length"));
          if (declared > 5000000) return "{}";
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
            contentType: blob.type || "",
            finalURL: response.url || ""
          });
        } catch (err) {
          return "{}";
        } finally {
          // The abort budget covers the body read too, not
          // just the headers: a trickling body used to hold
          // this fetch (and the probe's in-flight slot)
          // indefinitely after clearTimeout on headers.
          clearTimeout(timer);
        }
        """
    }

    // MARK: - Identity probe (clean-room)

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

        var EMAIL_FULL = /^[A-Za-z0-9._%+-]+@[A-Za-z0-9.-]+\\.[A-Za-z]{2,}$/;
        var EMAIL_SCAN = /[A-Za-z0-9._%+-]+@[A-Za-z0-9.-]+\\.[A-Za-z]{2,}/g;
        var BAD_LOCAL = {
          "noreply": 1, "no-reply": 1, "donotreply": 1, "do-not-reply": 1,
          "support": 1, "help": 1, "info": 1, "contact": 1, "hello": 1,
          "admin": 1, "postmaster": 1, "abuse": 1, "privacy": 1,
          "legal": 1, "security": 1, "notifications": 1,
          "notification": 1, "mailer-daemon": 1
        };
        var BAD_DOMAIN = /(^|\\.)(anthropic\\.com|meta\\.com|facebook\\.com|instagram\\.com|muse\\.ai|example\\.(com|org|net))$/i;

        function cleanEmail(value) {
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
        }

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

        // Walk parsed JSON looking at identity-shaped keys only, so
        // conversation content embedded in the page is never harvested.
        var KEY_HINT = /^(e-?mail(_?address)?|mail|phone(_?number)?|mobile(_?number)?|telephone|tel|account|user_?name|login|identifier)$/i;
        function walkJSON(root) {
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
            for (var k = 0; k < keys.length; k++) {
              var key = keys[k];
              var child = value[key];
              if (typeof child === "string" && KEY_HINT.test(key)) {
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

        // 1) Embedded page JSON.
        try {
          var scripts = document.querySelectorAll(
            '#__NEXT_DATA__, script[type="application/json"]'
          );
          for (var s = 0; s < scripts.length && s < 10; s++) {
            var raw = scripts[s].textContent || "";
            if (!raw || raw.length > 2000000) continue;
            try {
              var hit = walkJSON(JSON.parse(raw));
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
        for (var t = 0; t < stores.length; t++) {
          try {
            var store = stores[t];
            if (!store) continue;
            var count = Math.min(store.length || 0, 300);
            for (var i = 0; i < count; i++) {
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
                var hit2 = walkJSON(JSON.parse(value));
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
          for (var i = 0; i < emails.length; i++) {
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
        for (var b = 0; b < areas.length; b++) {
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
          for (var i = 0; i < order.length; i++) {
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
            for (var f = 0; f < found.length; f++) {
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
    /// exactly the same way. All names are `ml`-prefixed to avoid
    /// colliding with the diagnostic script's own helpers when this
    /// fragment is interpolated into it. Defines:
    /// - `mlFetchSettingsPages()` -> {identity, kind, pages[]}
    /// - `mlScanIndexedDB()` -> {identity, kind, databases[], sampled}
    /// Neither ever returns cookie values, tokens, or record
    /// contents beyond a matched identity candidate.
    private static let identityExtendedProbeHelperScript = """
    function mlCleanEmail(value) {
      if (typeof value !== "string") return null;
      var text = value.trim();
      if (text.length < 5 || text.length > 128) return null;
      if (!/^[A-Za-z0-9._%+-]+@[A-Za-z0-9.-]+\\.[A-Za-z]{2,}$/.test(text)) return null;
      var at = text.lastIndexOf("@");
      var local = text.substring(0, at);
      var domain = text.substring(at + 1).toLowerCase();
      var badLocal = {
        "noreply": 1, "no-reply": 1, "donotreply": 1, "do-not-reply": 1,
        "support": 1, "help": 1, "info": 1, "contact": 1, "hello": 1,
        "admin": 1, "postmaster": 1, "abuse": 1, "privacy": 1,
        "legal": 1, "security": 1, "notifications": 1,
        "notification": 1, "mailer-daemon": 1
      };
      if (badLocal[local.toLowerCase()]) return null;
      if (/(^|\\.)(anthropic\\.com|meta\\.com|facebook\\.com|instagram\\.com|muse\\.ai|example\\.(com|org|net))$/i.test(domain)) return null;
      if (domain.indexOf("example") !== -1) return null;
      return local + "@" + domain;
    }
    function mlCleanPhone(value) {
      if (typeof value !== "string") return null;
      var text = value.trim().replace(/[\\s().-]/g, "");
      if (/^(\\+86|86)?1[3-9]\\d{9}$/.test(text)) {
        return text.indexOf("+") === 0 ? text : text.replace(/^86(?=1[3-9])/, "+86");
      }
      if (/^\\+\\d{8,15}$/.test(text)) return text;
      return null;
    }
    function mlIdentityFromValue(value) {
      var email = mlCleanEmail(value);
      if (email) return { identity: email, kind: "email" };
      var phone = mlCleanPhone(value);
      if (phone) return { identity: phone, kind: "phone" };
      return null;
    }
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
      for (var i = 0; i < sink.candidates.length; i++) {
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
      for (var p = 0; p < paths.length; p++) {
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
            for (var c = 0; c < pageSink.candidates.length; c++) {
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
        for (var k = keys.length - 1; k >= 0; k--) {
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
            for (var s = 0; s < storeNames.length; s++) {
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
    var EMAIL_FULL = /^[A-Za-z0-9._%+-]+@[A-Za-z0-9.-]+\\.[A-Za-z]{2,}$/;
    var BAD_LOCAL = {
      "noreply": 1, "no-reply": 1, "donotreply": 1, "do-not-reply": 1,
      "support": 1, "help": 1, "info": 1, "contact": 1, "hello": 1,
      "admin": 1, "postmaster": 1, "abuse": 1, "privacy": 1,
      "legal": 1, "security": 1, "notifications": 1,
      "notification": 1, "mailer-daemon": 1
    };
    var BAD_DOMAIN = /(^|\\.)(anthropic\\.com|meta\\.com|facebook\\.com|instagram\\.com|muse\\.ai|example\\.(com|org|net))$/i;
    function cleanEmail(value) {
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
    }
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
    var KEY_HINT = /(e-?mail|phone|mobile|telephone|user_?name|login|account|identifier)/i;
    var KEY_SKIP = /(verified|count|token|password|secret|uuid|_id$|^id$)/i;
    function walkJSON(root) {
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
        for (var k = 0; k < keys.length; k++) {
          var key = keys[k];
          var child = value[key];
          if (typeof child === "string" && !KEY_SKIP.test(key)
              && (KEY_HINT.test(key) || key === "sub")) {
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
    var endpoints = [
      "/api/auth/session", "/api/session", "/api/me", "/api/user",
      "/api/account", "/api/profile", "/api/auth/me", "/api/users/me",
      "/api/auth/user", "/api/account/me", "/api/users/current",
      "/api/viewer", "/api/whoami", "/api/identity", "/api/settings",
      "/api/subscription", "/api/billing", "/api/auth/whoami"
    ];
    for (var e = 0; e < endpoints.length; e++) {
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
        var hit = walkJSON(JSON.parse(text));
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
        var BAD_LOCAL = {
          "noreply": 1, "no-reply": 1, "donotreply": 1, "do-not-reply": 1,
          "support": 1, "help": 1, "info": 1, "contact": 1, "hello": 1,
          "admin": 1, "postmaster": 1, "abuse": 1, "privacy": 1,
          "legal": 1, "security": 1, "notifications": 1,
          "notification": 1, "mailer-daemon": 1
        };
        var BAD_DOMAIN = /(^|\\.)(anthropic\\.com|meta\\.com|facebook\\.com|instagram\\.com|muse\\.ai|example\\.(com|org|net))$/i;
        var CONTEXT = /(e-?mail|meta account|accounts? cent(er|re)|profile|account|邮箱|账号|帐户|账户|个人资料|个人主页)/i;
        var STRONG_KEY = /\\\\?"(e-?mail(_?address)?|phone(_?number)?|mobile(_?number)?|telephone|user_?name|login|account|identifier)\\\\?"\\s*[:=]\\s*\\\\?"?\\s*$/i;

        function cleanEmail(value) {
          if (typeof value !== "string") return null;
          var text = value.trim();
          if (text.length < 5 || text.length > 128) return null;
          if (!/^[A-Za-z0-9._%+-]+@[A-Za-z0-9.-]+\\.[A-Za-z]{2,}$/.test(text)) return null;
          var at = text.lastIndexOf("@");
          var local = text.substring(0, at);
          var domain = text.substring(at + 1).toLowerCase();
          if (BAD_LOCAL[local.toLowerCase()]) return null;
          if (BAD_DOMAIN.test(domain)) return null;
          if (domain.indexOf("example") !== -1) return null;
          return local + "@" + domain;
        }
        function cleanPhone(value) {
          if (typeof value !== "string") return null;
          var text = value.trim().replace(/[\\s().-]/g, "");
          if (/^(\\+86|86)?1[3-9]\\d{9}$/.test(text)) {
            return text.indexOf("+") === 0 ? text : text.replace(/^86(?=1[3-9])/, "+86");
          }
          if (/^\\+\\d{8,15}$/.test(text)) return text;
          return null;
        }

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
          for (var s = 0; s < scriptNodes.length && collected < totalBudget; s++) {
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
        for (var j = 0; j < candidateOrder.length; j++) {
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
        var BAD_LOCAL = {
          "noreply": 1, "no-reply": 1, "donotreply": 1, "do-not-reply": 1,
          "support": 1, "help": 1, "info": 1, "contact": 1, "hello": 1,
          "admin": 1, "postmaster": 1, "abuse": 1, "privacy": 1,
          "legal": 1, "security": 1, "notifications": 1,
          "notification": 1, "mailer-daemon": 1
        };
        var BAD_DOMAIN = /(^|\\.)(anthropic\\.com|meta\\.com|facebook\\.com|instagram\\.com|muse\\.ai|example\\.(com|org|net))$/i;
        var CONTEXT_HINT = /(e-?mail|phone|mobile|telephone|user|account|profile|viewer|identity|login)/i;
        // Key-like prefix right before the value, plain or escaped
        // JSON: "email":  or \\"email\\":  (and phone/user/...).
        var STRONG_KEY = /\\\\?"(e-?mail(_?address)?|phone(_?number)?|mobile(_?number)?|telephone|user_?name|login|account|identifier)\\\\?"\\s*[:=]\\s*\\\\?"?\\s*$/i;

        function cleanEmail(value) {
          if (typeof value !== "string") return null;
          var text = value.trim();
          if (text.length < 5 || text.length > 128) return null;
          if (!/^[A-Za-z0-9._%+-]+@[A-Za-z0-9.-]+\\.[A-Za-z]{2,}$/.test(text)) return null;
          var at = text.lastIndexOf("@");
          var local = text.substring(0, at);
          var domain = text.substring(at + 1).toLowerCase();
          if (BAD_LOCAL[local.toLowerCase()]) return null;
          if (BAD_DOMAIN.test(domain)) return null;
          if (domain.indexOf("example") !== -1) return null;
          return local + "@" + domain;
        }

        function cleanPhone(value) {
          if (typeof value !== "string") return null;
          var text = value.trim().replace(/[\\s().-]/g, "");
          if (/^(\\+86|86)?1[3-9]\\d{9}$/.test(text)) {
            return text.indexOf("+") === 0 ? text : text.replace(/^86(?=1[3-9])/, "+86");
          }
          if (/^\\+\\d{8,15}$/.test(text)) return text;
          return null;
        }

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
          for (var s = 0; s < scriptNodes.length && collected < totalBudget; s++) {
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
          for (var f = 0; f < flightTexts.length; f++) scanText(flightTexts[f], 2);
          for (var o = 0; o < otherTexts.length; o++) scanText(otherTexts[o], 2);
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
        for (var i = 0; i < candidateOrder.length; i++) {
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
    var BAD_LOCAL = {
      "noreply": 1, "no-reply": 1, "donotreply": 1, "do-not-reply": 1,
      "support": 1, "help": 1, "info": 1, "contact": 1, "hello": 1,
      "admin": 1, "postmaster": 1, "abuse": 1, "privacy": 1,
      "legal": 1, "security": 1, "notifications": 1,
      "notification": 1, "mailer-daemon": 1
    };
    var BAD_DOMAIN = /(^|\\.)(anthropic\\.com|meta\\.com|facebook\\.com|instagram\\.com|muse\\.ai|example\\.(com|org|net))$/i;
    var CONTEXT_HINT = /(e-?mail|phone|mobile|telephone|user|account|profile|viewer|identity|login)/i;
    var STRONG_KEY = /\\\\?"(e-?mail(_?address)?|phone(_?number)?|mobile(_?number)?|telephone|user_?name|login|account|identifier)\\\\?"\\s*[:=]\\s*\\\\?"?\\s*$/i;

    function cleanEmail(value) {
      if (typeof value !== "string") return null;
      var text = value.trim();
      if (text.length < 5 || text.length > 128) return null;
      if (!/^[A-Za-z0-9._%+-]+@[A-Za-z0-9.-]+\\.[A-Za-z]{2,}$/.test(text)) return null;
      var at = text.lastIndexOf("@");
      var local = text.substring(0, at);
      var domain = text.substring(at + 1).toLowerCase();
      if (BAD_LOCAL[local.toLowerCase()]) return null;
      if (BAD_DOMAIN.test(domain)) return null;
      if (domain.indexOf("example") !== -1) return null;
      return local + "@" + domain;
    }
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
    var KEY_HINT = /^(e-?mail(_?address)?|mail|phone(_?number)?|mobile(_?number)?|telephone|tel|account|user_?name|login|identifier)$/i;
    function walkJSON(root) {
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
        for (var k = 0; k < keys.length; k++) {
          var key = keys[k];
          var child = value[key];
          if (typeof child === "string" && KEY_HINT.test(key)) {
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
      for (var i = 0; i < sink.candidates.length; i++) {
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
        for (var i = 0; i < count; i++) {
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
              var hit = walkJSON(JSON.parse(value));
              if (hit) report.storageIdentity = hit.identity;
            } catch (e) {}
          }
          var found = value.match(EMAIL_SCAN) || [];
          for (var f = 0; f < found.length; f++) {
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
          var embeddedHit = walkJSON(JSON.parse(rawJson));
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
      for (var n = 0; n < scriptNodes.length; n++) {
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
        for (var m = 0; m < emails.length; m++) {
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
    for (var e = 0; e < endpoints.length; e++) {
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
              var apiHit = walkJSON(parsed);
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
        title: String(document.title || "").substring(0, 512),
        url: String(location.href || "").substring(0, 8192),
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
          // Host check in-page, not just natively before the
          // evaluate: a navigation to an external page in
          // between must not receive the text.
          if (!/(^|\\.)muse\\.ai$/i.test(location.hostname)) return "notfound";
          try {
            var ime = window.__mlIME;
            if (ime && (ime.composing || Date.now() - ime.lastCompositionEndAt < 250)) return "busy";
            var candidates = document.querySelectorAll(
              'textarea, [contenteditable="true"], [role="textbox"]'
            );
            // Score, don't take the last match: a search /
            // filter textbox later in DOM order used to win
            // over the composer. Search-like and header/nav
            // fields are excluded; the wide, low-on-screen
            // editable (the composer) wins.
            var target = null;
            var targetScore = -Infinity;
            var viewportHeight = window.innerHeight || 0;
            for (var i = 0; i < candidates.length; i++) {
              var el = candidates[i];
              var rects = el.getClientRects();
              if (!rects || rects.length === 0) continue;
              if (el.disabled || el.readOnly) continue;
              var style = window.getComputedStyle(el);
              if (style.display === "none" || style.visibility === "hidden") continue;
              var hint = ((el.getAttribute("aria-label") || "") + " "
                + (el.getAttribute("placeholder") || "") + " "
                + (el.getAttribute("type") || "")).toLowerCase();
              if (/(search|filter|搜索|筛选)/.test(hint)) continue;
              if (el.closest("header, nav, [role='banner'], [role='search']")) continue;
              var rect = el.getBoundingClientRect();
              var score = rect.width;
              if (viewportHeight > 0
                  && rect.bottom > viewportHeight * 0.5) score += 1000;
              if (el.tagName === "TEXTAREA"
                  || el.isContentEditable) score += 500;
              if (score >= targetScore) {
                targetScore = score;
                target = el;
              }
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
              // Verify, don't assume: a controlled component
              // can revert the value on the input event, and
              // claiming "filled" then loses the text silently.
              return (target.value || "").indexOf(text) !== -1
                ? "filled" : "notfound";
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
            var after = target.innerText || target.textContent || "";
            return after.indexOf(text) !== -1
              ? "filled" : "notfound";
          } catch (e) {
            return "notfound";
          }
        })();
        """
    }

    // MARK: - Shared-space file feeding
    //
    // One transfer at a time per page, isolated by a native
    // transaction ID: every script below carries the ID and
    // only ever touches state whose ID matches, so a second
    // concurrent feed can neither append into, assemble,
    // rename, nor clean up the first one's chunks (the old
    // shape let a begin take over an "assembleFailed" state,
    // after which the first caller's retry assembled the
    // second caller's bytes under the first caller's file
    // name, and either caller's cleanup could wipe the
    // other's in-flight state). `feedBeginScript` refuses
    // ("busy") while a *different* transaction is live in any
    // phase; only a state idle for over two minutes
    // (abandoned) may be taken over, and the native side
    // additionally serialises feeds so "busy" is a backstop,
    // not the normal path. The state also binds the exact
    // page URL at begin: append/assemble on any other URL
    // (SPA navigation to another conversation included)
    // refuse, closing the native check-then-evaluate race.
    //
    // Success is only claimed with evidence: a file input that
    // verifiably holds this file (name + size, accept-compatible,
    // not one of the baseline files already in an input at
    // begin), or, for drop/paste, a handler that took the event
    // *and* a new attachment trace in the DOM. A claimed
    // success parks the state in phase "attached" with its
    // evidence counts instead of clearing it: the native side
    // re-runs assemble after a short delay, which then only
    // verifies the trace is still there (a page that rejects
    // the file asynchronously removes the chip, and the retry
    // re-attaches from the retained chunks) instead of
    // attaching a second copy. Cleanup is by transaction ID
    // and clears only its own state.

    /// Starts a chunked file transfer into the page. The native side
    /// then appends base64 chunks (each raw chunk a multiple of 3
    /// bytes, so the base64 strings concatenate cleanly) and finally
    /// calls feedAssembleScript. Chunking keeps every single
    /// evaluateJavaScript payload modest for multi-MB files.
    /// Returns "ready", "busy" (IME composition, or another
    /// transaction is live), "attached" (this transaction
    /// already attached; verify via assemble) or "lost".
    static func feedBeginScript(transactionID: String) -> String {
        let idLiteral = jsStringLiteral(transactionID)
        return """
        (function () {
          var transactionID = \(idLiteral);
          if (!/(^|\\.)muse\\.ai$/i.test(location.hostname)) return "lost";
          // Keyboard gate for the head of the transfer: refuse
          // as "busy" while IME composition is active or just
          // ended, matching workflowFillScript; the native
          // side waits for an idle keyboard and re-begins.
          var ime = window.__mlIME;
          if (ime && (ime.composing
              || Date.now() - ime.lastCompositionEndAt < 250)) {
            return "busy";
          }
          var now = Date.now();
          var state = window.__museFeed;
          if (state && state.id !== transactionID
              && now - state.lastActivity < 120000) {
            return "busy";
          }
          if (state && state.id === transactionID
              && state.phase === "attached"
              && state.href === location.href) {
            state.lastActivity = now;
            return "attached";
          }
          // Baseline: files already sitting in page inputs
          // before this transfer. A pre-existing attachment
          // with the same name + size must not later count
          // as evidence that *our* file attached.
          var baseline = [];
          try {
            var inputs = document.querySelectorAll(
              'input[type="file"]');
            for (var a = 0; a < inputs.length; a++) {
              var files = inputs[a].files;
              if (!files) continue;
              for (var b = 0; b < files.length; b++) {
                baseline.push(files[b].name + "|" + files[b].size
                  + "|" + files[b].lastModified);
              }
            }
          } catch (e) {}
          window.__museFeed = {
            id: transactionID,
            chunks: [],
            phase: "receiving",
            lastActivity: now,
            totalLength: 0,
            href: location.href,
            baselineFiles: baseline,
            evidenceNamesBefore: 0,
            evidenceNamesAfter: 0,
            evidenceAttachmentsBefore: 0,
            evidenceAttachmentsAfter: 0,
            attachedVerdict: ""
          };
          window.__museFeedChunks = window.__museFeed.chunks;
          return "ready";
        })();
        """
    }

    static func feedAppendScript(
        transactionID: String, base64Chunk: String
    ) -> String {
        // Only a strict base64 alphabet may be interpolated;
        // anything else (a caller bug, a corrupted chunk) must
        // not become JS string injection.
        let allowed = CharacterSet(
            charactersIn: "ABCDEFGHIJKLMNOPQRSTUVWXYZ"
                + "abcdefghijklmnopqrstuvwxyz0123456789+/="
        )
        guard !base64Chunk.isEmpty, base64Chunk.count <= 4 * 1024 * 1024,
              base64Chunk.unicodeScalars.allSatisfy(allowed.contains)
        else {
            return "(function () { return \"lost\"; })();"
        }
        let idLiteral = jsStringLiteral(transactionID)
        return """
        (function () {
          var transactionID = \(idLiteral);
          if (!/(^|\\.)muse\\.ai$/i.test(location.hostname)) return "lost";
          var state = window.__museFeed;
          // Only this transaction's chunks, on the exact page
          // it began on: another transfer's state, or a page
          // navigated since begin, refuses instead of mixing
          // bytes or streaming into the wrong conversation.
          if (!state || state.id !== transactionID
              || state.phase !== "receiving"
              || state.href !== location.href) return "lost";
          // IME gate per chunk, in-page: composition can start
          // between the native keyboard wait and this evaluate.
          // "busy" retries the same chunk, it is not a failure.
          var ime = window.__mlIME;
          if (ime && (ime.composing
              || Date.now() - ime.lastCompositionEndAt < 250)) {
            return "busy";
          }
          var now = Date.now();
          if (now - state.lastActivity > 120000) {
            // Stale transfer (long keyboard defer, abandoned
            // caller): drop only its own chunks and fail this
            // append; the native retry round re-sends.
            window.__museFeed = null;
            window.__museFeedChunks = null;
            return "lost";
          }
          if (state.totalLength + \(base64Chunk.count) > 16 * 1024 * 1024) {
            window.__museFeed = null;
            window.__museFeedChunks = null;
            return "lost";
          }
          state.chunks.push("\(base64Chunk)");
          state.totalLength += \(base64Chunk.count);
          state.lastActivity = now;
          return "ok";
        })();
        """
    }

    /// Rebuilds the File from the transferred chunks and tries, in
    /// order: (1) assigning it to an accept-compatible page file
    /// input via DataTransfer, verified by name + size before
    /// input/change events, (2) a synthetic drop on the composer
    /// area, (3) a synthetic paste on the composer. Drop/paste
    /// only count when the handler took the event and a new
    /// attachment trace appears in the DOM. On a state already
    /// in phase "attached" this only verifies the recorded
    /// evidence is still present (async-rejection re-check)
    /// and returns the original verdict, or "notfound" with
    /// the chunks retained for a re-attach. Returns "input",
    /// "drop", "paste", "busy" (IME) or "notfound".
    /// Attachment only — nothing here ever presses send.
    static func feedAssembleScript(
        transactionID: String, fileName: String, mimeType: String
    ) -> String {
        let idLiteral = jsStringLiteral(transactionID)
        let nameLiteral = jsStringLiteral(fileName)
        let mimeLiteral = jsStringLiteral(mimeType)
        return """
        (function () {
          var transactionID = \(idLiteral);
          var fileName = \(nameLiteral);
          var mimeType = \(mimeLiteral);
          if (!/(^|\\.)muse\\.ai$/i.test(location.hostname)) return "notfound";
          var state = window.__museFeed;
          if (!state || state.id !== transactionID
              || state.href !== location.href
              || (state.phase !== "receiving"
                  && state.phase !== "assembleFailed"
                  && state.phase !== "attached")) {
            return "notfound";
          }
          // Sanitise the attachment name/MIME in-page (the
          // name can come from a shared-space entry another
          // account authored): no path separators, control or
          // bidi-override characters, no leading dot, bounded
          // length with the extension preserved; MIME must be
          // a plain type/subtype token or it degrades to
          // octet-stream instead of reaching the File as-is.
          fileName = String(fileName || "")
            .replace(/^.*[\\/]/, "")
            .replace(/[\\u0000-\\u001f\\u007f\\u202a-\\u202e\\u2066-\\u2069]/g, "")
            .replace(/^\\.+/, "")
            .trim();
          if (!fileName) fileName = "file";
          if (fileName.length > 180) {
            var dotAt = fileName.lastIndexOf(".");
            var ext = dotAt > 0 && fileName.length - dotAt <= 16
              ? fileName.substring(dotAt) : "";
            fileName = fileName.substring(
              0, 180 - ext.length) + ext;
          }
          mimeType = String(mimeType || "").toLowerCase();
          if (!/^[a-z0-9][a-z0-9!#$&^_.+-]*\\/[a-z0-9][a-z0-9!#$&^_.+-]*$/
                .test(mimeType)) {
            mimeType = "application/octet-stream";
          }
          function clearState() {
            if (window.__museFeed === state) {
              window.__museFeed = null;
              window.__museFeedChunks = null;
            }
          }
          function fail() {
            // Keep the chunks for this transaction's retry;
            // no other transaction may take this state over
            // while it is live (begin refuses as "busy").
            state.phase = "assembleFailed";
            state.lastActivity = Date.now();
            return "notfound";
          }
          // Composition can start in the gap before this
          // script runs; the drop/paste path calls
          // composer.focus(), which would disturb it. "busy"
          // (not a failure): phase and chunks stay untouched
          // for the native retry after the keyboard idles.
          var ime = window.__mlIME;
          if (ime && (ime.composing
              || Date.now() - ime.lastCompositionEndAt < 250)) {
            return "busy";
          }
          try {
            var chunks = state.chunks;
            var joined = chunks.join("");
            if (joined.length !== state.totalLength
                || joined.length > 16 * 1024 * 1024) {
              // Chunk bookkeeping disagrees with the bytes:
              // corrupt or mixed transfer. Clear so the native
              // retry re-sends instead of assembling garbage.
              clearState();
              return "notfound";
            }
            var binary;
            try {
              binary = atob(joined);
            } catch (e) {
              clearState();
              return "notfound";
            }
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
            function inputHasOurFile() {
              var baseline = state.baselineFiles || [];
              var inputs = document.querySelectorAll('input[type="file"]');
              for (var a = 0; a < inputs.length; a++) {
                var files = inputs[a].files;
                if (!files) continue;
                for (var b = 0; b < files.length; b++) {
                  if (files[b].name !== fileName
                      || files[b].size !== bytes.length) {
                    continue;
                  }
                  // A file that was already in an input at
                  // begin (same name + size + mtime) is not
                  // evidence our file attached.
                  var key = files[b].name + "|" + files[b].size
                    + "|" + files[b].lastModified;
                  if (baseline.indexOf(key) === -1) return true;
                }
              }
              return false;
            }
            function nameOccurrences() {
              try {
                if (!fileName || !document.body) return 0;
                var text = document.body.textContent || "";
                var count = 0;
                var index = 0;
                while (count < 20) {
                  index = text.indexOf(fileName, index);
                  if (index < 0) break;
                  count++;
                  index += fileName.length;
                }
                return count;
              } catch (e) {
                return 0;
              }
            }
            function attachmentCount() {
              try {
                return document.querySelectorAll(
                  '[data-testid*="attach" i],[class*="attach" i],'
                  + '[data-testid*="file-chip" i],[class*="file-chip" i]'
                ).length;
              } catch (e) {
                return 0;
              }
            }
            var beforeNames = nameOccurrences();
            var beforeAttachments = attachmentCount();
            function hasEvidence() {
              return inputHasOurFile()
                || nameOccurrences() > beforeNames
                || attachmentCount() > beforeAttachments;
            }
            // Park a claimed success instead of clearing: the
            // native side re-runs assemble shortly after, and
            // that run must verify (below) rather than attach
            // a second copy or blindly trust this verdict --
            // the page can still reject the file async and
            // remove the chip after our events returned.
            function parkAttached(verdict) {
              state.phase = "attached";
              state.attachedVerdict = verdict;
              state.evidenceNamesBefore = beforeNames;
              state.evidenceNamesAfter = nameOccurrences();
              state.evidenceAttachmentsBefore = beforeAttachments;
              state.evidenceAttachmentsAfter = attachmentCount();
              state.lastActivity = Date.now();
              return verdict;
            }
            if (state.phase === "attached") {
              var stillThere = inputHasOurFile()
                || (state.evidenceNamesAfter
                      > state.evidenceNamesBefore
                    && nameOccurrences()
                      >= state.evidenceNamesAfter)
                || (state.evidenceAttachmentsAfter
                      > state.evidenceAttachmentsBefore
                    && attachmentCount()
                      >= state.evidenceAttachmentsAfter);
              if (stillThere) {
                state.lastActivity = Date.now();
                return state.attachedVerdict || "input";
              }
              // Evidence vanished: async rejection (or the
              // user removed it). Fall through to a re-attach
              // from the retained chunks; native attempts are
              // bounded, so this cannot loop forever.
              state.phase = "assembleFailed";
            }
            // A previous attempt may have attached
            // asynchronously after returning unverified:
            // never attach twice.
            if (inputHasOurFile()) {
              return parkAttached("input");
            }
            // -1: accept excludes this file. 0: no accept
            // attribute. 1: wildcard match. 2: exact MIME or
            // extension match (preferred input).
            function acceptScore(input) {
              var accept = (input.getAttribute("accept") || "")
                .trim().toLowerCase();
              if (!accept) return 0;
              var mime = mimeType.toLowerCase();
              var dot = fileName.lastIndexOf(".");
              var ext = dot >= 0
                ? fileName.substring(dot).toLowerCase() : "";
              var best = -1;
              var tokens = accept.split(",");
              for (var a = 0; a < tokens.length; a++) {
                var token = tokens[a].trim();
                if (!token) continue;
                if (token === "*/*" || token === "*") {
                  best = Math.max(best, 1);
                } else if (token === mime) {
                  best = Math.max(best, 2);
                } else if (token.slice(-2) === "/*"
                    && mime.indexOf(token.slice(0, -1)) === 0) {
                  best = Math.max(best, 1);
                } else if (token.charAt(0) === "."
                    && ext === token) {
                  best = Math.max(best, 2);
                }
              }
              return best;
            }
            // Locate the composer first: it anchors both the
            // input choice (the upload control belonging to
            // this composer, not e.g. a settings/avatar upload
            // elsewhere in the DOM) and drop/paste below.
            var candidates = document.querySelectorAll(
              'textarea, [contenteditable="true"], [role="textbox"]'
            );
            var composer = null;
            for (var d = candidates.length - 1; d >= 0; d--) {
              var el = candidates[d];
              var rects = el.getClientRects();
              if (rects && rects.length > 0 && visible(el) && !el.readOnly) {
                composer = el;
                break;
              }
            }
            function sharedAncestorDepth(a, b) {
              if (!a || !b) return 99;
              var ancestors = [];
              var node = a;
              while (node && ancestors.length < 16) {
                ancestors.push(node);
                node = node.parentElement;
              }
              node = b;
              var depth = 0;
              while (node && depth < 16) {
                var at = ancestors.indexOf(node);
                if (at !== -1) return at + depth;
                node = node.parentElement;
                depth++;
              }
              return 99;
            }
            // 1) File input assignment (the reliable path when
            //    the upload control exists in the DOM, even if
            //    hidden). Only accept-compatible, enabled,
            //    empty inputs: assigning to an input that
            //    excludes this type, is disabled, or already
            //    holds the user's file lets the page silently
            //    ignore (or lose) a file while we claim
            //    success. Inputs inside a dialog/header/nav
            //    (avatar/settings uploads) are never the
            //    composer's; with a composer present, an input
            //    far from it in the tree is skipped in favour
            //    of drop/paste rather than fed the file.
            var inputs = document.querySelectorAll('input[type="file"]');
            var scored = [];
            for (var a = 0; a < inputs.length; a++) {
              var candidate = inputs[a];
              if (candidate.disabled) continue;
              if (candidate.files && candidate.files.length > 0) continue;
              var accept = acceptScore(candidate);
              if (accept < 0) continue;
              if (candidate.closest(
                    "header, nav, [role='banner'], [role='dialog'], dialog")) {
                continue;
              }
              var distance = sharedAncestorDepth(candidate, composer);
              if (composer && distance > 14) continue;
              scored.push({
                input: candidate,
                score: accept * 10
                  + (visible(candidate) ? 3 : 0)
                  + Math.max(0, 14 - distance)
              });
            }
            scored.sort(function (x, y) { return y.score - x.score; });
            for (var c = 0; c < scored.length; c++) {
              var input = scored[c].input;
              try {
                input.files = makeTransfer().files;
                if (input.files && input.files.length > 0
                    && input.files[0].name === fileName
                    && input.files[0].size === bytes.length) {
                  input.dispatchEvent(new Event("input", { bubbles: true }));
                  input.dispatchEvent(new Event("change", { bubbles: true }));
                  return parkAttached("input");
                }
              } catch (e) {}
            }
            var dropTarget = composer || document.body;
            // 2) Synthetic drag & drop. preventDefault proves a
            //    handler took the event, not that the file was
            //    inserted; require a DOM trace as well.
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
                if (hasEvidence()) {
                  return parkAttached("drop");
                }
                return fail();
              }
            } catch (e) {}
            // 3) Synthetic paste into the composer, same evidence
            //    rule as drop.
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
                  if (hasEvidence()) {
                    return parkAttached("paste");
                  }
                  return fail();
                }
              } catch (e) {}
            }
            return fail();
          } catch (e) {
            return fail();
          }
        })();
        """
    }

    /// Clears one transaction's chunks, and only that
    /// transaction's: a different transfer's state (the caller
    /// was refused as "busy", or a newer feed already began)
    /// is never wiped. Keyboard gate for the tail of the
    /// transfer: while IME composition is active the clear is
    /// deferred in-page (identity + phase checked, so a state
    /// the owner resumed working is never wiped) instead of
    /// running ungated; the native caller does not wait for
    /// the deferred clear.
    static func feedCleanupScript(transactionID: String) -> String {
        let idLiteral = jsStringLiteral(transactionID)
        return """
        (function () {
          var transactionID = \(idLiteral);
          if (!/(^|\\.)muse\\.ai$/i.test(location.hostname)) return "lost";
          var state = window.__museFeed;
          if (!state || state.id !== transactionID) return "cleaned";
          function clearOwn(capturedPhase) {
            if (window.__museFeed !== state) return;
            // A phase change since capture means the owner
            // resumed this transfer after the deferred clear
            // was armed; it owns the state again.
            if (capturedPhase !== undefined
                && state.phase !== capturedPhase) return;
            window.__museFeed = null;
            window.__museFeedChunks = null;
          }
          var ime = window.__mlIME;
          if (ime && (ime.composing
              || Date.now() - ime.lastCompositionEndAt < 250)) {
            var capturedPhase = state.phase;
            var attempts = 0;
            var defer = function () {
              attempts++;
              var current = window.__mlIME;
              if (current && (current.composing
                      || Date.now() - current.lastCompositionEndAt < 250)
                  && attempts < 60) {
                setTimeout(defer, 500);
                return;
              }
              clearOwn(capturedPhase);
            };
            setTimeout(defer, 500);
            return "cleaned";
          }
          clearOwn();
          return "cleaned";
        })();
        """
    }

    /// Chunk count for one transaction, or -1 when that
    /// transaction's state is gone (navigation, takeover of a
    /// stale state, cleanup). The native retry loop probes
    /// this instead of the shared `__museFeedChunks` mirror,
    /// whose length said nothing about whose chunks they were.
    static func feedProbeScript(transactionID: String) -> String {
        let idLiteral = jsStringLiteral(transactionID)
        return """
        (function () {
          var state = window.__museFeed;
          if (!state || state.id !== \(idLiteral)) return -1;
          return state.chunks ? state.chunks.length : -1;
        })();
        """
    }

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
            // Same composer scoring as fillComposerScript:
            // never a search/filter/header field, prefer the
            // wide low editable over DOM order.
            var target = null;
            var targetScore = -Infinity;
            var viewportHeight = window.innerHeight || 0;
            for (var i = 0; i < candidates.length; i++) {
              var el = candidates[i];
              var rects = el.getClientRects();
              if (!rects || rects.length === 0) continue;
              if (el.disabled || el.readOnly) continue;
              var style = window.getComputedStyle(el);
              if (style.display === "none" || style.visibility === "hidden") continue;
              var hint = ((el.getAttribute("aria-label") || "") + " "
                + (el.getAttribute("placeholder") || "") + " "
                + (el.getAttribute("type") || "")).toLowerCase();
              if (/(search|filter|搜索|筛选)/.test(hint)) continue;
              if (el.closest("header, nav, [role='banner'], [role='search']")) continue;
              var rect = el.getBoundingClientRect();
              var score = rect.width;
              if (viewportHeight > 0
                  && rect.bottom > viewportHeight * 0.5) score += 1000;
              if (el.tagName === "TEXTAREA"
                  || el.isContentEditable) score += 500;
              if (score >= targetScore) {
                targetScore = score;
                target = el;
              }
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
              for (var t = 0; t < tagged.length; t++) {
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
              return (target.value || "") === text
                ? "filled" : "notfound";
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
            var after = target.innerText || target.textContent || "";
            return after.indexOf(marker) !== -1
              ? "filled" : "notfound";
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
    static let workflowSendScript = """
    (function () {
      if (!/(^|\\.)muse\\.ai$/i.test(location.hostname)) return "notfound";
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
          for (var q = 0; q < buttons.length; q++) {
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
        for (var i = buttons.length - 1; i >= 0; i--) {
          var button = buttons[i];
          if (!isVisible(button)) continue;
          var label = labelOf(button);
          if (!/^(send|send message|submit|发送|发送消息)$/i.test(label)) continue;
          if (button.disabled || button.getAttribute("aria-disabled") === "true") {
            disabledMatch = true;
            continue;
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
          return (text || "").replace(/\\u00a0/g, " ").trim().substring(0, cap);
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
        // marker search use textContent (no layout) and stop at
        // the marker, which sits near the end of the thread.
        function candidates(nodes) {
          var nodeSet = new Set();
          for (var i = 0; i < nodes.length; i++) nodeSet.add(nodes[i]);
          // Containers that merely wrap another candidate are
          // dropped by marking candidate ancestors, O(n x depth)
          // instead of the old O(n^2) contains() cross-check.
          var wraps = new Set();
          for (var i = 0; i < nodes.length; i++) {
            var parent = nodes[i].parentElement;
            while (parent) {
              if (nodeSet.has(parent)) wraps.add(parent);
              parent = parent.parentElement;
            }
          }
          var out = [];
          for (var i = 0; i < nodes.length; i++) {
            var el = nodes[i];
            if (wraps.has(el) || inExcludedArea(el)) continue;
            if ((el.textContent || "").trim().length < 2) continue;
            out.push(el);
          }
          return out;
        }
        // Index of the last candidate carrying the workflow
        // prompt marker, scanning backwards so the common case
        // (marker in the latest user turn) reads one or two
        // nodes, not the whole thread.
        function markerIndex(els) {
          for (var m = els.length - 1; m >= 0; m--) {
            if ((els[m].textContent || "").indexOf("[ML-WORKFLOW]") > -1) {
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
          for (var k = markerEls.length - 1; k >= 0; k--) {
            if ((markerEls[k].textContent || "")
                  .indexOf("[ML-WORKFLOW]") > -1) {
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
        for (var c = codes.length - 1; c >= 0; c--) {
          if (inExcludedArea(codes[c])) continue;
          // textContent, not innerText: <pre> preserves its
          // formatting either way, without forcing layout.
          var codeText = clean(codes[c].textContent || "", 80000);
          if (codeText.indexOf("{") > -1 || codeText.indexOf("[") > -1) {
            result.lastCodeText = codeText;
            break;
          }
        }
        var composer = document.querySelector(
          'textarea, [contenteditable="true"], [role="textbox"]'
        );
        if (composer) {
          var value = composer.tagName === "TEXTAREA" || composer.tagName === "INPUT"
            ? (composer.value || "")
            : (composer.textContent || "");
          result.composerLength = value.trim().length;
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
