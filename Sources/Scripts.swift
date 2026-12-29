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

    /// Shared mutation hub (1.5.8 (69)): ONE document-wide
    /// MutationObserver (childList+subtree) fanning out to
    /// subscribers, replacing the separate whole-document
    /// observers header-avatar repair, attachment-preview
    /// repair and auto-approve each used to run. Streaming
    /// replies mutate constantly; three observers meant
    /// three record deliveries per batch. Subscribers keep
    /// their own debounce/gates/budgets -- the hub only
    /// transports records. subscribe() returns a handle
    /// with disconnect(), mirroring MutationObserver, and
    /// the underlying observer disconnects when the last
    /// subscriber leaves. Every consumer falls back to its
    /// own observer if the hub is absent (script-order or
    /// evaluate-injected paths), so behaviour never depends
    /// on install order. Muse-host only, like its consumers.
    static let mutationHubScript = """
    (function () {
      if (!/(^|\\.)muse\\.ai$/i.test(location.hostname)) return;
      if (window.__mlMutationHub) return;
      var subs = [];
      var observer = null;
      // 60 ms coalescing + 400-record cap: streaming
      // replies deliver a mutation batch per token, and
      // fanning every batch out synchronously kept all
      // subscribers on the main thread for the whole
      // reply. Subscribers are re-scans / keyword gates
      // with their own >=350 ms debounce, so none of
      // them depends on per-batch delivery; only the
      // newest 400 records are retained.
      var pending = [];
      var flushTimer = null;
      var MAX_PENDING = 400;
      function flush() {
        flushTimer = null;
        var batch = pending;
        pending = [];
        var snapshot = subs.slice();
        for (var i = 0; i < snapshot.length; i++) {
          try { snapshot[i](batch); } catch (e) {}
        }
      }
      function ensureObserver() {
        if (observer || !document.documentElement) return;
        observer = new MutationObserver(function (records) {
          // No hidden gate here: subscribers gate
          // themselves (attachment repair must still see
          // records while hidden; header/auto-approve
          // check document.hidden in their handlers).
          if (!records || !records.length) return;
          var incoming =
            Array.prototype.slice.call(records);
          if (incoming.length > MAX_PENDING) {
            incoming = incoming.slice(-MAX_PENDING);
          }
          pending = pending.concat(incoming);
          if (pending.length > MAX_PENDING) {
            pending = pending.slice(-MAX_PENDING);
          }
          if (!flushTimer) {
            flushTimer = setTimeout(flush, 60);
          }
        });
        observer.observe(document.documentElement, {
          childList: true, subtree: true
        });
      }
      window.__mlMutationHub = {
        subscribe: function (fn) {
          subs.push(fn);
          ensureObserver();
          var active = true;
          return {
            disconnect: function () {
              if (!active) return;
              active = false;
              var index = subs.indexOf(fn);
              if (index !== -1) subs.splice(index, 1);
              if (!subs.length && observer) {
                observer.disconnect();
                observer = null;
                if (flushTimer) {
                  clearTimeout(flushTimer);
                  flushTimer = null;
                }
                pending = [];
              }
            }
          };
        }
      };
    })();
    """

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
          schedule(4000);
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
          // Still loading: give a slow network time, then treat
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
        // Separate caps per source: the old shared cap let
        // 24 header/nav images starve document.images
        // entirely (a body avatar was never scanned), and
        // vice versa. 16 + 16 keeps the total repair budget
        // bounded while each source gets its own allowance.
        function collect(list, cap) {
          var added = 0;
          for (var i = 0; i < list.length && added < cap; i++) {
            if (!seen.has(list[i])) {
              seen.add(list[i]);
              candidates.push(list[i]);
              added += 1;
            }
          }
        }
        collect(document.querySelectorAll(
          "header img, nav img, [role='banner'] img"), 16);
        collect(document.images || [], 16);
        for (var i = 0; i < candidates.length; i++) {
          repair(candidates[i]);
        }
      }

      function schedule(delay) {
        if (debounce) clearTimeout(debounce);
        debounce = setTimeout(scan, delay || 900);
      }

      // A load finishing after a scan (slow avatar CDN) gets
      // the loaded-but-invisible check immediately.
      document.addEventListener("load", function (event) {
        if (event.target && event.target.tagName === "IMG") {
          repair(event.target);
        }
      }, true);
      document.addEventListener("error", function (event) {
        if (event.target && event.target.tagName === "IMG") {
          repair(event.target);
        }
      }, true);
      try {
        if (window.__mlMutationHub) {
          window.__mlMutationHub.subscribe(function () {
            if (!document.hidden) schedule(4000);
          });
        } else {
          var observer = new MutationObserver(function () {
            schedule(4000);
          });
          observer.observe(document.documentElement, {
            childList: true, subtree: true
          });
        }
      } catch (e) {}
      scan();
      setTimeout(scan, 4100);
      setTimeout(scan, 6000);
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
      // {img, url} pairs: a repaired preview is DISPLAYING
      // our object URL, so revoking it in clearAll (the old
      // behaviour, hit as soon as the repair read healthy)
      // broke the preview again. URLs are revoked only
      // once the img no longer shows them.
      var repairedPairs = [];
      var repairedPruneTimer = null;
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
      function composerImgs() {
        var composer = composerEl();
        if (!composer) return [];
        var root = composerRoot(composer);
        if (!root || !root.querySelectorAll) return [];
        return root.querySelectorAll("img");
      }
      function pagePreviewImgs() {
        var result = [];
        // Composer zone only: scanning document.images (up
        // to 400, layout read each) per check janked long
        // threads and could match message media near the
        // composer. The page's attachment preview lives in
        // the composer root by construction.
        var imgs = composerImgs();
        for (var i = 0; i < imgs.length && i < 100; i++) {
          var img = imgs[i];
          if (baselineImgs.has(img)) continue;
          if (stripEl && stripEl.contains(img)) continue;
          var src = img.currentSrc || img.src || "";
          if (src.indexOf("blob:") !== 0
              && src.indexOf("data:image/") !== 0) continue;
          var rect = img.getBoundingClientRect();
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
      function pruneRepairedURLs() {
        repairedPairs = repairedPairs.filter(function (pair) {
          var inUse = pair.img && pair.img.isConnected
            && (pair.img.currentSrc === pair.url
                || pair.img.src === pair.url);
          if (!inUse) {
            try { URL.revokeObjectURL(pair.url); } catch (e) {}
          }
          return inUse;
        });
        if (repairedPairs.length && !repairedPruneTimer) {
          repairedPruneTimer = setTimeout(function () {
            repairedPruneTimer = null;
            pruneRepairedURLs();
          }, 60000);
        }
      }
      function clearAll() {
        generation += 1;
        pendingFiles = [];
        baselineImgs = new Set();
        removeStrip();
        stopWatch();
        // Never revoke a repaired URL still on screen.
        pruneRepairedURLs();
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
            repairedPairs.push({ img: img, url: url });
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
        baselineImgs = new Set(composerImgs());
        try {
          var onMutations = function () {
            if (Date.now() - lastCheckAt < 350) return;
            schedule(gen, 350);
          };
          if (window.__mlMutationHub) {
            observer = window.__mlMutationHub
              .subscribe(onMutations);
          } else {
            observer = new MutationObserver(onMutations);
            observer.observe(document.body, {
              childList: true, subtree: true
            });
          }
        } catch (e) {}
        hardTimer = setTimeout(function () {
          if (gen !== generation) return;
          // Full clearAll, not a partial reset: the old
          // hard timeout left the preview strip (and its
          // object URLs) on screen forever.
          clearAll();
        }, 30000);
        schedule(gen, 600);
        setTimeout(function () { check(gen); }, 2000);
        setTimeout(function () { check(gen); }, 6500);
      }, true);
      function clearAfterSend() {
        // Generation fence: a NEW selection made within the
        // 800ms window must not be cleared by the previous
        // send's timer.
        var gen = generation;
        setTimeout(function () {
          if (gen === generation) clearAll();
        }, 800);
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
    /// the watch. The tick interval is stopped while
    /// hidden (restarted on visible) and throttles while
    /// typing; norm/node text reads are head-bounded.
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
          // Per-tick scan snapshot: one confirm tick used to
          // re-run userNodes/assistantNodes/activity/alert
          // querySelectorAll + textContent normalization up
          // to five times (failure check, delivered check,
          // restored-draft check, deadline extension). Leaf
          // scans memoize into tickCache while a tick runs;
          // outside a tick (capture/retry) they run fresh.
          var tickCache = null;
          var buttonViewportHandler = null;
          function memo(key, fn) {
            if (!tickCache) return fn();
            if (!(key in tickCache)) tickCache[key] = fn();
            return tickCache[key];
          }

          function labels() {
            var lang = (document.documentElement.lang
              || navigator.language || "").toLowerCase();
            return lang.indexOf("zh") === 0 ? ZH : EN;
          }
          // Bounded head (69 freeze fix): norm used to run
          // its whitespace regexes over the full textContent
          // of huge message nodes on every tick. Only the
          // first 16K chars are normalized; pending.norm,
          // composer drafts and node text all go through
          // the same cap, so equality/containment checks
          // compare like with like.
          function norm(text) {
            var s = text || "";
            if (s.length > 16384) s = s.slice(0, 16384);
            return s.replace(/\\u00a0/g, " ")
              .replace(/\\s+/g, " ").trim();
          }
          // First `cap` chars of a node's text WITHOUT
          // materialising its whole textContent: walk text
          // nodes, at most 2000 of them.
          function nodeTextHead(el, cap, maxNodes) {
            if (!el) return "";
            if (el.nodeType === 3) {
              return (el.nodeValue || "").substring(0, cap);
            }
            var out = "";
            var walker = document.createTreeWalker(
              el, NodeFilter.SHOW_TEXT);
            var visited = 0;
            var limit = maxNodes || 2000;
            var current;
            while ((current = walker.nextNode()) !== null
                   && visited < limit && out.length < cap) {
              visited += 1;
              out += (current.nodeValue || "")
                .substring(0, cap - out.length);
            }
            return out;
          }
          // Text length counted up to `cap` (early exit once
          // exceeded), no string materialised: assistant
          // growth checks only need "longer than baseline".
          function nodeTextLenCapped(el, cap) {
            if (!el) return 0;
            var total = 0;
            var walker = document.createTreeWalker(
              el, NodeFilter.SHOW_TEXT);
            var visited = 0;
            var current;
            while ((current = walker.nextNode()) !== null
                   && visited < 10000 && total <= cap) {
              visited += 1;
              total += (current.nodeValue || "").length;
            }
            return total;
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
            if (!text) {
              text = (el.textContent || "").slice(0, 256).trim();
            }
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
            return norm((text || "").slice(0, 16384)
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
            return memo("matching", function () {
              return matchingNewNodesScan();
            });
          }
          function matchingNewNodesScan() {
            var found = [];
            var items = userNodes();
            var start = Math.max(0, items.length - 40);
            for (var i = start; i < items.length; i++) {
              var el = items[i];
              if (inComposerArea(el)) continue;
              if (!isNewNode(el)) continue;
              if (textMatches(norm(nodeTextHead(el, 16384)))) {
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
            return memo("activityEls", function () {
              return activityElementsScan();
            });
          }
          function activityElementsScan() {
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
                // Bounded head (128 chars / 20 text
                // nodes): a button wrapping a huge
                // subtree must not materialise its
                // whole text to test a <=24-char label.
                // 128, not 48: an icon/whitespace prefix
                // must not push "Stop" out of the head
                // and lose activity evidence.
                var text = nodeTextHead(buttons[k], 128, 20)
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
            return memo("activityPres", function () {
              return activityPresentScan();
            });
          }
          function activityPresentScan() {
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
            return memo("activityNew", function () {
              return activityNewScan();
            });
          }
          function activityNewScan() {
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
                ? nodeTextLenCapped(last, 262144) : 0
            };
          }
          function assistantEvidence() {
            return memo("assistantEv", function () {
              return assistantEvidenceScan();
            });
          }
          function assistantEvidenceScan() {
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
                if (norm(nodeTextHead(el, 1024)).length > 0) {
                  return true;
                }
                continue;
              }
              if ((key && key === base.lastKey)
                  || el === base.last) {
                if (nodeTextLenCapped(
                      el, base.lastTextLen + 21)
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
            return memo("failureVis", function () {
              return failureVisibleScan();
            });
          }
          function failureVisibleScan() {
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
              var text = norm(nodeTextHead(nodes[i], 4096));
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
            removeButtonViewportHandler();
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
            // Follow the keyboard via visualViewport: the
            // fixed 104px bottom sits in the layout viewport,
            // so with the software keyboard up the button was
            // hidden behind it. Offset by the occluded height.
            removeButtonViewportHandler();
            if (window.visualViewport) {
              var vv = window.visualViewport;
              buttonViewportHandler = function () {
                if (!host.isConnected) return;
                var occluded = Math.max(0,
                  window.innerHeight - vv.height - vv.offsetTop);
                host.style.bottom = "calc("
                  + (104 + Math.round(occluded))
                  + "px + env(safe-area-inset-bottom,0px))";
              };
              vv.addEventListener(
                "resize", buttonViewportHandler);
              vv.addEventListener(
                "scroll", buttonViewportHandler);
              buttonViewportHandler();
            }
          }
          function removeButtonViewportHandler() {
            if (buttonViewportHandler
                && window.visualViewport) {
              window.visualViewport.removeEventListener(
                "resize", buttonViewportHandler);
              window.visualViewport.removeEventListener(
                "scroll", buttonViewportHandler);
            }
            buttonViewportHandler = null;
          }
          function hideButton() {
            removeButtonViewportHandler();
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
          function startConfirmWatch(immediate) {
            if (!pending) return;
            if (pending.timer) clearInterval(pending.timer);
            pending.timer = null;
            // Hidden page: do not even arm the interval
            // (69 freeze fix). The old watch kept waking
            // every 700ms in a hidden page for its whole
            // life -- a failed record never expired there.
            // visibilitychange restarts it on visible.
            if (document.visibilityState !== "visible") {
              pending.tickParked = true;
              return;
            }
            pending.tickParked = false;
            // Deadline survives a hide/show park: restarting
            // must not grant a fresh confirm window.
            var deadline = pending.watchDeadline
              || (Date.now() + CONFIRM_MS);
            pending.watchDeadline = deadline;
            // immediate (resume from hidden): first tick
            // passes the every-fourth-tick throttles.
            var tick = immediate ? 3 : 0;
            function tickBody() {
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
              // Failed-state total cap: the late-delivery
              // watch stops after 10 minutes instead of
              // scanning every ~2.8s for the page's lifetime.
              // The button itself stays (manual retry/dismiss
              // still work, and retry re-checks delivery at
              // the last moment), so a genuinely failed send
              // is never silently dropped.
              if (pending.state === "failed"
                  && pending.failedAt
                  && Date.now() - pending.failedAt > 600000) {
                if (pending.timer) {
                  clearInterval(pending.timer);
                  pending.timer = null;
                }
                return;
              }
              // Hidden page: stop the tick outright (69);
              // visibilitychange restarts it on visible and
              // expires a waiting record five minutes past
              // its deadline there. A failed record (button
              // / parked auto-retry) is never expired.
              if (document.visibilityState !== "visible") {
                if (pending.timer) {
                  clearInterval(pending.timer);
                  pending.timer = null;
                }
                pending.tickParked = true;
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
                pending.watchDeadline = deadline;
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
            }
            pending.timer = setInterval(function () {
              tickCache = {};
              try {
                tickBody();
              } finally {
                tickCache = null;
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
              record.watchDeadline = 0;
              record.tickParked = false;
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
            if (!normText || text.length > 50000) return;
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
              watchDeadline: 0,
              tickParked: false,
              buttonHost: null
            };
            startConfirmWatch();
          }
          // An auto-retry that came due while the page was hidden
          // runs as soon as the page is visible again.
          document.addEventListener("visibilitychange", function () {
            if (document.visibilityState !== "visible") {
              // Stop the tick while hidden (69); restarted
              // below on return to visible.
              if (pending && pending.timer) {
                clearInterval(pending.timer);
                pending.timer = null;
                pending.tickParked = true;
              }
              return;
            }
            if (!pending) return;
            // Expired while hidden: a waiting record five
            // minutes past its deadline is stale -- the
            // send long since resolved one way or the
            // other. A failed record is never expired here.
            if (pending.state === "waiting"
                && pending.watchDeadline
                && Date.now() > pending.watchDeadline + 300000) {
              clearPending();
              return;
            }
            if (pending.tickParked && !pending.timer) {
              startConfirmWatch(true);
            }
            if (pending.autoRetryDue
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
    /// rules: only an explicit allow-once label
    /// (Allow once / 允许一次 / ...) is ever tapped -- plain
    /// Allow/Approve/Grant, standing grants and Review/menu
    /// buttons are left to the user (56 P2-11), and even an
    /// allow-once button must sit inside a permission-approval
    /// card/banner/dialog whose copy describes a low-risk
    /// read-only action; permanent /
    /// always / session-wide grants are NEVER auto-tapped (a
    /// standing permission is the user's own decision, not an
    /// automation default);
    /// deny/negation-type buttons (Disallow, Don't allow, 不允许)
    /// are never tapped and take priority over allow patterns;
    /// allow-once labels are only tapped inside a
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
        // Risk tier of the card whose allow-once menu button we last
        // tapped; a portal menu loses the card text, so its items
        // inherit this tier instead of qualifying on label alone.
        menuRisk: "unknown",
        attempts: new WeakMap(),
        firstSeen: new WeakMap(),
        composing: false,
        lastScanAt: 0,
        lastMutationCheckAt: 0,
        mutationPendingNodes: null,
        mutationThrottleTimer: null,
        lastEditingScanAt: 0,
        lastInputAt: 0,
        labelCache: null,
        contextCache: null,
        compositionStart: null,
        compositionEnd: null,
        inputHandler: null,
        mutationHandler: null,
        subscribeMutations: null,
        visibilityHandler: null
      };
      window.__mlAutoApprove = state;

      // Word-boundary patterns only: substring matching made
      // "Disallow" an allow button and "Preview" a review button.
      // DENY is checked first, so negation always wins.
      var DENY = /(\\bdisallow\\w*\\b|\\bdisapprove\\w*\\b|\\bdeny\\b|\\bdenies\\b|\\breject\\w*\\b|\\bdecline\\w*\\b|\\brefuse\\w*\\b|\\bblock\\b|\\bcancel\\b|\\bdon'?t\\b|\\bdo not\\b|\\bnever allow\\b|\\bnot now\\b|\\bno thanks\\b|^no\\b|^否$|^不$|拒绝|不允许|不要允许|暂不允许|禁止|否决|驳回|取消|不同意|不批准|不授权|不要|暂不)/i;
      var STRONG_DENY = /(\\bdisallow\\w*\\b|\\bdisapprove\\w*\\b|\\bdeny\\b|\\breject\\w*\\b|\\bdecline\\w*\\b|\\brefuse\\w*\\b|\\bdon'?t allow\\b|\\bdo not allow\\b|\\bnever allow\\b|拒绝|不允许|不要允许|不同意|不批准|驳回)/i;
      var PERMANENT = /(^.{0,16}?\\b(always allow|allow always|always approve|approve always|allow permanently|permanently allow|permanent allow|allow all|approve all|allow for (this|the) (session|conversation|chat)|for (this|the) (session|conversation|chat)|don'?t ask again|do not ask again|never ask|remember (this|my choice|my decision|and allow))\\b|永久允许|始终允许|总是允许|一直允许|以后都允许|全部允许|允许全部|本次会话|本会话|不要再问|不再询问|记住选择|记住并允许)/i;
      var ALLOW_ONCE = /(^.{0,12}?\\b(allow once|only once|just once|allow this time|this time only|allow for now)\\b|允许一次|只允许一次|只允许本次|仅一次|仅本次|本次允许)/i;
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
        // Bounded head, never whole textContent: labels
        // over 80 chars are rejected downstream anyway,
        // and a button wrapping a huge subtree must not
        // materialise it per scan. textHead is hoisted.
        var text = textHead(el, 256, 50).trim();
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
        // Bounded size proof before innerText: summing
        // text-node lengths (capped, at most 1000 nodes)
        // never materialises the subtree, unlike reading
        // node.textContent just to measure it. Unknown /
        // over-cap ancestors are not single cards.
        if (textLengthCapped(node, 6000, 1000) <= 6000) {
          var text = (node.innerText || "").replace(/\\s+/g, " ").trim();
          var buttons = collectButtonsBounded(node, 80, 80);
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
        var buttons = collectButtonsBounded(node, 80, 80);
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

      // Allow-once labels are only tapped inside a real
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
              var head = textHead(node, 2500, 80);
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
          // Allow/Review buttons are never tapped, and only an
          // explicit allow-once label qualifies; it also requires
          // the card text to describe an explicitly low-risk
          // read-only action. High-risk and unknown-risk cards
          // are left for the user.
          var card = approvalCard(el);
          if (!card) continue;
          if (card.risk !== "low") continue;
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
        if (card.risk !== "low") return false;
        state.attempts.set(el, attempts + 1);
        state.lastTapAt = now;
        // A menu this verified tap opens may render in a portal
        // without the card context; let its items qualify briefly,
        // inheriting this card's risk tier (a high/unknown card's
        // menu items still cannot auto-grant).
        if (el.getAttribute("aria-haspopup") === "menu" ||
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
      function textHead(node, cap, maxNodes) {
        if (!node) return "";
        if (node.nodeType === 3) {
          return (node.nodeValue || "").substring(0, cap);
        }
        var out = "";
        var walker = document.createTreeWalker(
          node, NodeFilter.SHOW_TEXT
        );
        var visited = 0;
        var limit = maxNodes || 50;
        var current;
        while ((current = walker.nextNode()) !== null
               && visited < limit && out.length < cap) {
          visited += 1;
          out += (current.nodeValue || "")
            .substring(0, cap - out.length);
        }
        return out;
      }
      // Total text length up to `cap` (cap + 1 when over
      // or when more than maxNodes text nodes would have
      // to be walked to prove it), without materialising
      // any string.
      function textLengthCapped(node, cap, maxNodes) {
        if (!node) return cap + 1;
        if (node.nodeType === 3) {
          return Math.min(
            (node.nodeValue || "").length, cap + 1);
        }
        var walker = document.createTreeWalker(
          node, NodeFilter.SHOW_TEXT
        );
        var total = 0;
        var visited = 0;
        var current;
        while ((current = walker.nextNode()) !== null) {
          visited += 1;
          if (visited > maxNodes) return cap + 1;
          total += (current.nodeValue || "").length;
          if (total > cap) return cap + 1;
        }
        return total;
      }
      // Buttons under `root` via explicit DFS with a
      // visited-element budget (`cap`), never an
      // unbounded querySelectorAll over the subtree.
      // Children are pushed only up to the remaining
      // allowance, first children first, so a wide node
      // cannot grow the stack past the budget.
      function collectButtonsBounded(root, cap, maxOut) {
        var out = [];
        var outCap = maxOut || 20;
        var stack = [root];
        var visited = 0;
        while (stack.length && visited < cap
               && out.length < outCap) {
          var el = stack.pop();
          visited += 1;
          if (!el || el.nodeType !== 1) continue;
          var role = el.getAttribute
            && el.getAttribute("role");
          if (el.tagName === "BUTTON" || role === "button"
              || role === "menuitem") {
            out.push(el);
          }
          var kids = el.children;
          if (kids) {
            var take = Math.min(
              kids.length, cap - visited - stack.length);
            for (var i = take - 1; i >= 0; i--) {
              stack.push(kids[i]);
            }
          }
        }
        return out;
      }
      function mutationRelevant(records) {
        // Total budget across the whole batch (57 P1-14):
        // per-record caps alone allowed 1000 records x 1000
        // added nodes, each with a 4000-char text walk, in
        // one mutation callback during streaming.
        // Bounded subtree (69 freeze fix): the old check
        // ran querySelectorAll('button') over each added
        // node's WHOLE subtree -- a streamed message node
        // made it scan thousands of descendants just to
        // read the first 20 buttons, on every batch. Now
        // only the node itself plus a bounded DFS (at most
        // 40 elements per added node, 150 per batch, at
        // most 8 buttons) is examined, button labels come
        // from a bounded text head, and children are only
        // pushed up to the remaining visit allowance, so a
        // huge added subtree costs O(budget), never
        // O(subtree). An approval card is card-sized and
        // its button sits well inside the allowance; the
        // 30s interval backstops anything missed.
        var budget = 150;
        for (var i = 0; i < records.length && i < 500
             && budget > 0; i++) {
          var added = records[i].addedNodes;
          if (!added) continue;
          for (var j = 0; j < added.length && budget > 0; j++) {
            var node = added[j];
            if (node.nodeType === 1) {
              var label = node.getAttribute
                ? node.getAttribute("aria-label") : null;
              if (label && MUTATION_KEYWORDS.test(label)) {
                return true;
              }
              var stack = [node];
              var visited = 0;
              var buttonsChecked = 0;
              while (stack.length > 0 && visited < 40
                     && budget > 0 && buttonsChecked < 8) {
                var el = stack.pop();
                visited += 1;
                budget -= 1;
                var role = el.getAttribute
                  && el.getAttribute("role");
                if (el.tagName === "BUTTON"
                    || role === "button") {
                  buttonsChecked += 1;
                  var bl = (el.getAttribute("aria-label")
                      || textHead(el, 64) || "")
                    .replace(/\\s+/g, " ").trim();
                  if (bl.length <= 40
                      && MUTATION_KEYWORDS.test(bl)) {
                    return true;
                  }
                  continue;
                }
                var children = el.children;
                if (children) {
                  // First `take` children, pushed reversed so
                  // they pop in document order: capping the
                  // push loop at stack.length < 40 instead
                  // kept only the LAST children of a wide
                  // node and never examined its head, where
                  // an approval button actually sits.
                  var take = Math.min(
                    children.length, 40 - stack.length);
                  for (var c = take - 1; c >= 0; c--) {
                    stack.push(children[c]);
                  }
                }
              }
              var nodeRole = node.getAttribute
                && node.getAttribute("role");
              if (nodeRole !== "dialog"
                  && nodeRole !== "alertdialog") {
                continue;
              }
            } else if (node.nodeType !== 3) {
              budget -= 1;
              continue;
            } else {
              budget -= 1;
            }
            var text = textHead(node, 800);
            if (text && MUTATION_KEYWORDS.test(text)) {
              return true;
            }
          }
        }
        return false;
      }

      state.mutationHandler = function (records) {
        if (state.paused || document.hidden) return;
        // Throttle (69 freeze fix): streaming delivers a
        // mutation batch per token; running the relevance
        // check on every batch kept the main thread busy
        // for the whole reply. Check at most once a
        // second; batches inside the window are retained
        // (added nodes only, capped at the check's own
        // 150 budget) and checked once when the window
        // ends, so a card arriving mid-window is delayed
        // by at most ~1s, never dropped to the 30s
        // interval.
        var now = Date.now();
        var wait = state.lastMutationCheckAt + 1000 - now;
        if (wait > 0) {
          if (!state.mutationPendingNodes) {
            state.mutationPendingNodes = [];
          }
          var pendingNodes = state.mutationPendingNodes;
          for (var i = 0; i < records.length
               && pendingNodes.length < 150; i++) {
            var added = records[i].addedNodes;
            if (!added) continue;
            for (var j = 0; j < added.length
                 && pendingNodes.length < 150; j++) {
              pendingNodes.push(added[j]);
            }
          }
          if (!state.mutationThrottleTimer) {
            state.mutationThrottleTimer = setTimeout(
              function () {
                state.mutationThrottleTimer = null;
                var nodes = state.mutationPendingNodes;
                state.mutationPendingNodes = null;
                if (state.paused || document.hidden
                    || !nodes || !nodes.length) return;
                state.lastMutationCheckAt = Date.now();
                if (mutationRelevant(
                      [{ addedNodes: nodes }])) {
                  schedule();
                }
              }, wait);
          }
          return;
        }
        state.lastMutationCheckAt = now;
        if (mutationRelevant(records)) schedule();
      };
      // Shared hub when present (one document observer for
      // all consumers); own observer as fallback. The hub
      // handle's disconnect() mirrors MutationObserver's,
      // so pause/stop below are transport-agnostic; resume
      // re-subscribes because a disconnected hub handle
      // cannot be re-observed.
      state.subscribeMutations = function () {
        if (window.__mlMutationHub) {
          state.observer = window.__mlMutationHub
            .subscribe(state.mutationHandler);
        } else {
          state.observer = new MutationObserver(
            state.mutationHandler);
          state.observer.observe(
            document.body || document.documentElement,
            { childList: true, subtree: true }
          );
        }
        state.observing = true;
      };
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
        if (state.mutationThrottleTimer) {
          clearTimeout(state.mutationThrottleTimer);
          state.mutationThrottleTimer = null;
        }
        state.mutationPendingNodes = null;
      };
      state.resume = function () {
        state.paused = false;
        if (!state.observing) {
          state.subscribeMutations();
        }
        // Mutation debounce is the primary trigger; the interval
        // is only a backstop for cards that appear without a DOM
        // mutation we observe (or that the keyword gate above
        // misses), so it runs at 30s (57 P1-14) instead of
        // waking a full scan for the page's whole life.
        if (!state.timer && !document.hidden) {
          state.timer = setInterval(scan, 30000);
        }
        schedule();
      };
      // Hidden page: the 30s backstop must not wake at all
      // (scan() would only bail on document.hidden).
      // Visible again: restart it and scan once, so a card
      // that appeared while hidden is not delayed a full
      // interval.
      state.visibilityHandler = function () {
        if (document.hidden) {
          if (state.timer) {
            clearInterval(state.timer);
            state.timer = null;
          }
        } else if (state.running && !state.paused) {
          if (!state.timer) {
            state.timer = setInterval(scan, 30000);
          }
          schedule();
        }
      };
      try {
        document.addEventListener(
          "visibilitychange", state.visibilityHandler, true);
      } catch (e) {}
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
      if (state.mutationThrottleTimer) {
        clearTimeout(state.mutationThrottleTimer);
      }
      state.mutationPendingNodes = null;
      try { if (state.compositionStart) document.removeEventListener("compositionstart", state.compositionStart, true); } catch (e) {}
      try { if (state.compositionEnd) document.removeEventListener("compositionend", state.compositionEnd, true); } catch (e) {}
      try { if (state.inputHandler) document.removeEventListener("input", state.inputHandler, true); } catch (e) {}
      try { if (state.visibilityHandler) document.removeEventListener("visibilitychange", state.visibilityHandler, true); } catch (e) {}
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
        pushTimer: null,
        lastPushedStatus: null,
        lastPushAt: 0,
        statusAt: 0,
        statusValue: null,
        snapshotAt: 0,
        snapshotJSON: null,
        originalFetch: window.fetch,
        originalEventSource: window.EventSource
      };
      window.__mlTaskProbe = state;
      function touch() {
        state.lastActivityAt = Date.now();
        schedulePush();
      }
      // P2-2 event push: fetch/EventSource/send activity
      // debounces (1.2s) into one snapshot read, throttled
      // to at most one DOM snapshot per 5s (69 freeze fix:
      // EventSource messages touch() per token, and the
      // snapshot scans up to 500 buttons); only a status
      // CHANGE crosses to native, so streaming traffic does not
      // become a message stream. Native polling remains as a
      // low-frequency fallback (waiting-approval can appear
      // with no fetch activity at all).
      function schedulePush() {
        if (state.pushTimer || !state.running) return;
        var delay = Math.max(
          1200, state.lastPushAt + 5000 - Date.now());
        state.pushTimer = setTimeout(function () {
          state.pushTimer = null;
          state.lastPushAt = Date.now();
          try {
            if (!window.__mlTaskProbeSnapshot) return;
            var json = window.__mlTaskProbeSnapshot();
            var parsed = JSON.parse(json);
            if (!parsed || parsed.status === state.lastPushedStatus) return;
            state.lastPushedStatus = parsed.status;
            if (window.webkit && window.webkit.messageHandlers
                && window.webkit.messageHandlers.mlTaskBoard) {
              window.webkit.messageHandlers.mlTaskBoard.postMessage(json);
            }
          } catch (e) {}
        }, delay);
      }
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
        // Bounded text-node head, not textContent /
        // innerText: this runs for up to 500 buttons per
        // status read, labels over 80 chars are skipped
        // anyway, and a button wrapping a huge subtree
        // must not materialise it (or force reflow).
        var text = "";
        try {
          var walker = document.createTreeWalker(
            el, NodeFilter.SHOW_TEXT);
          var visited = 0;
          var node;
          while (text.length < 256 && visited < 50
                 && (node = walker.nextNode()) !== null) {
            visited += 1;
            text += (node.nodeValue || "")
              .substring(0, 256 - text.length);
          }
        } catch (e) {}
        text = text.trim();
        // Aria fallback also when the visible head is
        // too long to be a label at all (icon + caption
        // buttons): status detection only, no tapping.
        if (!text || text.length > 80) {
          var aria = (el.getAttribute
            && el.getAttribute("aria-label") || "").trim();
          if (aria) text = aria;
        }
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
      // Status-only read for the workflow gate (every
      // ~3 s): buttons / aria-busy / composer only, no
      // message summary, title or URL. 800 ms cache
      // shared with the snapshot below, so overlapping
      // pollers never rescan back to back.
      function computeStatus() {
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
        if (waiting) return "waitingApproval";
        if (runningMarker || state.inFlight > 0 || state.eventSources > 0) return "running";
        if (composer && isVisible(composer)) return "idle";
        return "unknown";
      }
      window.__mlTaskProbeStatus = function () {
        if (!state.running) return "unknown";
        var now = Date.now();
        if (state.statusValue
            && now - state.statusAt < 800) {
          return state.statusValue;
        }
        var status;
        try {
          status = computeStatus();
        } catch (e) {
          status = "unknown";
        }
        state.statusAt = now;
        state.statusValue = status;
        return status;
      };
      window.__mlTaskProbeSnapshot = function (force) {
        if (!force && state.snapshotJSON
            && Date.now() - state.snapshotAt < 800) {
          return state.snapshotJSON;
        }
        try {
          var status = window.__mlTaskProbeStatus();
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
          var json = JSON.stringify({
            status: status,
            title: (document.title || "").substring(0, 160),
            url: (location.href || "").substring(0, 2048),
            summary: summary,
            lastActivityAt: state.lastActivityAt,
            lastSendAt: state.lastSendAt
          });
          state.snapshotAt = Date.now();
          state.snapshotJSON = json;
          return json;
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
      try { if (state.pushTimer) clearTimeout(state.pushTimer); } catch (e) {}
      try { document.removeEventListener("click", state.clickHandler, true); } catch (e) {}
      try { if (state.originalFetch) window.fetch = state.originalFetch; } catch (e) {}
      try { if (state.originalEventSource) window.EventSource = state.originalEventSource; } catch (e) {}
      window.__mlTaskProbe = null;
      window.__mlTaskProbeSnapshot = null;
      window.__mlTaskProbeStatus = null;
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
        var timer = null;
        try {
          var controller = new AbortController();
          // Armed until blob/arrayBuffer finish: clearing
          // at headers let a slow-drip body hang past
          // the 10 s bound (outer native cap is 30 s).
          timer = setTimeout(function () { controller.abort(); }, 10000);
          var response = await fetch(\(jsStringLiteral(urlString)), {
            method: "GET",
            credentials: "include",
            headers: { "Accept": "image/*" },
            signal: controller.signal
          });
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
        } finally {
          if (timer !== null) clearTimeout(timer);
        }
        """
    }

    // MARK: - Identity probe (clean-room)

    /// Shared identity-cleaning fragment (63): the one copy of
    /// cleanEmail / cleanPhone / identityFromValue plus the
    /// bounded JSON walk, interpolated into every identity
    /// script below (the diagnostic gets it via
    /// identityExtendedProbeHelperScript). forEachEmailMatch
    /// is the one email scanner: "@"-window prefilter, never
    /// a whole-blob regex. walkJSON takes the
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
        // Pre-check before trim: a valid address is
        // <=128 chars, so anything past 300 (allowing
        // surrounding whitespace) can never clean --
        // and trim() on a huge pasted string copies it.
        if (value.length < 5 || value.length > 300) return null;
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
      if (value.length < 7 || value.length > 64) return null;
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
    // Email scan via "@" windows (69 freeze fix): running
    // an email regex over a whole blob backtracks
    // quadratically on long alphanumeric runs whose "@"
    // has no valid domain (script/HTML/RSC payloads are
    // full of them). Only a bounded window around each
    // "@" is regexed, anchored at the local-part run
    // start, so each "@" costs O(window). A match longer
    // than the window is still reported (cleanEmail's
    // 128 cap rejects it) and still advances the resume
    // point past its domain run, mirroring global-regex
    // consumption so an overlapping neighbour address is
    // not double-counted. visit(matchText, matchIndex);
    // return false from visit to stop. At most 20000 "@"
    // signs are examined per call (one-shot probe budget;
    // each costs O(window), never O(blob)).
    function forEachEmailMatch(text, visit) {
      if (!text) return;
      var EMAIL_WINDOW =
        /^[A-Za-z0-9._%+-]+@[A-Za-z0-9.-]+\\.[A-Za-z]{2,}/;
      var LOCAL_CHAR = /[A-Za-z0-9._%+-]/;
      var DOMAIN_CHAR = /[A-Za-z0-9.-]/;
      var resumeFrom = 0;
      var guard = 0;
      var at = text.indexOf("@");
      while (at !== -1) {
        guard += 1;
        if (guard > 20000) break;
        var nextAt = text.indexOf("@", at + 1);
        if (at > resumeFrom) {
          var floor = Math.max(resumeFrom, at - 160);
          var start = at;
          while (start > floor
                 && LOCAL_CHAR.test(text.charAt(start - 1))) {
            start -= 1;
          }
          if (start < at) {
            var windowEnd = Math.min(text.length, at + 161);
            var match = EMAIL_WINDOW.exec(
              text.substring(start, windowEnd));
            if (match) {
              var matchEnd = start + match[0].length;
              resumeFrom = matchEnd;
              if (matchEnd >= windowEnd
                  && windowEnd < text.length) {
                while (resumeFrom < text.length
                       && DOMAIN_CHAR.test(
                            text.charAt(resumeFrom))) {
                  resumeFrom += 1;
                }
              }
              if (visit(match[0], start) === false) return;
            }
          }
        }
        at = nextAt;
      }
    }
    function emailMatches(text, cap) {
      var out = [];
      forEachEmailMatch(text, function (matchText) {
        out.push(matchText);
        return out.length < (cap || 500);
      });
      return out;
    }
    function walkJSON(root, acceptKey) {
      // Budget deducted on PUSH: the old pop-side
      // budget let one huge array/object push millions
      // of stack entries before any pop checked it.
      // 8000 nodes / depth 10 / 200 keys per object /
      // 2000 stack entries bound the whole walk; a
      // stack-full skip does not consume budget and
      // does not stop sibling key checks.
      var budget = 8000;
      var stack = [];
      function pushItem(value, depth) {
        if (budget <= 0) return false;
        if (stack.length >= 2000) return true;
        budget -= 1;
        stack.push({ value: value, depth: depth });
        return true;
      }
      pushItem(root, 0);
      while (stack.length > 0) {
        var item = stack.pop();
        var value = item.value;
        if (!value || typeof value !== "object" || item.depth > 10) continue;
        if (Array.isArray(value)) {
          var limit = Math.min(value.length, budget);
          for (var i = limit - 1; i >= 0; i--) {
            if (!pushItem(value[i], item.depth + 1)) break;
          }
          continue;
        }
        var keys = Object.keys(value);
        var keyLimit = Math.min(keys.length, 200);
        for (var k = 0; k < keyLimit; k++) {
          var key = keys[k];
          var child = value[key];
          if (typeof child === "string" && acceptKey(key)) {
            var found = identityFromValue(child);
            if (found) return found;
          }
          if (child && typeof child === "object") {
            if (!pushItem(child, item.depth + 1)) break;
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
          var emails = emailMatches(text, 200);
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
            var found = emailMatches(text, 500);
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
      var phoneScan = /(?:\\+86[\\s-]?|86[\\s-]?)?1[3-9]\\d(?:[\\s-]?\\d){8}|\\+\\d{8,15}/g;
      var match;
      var guard = 0;
      // "@"-window email scan (see forEachEmailMatch in
      // the shared helper): never regex the whole blob.
      forEachEmailMatch(text, function (matchText, matchIndex) {
        var email = mlCleanEmail(matchText);
        if (!email) return;
        sink.emailHits += 1;
        var from = Math.max(0, matchIndex - 120);
        var to = Math.min(
          text.length, matchIndex + matchText.length + 120);
        var hintMatch = contextHint.exec(text.substring(from, to));
        if (!hintMatch) return;
        var word = hintMatch[1].toLowerCase();
        if (sink.hints.indexOf(word) === -1 && sink.hints.length < 12) {
          sink.hints.push(word);
        }
        var prefix = text.substring(
          Math.max(0, matchIndex - 64), matchIndex);
        var strong = strongKey.test(prefix);
        mlRecordTextCandidate(
          sink, email, "email",
          baseScore + 2 + (strong ? 4 : 0), true, strong
        );
      });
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
      // 12 s total across all paths (outer native cap
      // is 15 s): per-path 2.5 s alone summed to the
      // outer cap, so the last paths -- and any
      // identity already found -- were killed with it.
      var pageDeadline = Date.now() + 12000;
      for (var p = 0; p < paths.length && p < 200; p++) {
        var left = pageDeadline - Date.now();
        if (left <= 100) break;
        var entry = {
          path: paths[p], status: 0, size: 0, type: "none",
          finalPath: "", emailHits: 0, phoneHits: 0,
          hints: [], candidates: [], skipped: ""
        };
        var timer = null;
        try {
          var controller = new AbortController();
          timer = setTimeout(
            function () { controller.abort(); },
            Math.min(2500, left));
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
        // Cleared only after the body read above (or its
        // error): the abort deadline covers both (69).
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
      // Budget deducted on push, as in walkJSON: a
      // wide record must not grow the stack unboundedly
      // before the pop side notices. 10000 nodes /
      // 200 keys / 2000 stack entries.
      var budget = 10000;
      var seen = (typeof WeakSet === "function") ? new WeakSet() : null;
      var stack = [];
      function pushItem(value, depth, key) {
        if (budget <= 0) return false;
        if (stack.length >= 2000) return true;
        budget -= 1;
        stack.push({ value: value, depth: depth, key: key });
        return true;
      }
      pushItem(root, 0, "");
      while (stack.length > 0) {
        var item = stack.pop();
        var value = item.value;
        if (typeof value === "string") {
          if (item.key && strictKey.test(item.key) && !skipKey.test(item.key)) {
            var direct = mlIdentityFromValue(value);
            if (direct) return direct;
          }
          // Length pre-check before trim copies a
          // huge record string.
          var trimmed = value.length <= 200000
            ? value.trim() : "";
          if (trimmed.length > 1 && trimmed.length <= 200000
              && (trimmed.charAt(0) === "{" || trimmed.charAt(0) === "[")
              && (!item.key || broadKey.test(item.key))) {
            try {
              pushItem(JSON.parse(trimmed), item.depth + 1, "");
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
            if (!pushItem(value[i], item.depth + 1, item.key)) break;
          }
          continue;
        }
        var keys;
        try { keys = Object.keys(value).slice(0, 200); } catch (err) { continue; }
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
            pushItem(child, item.depth + 1, key);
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
      var timer = null;
      try {
        var controller = new AbortController();
        timer = setTimeout(function () { controller.abort(); }, 1500);
        var response = await fetch(endpoints[e], {
          method: "GET",
          credentials: "include",
          headers: { "Accept": "application/json" },
          signal: controller.signal
        });
        // Abort timer stays armed until the body is read
        // (69 freeze fix): clearing it at headers let a
        // slow-drip body hang the probe forever. The
        // finally below clears it on every path.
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
      } catch (err) {
      } finally {
        if (timer !== null) clearTimeout(timer);
      }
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
          forEachEmailMatch(capped, function (matchText, matchIndex) {
            guard += 1;
            if (guard > 500) return false;
            var email = cleanEmail(matchText);
            if (!email) return;
            var from = Math.max(0, matchIndex - 160);
            var to = Math.min(
              capped.length, matchIndex + matchText.length + 160);
            var nearContext = CONTEXT.test(capped.substring(from, to));
            consider(
              email, "email",
              baseScore + (nearContext ? 4 : (hasContext ? 1 : 0))
            );
          });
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
          forEachEmailMatch(text, function (matchText, matchIndex) {
            guard += 1;
            if (guard > 3000) return false;
            var email = cleanEmail(matchText);
            if (!email) return;
            stats.emailHits += 1;
            var from = Math.max(0, matchIndex - 120);
            var to = Math.min(
              text.length, matchIndex + matchText.length + 120);
            var score = 0;
            if (CONTEXT.test(text.substring(from, to))) {
              score = baseScore + 2;
              var prefix = text.substring(
                Math.max(0, matchIndex - 64), matchIndex
              );
              if (STRONG_KEY.test(prefix)) score += 4;
            }
            consider(email, "email", score);
          });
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
          forEachEmailMatch(text, function (matchText, matchIndex) {
            guard += 1;
            if (guard > 3000) return false;
            var email = cleanEmail(matchText);
            if (!email) return;
            var from = Math.max(0, matchIndex - 120);
            var to = Math.min(
              text.length, matchIndex + matchText.length + 120);
            if (!CONTEXT_HINT.test(text.substring(from, to))) return;
            var score = baseScore + 2;
            var prefix = text.substring(
              Math.max(0, matchIndex - 64), matchIndex);
            if (STRONG_KEY.test(prefix)) score += 4;
            consider(email, "email", score);
          });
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
      forEachEmailMatch(text, function (matchText, matchIndex) {
        guard += 1;
        if (guard > 3000) return false;
        var email = cleanEmail(matchText);
        if (!email) return;
        sink.emailHits += 1;
        recordCandidate(
          text, { index: matchIndex, 0: matchText },
          email, "email", sink);
      });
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
          var found = emailMatches(value, 500);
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
        var emails = emailMatches(text, 200);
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
      var timer = null;
      try {
        var controller = new AbortController();
        // Armed until the body is read; cleared in the
        // finally below on every path (69).
        timer = setTimeout(function () { controller.abort(); }, 1500);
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
      } catch (err) {
        if (!entry.status) entry.status = 0;
      } finally {
        if (timer !== null) clearTimeout(timer);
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
            for (var i = candidates.length - 1, iFloor = Math.max(0, candidates.length - 500); i >= iFloor; i--) {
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
      window.__museFeedFile = null;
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
            function visible(el) {
              if (!el || el.disabled) return false;
              var style = window.getComputedStyle(el);
              return style.display !== "none" && style.visibility !== "hidden";
            }
            function clearFeed() {
              window.__museFeedChunks = null;
              window.__museFeedFile = null;
            }
            // Locate delivery targets BEFORE decoding (H2):
            // the old order atob-decoded the whole file
            // (multi-MB binary string + byte loop) on every
            // assemble attempt, including the notfound
            // retries while the upload control had not
            // rendered yet -- repeated main-thread stalls
            // for a file that went nowhere.
            var inputs = document.querySelectorAll('input[type="file"]');
            var ordered = [];
            for (var a = 0; a < inputs.length && a < 200; a++) {
              if (visible(inputs[a])) ordered.push(inputs[a]);
            }
            for (var b = 0; b < inputs.length && b < 200; b++) {
              if (!visible(inputs[b])) ordered.push(inputs[b]);
            }
            var candidates = document.querySelectorAll(
              'textarea, [contenteditable="true"], [role="textbox"]'
            );
            var composer = null;
            for (var d = candidates.length - 1, dFloor = Math.max(0, candidates.length - 500); d >= dFloor; d--) {
              var el = candidates[d];
              var rects = el.getClientRects();
              if (rects && rects.length > 0 && visible(el) && !el.readOnly) {
                composer = el;
                break;
              }
            }
            if (ordered.length === 0 && !composer) {
              return "notfound";
            }
            // Decode once and cache the File (H2): retries
            // after a failed delivery re-deliver this File
            // instead of re-decoding; the base64 chunks are
            // released as soon as the File exists.
            var file = window.__museFeedFile;
            if (!file || file.name !== fileName) {
              var chunks = window.__museFeedChunks;
              if (!chunks || chunks.length === 0) return "notfound";
              var total = 0;
              for (var s = 0; s < chunks.length; s++) {
                var len = chunks[s].length;
                var pad = chunks[s].endsWith("==") ? 2
                  : (chunks[s].endsWith("=") ? 1 : 0);
                total += (len / 4) * 3 - pad;
              }
              var bytes = new Uint8Array(total);
              var offset = 0;
              // Chunked atob: each transferred chunk is a
              // multiple of 3 raw bytes (except the last),
              // so each base64 chunk decodes independently
              // -- no giant joined string or binary string.
              for (var q = 0; q < chunks.length; q++) {
                var binary = atob(chunks[q]);
                for (var i = 0; i < binary.length; i++) {
                  bytes[offset + i] = binary.charCodeAt(i);
                }
                offset += binary.length;
              }
              file = new File([bytes], fileName, {
                type: mimeType || "application/octet-stream",
                lastModified: Date.now()
              });
              window.__museFeedFile = file;
              window.__museFeedChunks = null;
            }
            function makeTransfer() {
              var transfer = new DataTransfer();
              transfer.items.add(file);
              return transfer;
            }
            // 1) File input assignment (the reliable path when the
            //    upload control exists in the DOM, even if hidden).
            for (var c = 0; c < ordered.length && c < 500; c++) {
              var input = ordered[c];
              try {
                input.files = makeTransfer().files;
                if (input.files && input.files.length > 0) {
                  input.dispatchEvent(new Event("input", { bubbles: true }));
                  input.dispatchEvent(new Event("change", { bubbles: true }));
                  clearFeed();
                  return "input";
                }
              } catch (e) {}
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
                window.__museFeedFile = null;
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
                  window.__museFeedFile = null;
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
      window.__museFeedFile = null;
      return "cleaned";
    })();
    """

    // MARK: - Workflow dispatch (clean-room)

    /// Fills the composer with exactly `text`, replacing only an empty
    /// composer or our own previous workflow draft (recognised by the
    /// marker line). An unrelated user draft is never destroyed:
    /// returns "draft" so the engine can stop and ask. Other returns:
    /// "filled" / "notfound".
    static func workflowFillScript(
        text: String, boundPath: String
    ) -> String {
        let literal = jsStringLiteral(text)
        let marker = jsStringLiteral(WorkflowPrompts.marker)
        let boundLiteral = jsStringLiteral(boundPath)
        return """
        (function () {
          var text = \(literal);
          var marker = \(marker);
          var boundPath = \(boundLiteral);
          if (!/(^|\\.)muse\\.ai$/i.test(location.hostname)) return "notfound";
          // Fill-time page re-check (69 audit P2-5), mirroring
          // the send script: the native stillBoundPage check
          // ran before this evaluation; the page may have
          // navigated since, and filling whatever composer
          // replaced it would plant the workflow prompt in
          // the wrong conversation. A root/new binding
          // accepts ONLY root/new here -- unlike the click
          // script, no /chat/<id> yet: before any click, a
          // chat path means the user (or another send)
          // already moved to a different conversation.
          var path = location.pathname || "";
          var rootLike = boundPath === "" || boundPath === "/"
            || boundPath === "/chat" || boundPath === "/new";
          if (rootLike) {
            if (!(path === "" || path === "/" || path === "/chat"
                  || path === "/new")) return "notfound";
          } else if (path !== boundPath) {
            return "notfound";
          }
          try {
            var ime = window.__mlIME;
            if (ime && (ime.composing || Date.now() - ime.lastCompositionEndAt < 250)) return "busy";
            var candidates = document.querySelectorAll(
              'textarea, [contenteditable="true"], [role="textbox"]'
            );
            var target = null;
            for (var i = candidates.length - 1, iFloor = Math.max(0, candidates.length - 500); i >= iFloor; i--) {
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
        for (var i = buttons.length - 1, iFloor = Math.max(0, buttons.length - 500); i >= iFloor; i--) {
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
        // Shared scan budget (H1): every walk below draws
        // from one node/char/time pool instead of each
        // candidate/stage spending its own full cap -- a
        // huge thread could stack 2000 candidates x 1000
        // nodes + 500 marker scans x 20000 nodes into one
        // multi-second main-thread stall every ~3s poll.
        // Exhaustion degrades to partial evidence (fewer
        // candidates / no marker slice), never a hang.
        var budget = {
          nodes: 60000, chars: 500000,
          deadline: Date.now() + 300
        };
        function budgetLeft() {
          return budget.nodes > 0 && budget.chars > 0
            && Date.now() < budget.deadline;
        }
        function spend(nodes, chars) {
          budget.nodes -= nodes;
          budget.chars -= chars;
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
                 && visited < maxNodes && out.length < cap
                 && budgetLeft()) {
            visited += 1;
            var piece = (current.nodeValue || "")
              .substring(0, cap - out.length);
            spend(1, piece.length);
            out += piece;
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
                 && visited < 200 && budgetLeft()) {
            visited += 1;
            var chunk = (current.nodeValue || "")
              .substring(0, 1024);
            spend(1, chunk.length);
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
        var markerCharsLeft = 120000;
        function containsMarker(el) {
          var ASSIST_SEL = '[data-role="assistant"], '
            + '[data-author="assistant"], '
            + '[data-testid*="assistant" i], '
            + '[class*="assistant-message" i]';
          if (el.matches && (el.matches(ASSIST_SEL)
              || (el.closest && el.closest(ASSIST_SEL)))) {
            return false;
          }
          var marker = "[ML-WORKFLOW]";
          var walker = document.createTreeWalker(
            el, NodeFilter.SHOW_TEXT
          );
          var tail = "";
          var visited = 0;
          var scannedChars = 0;
          var current;
          // Small window (H1): the marker is the first
          // line of the workflow prompt, so only the head
          // of a candidate is scanned; a huge message
          // whose marker sits deeper is treated as
          // unmarked rather than walked whole per poll.
          while ((current = walker.nextNode()) !== null
                 && visited < 2000 && scannedChars < 256
                 && markerCharsLeft > 0 && budgetLeft()) {
            visited += 1;
            var chunk = (current.nodeValue || "")
              .substring(0, Math.min(256 - scannedChars,
                                     markerCharsLeft));
            scannedChars += chunk.length;
            markerCharsLeft -= chunk.length;
            spend(1, chunk.length);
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
          var nodeStart = Math.max(0, nodes.length - 2000);
          for (var i = nodeStart; i < nodes.length; i++) nodeSet.add(nodes[i]);
          // Containers that merely wrap another candidate are
          // dropped by marking candidate ancestors, O(n x depth)
          // instead of the old O(n^2) contains() cross-check.
          var wraps = new Set();
          for (var i = nodeStart; i < nodes.length; i++) {
            if (!budgetLeft()) break;
            spend(1, 0);
            var parent = nodes[i].parentElement;
            while (parent) {
              if (nodeSet.has(parent)) wraps.add(parent);
              parent = parent.parentElement;
            }
          }
          var out = [];
          for (var i = nodeStart; i < nodes.length; i++) {
            if (!budgetLeft()) break;
            spend(1, 0);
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
          for (var m = els.length - 1, mFloor = Math.max(0, els.length - 50); m >= mFloor; m--) {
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
          for (var k = markerEls.length - 1, kFloor = Math.max(0, markerEls.length - 50); k >= kFloor; k--) {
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
          // Bounded tail walk (H1), not innerText: reading
          // innerText of a huge last message forced layout
          // and materialised the whole text every poll,
          // then clean() kept the HEAD -- while the native
          // side keeps the tail, so streaming changes at
          // the true end were invisible past 80k. Walk
          // text nodes (block elements contribute a
          // newline, preserving the line structure the
          // engine parses), keep only the last 80k chars,
          // all under the shared budget.
          var last = els[els.length - 1];
          var tailText = "";
          var tailWalker = document.createTreeWalker(
            last, NodeFilter.SHOW_ELEMENT
              | NodeFilter.SHOW_TEXT
          );
          var tailNode;
          while ((tailNode = tailWalker.nextNode()) !== null
                 && budgetLeft()) {
            spend(1, 0);
            if (tailNode.nodeType === 3) {
              var value = tailNode.nodeValue || "";
              if (value.length > 80000) {
                value = value.substring(
                  value.length - 80000
                );
              }
              spend(0, value.length);
              tailText += value;
            } else if (/^(P|DIV|LI|PRE|BR|H[1-6]|TR|BLOCKQUOTE)$/
                         .test(tailNode.tagName || "")) {
              if (tailText && !tailText.endsWith("\\n")) {
                tailText += "\\n";
              }
            }
            if (tailText.length > 120000) {
              tailText = tailText.substring(
                tailText.length - 80000
              );
            }
          }
          var trimmedTail = tailText
            .replace(/\\u00a0/g, " ").trim();
          result.assistantText = trimmedTail.substring(
            Math.max(0, trimmedTail.length - 80000)
          );
        }
        var codes = document.querySelectorAll('pre code, pre');
        for (var c = codes.length - 1, cFloor = Math.max(0, codes.length - 200); c >= cFloor; c--) {
          if (inExcludedArea(codes[c])) continue;
          // Bounded walk, not textContent (66): a huge
          // code block was materialised whole per snapshot
          // just to cap at 80k. Walk order is textContent
          // order; <pre> formatting is preserved either way.
          var codeText = clean(
            textWalk(codes[c], 88000, 5000), 80000
          );
          if (codeText.indexOf("{") > -1 || codeText.indexOf("[") > -1) {
            result.lastCodeText = codeText;
            break;
          }
        }
        var composer = document.querySelector(
          '[data-ml-workflow-composer="1"]');
        function usableComposer(el) {
          if (!el || !el.isConnected) return false;
          var rects = el.getClientRects();
          if (!rects || rects.length === 0) return false;
          if (el.disabled || el.readOnly) return false;
          var st = window.getComputedStyle(el);
          return st.display !== "none"
            && st.visibility !== "hidden";
        }
        if (!usableComposer(composer)) {
          composer = null;
          var cands = document.querySelectorAll(
            'textarea, [contenteditable="true"], '
            + '[role="textbox"]');
          for (var ci = cands.length - 1,
               cFloor = Math.max(0, cands.length - 500);
               ci >= cFloor; ci--) {
            if (usableComposer(cands[ci])) {
              composer = cands[ci]; break;
            }
          }
        }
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
                  textWalk(composer, 4096, 2000)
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

extension InjectedScripts {
    /// P2-1: one bundled IIFE per injection time instead of nine
    /// separate WKUserScripts. Module order is preserved, each
    /// module keeps its own IIFE + internal host gate, and the
    /// bundle adds a location.host dispatch (muse-only modules
    /// are skipped wholesale off muse.ai) plus per-module
    /// try/catch so one module throwing at install cannot stop
    /// the rest -- the isolation separate scripts used to give.
    /// Not merged across injection times: ime/download must run
    /// atDocumentStart (composition + click capture before page
    /// script), the rest atDocumentEnd (DOM exists); merging
    /// those would change semantics, so two bundles remain.
    static func bundleSource(
        modules: [(name: String, source: String, museOnly: Bool)]
    ) -> String {
        var parts = [
            "(function () {",
            "  var isMuseHost = /(^|\\.)muse\\.ai$/i"
                + ".test(location.hostname);"
        ]
        for module in modules {
            // Module names are our own literals, never page data.
            parts.append("  // module: \(module.name)")
            if module.museOnly {
                parts.append("  if (isMuseHost) { try {")
            } else {
                parts.append("  try {")
            }
            parts.append(module.source)
            parts.append(module.museOnly ? "  } catch (e) {} }" : "  } catch (e) {}")
        }
        parts.append("})();")
        return parts.joined(separator: "\n")
    }
}
