import Foundation
import SwiftUI
import UIKit
import WebKit

/// Tracks whether the software keyboard is on screen so page-wide work
/// (identity probes, avatar scans, task-board polling, auto-approve DOM
/// scans) can be deferred while the user is composing text.
///
/// iOS 17.1.2 drops marked text / stalls the keyboard when a WKWebView
/// is asked to run heavy JavaScript or re-layout during an active input
/// session, so anything expensive waits for the keyboard to go away.
/// Single source of truth for keyboard visibility: the account-bar
/// slot (KeyboardCollapsibleBar) observes this instead of keeping
/// its own willShow/willHide state, so the account bar and the
/// page-work deferral can never disagree. ContentView itself must
/// not observe it — that re-rendered the whole view tree on every
/// keyboard show/hide.
///
/// Visibility is derived from the keyboard's actual end frame, not
/// from the notification name alone: willShow/didShow re-check the
/// frame (a hardware-keyboard accessory bar or a parked frame does
/// not count), and backgrounding force-resets the state because
/// willHide is not guaranteed to arrive. Without the reset a missed
/// willHide left `isVisible` true forever and every
/// `while isVisible { waitUntilIdle }` caller hung indefinitely.
@MainActor
final class KeyboardActivityCenter: ObservableObject {
    static let shared = KeyboardActivityCenter()

    @Published private(set) var isVisible = false
    private(set) var lastChangeAt = Date.distantPast
    /// Whether the app is foreground-active. Deliberately NOT
    /// @Published: publishing it would redraw the account-bar
    /// slot on every resign/active flip for no visual change.
    /// Waiters poll it inside `waitUntilIdle` instead.
    private(set) var isForeground =
        UIApplication.shared.applicationState == .active
    /// Page work (auto-approve / fill / workflow send / probes)
    /// must defer not only while the keyboard is up but also
    /// while the app is not foreground: backgrounding force-
    /// resets `isVisible` to false, and releasing waiters on
    /// that reset ran their JavaScript in the background (or
    /// in the resign transition) instead of after return.
    var shouldDeferPageWork: Bool { isVisible || !isForeground }
    /// Last keyboard end frame seen, kept for foreground recalibration.
    private var lastFrame: CGRect?
    /// Frame that was on screen when resign/background forced a reset.
    /// Cleared only on a successful recalibration, a real
    /// show/hide notification, or expiry of the retry window --
    /// never merely because one recalibration attempt failed.
    private var frameBeforeBackgroundReset: CGRect?
    /// Deadline for recalibration retries after foregrounding.
    /// didBecomeActive can fire before the first responder is
    /// restored or before the scene reports foregroundActive,
    /// so a single failed check must not consume the frame:
    /// that left a still-up keyboard permanently judged
    /// hidden (no fresh willShow ever arrives for it).
    private var recalibrateDeadline: Date?
    private var recalibrateRetryTask: Task<Void, Never>?
    private var observers: [NSObjectProtocol] = []
    /// Shared first-responder probe cache for waitUntilIdle:
    /// several waiters (task probe, identity, avatar, composer
    /// fill) can be parked at once, and each used to walk the
    /// whole window tree on its own 150ms tick. One walk per
    /// interval now serves every waiter.
    private var lastFirstResponderCheckAt = Date.distantPast
    private var lastFirstResponderCheckFound = true
    /// Periodic stuck-visible self-heal, armed while the
    /// keyboard is judged visible even when no waiter is
    /// parked in waitUntilIdle (a missed willHide otherwise
    /// left the account bar collapsed for the whole launch).
    /// DispatchSourceTimer on the main queue, not a
    /// Task.sleep loop: no Swift-concurrency task stays
    /// parked for the whole keyboard session, and hiding
    /// the keyboard cancels the timer outright (setVisible).
    private var selfHealTimer: DispatchSourceTimer?
    private var selfHealStaleChecks = 0

    private init() {
        let center = NotificationCenter.default
        let keyboardNames: [Notification.Name] = [
            UIResponder.keyboardWillShowNotification,
            UIResponder.keyboardDidShowNotification,
            UIResponder.keyboardWillHideNotification,
            UIResponder.keyboardDidHideNotification,
            UIResponder.keyboardWillChangeFrameNotification,
        ]
        for name in keyboardNames {
            let token = center.addObserver(
                forName: name,
                object: nil,
                queue: .main
            ) { [weak self] note in
                let frame = note.userInfo?[UIResponder.keyboardFrameEndUserInfoKey] as? CGRect
                // queue: .main already delivers on the main thread,
                // so handle synchronously instead of hopping through
                // a Task: `isVisible` then flips in the same runloop
                // turn as willShow/willHide, and the account bar's
                // instant collapse lands in the same transaction as
                // the system's keyboard safe-area animation instead
                // of a frame or two behind it (bar lingering, then
                // snapping away mid-animation).
                MainActor.assumeIsolated {
                    self?.handleKeyboardNotification(
                        name: name, frame: frame
                    )
                }
            }
            observers.append(token)
        }
        // willHide is not guaranteed when the app resigns active or
        // backgrounds with the keyboard up; reset instead of trusting
        // a notification that may never come.
        // Brief inactive (Control Centre, Face ID, a system
        // prompt) is not backgrounding: the keyboard and its
        // first responder survive it, and force-resetting
        // visibility there collapsed/expanded the account bar
        // and released/re-parked page-work waiters for a
        // sub-second interruption. Only a real backgrounding
        // resets (willHide is not guaranteed there).
        let resignToken = center.addObserver(
            forName: UIApplication.willResignActiveNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated {
                self?.noteResignActive()
            }
        }
        observers.append(resignToken)
        let backgroundToken = center.addObserver(
            forName: UIApplication.didEnterBackgroundNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated {
                self?.resetForBackground()
            }
        }
        observers.append(backgroundToken)
        let activeToken = center.addObserver(
            forName: UIApplication.didBecomeActiveNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated {
                guard let self else { return }
                self.isForeground = true
                self.recalibrateAfterForeground()
            }
        }
        observers.append(activeToken)
    }

    private func handleKeyboardNotification(
        name: Notification.Name,
        frame: CGRect?
    ) {
        switch name {
        case UIResponder.keyboardWillHideNotification,
             UIResponder.keyboardDidHideNotification:
            clearPendingRecalibration()
            if let frame { lastFrame = frame }
            setVisible(false)
        default:
            // A real show/change-frame notification supersedes
            // any pending foreground recalibration.
            clearPendingRecalibration()
            // willShow / didShow / willChangeFrame: trust the actual
            // end frame. didShow in particular must re-check it — the
            // keyboard may have settled parked or as a short accessory
            // bar (hardware keyboard) despite the show notification.
            guard let frame else {
                if name != UIResponder.keyboardWillChangeFrameNotification {
                    setVisible(true)
                }
                return
            }
            lastFrame = frame
            setVisible(Self.isOnScreen(frame: frame))
        }
    }

    /// A frame counts as visible only if it overlaps the app's
    /// window by more than an accessory bar's height. A hidden
    /// keyboard's end frame is parked below the window (zero
    /// overlap). Measured against the foreground window/scene,
    /// not UIScreen.main: the keyboard frame is in screen
    /// coordinates, and on a window that does not fill the screen
    /// (or after a scene resize) the screen bounds would count a
    /// keyboard parked outside this window as visible.
    private static func isOnScreen(frame: CGRect) -> Bool {
        var referenceRects: [CGRect] = []
        for scene in UIApplication.shared.connectedScenes {
            guard let windowScene = scene as? UIWindowScene,
                  scene.activationState == .foregroundActive
                    || scene.activationState == .foregroundInactive
            else { continue }
            referenceRects.append(contentsOf: windowScene.windows.map(\.frame))
            if referenceRects.isEmpty {
                referenceRects.append(windowScene.screen.bounds)
            }
        }
        // No foreground scene yet (early launch): fall back to any
        // connected scene's screen rather than guessing visible.
        if referenceRects.isEmpty {
            referenceRects = UIApplication.shared.connectedScenes
                .compactMap { ($0 as? UIWindowScene)?.screen.bounds }
        }
        return referenceRects.contains { rect in
            let intersection = rect.intersection(frame)
            // >44pt: a hardware-keyboard accessory bar alone
            // is 44pt and must not collapse the account bar
            // or defer page work, but compact/floating
            // software keyboards can be <=80pt tall -- the
            // old >80 threshold judged those hidden, leaving
            // the account bar up over the composer and every
            // keyboard gate open mid-typing.
            return !intersection.isNull
                && intersection.height > 44
                && intersection.width > 0
        }
    }

    private func setVisible(_ visible: Bool) {
        guard isVisible != visible else { return }
        isVisible = visible
        lastChangeAt = Date()
        if visible {
            scheduleSelfHeal()
        } else {
            stopSelfHeal()
        }
    }

    /// Two consecutive foreground checks (2s apart, past a
    /// 3s grace after the show) with no text-input first
    /// responder mean willHide was missed: reset instead of
    /// trusting the stale frame forever. A real input
    /// session always holds a first responder, so this
    /// cannot fire mid-typing; backgrounded checks are
    /// skipped (first-responder state there proves nothing).
    private func scheduleSelfHeal() {
        stopSelfHeal()
        let timer = DispatchSource.makeTimerSource(queue: .main)
        // First check after 2s, then every 2s -- the same
        // cadence as the old sleep loop.
        timer.schedule(deadline: .now() + 2, repeating: 2)
        timer.setEventHandler { [weak self] in
            // Main-queue timer: already on the main thread.
            MainActor.assumeIsolated {
                self?.selfHealTick()
            }
        }
        selfHealTimer = timer
        timer.resume()
    }

    private func stopSelfHeal() {
        selfHealTimer?.cancel()
        selfHealTimer = nil
        selfHealStaleChecks = 0
    }

    private func selfHealTick() {
        guard isVisible else {
            stopSelfHeal()
            return
        }
        // Backgrounded / inside the post-show grace: skip
        // this tick, keeping the stale count, as the old
        // loop's `continue` did.
        guard isForeground,
              Date().timeIntervalSince(lastChangeAt) > 3
        else { return }
        if keyboardStateLooksStale(forceFresh: true) {
            selfHealStaleChecks += 1
            if selfHealStaleChecks >= 2 {
                clearPendingRecalibration()
                // setVisible(false) stops the timer.
                setVisible(false)
            }
        } else {
            selfHealStaleChecks = 0
        }
    }

    /// Internal (not private): ContentView forwards
    /// scenePhase .inactive here too -- a scene can go
    /// inactive (split view, another window) without the
    /// app resigning active, and page work must defer in
    /// that state as well instead of running behind an
    /// inactive scene.
    func noteResignActive() {
        // Foreground gate closes (page work defers), but
        // keyboard visibility is left exactly as it was:
        // didBecomeActive recalibrates if a frame was saved
        // by a real backgrounding in between.
        isForeground = false
    }

    private func clearPendingRecalibration() {
        frameBeforeBackgroundReset = nil
        recalibrateDeadline = nil
        recalibrateRetryTask?.cancel()
        recalibrateRetryTask = nil
    }

    private func resetForBackground() {
        isForeground = false
        // A retry loop from a brief foreground blip must not
        // keep firing (or expire the frame) while backgrounded;
        // the next foregrounding gets a fresh retry window.
        recalibrateRetryTask?.cancel()
        recalibrateRetryTask = nil
        recalibrateDeadline = nil
        guard isVisible else { return }
        frameBeforeBackgroundReset = lastFrame
        setVisible(false)
    }

    /// After returning to the foreground the keyboard may still be up
    /// without a fresh willShow. Restore visibility only if the frame
    /// that was on screen before the reset still overlaps the screen
    /// AND a text input still holds first responder.
    ///
    /// A failed check does NOT consume the frame. The first
    /// attempt races first-responder restoration and scene
    /// activation, so failure is retried for up to 12 seconds;
    /// only success, a real show/hide, or expiry clears the
    /// pending frame. (Consuming it on the first failure left
    /// `isVisible` false forever under a still-up keyboard:
    /// the account bar reappeared over the composer and every
    /// keyboard gate let page work run mid-typing.)
    /// Idempotent: safe to call from both didBecomeActive and
    /// scenePhase; repeat calls join the same retry window.
    func recalibrateAfterForeground() {
        // scenePhase can report .active a beat before
        // didBecomeActive; either signal means foreground.
        isForeground = true
        guard !isVisible else { return }
        // No saved frame (willShow itself was missed, or the
        // keyboard came up during the inactive blip): a live
        // text-input first responder under the last known
        // on-screen frame is still proof enough.
        let frame = frameBeforeBackgroundReset ?? lastFrame
        guard let frame else { return }
        if Self.isOnScreen(frame: frame),
           Self.hasTextInputFirstResponder() {
            clearPendingRecalibration()
            lastFrame = frame
            setVisible(true)
            return
        }
        let now = Date()
        if recalibrateDeadline == nil {
            recalibrateDeadline = now.addingTimeInterval(12)
        }
        guard let deadline = recalibrateDeadline, now < deadline else {
            // Window expired with no first responder on the old
            // frame: the keyboard really is gone. Expiring
            // bounds the false-positive risk of a stale frame
            // matching a later hardware-keyboard accessory bar.
            clearPendingRecalibration()
            return
        }
        guard recalibrateRetryTask == nil else { return }
        recalibrateRetryTask = Task { @MainActor [weak self] in
            // 350ms early (first-responder restoration is
            // usually sub-second), backing off to 1s so a
            // 12s window does not walk the window tree
            // ~34 times.
            let remaining = deadline.timeIntervalSinceNow
            let delay: UInt64 = remaining > 9
                ? 3200_000_000 : 1_000_000_000
            try? await Task.sleep(nanoseconds: delay)
            guard let self, !Task.isCancelled else { return }
            self.recalibrateRetryTask = nil
            guard self.isForeground else { return }
            // Re-arms a fresh retry task while the window is
            // still open; success/expiry leaves none behind.
            self.recalibrateAfterForeground()
        }
    }

    /// The software keyboard cannot be up without a text-input first
    /// responder (WKWebView's content view, UITextField, UITextView
    /// all conform to UITextInput). Used to self-heal a stuck-true
    /// state after a missed willHide.
    private static func hasTextInputFirstResponder() -> Bool {
        for scene in UIApplication.shared.connectedScenes {
            // Foreground scenes only: a first responder
            // left in a backgrounded scene proves nothing
            // about the keyboard in front of the user, and
            // counting it blocked the stuck-visible
            // self-heal (and recalibration) indefinitely.
            guard let windowScene = scene as? UIWindowScene,
                  scene.activationState == .foregroundActive
                    || scene.activationState == .foregroundInactive
            else {
                continue
            }
            for window in windowScene.windows
            where containsTextInputFirstResponder(window) {
                return true
            }
        }
        return false
    }

    private static func containsTextInputFirstResponder(
        _ view: UIView
    ) -> Bool {
        if view.isFirstResponder,
           view is UITextInput || view is UIKeyInput {
            return true
        }
        return view.subviews.contains {
            containsTextInputFirstResponder($0)
        }
    }

    /// True when the still-visible state looks like a missed
    /// willHide (no text-input first responder). The window-tree
    /// walk is cached for 2s and shared across waiters; a cached
    /// "found" only ever delays the self-heal, never skips it,
    /// and a fresh "not found" resets immediately.
    private func keyboardStateLooksStale(forceFresh: Bool = false) -> Bool {
        let now = Date()
        if !forceFresh,
           now.timeIntervalSince(lastFirstResponderCheckAt) < 2 {
            return !lastFirstResponderCheckFound
        }
        lastFirstResponderCheckAt = now
        lastFirstResponderCheckFound = Self.hasTextInputFirstResponder()
        return !lastFirstResponderCheckFound
    }

    /// Suspends the caller (freeing the MainActor) until the app
    /// is foreground AND the keyboard is hidden, or `timeout`
    /// seconds of wall-clock time pass. Always returns on the
    /// MainActor.
    ///
    /// Backgrounding never releases a waiter early: the
    /// background reset flips `isVisible` to false, but
    /// `shouldDeferPageWork` stays true via `!isForeground`,
    /// so waiters released on that flip cannot run
    /// auto-approve / composer-fill / workflow-send
    /// JavaScript in the background. The timeout is a total
    /// wall-clock deadline, backgrounded time included:
    /// callers' post-wait `shouldDeferPageWork` re-check
    /// decides whether anything may actually run.
    ///
    /// A still-visible state with no text-input first responder
    /// after a 1-second foreground grace period (and once more
    /// at the deadline) is treated as a missed willHide and
    /// reset, so `while shouldDeferPageWork { waitUntilIdle }`
    /// callers terminate instead of hanging on a stale true.
    /// The stale check never runs while backgrounded: first
    /// responder state there says nothing about the keyboard
    /// the user will return to.
    ///
    /// Poll cadence is deliberately slow (500ms, first-responder
    /// walk at most every 2s shared across waiters): every waiter
    /// is deferring background work until typing ends, so resuming
    /// up to half a second after the keyboard hides is invisible,
    /// while the old 150ms tick + per-waiter tree walk burned
    /// MainActor time throughout the input session it was meant
    /// to protect. Backgrounded polls are suspended with the
    /// process and cost nothing.
    func waitUntilIdle(timeout: TimeInterval) async {
        // NaN/infinite/negative timeouts must not hang waiters
        // (or release them instantly mid-typing).
        let timeout = timeout.isFinite
            ? min(max(timeout, 0), 3600) : 30
        guard shouldDeferPageWork else { return }
        // One total wall-clock deadline: backgrounded time
        // COUNTS. The old foreground-only accounting slid
        // the deadline forward across every backgrounding,
        // so a 30s keyboard wait (auto-approve / task probe
        // / workflow send) could park for hours of real time
        // and then fire long after the user stopped caring.
        // Callers re-check shouldDeferPageWork on return and
        // fail/defer cleanly when it is still up; nothing
        // runs in the background because the return only
        // releases the wait, and every caller's gate sees
        // !isForeground and stands down.
        let deadline = Date().addingTimeInterval(timeout)
        while shouldDeferPageWork, !Task.isCancelled {
            let remaining = deadline.timeIntervalSinceNow
            if remaining <= 0 { break }
            if isForeground, isVisible,
               Date().timeIntervalSince(lastChangeAt) > 1,
               keyboardStateLooksStale() {
                clearPendingRecalibration()
                setVisible(false)
                break
            }
            try? await Task.sleep(
                nanoseconds: UInt64(min(0.5, remaining) * 1_000_000_000)
            )
        }
        if isForeground, isVisible, !Task.isCancelled,
           keyboardStateLooksStale(forceFresh: true) {
            clearPendingRecalibration()
            setVisible(false)
        }
    }
}

/// Layout slot that hides its content while the software keyboard
/// is up, reclaiming the content's height for the page.
///
/// This is the ONLY view that observes KeyboardActivityCenter, so
/// a keyboard show/hide invalidates this slot alone instead of
/// ContentView's whole tree (toolbar, web views, account buttons,
/// sheet/dialog wrappers). The content value is built once by the
/// parent and reused across flips, so the bar's own body is not
/// re-evaluated either; only the slot's frame/opacity change.
///
/// The height change is deliberately NOT animated. Animating it
/// over the keyboard's duration re-laid-out the parent stack and
/// resized the WKWebView on every frame (page relayout/repaint
/// plus glass-capsule clip/shadow re-compositing), stacked on top
/// of the safe-area resize the system already animates — the
/// visible keyboard-open frame drops. Instant collapse costs one
/// layout pass; the composer then rides the system's keyboard
/// animation alone. Content stays resident (fixedSize + clipped,
/// never removed) so its scroll offset survives, and opacity 0
/// keeps the renderer from compositing the hidden bar during the
/// keyboard animation.
struct KeyboardCollapsibleBar<Content: View>: View {
    /// Fallback slot height until the content's natural height
    /// has been measured (first layout pass).
    var height: CGFloat
    @ViewBuilder var content: Content

    @ObservedObject private var keyboardCenter =
        KeyboardActivityCenter.shared
    /// Measured natural height of the content. The slot used
    /// to hard-code the caller's arithmetic (76pt); any drift
    /// between that number and the bar's real height (glass
    /// padding, Dynamic Type, a taller capsule) clipped the
    /// bar while shown and made the keyboard collapse reclaim
    /// a different height than the bar occupied -- a visible
    /// jump on top of the instant collapse. Measuring makes
    /// the collapse delta exactly the bar's own height.
    @State private var measuredHeight: CGFloat = 0

    init(height: CGFloat, @ViewBuilder content: () -> Content) {
        self.height = height
        self.content = content()
    }

    var body: some View {
        let keyboardVisible = keyboardCenter.isVisible
        let slotHeight = measuredHeight > 0 ? measuredHeight : height
        content
            .fixedSize(horizontal: false, vertical: true)
            // Measure the fixed-size content itself, inside the
            // slot frame: while collapsed the content keeps its
            // natural height (clipped by the 0-height slot), so
            // the measurement stays valid across keyboard flips
            // and never feeds back into the slot height.
            .background {
                GeometryReader { geometry in
                    Color.clear.preference(
                        key: CollapsibleBarHeightKey.self,
                        value: geometry.size.height
                    )
                }
            }
            .frame(
                height: keyboardVisible ? 0
                    : (slotHeight.isFinite ? max(slotHeight, 0) : 0),
                alignment: .top
            )
            .clipped()
            .opacity(keyboardVisible ? 0 : 1)
            .allowsHitTesting(!keyboardVisible)
            .accessibilityHidden(keyboardVisible)
            .onPreferenceChange(CollapsibleBarHeightKey.self) { value in
                if value > 0, abs(value - measuredHeight) > 0.5 {
                    measuredHeight = value
                }
            }
    }
}

private struct CollapsibleBarHeightKey: PreferenceKey {
    static var defaultValue: CGFloat = 0
    static func reduce(value: inout CGFloat, nextValue: () -> CGFloat) {
        value = max(value, nextValue())
    }
}

extension WKWebView {
    /// Ends the text input session for this web view without reloading.
    /// Called when its account is switched away so a hidden page never
    /// keeps the keyboard's input context (and never swallows composed
    /// text meant for the visible account).
    func resignTextInputIfNeeded() {
        endEditing(true)
        evaluateJavaScript(
            "(function(){try{var a=document.activeElement;if(a&&a.blur)a.blur();}catch(e){}})();",
            completionHandler: nil
        )
    }
}

/// Lightweight release switch for the live-blur fallbacks. On iOS 17.1.2
/// a `.ultraThinMaterial` over a constantly repainting WKWebView forces
/// per-frame backdrop sampling; solid system colors cost nothing.
enum LegacySurface {
    static var fill: Color { Color(uiColor: .secondarySystemBackground) }
}
