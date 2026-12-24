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
/// Single source of truth for keyboard visibility: ContentView
/// observes this instead of keeping its own willShow/willHide state,
/// so the account bar and the page-work deferral can never disagree.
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
    /// Duration of the most recent keyboard animation, for syncing
    /// layout changes (account-bar collapse) with the keyboard.
    /// Deliberately NOT @Published: it is always written in the
    /// same handler pass just before `isVisible` flips, so the
    /// single isVisible publish already re-renders readers with
    /// the fresh duration. Publishing it separately fired a
    /// second objectWillChange (and a second ContentView render
    /// pass) for every keyboard show/hide, and a duration-only
    /// change (willChangeFrame, same visibility) needs no render
    /// at all — nothing on screen depends on it until the next
    /// visibility flip, which re-reads it.
    private(set) var animationDuration: TimeInterval = 0.25
    private(set) var lastChangeAt = Date.distantPast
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
                let duration = note.userInfo?[
                    UIResponder.keyboardAnimationDurationUserInfoKey
                ] as? TimeInterval
                Task { @MainActor [weak self] in
                    self?.handleKeyboardNotification(
                        name: name, frame: frame, duration: duration
                    )
                }
            }
            observers.append(token)
        }
        // willHide is not guaranteed when the app resigns active or
        // backgrounds with the keyboard up; reset instead of trusting
        // a notification that may never come.
        for name in [
            UIApplication.willResignActiveNotification,
            UIApplication.didEnterBackgroundNotification,
        ] {
            let token = center.addObserver(
                forName: name,
                object: nil,
                queue: .main
            ) { [weak self] _ in
                Task { @MainActor [weak self] in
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
            Task { @MainActor [weak self] in
                self?.recalibrateAfterForeground()
            }
        }
        observers.append(activeToken)
    }

    private func handleKeyboardNotification(
        name: Notification.Name,
        frame: CGRect?,
        duration: TimeInterval?
    ) {
        if let duration, duration > 0,
           abs(duration - animationDuration) > 0.001 {
            animationDuration = duration
        }
        switch name {
        case UIResponder.keyboardWillHideNotification,
             UIResponder.keyboardDidHideNotification:
            frameBeforeBackgroundReset = nil
            if let frame { lastFrame = frame }
            setVisible(false)
        default:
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

    /// A frame counts as visible only if it overlaps the screen by
    /// more than an accessory bar's height. A hidden keyboard's end
    /// frame is parked below the screen (zero overlap).
    private static func isOnScreen(frame: CGRect) -> Bool {
        let screen = UIScreen.main.bounds
        let overlap = min(frame.maxY, screen.maxY)
            - max(frame.minY, screen.minY)
        return overlap > 80
    }

    private func setVisible(_ visible: Bool) {
        guard isVisible != visible else { return }
        isVisible = visible
        lastChangeAt = Date()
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
        guard isVisible else { return }
        let start = Date()
        let deadline = start.addingTimeInterval(timeout)
        while isVisible, !Task.isCancelled {
            let now = Date()
            if now >= deadline { break }
            if now.timeIntervalSince(start) > 1,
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
