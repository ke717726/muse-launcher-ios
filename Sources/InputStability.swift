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
    /// Animation parameters of the keyboard transition that
    /// most recently flipped `isVisible`, captured from the
    /// same notification (duration + curve). The account-bar
    /// slot animates its height with exactly these, in the
    /// same transaction as the system's keyboard safe-area
    /// animation, so the net bottom inset (keyboard overlap
    /// growing while the bar shrinks, or the reverse on hide)
    /// moves monotonically instead of jumping by the bar
    /// height first and then tracking the keyboard.
    /// Zero duration = no animation (background reset,
    /// foreground recalibration, interactive frame changes).
    // Deliberately NOT @Published (1.5.7 (61)): publishing
    // duration and curve before the isVisible flip fired
    // three objectWillChange invalidations per keyboard
    // transition, re-laying-out the collapsible slot (and
    // everything observing the centre) two extra times at
    // the exact start of the keyboard animation -- a visible
    // stutter of the bottom bar. They are only ever read in
    // the body pass the isVisible flip triggers, in the same
    // main-actor turn, so plain storage is both correct and
    // single-invalidation.
    private(set) var transitionDuration: TimeInterval = 0
    private(set) var transitionCurveRawValue: Int = 0
    /// True when the keyboard belongs to a presented sheet
    /// (68 audit P2): the account bar behind the sheet must
    /// not collapse for a sheet-internal keyboard.
    private(set) var keyboardInSheet = false
    private(set) var lastChangeAt = Date.distantPast
    /// H1: willHide flips isVisible at the START of the hide
    /// animation; page work must stay deferred until it ends.
    private(set) var hideGraceUntil = Date.distantPast
    var isBusyForPageWork: Bool {
        isVisible || Date() < hideGraceUntil
    }
    /// Last keyboard end frame seen, kept for foreground recalibration.
    private var lastFrame: CGRect?
    /// Frame that was on screen when resign/background forced a reset;
    /// consumed by `recalibrateAfterForeground()`.
    private var frameBeforeBackgroundReset: CGRect?
    private var observers: [NSObjectProtocol] = []
    /// Shared first-responder probe cache for waitUntilIdle:
    /// several waiters (task probe, identity, avatar, composer
    /// fill) can be parked at once, and each used to walk the
    /// whole window tree on its own 150ms tick. One walk per
    /// interval now serves every waiter.
    private var lastFirstResponderCheckAt = Date.distantPast
    private var lastFirstResponderCheckFound = true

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
                let duration = (note.userInfo?[UIResponder.keyboardAnimationDurationUserInfoKey] as? NSNumber)?.doubleValue ?? 0.25
                let curve = (note.userInfo?[UIResponder.keyboardAnimationCurveUserInfoKey] as? NSNumber)?.intValue ?? 0
                // queue: .main already delivers on the main thread,
                // so handle synchronously instead of hopping through
                // a Task: `isVisible` then flips in the same runloop
                // turn as willShow/willHide, and the account bar's
                // collapse animation (same duration/curve, see
                // KeyboardCollapsibleBar) starts in the same
                // transaction as the system's keyboard safe-area
                // animation instead of a frame or two behind it.
                MainActor.assumeIsolated {
                    self?.handleKeyboardNotification(
                        name: name, frame: frame, duration: duration,
                        curveRawValue: curve
                    )
                }
            }
            observers.append(token)
        }
        // willHide is not guaranteed when the app resigns active or
        // backgrounds with the keyboard up; reset instead of trusting
        // a notification that may never come.
        // H5: willResignActive (notification centre, banners)
        // must not fake a keyboard hide.
        for name in [
            UIApplication.didEnterBackgroundNotification,
        ] {
            let token = center.addObserver(
                forName: name,
                object: nil,
                queue: .main
            ) { [weak self] _ in
                MainActor.assumeIsolated {
                    self?.resetForBackground()
                }
            }
            observers.append(token)
        }
        let activeToken = center.addObserver(
            forName: UIApplication.didBecomeActiveNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated {
                self?.recalibrateAfterForeground()
            }
        }
        observers.append(activeToken)
    }

    private func handleKeyboardNotification(
        name: Notification.Name,
        frame: CGRect?,
        duration: TimeInterval = 0.25,
        curveRawValue: Int = 0
    ) {
        switch name {
        case UIResponder.keyboardWillHideNotification:
            frameBeforeBackgroundReset = nil
            if let frame { lastFrame = frame }
            hideGraceUntil = Date().addingTimeInterval(
                max(duration, 0.2) + 0.05
            )
            // Interactive drag-dismiss reports duration 0:
            // restoring the bar instantly popped it in.
            // A short animation covers that case; a real
            // system duration still wins.
            setVisible(
                false, duration: max(duration, 0.18),
                curveRawValue: curveRawValue
            )
        case UIResponder.keyboardDidHideNotification:
            frameBeforeBackgroundReset = nil
            if let frame { lastFrame = frame }
            // didHide settles state only; the willHide flip
            // already animated the bar. No second animation.
            setVisible(false, duration: 0, curveRawValue: 0)
        default:
            // willShow/didShow: a first-responder probe cached
            // from before this input session ("not found" from
            // a stale-state check) must not let waitUntilIdle
            // declare the fresh keyboard stale and reset it.
            if name == UIResponder.keyboardWillShowNotification
                || name == UIResponder.keyboardDidShowNotification {
                lastFirstResponderCheckAt = .distantPast
                lastFirstResponderCheckFound = true
            }
            // willShow / didShow / willChangeFrame: trust the actual
            // end frame. didShow in particular must re-check it — the
            // keyboard may have settled parked or as a short accessory
            // bar (hardware keyboard) despite the show notification.
            guard let frame else {
                if name != UIResponder.keyboardWillChangeFrameNotification {
                    setVisible(
                        true, duration: duration,
                        curveRawValue: curveRawValue
                    )
                }
                return
            }
            lastFrame = frame
            // H4: interactive drag / frame change while visible
            // must not flip hidden early. Only willHide/didHide
            // -- or a frame with literally zero overlap with
            // the window -- hides; a partially dragged-down
            // keyboard (small but non-zero overlap, under the
            // isOnScreen accessory threshold) is still up, and
            // hiding there popped the account bar back in
            // mid-drag, then out again on release.
            if name == UIResponder.keyboardWillChangeFrameNotification,
               isVisible {
                if Self.overlapHeight(frame: frame) == 0 {
                    // Interactive drag to zero overlap carries
                    // duration 0; give the bar restore the
                    // same short animation as willHide.
                    setVisible(
                        false, duration: max(duration, 0.18),
                        curveRawValue: curveRawValue
                    )
                }
                return
            }
            hideGraceUntil = .distantPast
            // didShow settles only (willShow animated); a
            // willChangeFrame that raises the keyboard from
            // hidden carries the real transition parameters.
            let animated =
                name != UIResponder.keyboardDidShowNotification
            setVisible(
                Self.isOnScreen(frame: frame),
                duration: animated ? duration : 0,
                curveRawValue: animated ? curveRawValue : 0
            )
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
            return !intersection.isNull
                && intersection.height > 80
                && intersection.width > 0
        }
    }

    private static func overlapHeight(frame: CGRect) -> CGFloat {
        var best: CGFloat = 0
        for scene in UIApplication.shared.connectedScenes {
            guard let ws = scene as? UIWindowScene else { continue }
            for w in ws.windows {
                let i = w.frame.intersection(frame)
                if !i.isNull { best = max(best, i.height) }
            }
        }
        return best
    }

    private func setVisible(
        _ visible: Bool,
        duration: TimeInterval = 0,
        curveRawValue: Int = 0
    ) {
        if isVisible == visible {
            // Focus can move sheet <-> main page while the
            // keyboard stays up (no visibility flip): the
            // sheet flag must still be recomputed, or the
            // account bar stays collapsed/restored wrongly.
            if visible {
                let inSheet = Self.firstResponderInSheet()
                if inSheet != keyboardInSheet {
                    keyboardInSheet = inSheet
                    objectWillChange.send()
                }
            }
            return
        }
        // Publish the transition parameters BEFORE the flip,
        // in the same main-actor turn: KeyboardCollapsibleBar
        // reads both in one body pass, so its height animation
        // uses this transition's duration/curve, never the
        // previous one's.
        transitionDuration = max(0, duration)
        transitionCurveRawValue = curveRawValue
        if visible {
            keyboardInSheet = Self.firstResponderInSheet()
        } else {
            keyboardInSheet = false
        }
        isVisible = visible
        lastChangeAt = Date()
    }

    /// SwiftUI animation matching the last keyboard
    /// transition, or nil for an instant change. The system
    /// keyboard curve (raw value 7) is not a public
    /// UIView.AnimationCurve case; it is approximated with
    /// the ease-in-out timing curve UIKit itself substitutes
    /// for it, which keeps the bar's height change in step
    /// with the safe-area animation closely enough that the
    /// net inset stays monotonic.
    var transitionAnimation: Animation? {
        guard transitionDuration > 0 else { return nil }
        switch UIView.AnimationCurve(
            rawValue: transitionCurveRawValue
        ) {
        case .easeIn:
            return .easeIn(duration: transitionDuration)
        case .easeOut:
            return .easeOut(duration: transitionDuration)
        case .linear:
            return .linear(duration: transitionDuration)
        default:
            // System keyboard curve approximation (68 audit
            // P2): (0.38, 0.7, 0.125, 1) tracks the real
            // keyboard motion closer than ease-in-out.
            return .timingCurve(
                0.38, 0.7, 0.125, 1, duration: transitionDuration
            )
        }
    }

    private func resetForBackground() {
        guard isVisible else { return }
        frameBeforeBackgroundReset = lastFrame
        setVisible(false)
    }

    /// After returning to the foreground the keyboard may still be up
    /// without a fresh willShow. Restore visibility only if the frame
    /// that was on screen before the reset still overlaps the screen
    /// AND a text input still holds first responder — otherwise the
    /// keyboard really is gone and the reset stands. Idempotent:
    /// safe to call from both didBecomeActive and scenePhase.
    func recalibrateAfterForeground() {
        guard !isVisible, let frame = frameBeforeBackgroundReset else {
            return
        }
        frameBeforeBackgroundReset = nil
        if Self.isOnScreen(frame: frame),
           Self.hasTextInputFirstResponder() {
            lastFrame = frame
            setVisible(true)
        }
    }

    /// The software keyboard cannot be up without a text-input first
    /// responder (WKWebView's content view, UITextField, UITextView
    /// all conform to UITextInput). Used to self-heal a stuck-true
    /// state after a missed willHide.
    private static func hasTextInputFirstResponder() -> Bool {
        for scene in UIApplication.shared.connectedScenes {
            guard let windowScene = scene as? UIWindowScene else {
                continue
            }
            for window in windowScene.windows
            where containsTextInputFirstResponder(window) {
                return true
            }
        }
        return false
    }

    /// Whether the current first responder lives inside a
    /// presented view controller (sheet) rather than the
    /// root page.
    private static func firstResponderInSheet() -> Bool {
        for scene in UIApplication.shared.connectedScenes {
            guard let windowScene = scene as? UIWindowScene
            else { continue }
            for window in windowScene.windows {
                guard let root = window.rootViewController,
                      let responder = firstResponder(in: window)
                else { continue }
                var presented = root.presentedViewController
                while let current = presented {
                    if responder.isDescendant(of: current.view) {
                        return true
                    }
                    presented = current.presentedViewController
                }
            }
        }
        return false
    }

    private static func firstResponder(
        in view: UIView
    ) -> UIView? {
        if view.isFirstResponder { return view }
        for subview in view.subviews {
            if let found = firstResponder(in: subview) {
                return found
            }
        }
        return nil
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

    /// Suspends the caller (freeing the MainActor) until the keyboard is
    /// hidden or `timeout` seconds pass. Always returns on the MainActor
    /// and never waits indefinitely: after a 1-second grace period (and
    /// once more at the deadline) a still-visible state with no
    /// text-input first responder is treated as a missed willHide and
    /// reset, so `while isVisible { waitUntilIdle }` callers terminate
    /// instead of hanging on a stale true.
    ///
    /// Poll cadence is deliberately slow (500ms, first-responder
    /// walk at most every 2s shared across waiters): every waiter
    /// is deferring background work until typing ends, so resuming
    /// up to half a second after the keyboard hides is invisible,
    /// while the old 150ms tick + per-waiter tree walk burned
    /// MainActor time throughout the input session it was meant
    /// to protect.
    func waitUntilIdle(timeout: TimeInterval) async {
        guard isBusyForPageWork else { return }
        let start = Date()
        let deadline = start.addingTimeInterval(timeout)
        while isBusyForPageWork, !Task.isCancelled {
            let now = Date()
            if now >= deadline { break }
            if isVisible, now.timeIntervalSince(start) > 1,
               keyboardStateLooksStale() {
                frameBeforeBackgroundReset = nil
                setVisible(false)
                return
            }
            try? await Task.sleep(nanoseconds: 500_000_000)
        }
        if isVisible, !Task.isCancelled,
           keyboardStateLooksStale(forceFresh: true) {
            frameBeforeBackgroundReset = nil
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
/// The height change is animated with the keyboard's own
/// duration/curve (KeyboardActivityCenter.transitionAnimation),
/// starting in the same turn as willShow/willHide. The old
/// instant collapse made the net bottom inset non-monotonic:
/// the bar's 76pt vanished in one frame (page/composer jumped
/// down by 76pt) and only then did the keyboard safe area grow
/// and push everything back up -- a visible two-step bounce on
/// every keyboard open/close. Animating the bar 76 -> 0 over
/// the same interval the keyboard overlap grows 0 -> ~336 keeps
/// the sum monotonic, and the WKWebView's per-frame height
/// change is the keyboard delta MINUS the bar delta, i.e.
/// smaller than the safe-area resize alone. Content stays
/// resident (fixedSize + clipped, never removed) so its scroll
/// offset survives, and opacity 0 keeps the renderer from
/// compositing the hidden bar during the keyboard animation.
struct KeyboardCollapsibleBar<Content: View>: View {
    var height: CGFloat
    @ViewBuilder var content: Content

    @ObservedObject private var keyboardCenter =
        KeyboardActivityCenter.shared

    init(height: CGFloat, @ViewBuilder content: () -> Content) {
        self.height = height
        self.content = content()
    }

    var body: some View {
        // Sheet-internal keyboard never collapses the bar
        // behind the sheet (68 audit P2).
        let keyboardVisible = keyboardCenter.isVisible
            && !keyboardCenter.keyboardInSheet
        // Collapse the slot itself (76 -> 0) in step with the
        // keyboard animation, and restore it the same way on
        // hide. Keeping the height constant left a 76pt blank
        // band between the page and the keyboard; collapsing
        // instantly bounced the composer (see the type
        // comment). Content stays resident at its natural
        // height (fixedSize + clipped, never removed), so the
        // bar's scroll offset survives both flips.
        content
            // Pin the content to its full height inside the
            // shrinking slot (1.5.7 (61)): the account bar's
            // horizontal ScrollView otherwise re-laid-out its
            // capsules on every frame of the collapse, which
            // read as the bar jittering against the keyboard.
            // Now only the outer clip frame animates; the
            // bar's own layout never changes during the
            // transition.
            .frame(height: height)
            .fixedSize(horizontal: false, vertical: true)
            .frame(height: keyboardVisible ? 0 : height,
                   alignment: .top)
            .clipped()
            .allowsHitTesting(!keyboardVisible)
            .accessibilityHidden(keyboardVisible)
            .animation(
                keyboardCenter.transitionAnimation,
                value: keyboardVisible
            )
            // Opacity AFTER the animation modifier (66):
            // before it, opacity animated per frame and the
            // renderer composited the fading bar through the
            // whole keyboard transition. After it, the flip
            // is instant -- hidden before the collapse runs,
            // back before the restore reveals it.
            .opacity(keyboardVisible ? 0 : 1)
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
