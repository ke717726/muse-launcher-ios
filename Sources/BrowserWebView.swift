import CryptoKit
import Darwin
import ImageIO
import Photos
import QuickLook
import SwiftUI
import UIKit
import UniformTypeIdentifiers
import WebKit

struct BrowserWebView: UIViewRepresentable, Equatable {
    let webView: WKWebView
    var isActive: Bool = true

    /// Identity + visibility only: a root-view redraw for an
    /// unrelated account-store publish must not re-run
    /// updateUIView (container hosting, constraint checks)
    /// for every live page. Call sites use `.equatable()`.
    static func == (lhs: BrowserWebView, rhs: BrowserWebView) -> Bool {
        lhs.webView === rhs.webView && lhs.isActive == rhs.isActive
    }

    // The representable vends a container, never the WKWebView
    // itself: WebViewStore rebuilds an account's web view in
    // place (blocked retry, proxy edit, eviction) and removes
    // the old instance from its superview. If the WKWebView
    // were the representable's view, SwiftUI would keep handing
    // back that detached old instance in updateUIView and the
    // replacement would never enter the view tree — a blank,
    // untappable page until the process is killed. The
    // container swaps its hosted subview whenever the instance
    // changes, so the new web view is always the one on screen.
    func makeUIView(context: Context) -> BrowserWebViewContainerView {
        let container = BrowserWebViewContainerView()
        container.host(webView, isActive: isActive)
        return container
    }

    func updateUIView(_ container: BrowserWebViewContainerView, context: Context) {
        container.host(webView, isActive: isActive)
    }

    func sizeThatFits(
        _ proposal: ProposedViewSize,
        uiView: BrowserWebViewContainerView,
        context: Context
    ) -> CGSize? {
        // A plain container has no intrinsic size; always take
        // the full proposed area, exactly as the WKWebView did
        // when SwiftUI hosted it directly.
        proposal.replacingUnspecifiedDimensions()
    }

    static func dismantleUIView(
        _ container: BrowserWebViewContainerView,
        coordinator: Void
    ) {
        container.unhost()
    }
}

/// Hosts exactly one WKWebView, pinned to its edges, and swaps
/// it when WebViewStore replaces the account's instance.
final class BrowserWebViewContainerView: UIView {
    /// Weak: the subview hierarchy retains the hosted web view,
    /// and WebViewStore owns its lifetime. Weak also means a
    /// discarded instance that deallocates (and whose address a
    /// replacement may reuse) never compares equal to the new
    /// instance, so the swap below cannot be fooled.
    private weak var hostedWebView: WKWebView?
    private var hostedIsActive: Bool?
    /// Fill constraints (active page tracks the container,
    /// including the keyboard safe-area resize) vs fixed-size
    /// constraints (inactive page frozen at the size it had
    /// when deactivated). An inactive page pinned to the
    /// container edges resized with every keyboard show/hide
    /// on the *selected* account: a full page relayout/repaint
    /// in a hidden WebContent process, competing with the
    /// keyboard animation it had nothing to do with.
    private var fillConstraints: [NSLayoutConstraint] = []
    private var fixedWidthConstraint: NSLayoutConstraint?
    private var fixedHeightConstraint: NSLayoutConstraint?

    func host(_ webView: WKWebView, isActive: Bool) {
        if hostedWebView !== webView || webView.superview !== self {
            // Instance changed (rebuild), or the same instance
            // was pulled out externally (removeWebView calls
            // removeFromSuperview) and must be re-inserted.
            if let hostedWebView, hostedWebView !== webView,
               hostedWebView.superview === self {
                // Removing from the hierarchy also resigns any
                // first responder inside the outgoing page.
                hostedWebView.removeFromSuperview()
            }
            NSLayoutConstraint.deactivate(fillConstraints)
            fillConstraints = []
            fixedWidthConstraint?.isActive = false
            fixedHeightConstraint?.isActive = false
            fixedWidthConstraint = nil
            fixedHeightConstraint = nil
            hostedIsActive = nil
            if webView.superview !== self {
                webView.translatesAutoresizingMaskIntoConstraints = false
                addSubview(webView)
                // Pin origin to the container's edges, not its
                // safe area: the web view must keep receiving
                // the same safe-area insets it got when SwiftUI
                // hosted it directly. Size is governed by the
                // fill/fixed constraints in applyActiveState.
                NSLayoutConstraint.activate([
                    webView.leadingAnchor.constraint(equalTo: leadingAnchor),
                    webView.topAnchor.constraint(equalTo: topAnchor)
                ])
                fillConstraints = [
                    webView.widthAnchor.constraint(equalTo: widthAnchor),
                    webView.heightAnchor.constraint(equalTo: heightAnchor)
                ]
                fixedWidthConstraint = webView.widthAnchor
                    .constraint(equalToConstant: 0)
                fixedHeightConstraint = webView.heightAnchor
                    .constraint(equalToConstant: 0)
            }
            hostedWebView = webView
            backgroundColor = webView.backgroundColor
            // Freshly hosted page never held the keyboard, so
            // set visibility directly without resigning input.
            webView.isHidden = !isActive
            applyActiveState(isActive, to: webView, freshlyHosted: true)
        } else if hostedIsActive != isActive {
            // Hidden web views stop compositing and cannot hold
            // first responder; instance/state preserved by
            // WebViewStore.
            webView.isHidden = !isActive
            applyActiveState(isActive, to: webView, freshlyHosted: false)
            if !isActive {
                webView.resignTextInputIfNeeded()
            }
        }
        // Mirror visibility on the container so an inactive
        // account's page is out of compositing and hit-testing
        // even between instance swaps.
        if isHidden == isActive {
            isHidden = !isActive
        }
    }

    private func applyActiveState(
        _ isActive: Bool,
        to webView: WKWebView,
        freshlyHosted: Bool
    ) {
        hostedIsActive = isActive
        if isActive {
            fixedWidthConstraint?.isActive = false
            fixedHeightConstraint?.isActive = false
            NSLayoutConstraint.activate(fillConstraints)
            // Undo the media suspension from deactivation.
            // Unsuspending does not autoplay anything; it only
            // lets the page's own controls play again.
            webView.setAllMediaPlaybackSuspended(false, completionHandler: nil)
        } else {
            // Freeze at the current size before detaching from
            // the container size. A never-laid-out page (zero
            // bounds, hosted inactive) keeps the fill
            // constraints until it has a real size to freeze;
            // layoutSubviews retries the freeze then.
            let size = webView.bounds.size
            if size.width > 0, size.height > 0 {
                fixedWidthConstraint?.constant = size.width
                fixedHeightConstraint?.constant = size.height
                NSLayoutConstraint.deactivate(fillConstraints)
                fixedWidthConstraint?.isActive = true
                fixedHeightConstraint?.isActive = true
            } else {
                // No size to freeze yet: fill for now,
                // layoutSubviews freezes at first real layout.
                NSLayoutConstraint.activate(fillConstraints)
            }
            if !freshlyHosted {
                // Idle injected work stops with the page:
                // auto-approve only ever targets the selected
                // account and the task probe is re-installed
                // on demand by explicit polling, so neither
                // needs to keep scanning a hidden page. (Page
                // JS itself cannot be paused without breaking
                // workflow reads; freezing the size above at
                // least stops its resize relayouts.)
                webView.evaluateJavaScript(
                    InjectedScripts.autoApproveStopScript,
                    completionHandler: nil
                )
                webView.evaluateJavaScript(
                    InjectedScripts.taskProbeStopScript,
                    completionHandler: nil
                )
            }
            // Suspend, not just pause: a hidden page's script
            // must not resume decoding media invisibly.
            webView.pauseAllMediaPlayback(completionHandler: nil)
            webView.setAllMediaPlaybackSuspended(true, completionHandler: nil)
        }
    }

    override func layoutSubviews() {
        super.layoutSubviews()
        guard hostedIsActive == false,
              hostedWebView != nil,
              bounds.width > 0, bounds.height > 0
        else { return }
        if fixedWidthConstraint?.isActive != true {
            // Hosted inactive before first layout: freeze now
            // that a real size exists, so later keyboard
            // resizes of the container no longer reach this
            // page. Container size is the fill size; the web
            // view's own bounds may not have been solved yet.
            fixedWidthConstraint?.constant = bounds.width
            fixedHeightConstraint?.constant = bounds.height
            NSLayoutConstraint.deactivate(fillConstraints)
            fixedWidthConstraint?.isActive = true
            fixedHeightConstraint?.isActive = true
            return
        }
        // Already frozen, but the container itself changed
        // size for a non-keyboard reason (rotation, split
        // view) while this page was inactive: re-freeze at
        // the new size now, while hidden, instead of
        // snapping through a full relayout on activation.
        // While the keyboard is up the container height is
        // keyboard-shrunk and must NOT be adopted -- but a
        // width change in that state is a rotation/split
        // resize, not the keyboard, so adopt the width now
        // and only defer the height. (Ignoring both left a
        // stale-width frame that snapped on activation.)
        guard let fixedWidthConstraint,
              let fixedHeightConstraint
        else { return }
        if abs(fixedWidthConstraint.constant - bounds.width) > 0.5 {
            fixedWidthConstraint.constant = bounds.width
        }
        if !KeyboardActivityCenter.shared.isVisible,
           abs(fixedHeightConstraint.constant - bounds.height) > 0.5 {
            fixedHeightConstraint.constant = bounds.height
        }
    }

    func unhost() {
        // Detach only if the page is still ours: on an identity
        // change SwiftUI may host the same instance in the new
        // container before dismantling this one, and yanking it
        // back out would blank the visible page. The instance
        // itself stays alive in WebViewStore for reuse.
        if let hostedWebView, hostedWebView.superview === self {
            hostedWebView.removeFromSuperview()
        }
        NSLayoutConstraint.deactivate(fillConstraints)
        fillConstraints = []
        fixedWidthConstraint?.isActive = false
        fixedHeightConstraint?.isActive = false
        fixedWidthConstraint = nil
        fixedHeightConstraint = nil
        hostedWebView = nil
        hostedIsActive = nil
    }
}

final class BrowserWebViewDelegate: NSObject, WKNavigationDelegate, WKUIDelegate,
    WKDownloadDelegate, WKScriptMessageHandler,
    QLPreviewControllerDataSource, QLPreviewControllerDelegate,
    UIDocumentPickerDelegate {
    private let accountID: UUID
    private let onStateChange: (UUID, BrowserNavigationState) -> Void
    private let onFinish: (UUID, URL?) -> Void
    private var observations: [NSKeyValueObservation] = []
    private weak var webView: WKWebView?
    private weak var refreshControl: UIRefreshControl?
    private var terminationCount = 0
    private var lastTerminationAt = Date.distantPast
    /// True between a WebContent termination (or manual recovery)
    /// and the next finish/failure, so failures during recovery
    /// re-show the recovery overlay instead of a black page.
    private var awaitingRecovery = false
    /// Watchdog for a recovery reload that neither finishes nor
    /// fails (hung provisional load on a dead proxy): without
    /// it the page sat blank forever with no recovery entry,
    /// because the overlay only appeared on exhaustion/failure.
    private var recoveryWatchdog: DispatchWorkItem?
    private var recoveryGeneration = 0
    /// Recovery reload budget before the manual entry is shown
    /// alongside the recovering indicator. Generous: a slow
    /// proxied reload that eventually lands clears the overlay
    /// via didFinish, so an early entry costs nothing.
    private static let recoveryWatchdogSeconds: TimeInterval = 25
    private var lastState: BrowserNavigationState?
    private var lastPublishAt = Date.distantPast
    private var pendingPublish: DispatchWorkItem?
    /// Called only when automatic recovery is exhausted or a
    /// recovery load fails — not on every termination, so the
    /// overlay never covers a page that is reloading fine.
    var onTerminated: ((UUID) -> Void)?
    /// Mirrors `awaitingRecovery` into the store so the UI can
    /// show a recovering indicator while an automatic/manual
    /// reload is in flight, instead of a silent blank page.
    var onRecoveryChanged: ((UUID, Bool) -> Void)?
    /// Ordinary main-frame navigation failure (not load-blocked,
    /// not a recovery reload): the store shows a dismissible
    /// banner with retry instead of leaving a blank page.
    var onLoadFailed: ((UUID, PageLoadFailure) -> Void)?
    /// A new main-frame navigation started; clears any failure
    /// banner the previous navigation left behind.
    var onLoadStarted: ((UUID) -> Void)?
    /// The main-frame URL actually changed (KVO), including
    /// SPA pushState/replaceState navigations that never fire
    /// a navigation-delegate callback. The store uses it to
    /// drop a failure banner the SPA has navigated away from.
    var onURLChanged: ((UUID, URL?) -> Void)?
    /// Whether an automatic recovery reload may start now:
    /// only the selected account in the foreground. An
    /// inactive/background page whose WebContent terminated
    /// must not reload behind the user's back -- that
    /// re-spawns the very WebContent process memory pressure
    /// just reclaimed, competing with the visible page and
    /// the keyboard. Recovery is deferred instead and the
    /// store resumes it on selection/foreground.
    var recoveryGate: () -> Bool = { true }
    /// Termination was deferred by `recoveryGate`; the store
    /// records it so selection/foreground can resume it.
    var onDeferredTermination: ((UUID) -> Void)?
    /// Native context menu presentation flips (balanced by
    /// `contextMenuIsPresented` below); the store pauses
    /// injected scanners behind the menu like a modal.
    var onContextMenuPresentedChanged: ((Bool) -> Void)?
    /// Native modals this delegate presents itself (JS
    /// panels, download notices, certificate prompt, export
    /// picker, preview): counted by the store exactly like
    /// context menus, so injected scanners never tap/read
    /// behind a dialog the user is looking at. Every
    /// increment is paired with a decrement in the action /
    /// dismissal callback of the same presentation.
    var onModalPresentedChanged: ((Bool) -> Void)?
    /// One counted presentation. The token makes the
    /// increment/decrement pair idempotent: an action tap,
    /// a dismissal callback, a present-failure rollback and
    /// the watchdog below can all race to finish the same
    /// presentation, and exactly one of them counts.
    /// `onAbandoned` runs only when the presentation never
    /// actually happened (present refused/failed, or the
    /// watchdog found no presented controller) so callers
    /// with a completion contract (JS panels, certificate
    /// challenge, download-notice queue) are always
    /// resolved exactly once instead of hanging -- and the
    /// count can never stick above zero, which previously
    /// froze the injected scanners and black-screen
    /// recovery (recoveryGate) for the whole launch when a
    /// `present` silently failed.
    final class ModalPresentationToken {
        fileprivate var finished = false
        fileprivate weak var viewController: UIViewController?
        fileprivate var onAbandoned: (() -> Void)?
    }
    private var activeModalTokens: [ModalPresentationToken] = []
    /// Self-retain while any counted modal is up: preview /
    /// export-picker delegates are weak, so an evicted
    /// delegate deallocating mid-modal lost the dismissal
    /// callback and left the store's count stuck.
    private var modalSelfRetain: BrowserWebViewDelegate?
    private var modalWatchdog: DispatchWorkItem?
    private var modalStaleChecks = 0

    func makeModalToken() -> ModalPresentationToken {
        ModalPresentationToken()
    }

    /// Presents `viewController` as a counted modal.
    /// Refuses (without counting) when the presenter cannot
    /// actually present -- already presenting, off-window,
    /// mid-transition -- and rolls the count back if the
    /// presentation completes without the controller ever
    /// landing in a window. Either failure runs the token's
    /// `onAbandoned` exactly once.
    func presentCountedModal(
        _ viewController: UIViewController,
        from presenter: UIViewController,
        token: ModalPresentationToken,
        onAbandoned: (() -> Void)? = nil
    ) {
        token.viewController = viewController
        token.onAbandoned = onAbandoned
        guard !token.finished,
              presenter.presentedViewController == nil,
              presenter.view.window != nil,
              !presenter.isBeingPresented,
              !presenter.isBeingDismissed else {
            finishModal(token, abandoned: true)
            return
        }
        activeModalTokens.append(token)
        modalSelfRetain = self
        modalStaleChecks = 0
        onModalPresentedChanged?(true)
        scheduleModalWatchdog()
        presenter.present(viewController, animated: true) {
            [weak self, weak viewController] in
            guard let self, let viewController,
                  !token.finished,
                  viewController.presentingViewController == nil,
                  viewController.view.window == nil else {
                return
            }
            // Present completed but nothing is on screen:
            // the presentation failed silently.
            self.finishModal(token, abandoned: true)
        }
    }

    /// Finishes a counted presentation exactly once.
    /// `abandoned` is for presentations that never landed;
    /// a normal action/dismissal finish clears the
    /// abandoned handler without running it.
    func finishModal(
        _ token: ModalPresentationToken,
        abandoned: Bool = false
    ) {
        guard !token.finished else { return }
        token.finished = true
        let wasCounted = activeModalTokens.contains {
            $0 === token
        }
        activeModalTokens.removeAll { $0 === token }
        let handler = token.onAbandoned
        token.onAbandoned = nil
        token.viewController = nil
        if wasCounted {
            onModalPresentedChanged?(false)
        }
        if activeModalTokens.isEmpty {
            modalWatchdog?.cancel()
            modalWatchdog = nil
            modalStaleChecks = 0
            modalSelfRetain = nil
        }
        if abandoned {
            handler?()
        }
    }

    /// Backstop self-heal: while tokens are counted, verify
    /// periodically that some window actually has a
    /// presented controller. Two consecutive checks (1.5s
    /// apart) with none mean every counted presentation
    /// failed or its dismissal callback was lost; finish
    /// them as abandoned so scanners/recovery unfreeze and
    /// completion contracts resolve. A SwiftUI sheet up at
    /// the same time masks a failed alert until it
    /// dismisses, then this heals within ~3s -- bounded,
    /// never permanent. Chained presentations (notice ->
    /// preview) re-count within a frame, far inside the
    /// two-check window.
    private func scheduleModalWatchdog() {
        guard modalWatchdog == nil,
              !activeModalTokens.isEmpty else { return }
        let work = DispatchWorkItem { [weak self] in
            guard let self else { return }
            self.modalWatchdog = nil
            guard !self.activeModalTokens.isEmpty else { return }
            if Self.anyPresentedViewController() {
                self.modalStaleChecks = 0
            } else {
                self.modalStaleChecks += 1
                if self.modalStaleChecks >= 2 {
                    NSLog(
                        "MuseLauncher: modal count self-healed (%d stale)",
                        self.activeModalTokens.count
                    )
                    for token in self.activeModalTokens {
                        self.finishModal(token, abandoned: true)
                    }
                    return
                }
            }
            self.scheduleModalWatchdog()
        }
        modalWatchdog = work
        DispatchQueue.main.asyncAfter(
            deadline: .now() + 1.5, execute: work
        )
    }

    private static func anyPresentedViewController() -> Bool {
        for scene in UIApplication.shared.connectedScenes {
            guard let windowScene = scene as? UIWindowScene
            else { continue }
            for window in windowScene.windows {
                var controller = window.rootViewController
                while let presented =
                    controller?.presentedViewController {
                    if presented.view.window != nil
                        || !presented.isBeingDismissed {
                        return true
                    }
                    controller = presented
                }
            }
        }
        return false
    }
    /// Host -> leaf-certificate SHA-256 the user explicitly
    /// trusted for this delegate's lifetime (session only,
    /// never persisted, never for Muse/auth hosts).
    private var trustedCertificateFingerprints: [String: String] = [:]
    private var certificatePromptHosts: Set<String> = []
    private var previewURL: URL?
    private var previewModalToken: ModalPresentationToken?
    private var exportModalToken: ModalPresentationToken?
    private var contextMenuIsPresented = false
    /// Self-retain while the menu is up: the store may drop
    /// this delegate (eviction/rebuild) mid-menu, and the
    /// didEnd flip must still reach the store or scanners
    /// stay suspended for the launch.
    private var contextMenuSelfRetain: BrowserWebViewDelegate?
    private var deferredRecovery = false
    /// Whether a termination recovery is still deferred, for
    /// the store's wake-up path to tell a live deferral from
    /// a stale record (which must surface manual recovery).
    var hasDeferredRecovery: Bool { deferredRecovery }
    private var lastObservedURL: URL?
    /// The latest main-frame navigation and whether it is
    /// still in flight, so a failure reported for a navigation
    /// a newer one already superseded (or that already
    /// finished) is not misreported as the current page
    /// failing. Retained strongly: a weak reference could
    /// deallocate once the newer navigation finishes, losing
    /// the identity the stale-failure check compares against
    /// (and a recycled address could false-match). One
    /// navigation object per delegate is trivial to keep.
    private var currentNavigation: WKNavigation?
    private var navigationInFlight = false
    /// Mirrors WebViewStore.loadBlockedReasons for this account
    /// (fail-closed proxy / cookie cleanup). While true, no
    /// recovery path here may navigate: reloading or loading
    /// home would go direct and defeat the block. Kept in sync
    /// by the store, which owns the reason.
    var loadBlocked = false
    /// App language for download alerts; kept in sync by the store.
    var languageMode: LanguageMode = .system

    // MARK: - Download state

    /// Script-message name the injected blob/data download hook
    /// posts to (see InjectedScripts.downloadHookScript).
    static let downloadMessageHandlerName = "mlDownload"
    /// Cap for the JS blob/data path: the bytes cross the
    /// script-message bridge as base64 chunks and are written
    /// incrementally, but an unbounded transfer could still fill
    /// the disk from page script.
    private static let maxBlobDownloadSize: Int64 = 32 * 1024 * 1024
    private static let maxBlobChunkBase64Length = 1024 * 1024
    /// Cap for server (https) downloads via WKDownload.
    /// Deliberately generous -- far above any document/image/
    /// archive Muse hands out, and above typical video exports --
    /// so normal large files are never rejected; it exists so a
    /// runaway or hostile response cannot fill the device.
    /// Enforced on the declared length up front and on received
    /// bytes while streaming (chunked responses declare none).
    private static let maxServerDownloadSize: Int64 = 512 * 1024 * 1024

    private struct ActiveDownload {
        let download: WKDownload
        var destinationURL: URL?
        /// We cancelled this download ourselves for a reason the
        /// user must hear about (no destination could be
        /// reserved, or the size cap was hit). WKDownload reports
        /// our own cancellation as NSURLErrorCancelled, which
        /// didFail otherwise swallows as "superseded" -- these
        /// flags are how a real failure stays visible while a
        /// genuine user/system cancellation stays silent.
        var destinationFailed = false
        var exceededSizeCap = false
        /// Rejected by the global download admission (rate /
        /// concurrency / byte budget); reported once via the
        /// coalesced notice instead of swallowed as a cancel.
        var rateLimited = false
        var rateLimitAlertShown = false
        /// Non-2xx HTTP status rejected at decideDestination:
        /// a 403/404 error page must never be saved and
        /// reported as a successful download.
        var httpStatusCode: Int?
        let createdAt = Date()
        /// First watchdog tick that saw a terminal flag;
        /// force-cleanup waits 30s past this, not past
        /// creation, so a long download cancelled late
        /// still gets its didFail (and user alert).
        var terminalSeenAt: Date?
        var lastCompletedBytes: Int64 = 0
        var admissionHeld = false
        var admissionToken: DownloadAdmissionToken?
        /// Bytes counted against the global rolling budget
        /// for this download so far, and the reservation
        /// entries backing them (refunded on failure/cancel
        /// so a failed transfer does not keep eating the
        /// rolling budget for five minutes).
        var reservedBytes: Int64 = 0
        var byteReservationIDs: [UUID] = []
        var lastProgressAt = Date()
        var admissionWatchdog: DispatchWorkItem?
        var progressObservation: NSKeyValueObservation?
    }
    /// Retained until finish/failure so the download and its
    /// chosen destination outlive the navigation that spawned it.
    private var activeDownloads: [ObjectIdentifier: ActiveDownload] = [:]
    /// WKDownload.delegate is weak and WebViewStore drops this
    /// delegate on eviction/rebuild; self-retain while a download
    /// is in flight so finish/failure (picker, partial cleanup)
    /// still runs. Cleared when the last download ends.
    private var downloadSelfRetain: BrowserWebViewDelegate?
    /// In-flight download destinations are reserved in
    /// DownloadFileStore's process-wide set, not per delegate:
    /// two accounts downloading the same filename at once must
    /// not be handed the same destination.

    /// Reference type so background write blocks and the main
    /// thread share one transfer. receivedSize/nextSeq/
    /// lastActivity are main-thread only (validated and advanced
    /// when a chunk message arrives); writeFailed is touched
    /// only on blobWriteQueue, which serialises every chunk's
    /// decode+write and the final close/move behind them, so
    /// chunk order on disk always matches message order.
    private final class BlobTransfer {
        let fileHandle: FileHandle
        let tempURL: URL
        let fileName: String
        let mimeType: String
        let expectedSize: Int64?
        /// Non-Muse https main frame. External transfers are
        /// capped at one concurrent (Muse keeps two): the
        /// gesture gate lives in injected JS, which a hostile
        /// page can bypass by posting to the handler directly,
        /// so native concurrency/size caps are the hard bound.
        let isExternal: Bool
        var receivedSize: Int64 = 0
        var admissionHeld = false
        var admissionToken: DownloadAdmissionToken?
        var reservedBytes: Int64 = 0
        var byteReservationIDs: [UUID] = []
        var nextSeq = 0
        var lastActivity = Date()
        var writeFailed = false

        init(
            fileHandle: FileHandle,
            tempURL: URL,
            fileName: String,
            mimeType: String,
            expectedSize: Int64?,
            isExternal: Bool
        ) {
            self.fileHandle = fileHandle
            self.tempURL = tempURL
            self.fileName = fileName
            self.mimeType = mimeType
            self.expectedSize = expectedSize
            self.isExternal = isExternal
        }
    }
    private var blobTransfers: [String: BlobTransfer] = [:]
    /// Periodic stale-blob prune, re-armed while any
    /// transfer is in flight (see pruneStaleBlobTransfers).
    private var blobPruneWorkItem: DispatchWorkItem?
    /// Download cancellation sweep state: generation
    /// captured by startDownload call sites, a short
    /// adopt-rejection window for downloads that became
    /// downloads around the sweep, and tombstones for the
    /// exact downloads the sweep cancelled (retained so
    /// their ObjectIdentifier cannot be recycled by a new
    /// download while tombstoned).
    private var downloadCancellationGeneration = 0
    private var adoptRejectionDeadline = Date.distantPast
    private var cancelledDownloadTombstones:
        [ObjectIdentifier: (download: WKDownload, until: Date)] = [:]

    // MARK: - Global download admission
    //
    // Process-wide, across every account delegate and both
    // download paths (blob script-message and WKDownload
    // server attachments). The old limit was per-delegate
    // blob-only (8 begins/min x 32 MiB = 256 MiB/min per
    // account, server downloads and alerts unbounded), so a
    // page posting directly to the handler -- or serving
    // attachment redirects -- could fill the disk and stack
    // dialogs. Legitimate use stays well inside these caps:
    // 3 concurrent, 12 starts/min, and 512 MiB of reserved
    // bytes per rolling 5 minutes (a single file up to the
    // 512 MiB server cap always fits an empty window).
    private static let admissionLock = NSLock()
    private static var admissionActiveCount = 0
    private static var admissionBeginTimestamps:
        [(id: UUID, at: Date)] = []
    private static var admissionByteReservations:
        [(id: UUID, at: Date, bytes: Int64)] = []
    private static let maxConcurrentDownloads = 3
    private static let maxDownloadBeginsPerMinute = 12
    private static let maxReservedBytesPerFiveMinutes:
        Int64 = 512 * 1024 * 1024
    /// Placeholder reservation for a download whose length
    /// is not declared yet; extended as bytes actually land.
    private static let unknownLengthReservation:
        Int64 = 32 * 1024 * 1024
    /// A download with no progress for this long releases
    /// its concurrency slot (the transfer itself is left
    /// alone): a hung WKDownload/blob that never finishes
    /// or fails must not hold one of only three slots for
    /// the whole launch and rate-limit every later download.
    private static let admissionStallTimeout: TimeInterval = 180

    struct DownloadAdmissionToken {
        let id: UUID
        let beganAt: Date
    }

    private static func acquireDownloadAdmission()
        -> DownloadAdmissionToken?
    {
        admissionLock.lock()
        defer { admissionLock.unlock() }
        let now = Date()
        admissionBeginTimestamps.removeAll {
            now.timeIntervalSince($0.at) >= 60
        }
        guard admissionActiveCount < maxConcurrentDownloads,
              admissionBeginTimestamps.count
                < maxDownloadBeginsPerMinute else {
            return nil
        }
        admissionActiveCount += 1
        let token = DownloadAdmissionToken(id: UUID(), beganAt: now)
        admissionBeginTimestamps.append((id: token.id, at: now))
        return token
    }

    private static func releaseDownloadAdmission() {
        admissionLock.lock()
        admissionActiveCount = max(0, admissionActiveCount - 1)
        admissionLock.unlock()
    }

    /// A failed/cancelled start does not count against the
    /// starts-per-minute cap: the user's explicit Retry
    /// after a failure must not be rejected as "too
    /// frequent" because the failed attempt ate the budget.
    /// Successful starts keep counting.
    private static func refundDownloadBegin(
        _ token: DownloadAdmissionToken?
    ) {
        guard let token else { return }
        admissionLock.lock()
        admissionBeginTimestamps.removeAll { $0.id == token.id }
        admissionLock.unlock()
    }

    /// Counts `bytes` against the rolling budget and returns
    /// the reservation entry, or nil when the budget is
    /// full. An empty window always accepts (one legitimate
    /// large file); after that, starts that would pass the
    /// cap are rejected until older reservations age out
    /// or are refunded by a failure.
    /// `force` records bytes that have already landed
    /// (a chunked transfer that finished before progress
    /// extensions caught up): refusing to count them let
    /// a fast 500 MiB chunked download consume only its
    /// 32 MiB placeholder against the rolling budget, so
    /// the next downloads sailed past the 512 MiB window.
    /// Forced entries may push the window over the cap;
    /// later starts are then rejected until it ages out,
    /// which is the correct accounting.
    private static func reserveDownloadBytes(
        _ bytes: Int64,
        force: Bool = false
    ) -> UUID? {
        guard bytes > 0 else { return UUID() }
        admissionLock.lock()
        defer { admissionLock.unlock() }
        let now = Date()
        admissionByteReservations.removeAll {
            now.timeIntervalSince($0.at) >= 300
        }
        let reserved = admissionByteReservations
            .reduce(Int64(0)) { $0 + $1.bytes }
        guard force
                || reserved == 0
                || reserved + bytes
                    <= maxReservedBytesPerFiveMinutes else {
            return nil
        }
        let id = UUID()
        admissionByteReservations.append(
            (id: id, at: now, bytes: bytes)
        )
        return id
    }

    /// Returns reserved bytes to the rolling budget: all of
    /// them on failure/cancel, or just the unused part when
    /// a transfer finishes smaller than its placeholder
    /// reservation. Bytes that actually landed and were
    /// kept stay counted.
    private static func refundDownloadBytes(
        _ ids: [UUID], amount: Int64? = nil
    ) {
        guard !ids.isEmpty else { return }
        admissionLock.lock()
        defer { admissionLock.unlock() }
        var remaining = amount ?? Int64.max
        for id in ids where remaining > 0 {
            guard let index = admissionByteReservations
                .firstIndex(where: { $0.id == id }) else {
                continue
            }
            let entry = admissionByteReservations[index]
            if entry.bytes <= remaining {
                remaining -= entry.bytes
                admissionByteReservations.remove(at: index)
            } else {
                admissionByteReservations[index] = (
                    id: entry.id, at: entry.at,
                    bytes: entry.bytes - remaining
                )
                remaining = 0
            }
        }
    }

    private var downloadRateLimitedMessage: String {
        localized(
            zh: "下载过于频繁，已暂停新的下载，请稍后再试。已保存的文件在 Downloads 中。",
            en: "Downloads are happening too frequently; new downloads are paused briefly. Saved files are in Downloads."
        )
    }
    /// Serial queue for blob chunk base64-decode + file write.
    /// A 32 MB transfer is ~86 chunks; decoding and writing them
    /// on the main thread hitched typing/scrolling for the whole
    /// download. Serial (not concurrent) so writes land in seq
    /// order and finish/abort cleanup queues behind them.
    private let blobWriteQueue = DispatchQueue(
        label: "muselauncher.blob-download-writes",
        qos: .userInitiated
    )

    private func t(_ key: String) -> String {
        L10n.text(key, language: languageMode)
    }

    /// Bilingual inline strings for download messages that have
    /// no L10n key yet (the 32 MB download_too_large wording
    /// would be wrong for the server-download cap).
    private func localized(zh: String, en: String) -> String {
        L10n.resolvedLanguage(languageMode) == .zh ? zh : en
    }

    private var serverDownloadTooLargeMessage: String {
        localized(
            zh: "文件超过 512MB 上限，已取消下载，未保存到本地。",
            en: "The file exceeds the 512 MB limit; the download was cancelled and nothing was saved."
        )
    }

    init(
        accountID: UUID,
        onStateChange: @escaping (UUID, BrowserNavigationState) -> Void,
        onFinish: @escaping (UUID, URL?) -> Void
    ) {
        self.accountID = accountID
        self.onStateChange = onStateChange
        self.onFinish = onFinish
        super.init()
    }

    deinit {
        // A queued trailing KVO publish must not fire after
        // teardown (it would republish state for a dead page
        // into the store), and neither may the recovery
        // watchdog.
        pendingPublish?.cancel()
        recoveryWatchdog?.cancel()
        modalWatchdog?.cancel()
        blobPruneWorkItem?.cancel()
        observations.forEach { $0.invalidate() }
        for download in activeDownloads.values {
            download.progressObservation?.invalidate()
            download.admissionWatchdog?.cancel()
            if download.admissionHeld {
                Self.releaseDownloadAdmission()
            }
            Self.refundDownloadBegin(download.admissionToken)
            Self.refundDownloadBytes(download.byteReservationIDs)
            if let destination = download.destinationURL {
                DownloadFileStore
                    .releaseReservedDestination(destination)
            }
        }
        // Close/delete behind any queued chunk writes, never
        // concurrently with them.
        for transfer in blobTransfers.values {
            if transfer.admissionHeld {
                Self.releaseDownloadAdmission()
            }
            Self.refundDownloadBegin(transfer.admissionToken)
            Self.refundDownloadBytes(transfer.byteReservationIDs)
            blobWriteQueue.async {
                try? transfer.fileHandle.close()
                try? FileManager.default.removeItem(at: transfer.tempURL)
            }
        }
    }

    /// Teardown when the store removes this page: a queued
    /// trailing KVO publish or recovery watchdog must not
    /// fire into the store afterwards and resurrect state
    /// (navigation/failure/terminated) for a removed or
    /// rolled-back-orphan account. Downloads keep their own
    /// self-retain and are unaffected.
    func detach() {
        pendingPublish?.cancel()
        pendingPublish = nil
        recoveryWatchdog?.cancel()
        recoveryWatchdog = nil
        observations.forEach { $0.invalidate() }
        observations = []
        deferredRecovery = false
    }

    func attach(to webView: WKWebView) {
        // Trailing publish queued for the previous page must
        // not land after re-attach and overwrite fresh state.
        pendingPublish?.cancel()
        pendingPublish = nil
        lastState = nil
        lastObservedURL = webView.url
        currentNavigation = nil
        navigationInFlight = false
        self.webView = webView
        webView.navigationDelegate = self
        webView.uiDelegate = self

        let refreshControl = UIRefreshControl()
        refreshControl.addTarget(
            self,
            action: #selector(handleRefresh(_:)),
            for: .valueChanged
        )
        webView.scrollView.refreshControl = refreshControl
        self.refreshControl = refreshControl

        observations.forEach { $0.invalidate() }
        observations = [
            webView.observe(\.estimatedProgress, options: [.new]) { [weak self] observed, _ in
                self?.publishState(from: observed)
            },
            webView.observe(\.isLoading, options: [.new]) { [weak self] observed, _ in
                self?.publishState(from: observed)
            },
            webView.observe(\.url, options: [.new]) { [weak self] observed, _ in
                self?.publishState(from: observed)
            },
            webView.observe(\.canGoBack, options: [.new]) { [weak self] observed, _ in
                self?.publishState(from: observed)
            },
            webView.observe(\.canGoForward, options: [.new]) { [weak self] observed, _ in
                self?.publishState(from: observed)
            }
        ]
        publishState(from: webView)
    }

    @objc private func handleRefresh(_ sender: UIRefreshControl) {
        guard let webView, !loadBlocked else {
            sender.endRefreshing()
            return
        }
        webView.reload()
    }

    private func publishState(from webView: WKWebView) {
        // KVO callbacks are not guaranteed to arrive on the main thread;
        // reading WKWebView properties off-main is unsafe. Hop first.
        guard Thread.isMainThread else {
            DispatchQueue.main.async { [weak self, weak webView] in
                guard let self, let webView else { return }
                self.publishState(from: webView)
            }
            return
        }
        if webView.url != lastObservedURL {
            lastObservedURL = webView.url
            onURLChanged?(accountID, webView.url)
        }
        var state = BrowserNavigationState(
            canGoBack: webView.canGoBack,
            canGoForward: webView.canGoForward,
            isLoading: webView.isLoading,
            progress: webView.estimatedProgress,
            currentURL: webView.url
        )
        // KVO throttle: bucket progress, dedupe, max ~10/s while
        // loading — but only progress-only changes are throttled.
        // canGoBack/canGoForward/URL/isLoading changes publish
        // immediately, and a throttled progress value gets a
        // trailing publish so the final state is never dropped.
        state.progress = (state.progress * 20).rounded() / 20
        let now = Date()
        if state == lastState { return }
        if let last = lastState, state.isLoading,
           now.timeIntervalSince(lastPublishAt) < 0.1,
           last.isLoading, last.currentURL == state.currentURL,
           last.canGoBack == state.canGoBack,
           last.canGoForward == state.canGoForward {
            pendingPublish?.cancel()
            let work = DispatchWorkItem { [weak self, weak webView] in
                guard let self, let webView else { return }
                self.pendingPublish = nil
                self.publishState(from: webView)
            }
            pendingPublish = work
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.11, execute: work)
            return
        }
        pendingPublish?.cancel()
        pendingPublish = nil
        lastState = state
        lastPublishAt = now
        onStateChange(accountID, state)
    }

    private func finishRefreshing(for webView: WKWebView) {
        refreshControl?.endRefreshing()
        publishState(from: webView)
    }

    // MARK: - WKNavigationDelegate

    func webView(
        _ webView: WKWebView,
        decidePolicyFor navigationAction: WKNavigationAction,
        decisionHandler: @escaping (WKNavigationActionPolicy) -> Void
    ) {
        guard let url = navigationAction.request.url else {
            decisionHandler(.cancel)
            return
        }
        let scheme = url.scheme?.lowercased() ?? ""
        if loadBlocked {
            // Fail closed for every frame, main included: while
            // blocked (unusable proxy / pending-cookie cleanup)
            // no navigation may go direct — not a link tap, not
            // a redirect or script navigation, not the toolbar's
            // back/forward/reload (those reach this policy too),
            // and not a non-web scheme handed to the system.
            // Only about:blank is allowed: it loads nothing, runs
            // no page script, and is what a withheld page sits on.
            if Self.isSafeWhileLoadBlocked(url) {
                decisionHandler(.allow)
            } else {
                decisionHandler(.cancel)
                if navigationAction.shouldPerformDownload {
                    presentDownloadAlert(
                        title: t("download_failed"),
                        message: t("download_blocked")
                    )
                }
            }
            return
        }
        if scheme == "http" {
            // ATS grants no cleartext exception and URLPolicy
            // no longer lists http as in-app, so policy and
            // ATS agree: upgrade to https in place (same web
            // view, proxy and data store preserved) instead of
            // allowing a load ATS then blocks, or handing the
            // link to Safari and leaking the real egress IP.
            handleCleartextHTTP(navigationAction, in: webView)
            decisionHandler(.cancel)
        } else if navigationAction.shouldPerformDownload,
           ["https", "blob", "data"].contains(scheme) {
            // Explicit download intent (a[download] / context-menu
            // download). WKDownload fetches through this web
            // view's own data store, so the per-account proxy and
            // cookies apply exactly as for the page; never fetch
            // the URL natively. blob:/data: a[download] clicks
            // are intercepted earlier by the injected hook
            // (muse.ai always, external https main frames on
            // a user gesture), so reaching here with those
            // schemes means a subframe, a cross-origin blob, or
            // a gesture-less programmatic navigation -- let
            // WebKit try, and surface its failure if it cannot.
            decisionHandler(.download)
        } else if URLPolicy.inAppSchemes.contains(scheme) {
            // Same-page navigation stays in-app even to external sites;
            // the return bar appears for non-Muse, non-auth pages.
            decisionHandler(.allow)
        } else if navigationAction.navigationType == .linkActivated {
            // Only a real user tap may hand a non-web scheme
            // (tel:, mailto:, another app) to the system. A page
            // redirect/script must never auto-open an external app
            // -- that escapes this account's proxy/data-store
            // isolation without the user choosing it.
            UIApplication.shared.open(url, options: [:], completionHandler: nil)
            decisionHandler(.cancel)
        } else {
            decisionHandler(.cancel)
        }
    }

    /// The only navigation a load-blocked account may make:
    /// about:blank (optionally with a fragment/query). Anything
    /// else — http(s), blob:, data:, javascript:, external
    /// schemes — either fetches direct or runs page content
    /// that can, so it is cancelled while blocked.
    private static func isSafeWhileLoadBlocked(_ url: URL) -> Bool {
        let text = url.absoluteString.lowercased()
        return text == "about:blank"
            || text.hasPrefix("about:blank#")
            || text.hasPrefix("about:blank?")
    }

    /// Cleartext http navigation/download, upgraded to https.
    /// Downloads start as a real WKDownload on the https URL
    /// (same data store, so proxy + cookies apply); main-frame
    /// navigations load the https URL in this web view,
    /// preserving method/body/headers from the original
    /// request. A cleartext subframe is dropped silently:
    /// ATS/mixed-content rules would block it anyway, and
    /// loading it in the main frame would hijack the page.
    /// If the https endpoint does not exist the load/download
    /// fails visibly -- there is no cleartext fallback.
    private func handleCleartextHTTP(
        _ navigationAction: WKNavigationAction,
        in webView: WKWebView
    ) {
        guard let url = navigationAction.request.url,
              let upgraded = URLPolicy.upgradedHTTPSURL(url) else {
            if navigationAction.shouldPerformDownload {
                presentDownloadAlert(
                    title: t("download_failed"),
                    message: t("download_blocked")
                )
            }
            return
        }
        var request = navigationAction.request
        request.url = upgraded
        if navigationAction.shouldPerformDownload {
            downloadSelfRetain = self
            let generation = downloadCancellationGeneration
            webView.startDownload(using: request) {
                [weak self] download in
                guard let self else {
                    download.cancel { _ in }
                    return
                }
                self.adopt(
                    download, expectedGeneration: generation
                )
            }
        } else if navigationAction.targetFrame?.isMainFrame ?? true {
            webView.load(request)
        }
    }

    func webView(
        _ webView: WKWebView,
        decidePolicyFor navigationResponse: WKNavigationResponse,
        decisionHandler: @escaping (WKNavigationResponsePolicy) -> Void
    ) {
        let response = navigationResponse.response
        let scheme = response.url?.scheme?.lowercased() ?? ""
        if scheme == "http" {
            // Defence in depth: the action policy upgrades
            // http to https before any fetch, so a cleartext
            // response here means a path that bypassed it.
            // Never let it commit (ATS grants no exception);
            // downloads still get a visible failure.
            decisionHandler(.cancel)
            if !navigationResponse.canShowMIMEType || Self.isAttachment(response) {
                presentDownloadAlert(
                    title: t("download_failed"),
                    message: t("download_blocked")
                )
            }
            return
        }
        guard ["https", "blob", "data"].contains(scheme) else {
            decisionHandler(.allow)
            return
        }
        if loadBlocked {
            // The block may have been set after this navigation
            // started (async cookie cleanup / proxy failure).
            // Cancelling at response time keeps the direct page
            // from committing and running script; downloads get
            // the same visible failure as the action policy.
            decisionHandler(.cancel)
            if !navigationResponse.canShowMIMEType || Self.isAttachment(response) {
                presentDownloadAlert(
                    title: t("download_failed"),
                    message: t("download_blocked")
                )
            }
            return
        }
        // Server-driven downloads: an attachment disposition, or
        // a type the web view cannot render (zip, octet-stream,
        // ...). Without this the navigation just fails / blanks
        // and the file is lost. Inline renderable types (HTML,
        // PDF, images) still preview in place. This also covers
        // target=_blank / window.open attachment links, which
        // createWebViewWith loads into this same web view.
        if !navigationResponse.canShowMIMEType || Self.isAttachment(response) {
            decisionHandler(.download)
        } else {
            decisionHandler(.allow)
        }
    }

    private static func isAttachment(_ response: URLResponse) -> Bool {
        guard let httpResponse = response as? HTTPURLResponse,
              let disposition = httpResponse.value(
                  forHTTPHeaderField: "Content-Disposition"
              ) else {
            return false
        }
        let type = disposition
            .split(separator: ";", maxSplits: 1)
            .first?
            .trimmingCharacters(in: .whitespaces)
            .lowercased()
        return type == "attachment"
    }

    func webView(
        _ webView: WKWebView,
        navigationAction: WKNavigationAction,
        didBecome download: WKDownload
    ) {
        adopt(download)
    }

    func webView(
        _ webView: WKWebView,
        navigationResponse: WKNavigationResponse,
        didBecome download: WKDownload
    ) {
        adopt(download)
    }

    /// Thread-safe progress throttle: Progress KVO is not
    /// guaranteed main-thread, and the old captured
    /// `nextByteCheck` var was mutated from whichever
    /// queue KVO fired on. Reports at most every 8 MiB of
    /// new bytes or 5s, and always past the size cap.
    private final class ProgressReportGate: @unchecked Sendable {
        private let lock = NSLock()
        private var lastReportedBytes: Int64 = 0
        private var lastReportedAt = Date.distantPast
        func shouldReport(completed: Int64, cap: Int64) -> Bool {
            lock.lock()
            defer { lock.unlock() }
            let now = Date()
            guard completed > cap
                    || completed - lastReportedBytes
                        >= 8 * 1024 * 1024
                    || (completed > lastReportedBytes
                        && now.timeIntervalSince(lastReportedAt) >= 5)
            else { return false }
            lastReportedBytes = completed
            lastReportedAt = now
            return true
        }
    }

    /// Idempotent: didBecome, startDownload completions and
    /// decideDestination can all reach here for one download.
    /// A second adopt must not overwrite the reserved
    /// destination, the reportable-cancel flags, or the
    /// progress observation of the first.
    ///
    /// Returns false when the download is refused because
    /// a cancellation sweep (proxy change / forceProxy /
    /// load-block / account deletion) already ran: a
    /// download that only surfaces afterwards was started
    /// under the old configuration and must not continue
    /// under the new one (or direct). `expectedGeneration`
    /// is captured by startDownload call sites; downloads
    /// arriving via didBecome/decideDestination have no
    /// generation, so they are refused when tombstoned by
    /// the sweep or inside its short rejection window (a
    /// genuinely new download cannot be produced by the
    /// rebuilt/blocked page that fast; a retry after the
    /// window works normally).
    @discardableResult
    private func adopt(
        _ download: WKDownload,
        expectedGeneration: Int? = nil
    ) -> Bool {
        let key = ObjectIdentifier(download)
        if activeDownloads[key] != nil {
            download.delegate = self
            return true
        }
        pruneCancelledDownloadTombstones()
        let generationStale = expectedGeneration.map {
            $0 != downloadCancellationGeneration
        } ?? false
        if generationStale
            || cancelledDownloadTombstones[key] != nil
            || (expectedGeneration == nil
                && Date() < adoptRejectionDeadline) {
            cancelledDownloadTombstones[key] = (
                download: download,
                until: Date().addingTimeInterval(600)
            )
            download.delegate = self
            download.cancel { _ in }
            NSLog(
                "MuseLauncher: refused adopt of download cancelled by sweep"
            )
            return false
        }
        download.delegate = self
        downloadSelfRetain = self
        var active = ActiveDownload(
            download: download,
            destinationURL: nil
        )
        registerDownloadOwner()
        active.admissionToken = Self.acquireDownloadAdmission()
        active.admissionHeld = active.admissionToken != nil
        if !active.admissionHeld {
            active.rateLimited = true
            active.rateLimitAlertShown = true
            activeDownloads[key] = active
            download.cancel { _ in }
            // Watchdog also force-cleans this entry if
            // didFail never arrives (see below), so the
            // self-retain/owner registration cannot leak.
            scheduleAdmissionWatchdog(for: key)
            presentDownloadAlert(
                title: t("download_failed"),
                message: downloadRateLimitedMessage
            )
            return true
        }
        // Streaming enforcement for responses that declare no
        // length (chunked): cancel past the 512 MiB cap, and
        // extend the rolling byte reservation as bytes land
        // instead of letting an undeclared-length response
        // bypass the global budget entirely. The finish
        // path force-counts any remainder progress missed.
        let gate = ProgressReportGate()
        active.progressObservation = download.progress.observe(
            \.completedUnitCount,
            options: [.new]
        ) { [weak self, weak download] progress, _ in
            let completed = progress.completedUnitCount
            guard gate.shouldReport(
                completed: completed,
                cap: Self.maxServerDownloadSize
            ) else { return }
            DispatchQueue.main.async { [weak self, weak download] in
                guard let self, let download,
                      var current = self.activeDownloads[
                          ObjectIdentifier(download)
                      ],
                      !current.exceededSizeCap,
                      !current.rateLimited,
                      current.httpStatusCode == nil else { return }
                if completed > current.lastCompletedBytes {
                    current.lastCompletedBytes = completed
                    current.lastProgressAt = Date()
                }
                if completed > Self.maxServerDownloadSize {
                    current.exceededSizeCap = true
                    self.activeDownloads[
                        ObjectIdentifier(download)
                    ] = current
                    download.cancel { _ in }
                    return
                }
                if completed > current.reservedBytes {
                    let delta = completed - current.reservedBytes
                    if let reservationID =
                        Self.reserveDownloadBytes(delta) {
                        current.reservedBytes = completed
                        current.byteReservationIDs.append(reservationID)
                    } else {
                        current.rateLimited = true
                        self.activeDownloads[
                            ObjectIdentifier(download)
                        ] = current
                        download.cancel { _ in }
                        return
                    }
                }
                self.activeDownloads[
                    ObjectIdentifier(download)
                ] = current
            }
        }
        activeDownloads[key] = active
        scheduleAdmissionWatchdog(for: key)
        return true
    }

    private func pruneCancelledDownloadTombstones() {
        let now = Date()
        cancelledDownloadTombstones = cancelledDownloadTombstones
            .filter { $0.value.until > now }
        if cancelledDownloadTombstones.count > 64 {
            // Keep the newest tombstones; older downloads
            // have long since reported failure.
            let kept = cancelledDownloadTombstones
                .sorted { $0.value.until > $1.value.until }
                .prefix(64)
            cancelledDownloadTombstones = Dictionary(
                uniqueKeysWithValues: kept.map { ($0.key, $0.value) }
            )
        }
    }

    // MARK: - In-flight download registry / cancellation
    //
    // A delegate with downloads in flight self-retains and
    // may outlive its page (eviction). A proxy change,
    // forceProxy toggle or account deletion must still be
    // able to cancel those transfers: they are running
    // under the OLD configuration (possibly direct, after
    // forceProxy was just switched on), and the store no
    // longer holds the delegate to ask. Main-thread only.
    private struct WeakDownloadOwner {
        weak var owner: BrowserWebViewDelegate?
    }
    private static var downloadOwners:
        [UUID: [WeakDownloadOwner]] = [:]

    private func registerDownloadOwner() {
        var owners = Self.downloadOwners[accountID] ?? []
        owners.removeAll { $0.owner == nil || $0.owner === self }
        owners.append(WeakDownloadOwner(owner: self))
        Self.downloadOwners[accountID] = owners
    }

    private func unregisterDownloadOwnerIfIdle() {
        guard activeDownloads.isEmpty, blobTransfers.isEmpty
        else { return }
        var owners = Self.downloadOwners[accountID] ?? []
        owners.removeAll { $0.owner == nil || $0.owner === self }
        if owners.isEmpty {
            Self.downloadOwners.removeValue(forKey: accountID)
        } else {
            Self.downloadOwners[accountID] = owners
        }
    }

    /// Cancels every in-flight download for an account,
    /// including transfers owned by an evicted delegate the
    /// store no longer references. Called on proxy change /
    /// forceProxy toggle / account deletion -- never on
    /// plain eviction, where downloads continue by design.
    static func cancelInFlightDownloads(accountID: UUID) {
        let owners = (downloadOwners[accountID] ?? [])
            .compactMap(\.owner)
        for owner in owners {
            owner.cancelInFlightDownloads()
        }
    }

    private func cancelInFlightDownloads() {
        // Generation + rejection window + tombstones first:
        // any adopt surfacing after this sweep belongs to a
        // download started under the old configuration.
        downloadCancellationGeneration += 1
        adoptRejectionDeadline = Date().addingTimeInterval(3)
        let downloads = activeDownloads
        activeDownloads = [:]
        for active in downloads.values {
            active.progressObservation?.invalidate()
            active.admissionWatchdog?.cancel()
            if active.admissionHeld {
                Self.releaseDownloadAdmission()
            }
            Self.refundDownloadBegin(active.admissionToken)
            Self.refundDownloadBytes(active.byteReservationIDs)
            cancelledDownloadTombstones[
                ObjectIdentifier(active.download)
            ] = (
                download: active.download,
                until: Date().addingTimeInterval(600)
            )
            // Cancel FIRST, delete after cancellation
            // completes, and keep the destination reserved
            // until then. The old order (delete + release
            // reservation, then cancel) let the still-
            // writing transfer recreate the file, and a new
            // download reserving the same name could be
            // written over by the old transfer. Removed
            // from the table first: the didFail this
            // triggers finds no context and stays silent --
            // the user just changed the proxy/deleted the
            // account, a failure dialog would be noise.
            let destination = active.destinationURL
            let cleanup = CancelledDownloadCleanup(
                destination: destination
            )
            active.download.cancel { _ in
                cleanup.run(releaseReservation: true)
            }
            if destination != nil {
                // If the cancel completion never arrives,
                // still remove the partial eventually, but
                // keep the name reserved: an orphan partial
                // under a reserved name is harmless, a
                // reused name being written by the old
                // transfer is not.
                DispatchQueue.main.asyncAfter(
                    deadline: .now() + 60
                ) {
                    cleanup.run(releaseReservation: false)
                }
            }
        }
        pruneCancelledDownloadTombstones()
        for id in Array(blobTransfers.keys) {
            abortBlobTransfer(id: id)
        }
        releaseDownloadSelfRetainIfIdle()
    }

    /// Exactly-once destination cleanup for a cancelled
    /// download, callable from the cancel completion
    /// (unknown queue) and the main-thread fallback timer.
    private final class CancelledDownloadCleanup:
        @unchecked Sendable
    {
        private let lock = NSLock()
        private var done = false
        private let destination: URL?
        init(destination: URL?) {
            self.destination = destination
        }
        func run(releaseReservation: Bool) {
            lock.lock()
            guard !done else {
                lock.unlock()
                return
            }
            done = true
            lock.unlock()
            guard let destination else { return }
            try? FileManager.default.removeItem(at: destination)
            if releaseReservation {
                DownloadFileStore
                    .releaseReservedDestination(destination)
            }
        }
    }

    /// Stall watchdog for one WKDownload. Two jobs:
    /// 1. Releases only the concurrency slot after
    ///    `admissionStallTimeout` with no progress. The
    ///    transfer keeps running and its finish/failure
    ///    still cleans up (admissionHeld is already false,
    ///    so no double release).
    /// 2. Force-cleans an entry we already cancelled for a
    ///    reportable reason (rate-limited / over cap / no
    ///    destination / HTTP error) when didFail never
    ///    arrives: without this the entry, self-retain and
    ///    owner registration leaked for the launch and the
    ///    admission slot was only freed by job 1.
    private func scheduleAdmissionWatchdog(
        for key: ObjectIdentifier
    ) {
        activeDownloads[key]?.admissionWatchdog?.cancel()
        let work = DispatchWorkItem { [weak self] in
            guard let self,
                  var current = self.activeDownloads[key]
            else { return }
            let terminal = current.rateLimited
                || current.exceededSizeCap
                || current.destinationFailed
                || current.httpStatusCode != nil
            if terminal, current.terminalSeenAt == nil {
                current.terminalSeenAt = Date()
                self.activeDownloads[key] = current
            }
            if terminal,
               let seenAt = current.terminalSeenAt,
               Date().timeIntervalSince(seenAt) >= 30 {
                self.activeDownloads.removeValue(forKey: key)
                current.progressObservation?.invalidate()
                if current.admissionHeld {
                    Self.releaseDownloadAdmission()
                }
                Self.refundDownloadBegin(current.admissionToken)
                Self.refundDownloadBytes(current.byteReservationIDs)
                self.cancelledDownloadTombstones[key] = (
                    download: current.download,
                    until: Date().addingTimeInterval(600)
                )
                let cleanup = CancelledDownloadCleanup(
                    destination: current.destinationURL
                )
                current.download.cancel { _ in
                    cleanup.run(releaseReservation: true)
                }
                NSLog(
                    "MuseLauncher: force-cleaned cancelled download with no didFail"
                )
                self.releaseDownloadSelfRetainIfIdle()
                // The failure outcome must still reach the
                // user even though didFail never arrived.
                if let status = current.httpStatusCode {
                    self.presentDownloadAlert(
                        title: self.t("download_failed"),
                        message: self.localized(
                            zh: "服务器返回 HTTP \(status)，文件未保存到本地。",
                            en: "The server returned HTTP \(status); nothing was saved."
                        )
                    )
                } else if current.exceededSizeCap {
                    self.presentDownloadAlert(
                        title: self.t("download_failed"),
                        message: self.serverDownloadTooLargeMessage
                    )
                } else if current.rateLimited {
                    if !current.rateLimitAlertShown {
                        self.presentDownloadAlert(
                            title: self.t("download_failed"),
                            message: self.downloadRateLimitedMessage
                        )
                    }
                } else {
                    self.presentDownloadAlert(
                        title: self.t("download_failed"),
                        message: self.t("download_missing")
                    )
                }
                return
            }
            if current.admissionHeld,
               Date().timeIntervalSince(current.lastProgressAt)
                >= Self.admissionStallTimeout {
                current.admissionHeld = false
                self.activeDownloads[key] = current
                Self.releaseDownloadAdmission()
                NSLog("MuseLauncher: released stalled download admission slot")
            }
            // Re-arm while the entry lives: terminal entries
            // need the 30s check, stalled-slot release needs
            // a later look if progress resumed. 30s cadence
            // is negligible for at most a few downloads.
            if self.activeDownloads[key] != nil {
                self.scheduleAdmissionWatchdog(for: key)
            }
        }
        activeDownloads[key]?.admissionWatchdog = work
        DispatchQueue.main.asyncAfter(
            deadline: .now() + 30, execute: work
        )
    }

    private func releaseDownloadSelfRetainIfIdle() {
        if activeDownloads.isEmpty && blobTransfers.isEmpty {
            downloadSelfRetain = nil
            unregisterDownloadOwnerIfIdle()
        }
    }

    // MARK: - WKDownloadDelegate

    func download(
        _ download: WKDownload,
        decideDestinationUsing response: URLResponse,
        suggestedFilename: String,
        completionHandler: @escaping (URL?) -> Void
    ) {
        if activeDownloads[ObjectIdentifier(download)] == nil,
           !adopt(download) {
            // Refused after a cancellation sweep: no
            // destination, no bytes under the new config.
            completionHandler(nil)
            return
        }
        // Already decided (repeat call / re-adopt): hand back
        // the same reserved destination, never reserve a
        // second path for one download.
        if let existing = activeDownloads[
            ObjectIdentifier(download)
        ] {
            if existing.rateLimited || existing.exceededSizeCap
                || existing.destinationFailed
                || existing.httpStatusCode != nil {
                completionHandler(nil)
                return
            }
            if let destination = existing.destinationURL {
                completionHandler(destination)
                return
            }
        }
        // HTTP status gate, before any byte reservation or
        // destination: WKDownload happily saves a 403/404
        // error page as the "downloaded file" and reports
        // finish. Non-2xx is a failure, never a saved file.
        if let httpResponse = response as? HTTPURLResponse,
           !(200...299).contains(httpResponse.statusCode) {
            activeDownloads[ObjectIdentifier(download)]?
                .httpStatusCode = httpResponse.statusCode
            completionHandler(nil)
            return
        }
        // Declared-length pre-check: reject an over-cap file
        // before a single byte lands. Flagged so didFail shows
        // the cap message instead of swallowing the cancellation.
        if response.expectedContentLength > Self.maxServerDownloadSize {
            activeDownloads[ObjectIdentifier(download)]?.exceededSizeCap = true
            completionHandler(nil)
            return
        }
        // Global rolling byte budget (see admission above):
        // declared length when known, a 32 MiB placeholder
        // extended by progress when not.
        let reservation = response.expectedContentLength > 0
            ? response.expectedContentLength
            : Self.unknownLengthReservation
        guard let reservationID =
            Self.reserveDownloadBytes(reservation) else {
            activeDownloads[ObjectIdentifier(download)]?
                .rateLimited = true
            completionHandler(nil)
            return
        }
        activeDownloads[ObjectIdentifier(download)]?
            .reservedBytes = reservation
        activeDownloads[ObjectIdentifier(download)]?
            .byteReservationIDs.append(reservationID)
        activeDownloads[ObjectIdentifier(download)]?
            .lastProgressAt = Date()
        // Atomically reserved process-wide: another account's
        // same-name download in flight cannot take this path
        // even though the file does not exist on disk yet.
        let destination = DownloadFileStore.reserveUniqueDestination(
            suggestedFilename: suggestedFilename,
            mimeType: response.mimeType
        )
        if let destination {
            activeDownloads[ObjectIdentifier(download)]?.destinationURL = destination
        } else {
            // Reserving failed (Downloads unavailable): cancelling
            // via nil surfaces as NSURLErrorCancelled, which
            // didFail treats as a silent superseded download --
            // flag it so the user actually hears it failed.
            // Refund the byte reservation now; didFail's
            // refund then finds nothing left to return.
            if let current = activeDownloads[
                ObjectIdentifier(download)
            ] {
                Self.refundDownloadBytes(current.byteReservationIDs)
                activeDownloads[ObjectIdentifier(download)]?
                    .byteReservationIDs = []
                activeDownloads[ObjectIdentifier(download)]?
                    .reservedBytes = 0
            }
            activeDownloads[ObjectIdentifier(download)]?.destinationFailed = true
        }
        completionHandler(destination)
    }

    func downloadDidFinish(_ download: WKDownload) {
        let context = activeDownloads.removeValue(
            forKey: ObjectIdentifier(download)
        )
        // No context: cancelled by proxy-change/delete
        // cleanup, which already released everything.
        guard let context else { return }
        if context.admissionHeld {
            Self.releaseDownloadAdmission()
        }
        context.progressObservation?.invalidate()
        context.admissionWatchdog?.cancel()
        releaseDownloadSelfRetainIfIdle()
        if let destination = context.destinationURL {
            if FileManager.default.fileExists(atPath: destination.path) {
                // Final backstop for the cap (e.g. progress KVO
                // coalesced past it): never keep an over-cap file.
                let size = (try? FileManager.default.attributesOfItem(
                    atPath: destination.path
                )[.size] as? NSNumber)?.int64Value ?? 0
                if size > Self.maxServerDownloadSize {
                    DownloadFileStore.releaseReservedDestination(destination)
                    try? FileManager.default.removeItem(at: destination)
                    Self.refundDownloadBegin(context.admissionToken)
                    Self.refundDownloadBytes(
                        context.byteReservationIDs
                    )
                    presentDownloadAlert(
                        title: t("download_failed"),
                        message: serverDownloadTooLargeMessage
                    )
                    return
                }
                // Refund only the placeholder excess: bytes
                // that actually landed stay counted against
                // the rolling budget. The converse matters
                // just as much: a chunked transfer that
                // finished before progress extensions caught
                // up (or declared less than it sent) force-
                // counts the remainder now, so it cannot
                // bypass the 512 MiB window.
                if context.reservedBytes > size {
                    Self.refundDownloadBytes(
                        context.byteReservationIDs,
                        amount: context.reservedBytes - size
                    )
                } else if size > context.reservedBytes {
                    _ = Self.reserveDownloadBytes(
                        size - context.reservedBytes,
                        force: true
                    )
                }
                // Reservation stays held until the complete
                // notice is dismissed/coalesced (see notice
                // queue): a clear-older-downloads from an
                // earlier notice cannot delete this file
                // before the user has seen it saved. Fsync
                // file + directory off-main first so a crash
                // right after "download complete" cannot
                // leave a truncated file under that name.
                DispatchQueue.global(qos: .utility).async { [self] in
                    DownloadFileStore.syncFileAndDirectory(
                        destination
                    )
                    DispatchQueue.main.async { [self] in
                        presentDownloadComplete(for: destination)
                    }
                }
                return
            }
            DownloadFileStore.releaseReservedDestination(destination)
        }
        Self.refundDownloadBegin(context.admissionToken)
        Self.refundDownloadBytes(context.byteReservationIDs)
        presentDownloadAlert(
            title: t("download_failed"),
            message: t("download_missing")
        )
    }

    func download(
        _ download: WKDownload,
        didFailWithError error: Error,
        resumeData: Data?
    ) {
        let context = activeDownloads.removeValue(
            forKey: ObjectIdentifier(download)
        )
        // No context: proxy-change/delete cancellation
        // already cleaned up silently.
        guard let context else { return }
        if context.admissionHeld {
            Self.releaseDownloadAdmission()
        }
        context.progressObservation?.invalidate()
        context.admissionWatchdog?.cancel()
        // Failure refunds both budgets: a retry is not
        // rate-limited by the attempt that just failed, and
        // bytes that never landed stop eating the rolling
        // byte budget immediately instead of after 5 min.
        Self.refundDownloadBegin(context.admissionToken)
        Self.refundDownloadBytes(context.byteReservationIDs)
        releaseDownloadSelfRetainIfIdle()
        var fileName = download.originalRequest?.url?.lastPathComponent ?? ""
        if let destination = context.destinationURL {
            DownloadFileStore.releaseReservedDestination(destination)
            fileName = destination.lastPathComponent
            // No resume UI, so a partial file is just a corrupt
            // file in Downloads; remove it.
            try? FileManager.default.removeItem(at: destination)
        }
        // Cancellations we initiated for a reportable reason
        // (size cap, unreservable destination) arrive here as
        // NSURLErrorCancelled too -- surface those explicitly.
        if let status = context.httpStatusCode {
            presentDownloadAlert(
                title: t("download_failed"),
                message: localized(
                    zh: "服务器返回 HTTP \(status)，文件未保存到本地。",
                    en: "The server returned HTTP \(status); nothing was saved."
                )
            )
            return
        }
        if context.exceededSizeCap {
            presentDownloadAlert(
                title: t("download_failed"),
                message: serverDownloadTooLargeMessage
            )
            return
        }
        if context.destinationFailed {
            presentDownloadAlert(
                title: t("download_failed"),
                message: t("download_missing")
            )
            return
        }
        if context.rateLimited, !context.rateLimitAlertShown {
            // Destination/progress rejections surface here;
            // an admission refusal already alerted in
            // adopt() and must not alert twice.
            presentDownloadAlert(
                title: t("download_failed"),
                message: downloadRateLimitedMessage
            )
            return
        }
        // Any other cancelled download was superseded or stopped
        // by the user/system; not a user-visible failure.
        guard (error as NSError).code != NSURLErrorCancelled else { return }
        let detail = fileName.isEmpty
            ? error.localizedDescription
            : "\(fileName)\n\(error.localizedDescription)"
        presentDownloadAlert(title: t("download_failed"), message: detail)
    }

    func webView(_ webView: WKWebView, didStartProvisionalNavigation navigation: WKNavigation!) {
        currentNavigation = navigation
        navigationInFlight = true
        onLoadStarted?(accountID)
        publishState(from: webView)
    }

    func webView(_ webView: WKWebView, didCommit navigation: WKNavigation!) {
        publishState(from: webView)
    }

    func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) {
        // A successful load ends the incident: clear the
        // termination burst count instead of letting it decay
        // only by the 60s window. Without this, terminations
        // at t=0/20/40s each recovering fine left the count
        // at 3, and one more at t=55s was judged a crash loop
        // and denied auto-recovery despite every reload
        // having succeeded.
        terminationCount = 0
        lastTerminationAt = .distantPast
        deferredRecovery = false
        if navigation === currentNavigation {
            navigationInFlight = false
        }
        setAwaitingRecovery(false)
        finishRefreshing(for: webView)
        onFinish(accountID, webView.url)
    }

    /// Single writer for `awaitingRecovery`: mirrors the state
    /// to the store (recovering indicator) and arms/cancels
    /// the hung-reload watchdog. On watchdog expiry the manual
    /// recovery entry is shown (onTerminated) while
    /// `awaitingRecovery` stays true, so a late finish still
    /// clears the overlay and a late failure re-shows it; a
    /// manual retry re-arms the watchdog via
    /// beginManualRecovery.
    private func setAwaitingRecovery(_ awaiting: Bool) {
        recoveryWatchdog?.cancel()
        recoveryWatchdog = nil
        recoveryGeneration += 1
        if awaitingRecovery != awaiting {
            awaitingRecovery = awaiting
            onRecoveryChanged?(accountID, awaiting)
        }
        guard awaiting else { return }
        let generation = recoveryGeneration
        let work = DispatchWorkItem { [weak self] in
            guard let self, self.awaitingRecovery,
                  self.recoveryGeneration == generation else { return }
            self.onTerminated?(self.accountID)
        }
        recoveryWatchdog = work
        DispatchQueue.main.asyncAfter(
            deadline: .now() + Self.recoveryWatchdogSeconds,
            execute: work
        )
    }

    func webView(
        _ webView: WKWebView,
        didFail navigation: WKNavigation!,
        withError error: Error
    ) {
        handleLoadFailure(error, navigation: navigation, in: webView)
        finishRefreshing(for: webView)
    }

    func webView(
        _ webView: WKWebView,
        didFailProvisionalNavigation navigation: WKNavigation!,
        withError error: Error
    ) {
        handleLoadFailure(error, navigation: navigation, in: webView)
        finishRefreshing(for: webView)
    }

    /// Main-frame load failure routing. Recovery reloads keep
    /// their existing behaviour (manual recovery overlay);
    /// ordinary failures are reported to the store for a
    /// dismissible retry banner. Previously ordinary failures
    /// fell through `recoveryLoadFailed`'s awaitingRecovery
    /// guard and were swallowed entirely, leaving the blank
    /// page a failed first/provisional load produces with no
    /// explanation and no retry entry.
    private func handleLoadFailure(
        _ error: Error,
        navigation: WKNavigation!,
        in webView: WKWebView
    ) {
        // A failure for a navigation a newer one superseded
        // (or that already finished) belongs to the old load,
        // not the page on screen.
        if let currentNavigation {
            guard navigation === currentNavigation,
                  navigationInFlight else { return }
            navigationInFlight = false
        }
        let nsError = error as NSError
        // Cancelled / policy-interrupted loads are superseded
        // navigations, download conversions or our own policy
        // cancels (load-blocked, http-to-https upgrade), never
        // user-visible failures. During recovery they also
        // leave awaitingRecovery set, so the watchdog/manual
        // entry still escalates a hung reload.
        guard !Self.isIgnorableLoadError(nsError) else { return }
        if awaitingRecovery {
            setAwaitingRecovery(false)
            onTerminated?(accountID)
            return
        }
        // Load-blocked accounts already show the blocked
        // overlay with its own retry; do not stack a banner.
        guard !loadBlocked else { return }
        let detail = nsError.localizedDescription
            .trimmingCharacters(in: .whitespacesAndNewlines)
        onLoadFailed?(
            accountID,
            PageLoadFailure(
                message: detail.isEmpty
                    ? t("page_load_failed_hint") : detail,
                retryURL: Self.retryURL(from: nsError, in: webView)
            )
        )
    }

    private static func isIgnorableLoadError(_ error: NSError) -> Bool {
        if error.domain == NSURLErrorDomain {
            return error.code == NSURLErrorCancelled
                || error.code == NSURLErrorUserCancelledAuthentication
        }
        if error.domain == "WebKitErrorDomain" {
            // 102 frame load interrupted by policy change
            // (navigation became a download, policy cancel,
            // http-to-https upgrade), 203 plug-in cancelled
            // connection, 204 plug-in will handle load.
            return error.code == 102
                || error.code == 203
                || error.code == 204
        }
        return false
    }

    /// Replayable https target for the banner's retry: the
    /// failing URL from the error (http upgraded, never loaded
    /// cleartext), else the web view's current https page.
    /// blob:/data:/about:/javascript: targets are not replayed
    /// (a blob may already be revoked); nil lets the store
    /// fall back to the resume/home URL.
    private static func retryURL(
        from error: NSError,
        in webView: WKWebView
    ) -> URL? {
        let failing = (error.userInfo[NSURLErrorFailingURLErrorKey] as? URL)
            ?? (error.userInfo[NSURLErrorFailingURLStringErrorKey] as? String)
                .flatMap { URL(string: $0) }
        for candidate in [failing, webView.url].compactMap({ $0 }) {
            switch candidate.scheme?.lowercased() {
            case "https":
                return candidate
            case "http":
                if let upgraded = URLPolicy.upgradedHTTPSURL(candidate) {
                    return upgraded
                }
            default:
                continue
            }
        }
        return nil
    }

    /// Manual recovery from the overlay: a failure of this load
    /// must bring the overlay back.
    func beginManualRecovery() {
        deferredRecovery = false
        setAwaitingRecovery(true)
        terminationCount = 0
        lastTerminationAt = .distantPast
    }

    /// Resumes a termination recovery that was deferred
    /// while inactive/backgrounded, now that the account is
    /// selected in the foreground. The burst count is kept
    /// (unlike manual recovery): repeated terminations still
    /// exhaust into the manual overlay. Returns false when
    /// nothing was deferred or the page is load-blocked
    /// (the blocked overlay owns that state; a fixing
    /// rebuild replaces this delegate anyway).
    @discardableResult
    func resumeDeferredRecovery(fallbackURL: URL) -> Bool {
        guard deferredRecovery, let webView, !loadBlocked else {
            return false
        }
        deferredRecovery = false
        setAwaitingRecovery(true)
        if webView.url != nil { webView.reload() }
        else { webView.load(URLRequest(url: fallbackURL)) }
        return true
    }

    func webViewWebContentProcessDidTerminate(_ webView: WKWebView) {
        // Fail-closed account: the blank page was withheld on
        // purpose. Auto-reloading (or loading home when url is
        // nil) would navigate direct, bypassing the unusable
        // proxy / cookie-replay block. The blocked overlay
        // already explains and offers retry via rebuild.
        guard !loadBlocked else {
            setAwaitingRecovery(false)
            publishState(from: webView)
            return
        }
        let now = Date()
        // Terminations far apart are independent incidents; a
        // burst within a minute is a crash loop.
        if now.timeIntervalSince(lastTerminationAt) > 60 {
            terminationCount = 0
        }
        lastTerminationAt = now
        terminationCount += 1
        guard terminationCount <= 3 else {
            // Exhausted: stop auto-reloading (battery) and show
            // the manual recovery overlay instead of a black page.
            setAwaitingRecovery(false)
            onTerminated?(accountID)
            publishState(from: webView)
            return
        }
        guard recoveryGate() else {
            // Inactive or backgrounded: defer the reload
            // until the account is selected in the foreground
            // (store resumes via resumeDeferredRecovery).
            // No watchdog/overlay yet -- nobody is looking at
            // this page, and arming either would only leave
            // stale recovering/terminated state behind.
            deferredRecovery = true
            onDeferredTermination?(accountID)
            publishState(from: webView)
            return
        }
        setAwaitingRecovery(true)
        // Backoff 0.5s / 1s / 2s; the manual overlay stays
        // hidden while an automatic reload is in flight (the
        // recovering indicator shows instead), until the
        // watchdog budget above expires.
        let delay = 0.5 * pow(2.0, Double(terminationCount - 1))
        DispatchQueue.main.asyncAfter(deadline: .now() + delay) { [weak self, weak webView] in
            guard let self, let webView, self.webView === webView,
                  self.awaitingRecovery else { return }
            // Block may have been set during the backoff delay
            // (async cookie cleanup); re-check before navigating.
            guard !self.loadBlocked else {
                self.setAwaitingRecovery(false)
                return
            }
            // Switched away / backgrounded during the backoff:
            // convert to a deferred recovery instead of
            // reloading an inactive page.
            guard self.recoveryGate() else {
                self.setAwaitingRecovery(false)
                self.deferredRecovery = true
                self.onDeferredTermination?(self.accountID)
                return
            }
            if webView.url != nil { webView.reload() }
            else { webView.load(URLRequest(url: WebViewStore.homeURL)) }
        }
        publishState(from: webView)
    }

    // MARK: - HTTPS server-trust challenge (self-signed entry)
    //
    // Without this, a self-signed / private-CA https site
    // simply failed with no way in. The prompt is explicit,
    // per host + leaf-certificate fingerprint, session-only
    // (this delegate's lifetime, never persisted), and
    // never offered for Muse/auth hosts or while
    // load-blocked -- those must fail closed, not become a
    // tap-through MITM. Background/inactive pages get no
    // prompt either (recoveryGate = selected + foreground).
    func webView(
        _ webView: WKWebView,
        didReceive challenge: URLAuthenticationChallenge,
        completionHandler: @escaping (
            URLSession.AuthChallengeDisposition, URLCredential?
        ) -> Void
    ) {
        let space = challenge.protectionSpace
        guard space.authenticationMethod
                == NSURLAuthenticationMethodServerTrust,
              let trust = space.serverTrust else {
            completionHandler(.performDefaultHandling, nil)
            return
        }
        let host = space.host.lowercased()
        guard !loadBlocked,
              !URLPolicy.isMuseHost(host),
              !URLPolicy.isAuthHost(host),
              let fingerprint = Self.leafCertificateFingerprint(trust)
        else {
            completionHandler(.cancelAuthenticationChallenge, nil)
            return
        }
        if trustedCertificateFingerprints[host] == fingerprint {
            completionHandler(
                .useCredential, URLCredential(trust: trust)
            )
            return
        }
        guard recoveryGate(),
              !certificatePromptHosts.contains(host),
              let presenter = downloadPresenter() else {
            completionHandler(.cancelAuthenticationChallenge, nil)
            return
        }
        certificatePromptHosts.insert(host)
        let modalToken = makeModalToken()
        let shortFingerprint = String(fingerprint.prefix(16))
        let alert = UIAlertController(
            title: localized(
                zh: "证书不受信任", en: "Untrusted certificate"
            ),
            message: localized(
                zh: "\(host) 使用了自签名或不受信任的证书（指纹 \(shortFingerprint)…）。仅当你确认这是你要访问的站点时才继续；信任仅本次运行有效。",
                en: "\(host) presented a self-signed or untrusted certificate (fingerprint \(shortFingerprint)…). Continue only if you are sure this is the site you meant to visit; trust lasts for this session only."
            ),
            preferredStyle: .alert
        )
        alert.addAction(UIAlertAction(
            title: t("cancel"), style: .cancel
        ) { [self] _ in
            certificatePromptHosts.remove(host)
            finishModal(modalToken)
            completionHandler(.cancelAuthenticationChallenge, nil)
        })
        alert.addAction(UIAlertAction(
            title: localized(zh: "本次信任并继续", en: "Trust for this session"),
            style: .destructive
        ) { [self] _ in
            certificatePromptHosts.remove(host)
            finishModal(modalToken)
            // Re-check at tap time: a proxy edit / block /
            // account switch while the prompt was up must
            // not let the trust land under new conditions.
            guard !loadBlocked, recoveryGate() else {
                completionHandler(
                    .cancelAuthenticationChallenge, nil
                )
                return
            }
            trustedCertificateFingerprints[host] = fingerprint
            completionHandler(
                .useCredential, URLCredential(trust: trust)
            )
        })
        presentCountedModal(
            alert, from: presenter, token: modalToken
        ) { [self] in
            // Presentation never landed: resolve the
            // challenge (fail closed) instead of hanging
            // the load and leaking the prompt host.
            certificatePromptHosts.remove(host)
            completionHandler(.cancelAuthenticationChallenge, nil)
        }
    }

    private static func leafCertificateFingerprint(
        _ trust: SecTrust
    ) -> String? {
        guard let chain = SecTrustCopyCertificateChain(trust)
                as? [SecCertificate],
              let leaf = chain.first else {
            return nil
        }
        let data = SecCertificateCopyData(leaf) as Data
        return SHA256.hash(data: data)
            .map { String(format: "%02x", $0) }.joined()
    }

    // MARK: - WKUIDelegate

    func webView(
        _ webView: WKWebView,
        createWebViewWith configuration: WKWebViewConfiguration,
        for navigationAction: WKNavigationAction,
        windowFeatures: WKWindowFeatures
    ) -> WKWebView? {
        guard let url = navigationAction.request.url else { return nil }
        let scheme = url.scheme?.lowercased() ?? ""
        if loadBlocked {
            // A popup must not become the one navigation path
            // around the fail-closed block (proxy unusable /
            // cookie cleanup): loading it here would go direct.
            if navigationAction.shouldPerformDownload {
                presentDownloadAlert(
                    title: t("download_failed"),
                    message: t("download_blocked")
                )
            }
            return nil
        }
        if scheme == "http" {
            // Same https upgrade as the action policy: a
            // cleartext popup/download must neither load under
            // a non-existent ATS exception nor escape to
            // Safari. targetFrame is nil here, so the helper
            // loads/downloads in this web view.
            handleCleartextHTTP(navigationAction, in: webView)
            return nil
        }
        if navigationAction.shouldPerformDownload,
           ["https", "blob", "data"].contains(scheme) {
            // target=_blank / window.open download: start a real
            // WKDownload on this web view (same data store, so
            // proxy + cookies apply) instead of loading the file
            // URL into the current page, which replaced the chat
            // and lost the download. blob:/data: anchors are
            // intercepted by the injected hook before they can
            // open a window (external hosts: user gesture only);
            // anything reaching here gets WebKit's attempt and
            // a visible failure.
            downloadSelfRetain = self
            let generation = downloadCancellationGeneration
            webView.startDownload(using: navigationAction.request) {
                [weak self] download in
                guard let self else {
                    download.cancel { _ in }
                    return
                }
                self.adopt(
                    download, expectedGeneration: generation
                )
            }
            return nil
        }
        if URLPolicy.inAppSchemes.contains(scheme) {
            // Muse, sign-in and ordinary external popups all stay
            // inside this account's web view (the return bar
            // appears for external pages). Never auto-open Safari:
            // that would drop the per-account proxy and data-store
            // isolation and expose the real egress IP, including
            // for window.open calls the user never tapped. The
            // explicit "open in Safari" button remains available.
            webView.load(navigationAction.request)
        } else if navigationAction.navigationType == .linkActivated {
            UIApplication.shared.open(url, options: [:], completionHandler: nil)
        }
        return nil
    }

    // MARK: - Native context menu / JS panels

    func webView(
        _ webView: WKWebView,
        contextMenuWillPresentForElement elementInfo: WKContextMenuElementInfo
    ) {
        guard !contextMenuIsPresented else { return }
        contextMenuIsPresented = true
        contextMenuSelfRetain = self
        onContextMenuPresentedChanged?(true)
    }

    func webView(
        _ webView: WKWebView,
        contextMenuDidEndForElement elementInfo: WKContextMenuElementInfo
    ) {
        guard contextMenuIsPresented else { return }
        contextMenuIsPresented = false
        onContextMenuPresentedChanged?(false)
        contextMenuSelfRetain = nil
    }

    /// Page JS panels are page-controlled dialogs: at most
    /// one presentation per second process-wide, excess
    /// panels resolve immediately (alert dismissed, confirm
    /// false, prompt nil) instead of stacking dialogs the
    /// user must tap through. Main-thread only.
    private static var lastJSPanelPresentedAt = Date.distantPast
    private func shouldPresentJSPanel() -> Bool {
        let now = Date()
        guard now.timeIntervalSince(
            Self.lastJSPanelPresentedAt
        ) >= 1 else { return false }
        Self.lastJSPanelPresentedAt = now
        return true
    }

    func webView(
        _ webView: WKWebView,
        runJavaScriptAlertPanelWithMessage message: String,
        initiatedByFrame frame: WKFrameInfo,
        completionHandler: @escaping () -> Void
    ) {
        guard shouldPresentJSPanel(),
              let presenter = topViewController(from: webView),
              !(presenter is UIAlertController) else {
            completionHandler()
            return
        }
        let alert = UIAlertController(title: nil, message: message, preferredStyle: .alert)
        let modalToken = makeModalToken()
        alert.addAction(UIAlertAction(title: "OK", style: .default) { [self] _ in
            finishModal(modalToken)
            completionHandler()
        })
        presentCountedModal(
            alert, from: presenter, token: modalToken,
            onAbandoned: { completionHandler() }
        )
    }

    func webView(
        _ webView: WKWebView,
        runJavaScriptConfirmPanelWithMessage message: String,
        initiatedByFrame frame: WKFrameInfo,
        completionHandler: @escaping (Bool) -> Void
    ) {
        guard shouldPresentJSPanel(),
              let presenter = topViewController(from: webView),
              !(presenter is UIAlertController) else {
            completionHandler(false)
            return
        }
        let alert = UIAlertController(title: nil, message: message, preferredStyle: .alert)
        let modalToken = makeModalToken()
        alert.addAction(UIAlertAction(title: "Cancel", style: .cancel) { [self] _ in
            finishModal(modalToken)
            completionHandler(false)
        })
        alert.addAction(UIAlertAction(title: "OK", style: .default) { [self] _ in
            finishModal(modalToken)
            completionHandler(true)
        })
        presentCountedModal(
            alert, from: presenter, token: modalToken,
            onAbandoned: { completionHandler(false) }
        )
    }

    func webView(
        _ webView: WKWebView,
        runJavaScriptTextInputPanelWithPrompt prompt: String,
        defaultText: String?,
        initiatedByFrame frame: WKFrameInfo,
        completionHandler: @escaping (String?) -> Void
    ) {
        guard shouldPresentJSPanel(),
              let presenter = topViewController(from: webView),
              !(presenter is UIAlertController) else {
            completionHandler(nil)
            return
        }
        let alert = UIAlertController(title: nil, message: prompt, preferredStyle: .alert)
        alert.addTextField { textField in
            textField.text = defaultText
        }
        let modalToken = makeModalToken()
        alert.addAction(UIAlertAction(title: "Cancel", style: .cancel) { [self] _ in
            finishModal(modalToken)
            completionHandler(nil)
        })
        alert.addAction(UIAlertAction(title: "OK", style: .default) { [self] _ in
            finishModal(modalToken)
            completionHandler(alert.textFields?.first?.text)
        })
        presentCountedModal(
            alert, from: presenter, token: modalToken,
            onAbandoned: { completionHandler(nil) }
        )
    }

    func webView(
        _ webView: WKWebView,
        requestMediaCapturePermissionFor origin: WKSecurityOrigin,
        initiatedByFrame frame: WKFrameInfo,
        type: WKMediaCaptureType,
        decisionHandler: @escaping (WKPermissionDecision) -> Void
    ) {
        if URLPolicy.isMediaTrustedHost(origin.host) {
            decisionHandler(.grant)
        } else {
            decisionHandler(.prompt)
        }
    }

    // MARK: - blob:/data: downloads via script message

    /// Receives chunked base64 from the injected download hook.
    /// WKDownload cannot reliably save blob:/data: URLs, so the
    /// page reads its own blob (no network, proxy untouched) and
    /// streams it here. Restricted to https main frames --
    /// muse.ai and external sites alike (D1): subframes and
    /// cleartext frames are rejected here, and on external
    /// hosts the injected hook only starts a transfer for a
    /// trusted user gesture (one download per gesture). A
    /// hostile page can still post fabricated transfers
    /// directly, bypassing the JS gesture gate; that residual
    /// risk is bounded natively by the 32 MiB cap, a single
    /// concurrent external transfer, filename sanitising, the
    /// load-blocked check below, and a visible completion
    /// alert per saved file -- no worse than the server-driven
    /// https attachment downloads WKDownload already accepts.
    func userContentController(
        _ userContentController: WKUserContentController,
        didReceive message: WKScriptMessage
    ) {
        guard message.name == Self.downloadMessageHandlerName,
              message.frameInfo.isMainFrame,
              let frameURL = message.frameInfo.request.url,
              URLPolicy.isBlobDownloadFrameURL(frameURL),
              let body = message.body as? [String: Any],
              let type = body["type"] as? String,
              let transferID = body["id"] as? String,
              !transferID.isEmpty, transferID.count <= 64 else {
            return
        }
        let isExternalFrame = !URLPolicy.isMuseHost(frameURL.host)
        if loadBlocked {
            // Same fail-closed rule as WKDownload paths; report
            // once at begin instead of silently swallowing it.
            if type == "begin" {
                presentDownloadAlert(
                    title: t("download_failed"),
                    message: t("download_blocked")
                )
            }
            return
        }
        switch type {
        case "begin":
            beginBlobTransfer(
                id: transferID, body: body,
                isExternal: isExternalFrame
            )
        case "chunk":
            appendBlobChunk(id: transferID, body: body)
        case "end":
            finishBlobTransfer(id: transferID)
        case "error":
            abortBlobTransfer(id: transferID)
            presentBlobErrorAlert(
                code: body["code"] as? String,
                status: (body["status"] as? NSNumber)?.intValue,
                frameHost: frameURL.host
            )
        default:
            break
        }
    }

    /// Blob-path failure alerts all funnel into the global
    /// download-notice coalescer (one showing, one pending,
    /// the rest counted into a summary), so page-controlled
    /// begin/chunk/error messages cannot stack dialogs and
    /// no failure is silently swallowed either.
    private func shouldPresentBlobAlert() -> Bool { true }

    /// Throttled log for fabricated/unknown transfer IDs:
    /// visible in diagnostics, but a page spamming chunk
    /// messages cannot flood the log either.
    private static var lastUnknownBlobLogAt = Date.distantPast
    private func noteUnknownBlobTransfer(_ kind: String) {
        let now = Date()
        guard now.timeIntervalSince(
            Self.lastUnknownBlobLogAt
        ) >= 60 else { return }
        Self.lastUnknownBlobLogAt = now
        NSLog("MuseLauncher: dropped blob download %@ for unknown transfer", kind)
    }

    /// Blob read failure: the hook already checked
    /// response.ok and retried the fetch once (D5), so this
    /// alert is the user-visible end of that path, with a
    /// Retry button that re-runs the retained download in
    /// the page. Throttled so fabricated error messages
    /// cannot stack alerts; tooLarge has no retry (retrying
    /// cannot shrink the file).
    private func presentBlobErrorAlert(
        code: String?,
        status: Int?,
        frameHost: String?
    ) {
        guard shouldPresentBlobAlert() else { return }
        if code == "tooLarge" {
            presentDownloadAlert(
                title: t("download_failed"),
                message: t("download_too_large")
            )
            return
        }
        let statusText: String
        if let status, status > 0 {
            statusText = " (HTTP \(status))"
        } else {
            statusText = ""
        }
        presentDownloadAlert(
            title: t("download_failed"),
            message: localized(
                zh: "无法读取页面生成的文件\(statusText)，已自动重试一次仍失败。可点「重试」，或重新点击页面上的下载。",
                en: "Could not read the file generated by the page\(statusText); an automatic retry also failed. Tap Retry, or tap the download on the page again."
            ),
            retryHost: frameHost
        )
    }

    /// Native Retry button for a failed blob download: ask
    /// the page to re-run the retained href/name once. Only
    /// while the same host is still showing and loading is
    /// not blocked; a navigated-away page reports false (or
    /// has no retained download) and the failure is shown
    /// again instead of silently doing nothing.
    private func retryFailedBlobDownload(host: String) {
        guard !loadBlocked, let webView,
              webView.url?.host?.lowercased() == host.lowercased()
        else {
            presentDownloadAlert(
                title: t("download_failed"),
                message: t("download_blob_failed")
            )
            return
        }
        webView.evaluateJavaScript(
            "window.__mlRetryFailedDownload"
                + " ? window.__mlRetryFailedDownload() : false"
        ) { [weak self] result, _ in
            guard (result as? Bool) != true else { return }
            self?.presentDownloadAlert(
                title: self?.t("download_failed") ?? "",
                message: self?.t("download_blob_failed") ?? ""
            )
        }
    }

    private func beginBlobTransfer(
        id: String,
        body: [String: Any],
        isExternal: Bool
    ) {
        pruneStaleBlobTransfers()
        if blobTransfers[id] != nil {
            // Same ID re-begun: the earlier transfer is
            // abandoned. Logged (throttled), not alerted --
            // a legitimate retry reuses the ID on purpose.
            noteUnknownBlobTransfer("re-begin")
            abortBlobTransfer(id: id)
        }
        let expectedSize = (body["size"] as? NSNumber)?.int64Value
        if let expectedSize,
           expectedSize < 0 || expectedSize > Self.maxBlobDownloadSize {
            if shouldPresentBlobAlert() {
                presentDownloadAlert(
                    title: t("download_failed"),
                    message: t("download_too_large")
                )
            }
            return
        }
        // Two concurrent for Muse, one for external hosts:
        // the JS gesture gate is bypassable by direct
        // handler posts, so external concurrency is the
        // native hard bound (see userContentController).
        let externalInFlight = blobTransfers.values
            .filter { $0.isExternal }.count
        guard blobTransfers.count < 2,
              !isExternal || externalInFlight < 1 else {
            if shouldPresentBlobAlert() {
                presentDownloadAlert(
                    title: t("download_failed"),
                    message: t("download_blob_failed")
                )
            }
            return
        }
        // Global admission (concurrency / starts / rolling
        // bytes, shared with WKDownload): a page posting
        // directly to this handler is bounded exactly like
        // a server attachment. Rejection is reported via
        // the coalesced notice, never silently dropped.
        guard let admissionToken =
            Self.acquireDownloadAdmission() else {
            presentDownloadAlert(
                title: t("download_failed"),
                message: downloadRateLimitedMessage
            )
            return
        }
        let reservation = expectedSize
            ?? Self.maxBlobDownloadSize
        guard let reservationID =
            Self.reserveDownloadBytes(reservation) else {
            Self.releaseDownloadAdmission()
            Self.refundDownloadBegin(admissionToken)
            presentDownloadAlert(
                title: t("download_failed"),
                message: downloadRateLimitedMessage
            )
            return
        }
        let tempURL = FileManager.default.temporaryDirectory
            .appendingPathComponent("ml-download-\(UUID().uuidString).partial")
        guard FileManager.default.createFile(atPath: tempURL.path, contents: nil),
              let fileHandle = try? FileHandle(forWritingTo: tempURL) else {
            Self.releaseDownloadAdmission()
            Self.refundDownloadBegin(admissionToken)
            Self.refundDownloadBytes([reservationID])
            presentDownloadAlert(
                title: t("download_failed"),
                message: t("download_missing")
            )
            return
        }
        // Retain delegate for the whole blob transfer: account
        // eviction mid-transfer must not silently drop it.
        downloadSelfRetain = self
        let transfer = BlobTransfer(
            fileHandle: fileHandle,
            tempURL: tempURL,
            fileName: String((body["name"] as? String ?? "").prefix(512)),
            mimeType: String((body["mime"] as? String ?? "").prefix(128)),
            expectedSize: expectedSize,
            isExternal: isExternal
        )
        transfer.admissionHeld = true
        transfer.admissionToken = admissionToken
        transfer.reservedBytes = reservation
        transfer.byteReservationIDs = [reservationID]
        registerDownloadOwner()
        blobTransfers[id] = transfer
        // Hung-transfer cleanup must not wait for the next
        // begin to prune: a page that begins and then goes
        // silent held its admission slot + byte reservation
        // until some unrelated download started. The prune
        // watchdog re-arms while any transfer lives (the
        // old single scheduled prune fired once, found the
        // transfer still active, and never looked again --
        // a transfer that went silent after that point
        // leaked its slot for the launch).
        scheduleBlobPruneWatchdog()
        Self.pruneOrphanedBlobTempFiles()
    }

    private func appendBlobChunk(id: String, body: [String: Any]) {
        // Unknown id: drop with a throttled log line.
        // Alerting here would let any external page stack
        // failure alerts by posting fabricated chunks; a
        // real transfer is in the table.
        guard let transfer = blobTransfers[id] else {
            noteUnknownBlobTransfer("chunk")
            return
        }
        guard (body["seq"] as? NSNumber)?.intValue == transfer.nextSeq,
              let base64 = body["data"] as? String,
              base64.count <= Self.maxBlobChunkBase64Length,
              base64.count % 4 == 0 else {
            abortBlobTransfer(id: id)
            if shouldPresentBlobAlert() {
                presentDownloadAlert(
                    title: t("download_failed"),
                    message: t("download_blob_failed")
                )
            }
            return
        }
        // Exact decoded size from the base64 length and padding,
        // so cap/expected accounting stays synchronous and exact
        // while the decode itself moves off the main thread. A
        // malformed payload still fails at decode time below.
        let padding = base64.hasSuffix("==") ? 2
            : (base64.hasSuffix("=") ? 1 : 0)
        let decodedSize = Int64(base64.count / 4 * 3 - padding)
        let newSize = transfer.receivedSize + decodedSize
        guard decodedSize >= 0,
              newSize <= Self.maxBlobDownloadSize,
              transfer.expectedSize.map({ newSize <= $0 }) ?? true else {
            abortBlobTransfer(id: id)
            if shouldPresentBlobAlert() {
                presentDownloadAlert(
                    title: t("download_failed"),
                    message: t("download_too_large")
                )
            }
            return
        }
        transfer.receivedSize = newSize
        transfer.nextSeq += 1
        transfer.lastActivity = Date()
        // Decode + write on the serial background queue: chunk
        // order on disk matches seq order, and the main thread
        // only does O(1) bookkeeping per chunk. A failure marks
        // the transfer (queue-confined flag) and reports on the
        // main thread -- unless finish/abort already claimed it,
        // in which case that path reports/cleans up exactly once.
        blobWriteQueue.async { [weak self] in
            guard !transfer.writeFailed else { return }
            // nil message + failed == undecodable chunk (reported
            // as download_blob_failed); a write error carries its
            // own description, matching the old main-thread path.
            var failed = false
            var failureMessage: String?
            if let data = Data(base64Encoded: base64),
               Int64(data.count) == decodedSize {
                do {
                    try transfer.fileHandle.write(contentsOf: data)
                } catch {
                    failed = true
                    failureMessage = error.localizedDescription
                }
            } else {
                failed = true
            }
            guard failed else { return }
            transfer.writeFailed = true
            DispatchQueue.main.async { [weak self] in
                guard let self, self.blobTransfers[id] === transfer else {
                    return
                }
                self.abortBlobTransfer(id: id)
                self.presentDownloadAlert(
                    title: self.t("download_failed"),
                    message: failureMessage ?? self.t("download_blob_failed")
                )
            }
        }
    }

    private func finishBlobTransfer(id: String) {
        guard let transfer = blobTransfers.removeValue(forKey: id) else {
            noteUnknownBlobTransfer("end")
            return
        }
        // Queued behind every chunk write on the serial queue, so
        // close/size-check/move see the complete file. UI work
        // hops back to the main thread.
        blobWriteQueue.async { [self] in
            defer {
                if transfer.admissionHeld {
                    transfer.admissionHeld = false
                    Self.releaseDownloadAdmission()
                }
                DispatchQueue.main.async { self.releaseDownloadSelfRetainIfIdle() }
            }
            // Fsync before close/move: "download complete"
            // must not precede durability.
            do {
                try transfer.fileHandle.synchronize()
            } catch {
                transfer.writeFailed = true
            }
            try? transfer.fileHandle.close()
            let actualSize = (try? FileManager.default.attributesOfItem(
                atPath: transfer.tempURL.path
            )[.size] as? NSNumber)?.int64Value
            if transfer.writeFailed
                || actualSize != transfer.receivedSize
                || (transfer.expectedSize != nil
                    && transfer.expectedSize != actualSize) {
                Self.refundDownloadBegin(transfer.admissionToken)
                Self.refundDownloadBytes(transfer.byteReservationIDs)
                try? FileManager.default.removeItem(at: transfer.tempURL)
                self.presentDownloadAlert(
                    title: self.t("download_failed"),
                    message: self.t("download_blob_failed")
                )
                return
            }
            // Same atomic reservation as WKDownload: the move below
            // is not the claim — another account could otherwise
            // reserve this name between the existence check and it.
            guard let destination = DownloadFileStore.reserveUniqueDestination(
                suggestedFilename: transfer.fileName,
                mimeType: transfer.mimeType.isEmpty ? nil : transfer.mimeType
            ) else {
                Self.refundDownloadBegin(transfer.admissionToken)
                Self.refundDownloadBytes(transfer.byteReservationIDs)
                try? FileManager.default.removeItem(at: transfer.tempURL)
                self.presentDownloadAlert(
                    title: self.t("download_failed"),
                    message: self.t("download_missing")
                )
                return
            }
            do {
                try FileManager.default.moveItem(at: transfer.tempURL, to: destination)
            } catch {
                DownloadFileStore.releaseReservedDestination(destination)
                Self.refundDownloadBegin(transfer.admissionToken)
                Self.refundDownloadBytes(transfer.byteReservationIDs)
                try? FileManager.default.removeItem(at: transfer.tempURL)
                self.presentDownloadAlert(
                    title: self.t("download_failed"),
                    message: error.localizedDescription
                )
                return
            }
            // Refund the placeholder excess only (unknown
            // size reserved the full 32 MiB cap).
            if let actualSize, transfer.reservedBytes > actualSize {
                Self.refundDownloadBytes(
                    transfer.byteReservationIDs,
                    amount: transfer.reservedBytes - actualSize
                )
            }
            DownloadFileStore.syncDirectory(destination)
            // Reservation held until the complete notice is
            // dismissed/coalesced, like the WKDownload path.
            self.presentDownloadComplete(for: destination)
        }
    }

    private func abortBlobTransfer(id: String) {
        guard let transfer = blobTransfers.removeValue(forKey: id) else {
            return
        }
        if transfer.admissionHeld {
            transfer.admissionHeld = false
            Self.releaseDownloadAdmission()
        }
        Self.refundDownloadBegin(transfer.admissionToken)
        Self.refundDownloadBytes(transfer.byteReservationIDs)
        transfer.admissionToken = nil
        transfer.byteReservationIDs = []
        // Behind queued writes: closing/deleting concurrently
        // with an in-flight chunk write could resurrect the
        // partial file or write into a closed handle.
        blobWriteQueue.async { [self] in
            try? transfer.fileHandle.close()
            try? FileManager.default.removeItem(at: transfer.tempURL)
            DispatchQueue.main.async { self.releaseDownloadSelfRetainIfIdle() }
        }
    }

    private func pruneStaleBlobTransfers() {
        let cutoff = Date().addingTimeInterval(-180)
        var pruned = 0
        for (id, transfer) in blobTransfers
        where transfer.lastActivity < cutoff {
            abortBlobTransfer(id: id)
            pruned += 1
        }
        if pruned > 0 {
            // The user may be waiting on this file: a stale
            // transfer timing out is a visible failure
            // (coalesced), not a silent disappearance.
            presentDownloadAlert(
                title: t("download_failed"),
                message: t("download_blob_failed")
            )
        }
        if blobTransfers.isEmpty {
            blobPruneWorkItem?.cancel()
            blobPruneWorkItem = nil
        } else {
            scheduleBlobPruneWatchdog()
        }
    }

    /// Periodic (30s) stale-transfer prune while any blob
    /// transfer is in flight; stops when none remain.
    private func scheduleBlobPruneWatchdog() {
        guard blobPruneWorkItem == nil,
              !blobTransfers.isEmpty else { return }
        let work = DispatchWorkItem { [weak self] in
            guard let self else { return }
            self.blobPruneWorkItem = nil
            self.pruneStaleBlobTransfers()
        }
        blobPruneWorkItem = work
        DispatchQueue.main.asyncAfter(
            deadline: .now() + 30, execute: work
        )
    }

    /// Crash/kill debris: ml-download-*.partial files in
    /// the temporary directory from a previous launch.
    /// Swept (older than an hour, off-main, throttled
    /// process-wide) on blob begin so they cannot
    /// accumulate across launches.
    private static var lastBlobTempPruneAt = Date.distantPast
    private static func pruneOrphanedBlobTempFiles() {
        let now = Date()
        guard now.timeIntervalSince(lastBlobTempPruneAt) >= 3600
        else { return }
        lastBlobTempPruneAt = now
        DispatchQueue.global(qos: .utility).async {
            let directory = FileManager.default.temporaryDirectory
            guard let names = try? FileManager.default
                .contentsOfDirectory(atPath: directory.path)
            else { return }
            let cutoff = now.addingTimeInterval(-3600)
            for name in names
            where name.hasPrefix("ml-download-")
                && name.hasSuffix(".partial") {
                let url = directory.appendingPathComponent(name)
                let modified = (try? FileManager.default
                    .attributesOfItem(atPath: url.path))?[
                        .modificationDate
                    ] as? Date
                if let modified, modified < cutoff {
                    try? FileManager.default.removeItem(at: url)
                }
            }
        }
    }

    // MARK: - Download presentation
    //
    // One coalesced notice queue for every download outcome
    // (complete / failed / rate-limited), process-wide: at
    // most one dialog showing and one pending, further
    // outcomes are counted into a summary line instead of
    // stacking dialogs a page can force the user to tap
    // through -- or being silently dropped after a retry
    // budget, as the old per-alert 20x0.5s retry did. A
    // pending notice waits up to 10 minutes for a presenter
    // (sheet/alert/picker up) and is then logged, not lost
    // without a trace. All state is main-thread only.
    private struct DownloadNotice {
        let owner: BrowserWebViewDelegate
        var title: String
        var message: String
        var completeURL: URL?
        var retryHost: String?
    }
    private static var downloadNoticeBusy = false
    private static var currentDownloadNotice: DownloadNotice?
    private static var pendingDownloadNotice: DownloadNotice?
    private static var coalescedDownloadNoticeCount = 0
    private static var downloadNoticeWaitAttempts = 0
    private static var lastDownloadNoticeDismissedAt =
        Date.distantPast

    private func enqueueDownloadNotice(_ notice: DownloadNotice) {
        DispatchQueue.main.async {
            // Exact-duplicate dedupe: the same outcome
            // reported twice (adopt + didFail rate-limit,
            // repeated blob errors) must not queue a second
            // identical dialog or inflate the coalesced
            // summary. Complete notices key on the file
            // URL, so two same-named files still both show.
            let isDuplicate = [Self.currentDownloadNotice,
                               Self.pendingDownloadNotice]
                .compactMap { $0 }
                .contains {
                    $0.title == notice.title
                        && $0.message == notice.message
                        && $0.completeURL == notice.completeURL
                        && $0.retryHost == notice.retryHost
                }
            if isDuplicate { return }
            if Self.downloadNoticeBusy {
                if Self.pendingDownloadNotice == nil {
                    Self.pendingDownloadNotice = notice
                } else {
                    Self.coalescedDownloadNoticeCount += 1
                    // Coalesced complete notice never shows:
                    // release its destination reservation now.
                    if let url = notice.completeURL {
                        DownloadFileStore
                            .releaseReservedDestination(url)
                    }
                }
                return
            }
            Self.downloadNoticeBusy = true
            Self.pendingDownloadNotice = notice
            Self.tryPresentPendingDownloadNotice()
        }
    }

    private static func tryPresentPendingDownloadNotice() {
        guard downloadNoticeBusy,
              let notice = pendingDownloadNotice else { return }
        let presenter = notice.owner.downloadPresenter()
        let tooSoon = Date().timeIntervalSince(
            lastDownloadNoticeDismissedAt
        ) < 1
        guard let presenter, !tooSoon else {
            downloadNoticeWaitAttempts += 1
            if downloadNoticeWaitAttempts > 1200 {
                if let url = notice.completeURL {
                    DownloadFileStore
                        .releaseReservedDestination(url)
                }
                NSLog(
                    "MuseLauncher: dropped download notice after waiting for a presenter (coalesced=%d)",
                    coalescedDownloadNoticeCount
                )
                downloadNoticeBusy = false
                pendingDownloadNotice = nil
                coalescedDownloadNoticeCount = 0
                downloadNoticeWaitAttempts = 0
                return
            }
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.5) {
                tryPresentPendingDownloadNotice()
            }
            return
        }
        pendingDownloadNotice = nil
        currentDownloadNotice = notice
        downloadNoticeWaitAttempts = 0
        notice.owner.presentDownloadNoticeNow(
            notice, presenter: presenter
        )
    }

    /// Called from every notice action: records the
    /// dismissal, folds any coalesced count into the next
    /// notice (or a summary), and releases the queue.
    private func finishDownloadNotice(
        token: ModalPresentationToken
    ) {
        finishModal(token)
        Self.lastDownloadNoticeDismissedAt = Date()
        if let url = Self.currentDownloadNotice?.completeURL {
            DownloadFileStore.releaseReservedDestination(url)
        }
        Self.currentDownloadNotice = nil
        if Self.coalescedDownloadNoticeCount > 0 {
            let count = Self.coalescedDownloadNoticeCount
            Self.coalescedDownloadNoticeCount = 0
            let summary = localized(
                zh: "另有 \(count) 条下载结果提示已合并，请在 Downloads 中确认文件。",
                en: "\(count) more download result(s) were merged; check Downloads to confirm your files."
            )
            if Self.pendingDownloadNotice != nil {
                Self.pendingDownloadNotice?.message +=
                    "\n" + summary
            } else {
                Self.pendingDownloadNotice = DownloadNotice(
                    owner: self,
                    title: localized(
                        zh: "下载提示", en: "Download notice"
                    ),
                    message: summary,
                    completeURL: nil, retryHost: nil
                )
            }
        }
        if Self.pendingDownloadNotice != nil {
            DispatchQueue.main.asyncAfter(deadline: .now() + 1) {
                Self.tryPresentPendingDownloadNotice()
            }
        } else {
            Self.downloadNoticeBusy = false
        }
    }

    private func presentDownloadNoticeNow(
        _ notice: DownloadNotice,
        presenter: UIViewController
    ) {
        let alert = UIAlertController(
            title: notice.title,
            message: notice.message,
            preferredStyle: .alert
        )
        let modalToken = makeModalToken()
        if let url = notice.completeURL {
            // Inline preview + save entries: a downloaded
            // PDF/image used to require leaving for Files
            // just to look at it or keep it in Photos.
            if QLPreviewController.canPreview(url as QLPreviewItem) {
                alert.addAction(UIAlertAction(
                    title: localized(zh: "预览", en: "Preview"),
                    style: .default
                ) { [self] _ in
                    finishDownloadNotice(token: modalToken)
                    presentDownloadPreview(for: url)
                })
            }
            if Self.isImageFile(url) {
                alert.addAction(UIAlertAction(
                    title: localized(
                        zh: "保存到相册", en: "Save to Photos"
                    ),
                    style: .default
                ) { [self] _ in
                    finishDownloadNotice(token: modalToken)
                    saveImageToPhotos(url)
                })
            }
            alert.addAction(UIAlertAction(
                title: localized(
                    zh: "导出到其他位置", en: "Export a copy"
                ),
                style: .default
            ) { [self] _ in
                finishDownloadNotice(token: modalToken)
                presentExportPicker(for: url)
            })
            alert.addAction(UIAlertAction(
                title: localized(
                    zh: "清理旧下载", en: "Clear older downloads"
                ),
                style: .destructive
            ) { [self] _ in
                finishDownloadNotice(token: modalToken)
                clearOlderDownloads(keeping: url)
            })
            alert.addAction(UIAlertAction(
                title: t("ok"), style: .cancel
            ) { [self] _ in
                finishDownloadNotice(token: modalToken)
            })
        } else {
            if let retryHost = notice.retryHost {
                alert.addAction(UIAlertAction(
                    title: localized(zh: "重试", en: "Retry"),
                    style: .default
                ) { [self] _ in
                    finishDownloadNotice(token: modalToken)
                    retryFailedBlobDownload(host: retryHost)
                })
            }
            alert.addAction(UIAlertAction(
                title: t("ok"), style: .default
            ) { [self] _ in
                finishDownloadNotice(token: modalToken)
            })
        }
        presentCountedModal(
            alert, from: presenter, token: modalToken
        ) { [self] in
            // Presentation never landed: put the notice
            // back at the head of the queue instead of
            // leaving the queue busy forever with the
            // outcome silently lost.
            Self.currentDownloadNotice = nil
            if Self.pendingDownloadNotice == nil {
                Self.pendingDownloadNotice = notice
            } else if let url = notice.completeURL {
                DownloadFileStore
                    .releaseReservedDestination(url)
            }
            Self.downloadNoticeWaitAttempts += 1
            if Self.downloadNoticeWaitAttempts > 1200 {
                if let url = Self.pendingDownloadNotice?
                    .completeURL {
                    DownloadFileStore
                        .releaseReservedDestination(url)
                }
                NSLog(
                    "MuseLauncher: dropped download notice after repeated present failures"
                )
                Self.downloadNoticeBusy = false
                Self.pendingDownloadNotice = nil
                Self.coalescedDownloadNoticeCount = 0
                Self.downloadNoticeWaitAttempts = 0
                return
            }
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.5) {
                Self.tryPresentPendingDownloadNotice()
            }
        }
    }

    private static func isImageFile(_ url: URL) -> Bool {
        guard let type = UTType(
            filenameExtension: url.pathExtension
        ) else { return false }
        return type.conforms(to: .image)
    }

    private func presentDownloadPreview(for url: URL, attempt: Int = 0) {
        DispatchQueue.main.async { [self] in
            // File may have been cleared between the notice
            // and this tap: say so instead of a blank
            // preview or silence.
            guard FileManager.default.fileExists(
                atPath: url.path
            ) else {
                presentDownloadAlert(
                    title: t("download_failed"),
                    message: localized(
                        zh: "该文件已不在 Downloads 中，无法预览。",
                        en: "The file is no longer in Downloads and cannot be previewed."
                    )
                )
                return
            }
            guard let presenter = downloadPresenter() else {
                if attempt < 40 {
                    DispatchQueue.main.asyncAfter(
                        deadline: .now() + 0.5
                    ) { [self] in
                        presentDownloadPreview(
                            for: url, attempt: attempt + 1
                        )
                    }
                } else {
                    // Previously silent: the user tapped
                    // Preview and nothing ever happened.
                    presentDownloadAlert(
                        title: t("download_failed"),
                        message: localized(
                            zh: "暂时无法打开预览，文件已保存在 Downloads 中，可从「文件」App 打开。",
                            en: "The preview could not be opened right now; the file is saved in Downloads and available in the Files app."
                        )
                    )
                }
                return
            }
            previewURL = url
            let preview = QLPreviewController()
            preview.dataSource = self
            preview.delegate = self
            let modalToken = makeModalToken()
            previewModalToken = modalToken
            presentCountedModal(
                preview, from: presenter, token: modalToken
            ) { [self] in
                previewURL = nil
                previewModalToken = nil
                presentDownloadAlert(
                    title: t("download_failed"),
                    message: localized(
                        zh: "暂时无法打开预览，文件已保存在 Downloads 中，可从「文件」App 打开。",
                        en: "The preview could not be opened right now; the file is saved in Downloads and available in the Files app."
                    )
                )
            }
        }
    }

    func numberOfPreviewItems(
        in controller: QLPreviewController
    ) -> Int {
        previewURL == nil ? 0 : 1
    }

    func previewController(
        _ controller: QLPreviewController,
        previewItemAt index: Int
    ) -> QLPreviewItem {
        (previewURL ?? URL(fileURLWithPath: "/")) as QLPreviewItem
    }

    func previewControllerDidDismiss(
        _ controller: QLPreviewController
    ) {
        previewURL = nil
        if let previewModalToken {
            finishModal(previewModalToken)
            self.previewModalToken = nil
        }
    }

    private func saveImageToPhotos(_ url: URL) {
        let size = (try? FileManager.default.attributesOfItem(
            atPath: url.path
        )[.size] as? NSNumber)?.int64Value ?? 0
        // Validate from the image header only and hand
        // Photos the original file: decoding the full
        // image here (up to 64 MiB compressed, potentially
        // hundreds of megapixels) spiked memory for no
        // benefit and re-encoded the asset. Pixel bounds
        // reject decompression-bomb dimensions up front.
        guard size > 0, size <= 64 * 1024 * 1024,
              Self.imagePixelBoundsOK(url) else {
            presentDownloadAlert(
                title: t("download_failed"),
                message: localized(
                    zh: "无法读取该图片，未保存到相册；文件仍在 Downloads 中。",
                    en: "The image could not be read and was not saved to Photos; the file is still in Downloads."
                )
            )
            return
        }
        PHPhotoLibrary.requestAuthorization(for: .addOnly) { [self] status in
            guard status == .authorized || status == .limited else {
                presentDownloadAlert(
                    title: t("download_failed"),
                    message: localized(
                        zh: "没有相册写入权限，未保存；文件仍在 Downloads 中。",
                        en: "Photo library access was not granted; the file is still in Downloads."
                    )
                )
                return
            }
            PHPhotoLibrary.shared().performChanges({
                PHAssetChangeRequest
                    .creationRequestForAssetFromImage(
                        atFileURL: url
                    )
            }) { [self] success, _ in
                presentDownloadAlert(
                    title: localized(
                        zh: success ? "已保存到相册" : "保存失败",
                        en: success ? "Saved to Photos" : "Save failed"
                    ),
                    message: success
                        ? url.lastPathComponent
                        : localized(
                            zh: "未能保存到相册；文件仍在 Downloads 中。",
                            en: "Could not save to Photos; the file is still in Downloads."
                        )
                )
            }
        }
    }

    /// Download-complete dialog: the file is already saved in
    /// Documents/Downloads; from here the user can export a copy
    /// elsewhere, clear out older downloads (the only cleanup
    /// entry point -- Downloads otherwise grows forever), or
    /// just dismiss.
    private func presentDownloadComplete(for url: URL) {
        enqueueDownloadNotice(DownloadNotice(
            owner: self,
            title: localized(zh: "下载完成", en: "Download complete"),
            message: localized(
                zh: "\(url.lastPathComponent)\n已保存到「文件 → 我的 iPhone → Muse Launcher → Downloads」。",
                en: "\(url.lastPathComponent)\nSaved to Files > On My iPhone > Muse Launcher > Downloads."
            ),
            completeURL: url, retryHost: nil
        ))
    }

    /// Deletes every Downloads file except the one just saved
    /// and any destination an in-flight download has reserved.
    /// Runs off the main thread; reports how many were removed.
    private func clearOlderDownloads(keeping keptURL: URL) {
        // Destructive and irreversible: confirm with the
        // actual count first instead of deleting on the
        // same tap that dismissed the completion notice.
        DispatchQueue.global(qos: .userInitiated).async { [self] in
            let count = DownloadFileStore.countDownloads(
                except: keptURL
            )
            DispatchQueue.main.async { [self] in
                guard count > 0 else {
                    presentDownloadAlert(
                        title: localized(
                            zh: "清理完成", en: "Cleanup complete"
                        ),
                        message: localized(
                            zh: "没有可清理的旧下载文件。",
                            en: "There are no older downloads to clear."
                        )
                    )
                    return
                }
                guard let presenter = downloadPresenter() else {
                    presentDownloadAlert(
                        title: t("download_failed"),
                        message: localized(
                            zh: "暂时无法打开清理确认，旧下载文件未删除。",
                            en: "The cleanup confirmation could not be opened right now; no older downloads were deleted."
                        )
                    )
                    return
                }
                let alert = UIAlertController(
                    title: localized(
                        zh: "清理旧下载？", en: "Clear older downloads?"
                    ),
                    message: localized(
                        zh: "将删除 Downloads 中的 \(count) 个旧文件（刚下载的文件保留），此操作无法撤销。",
                        en: "This deletes \(count) older file(s) in Downloads (the file you just downloaded is kept). This cannot be undone."
                    ),
                    preferredStyle: .alert
                )
                let modalToken = makeModalToken()
                alert.addAction(UIAlertAction(
                    title: t("cancel"), style: .cancel
                ) { [self] _ in
                    finishModal(modalToken)
                })
                alert.addAction(UIAlertAction(
                    title: localized(zh: "删除", en: "Delete"),
                    style: .destructive
                ) { [self] _ in
                    finishModal(modalToken)
                    performClearOlderDownloads(keeping: keptURL)
                })
                presentCountedModal(
                    alert, from: presenter, token: modalToken
                ) { [self] in
                    presentDownloadAlert(
                        title: t("download_failed"),
                        message: localized(
                            zh: "暂时无法打开清理确认，旧下载文件未删除。",
                            en: "The cleanup confirmation could not be opened right now; no older downloads were deleted."
                        )
                    )
                }
            }
        }
    }

    private func performClearOlderDownloads(keeping keptURL: URL) {
        DispatchQueue.global(qos: .userInitiated).async { [self] in
            let removed = DownloadFileStore.clearDownloads(except: keptURL)
            // UIKit presentation must be on the main thread;
            // the background queue only deletes files.
            DispatchQueue.main.async { [self] in
                presentDownloadAlert(
                    title: localized(zh: "清理完成", en: "Cleanup complete"),
                    message: localized(
                        zh: "已删除 \(removed) 个旧下载文件，刚下载的文件已保留。",
                        en: "Removed \(removed) older download(s); the file you just downloaded was kept."
                    )
                )
            }
        }
    }

    /// The file already lives in Documents/Downloads (visible in
    /// Files > On My iPhone > Muse Launcher > Downloads via
    /// UIFileSharingEnabled); the export picker additionally
    /// lets the user copy it into any local folder they pick.
    /// asCopy keeps the Downloads original if they cancel or
    /// pick another folder. Retries while another alert or
    /// picker is up; if no presenter ever frees up the user
    /// is told the Downloads copy stands, instead of the
    /// export silently never appearing.
    private func presentExportPicker(for url: URL, attempt: Int = 0) {
        // Strong capture: the delegate may have been dropped by
        // the store (eviction) with only the download keeping it
        // alive; it must survive until the picker is up.
        DispatchQueue.main.async { [self] in
            guard let presenter = downloadPresenter() else {
                if attempt < 40 {
                    DispatchQueue.main.asyncAfter(deadline: .now() + 0.5) {
                        [self] in
                        presentExportPicker(for: url, attempt: attempt + 1)
                    }
                } else {
                    presentDownloadAlert(
                        title: t("download_failed"),
                        message: localized(
                            zh: "暂时无法打开导出选择器，文件已保存在 Downloads 中，可从「文件」App 取用。",
                            en: "The export picker could not be opened right now; the file is saved in Downloads and available in the Files app."
                        )
                    )
                }
                return
            }
            let picker = UIDocumentPickerViewController(
                forExporting: [url],
                asCopy: true
            )
            picker.delegate = self
            picker.shouldShowFileExtensions = true
            if let popover = picker.popoverPresentationController {
                popover.sourceView = presenter.view
                popover.sourceRect = CGRect(
                    x: presenter.view.bounds.midX,
                    y: presenter.view.bounds.midY,
                    width: 1,
                    height: 1
                )
                popover.permittedArrowDirections = []
            }
            let modalToken = makeModalToken()
            exportModalToken = modalToken
            presentCountedModal(
                picker, from: presenter, token: modalToken
            ) { [self] in
                exportModalToken = nil
                if attempt < 40 {
                    DispatchQueue.main.asyncAfter(
                        deadline: .now() + 0.5
                    ) { [self] in
                        presentExportPicker(
                            for: url, attempt: attempt + 1
                        )
                    }
                } else {
                    presentDownloadAlert(
                        title: t("download_failed"),
                        message: localized(
                            zh: "暂时无法打开导出选择器，文件已保存在 Downloads 中，可从「文件」App 取用。",
                            en: "The export picker could not be opened right now; the file is saved in Downloads and available in the Files app."
                        )
                    )
                }
            }
        }
    }

    func documentPickerWasCancelled(
        _ controller: UIDocumentPickerViewController
    ) {
        if let exportModalToken {
            finishModal(exportModalToken)
            self.exportModalToken = nil
        }
    }

    func documentPicker(
        _ controller: UIDocumentPickerViewController,
        didPickDocumentsAt urls: [URL]
    ) {
        if let exportModalToken {
            finishModal(exportModalToken)
            self.exportModalToken = nil
        }
    }

    /// Header-only image validation for save-to-Photos:
    /// a real image type with sane pixel dimensions
    /// (<= 200 MP, each side <= 65535), read via ImageIO
    /// properties without decoding a single pixel row.
    private static func imagePixelBoundsOK(_ url: URL) -> Bool {
        guard let source = CGImageSourceCreateWithURL(
            url as CFURL, nil
        ), CGImageSourceGetCount(source) > 0,
              let properties = CGImageSourceCopyPropertiesAtIndex(
                  source, 0, nil
              ) as NSDictionary?,
              let width = (properties.object(
                  forKey: kCGImagePropertyPixelWidth
              ) as? NSNumber)?.int64Value,
              let height = (properties.object(
                  forKey: kCGImagePropertyPixelHeight
              ) as? NSNumber)?.int64Value,
              width > 0, height > 0,
              width <= 65_535, height <= 65_535,
              width * height <= 200_000_000 else {
            return false
        }
        return true
    }

    private func presentDownloadAlert(
        title: String,
        message: String,
        retryHost: String? = nil
    ) {
        enqueueDownloadNotice(DownloadNotice(
            owner: self, title: title, message: message,
            completeURL: nil, retryHost: retryHost
        ))
    }

    /// Topmost controller that can actually present: never stack
    /// onto a JS alert or another document picker, and never
    /// present from a controller mid-transition.
    private func downloadPresenter() -> UIViewController? {
        guard let top = topViewController(),
              !(top is UIAlertController),
              !(top is UIDocumentPickerViewController),
              !top.isBeingPresented, !top.isBeingDismissed else {
            return nil
        }
        return top
    }

    private func topViewController(
        from sourceWebView: WKWebView? = nil
    ) -> UIViewController? {
        // The downloading account may be hidden/evicted, so its
        // web view has no window; fall back to the key window
        // instead of silently dropping the picker/alert after
        // the retry window. JS panels pass their web view and
        // stay bound to its window.
        let keyWindow = sourceWebView == nil
            ? UIApplication.shared.connectedScenes
                .compactMap { $0 as? UIWindowScene }
                .flatMap { $0.windows }
                .first { $0.isKeyWindow }
            : nil
        guard var topViewController =
            (sourceWebView ?? webView)?.window?.rootViewController
            ?? keyWindow?.rootViewController else {
            return nil
        }
        while let presentedViewController = topViewController.presentedViewController {
            topViewController = presentedViewController
        }
        return topViewController
    }
}

/// Where downloaded files land: Documents/Downloads, exposed in
/// the Files app (On My iPhone > Muse Launcher > Downloads)
/// because UIFileSharingEnabled is on. Filenames come from the
/// server / page and are untrusted: sanitize against path
/// traversal and uniquify instead of overwriting.
enum DownloadFileStore {
    /// Set once the Downloads directory has been marked
    /// excluded from backup this launch. Guarded by its
    /// own lock: downloadsDirectory is called with
    /// reservationLock already held (reserve path), so
    /// reusing that lock here would deadlock.
    private static let backupExclusionLock = NSLock()
    private static var backupExclusionApplied = false

    static func downloadsDirectory() -> URL? {
        guard let documents = FileManager.default.urls(
            for: .documentDirectory,
            in: .userDomainMask
        ).first else {
            return nil
        }
        let directory = documents.appendingPathComponent(
            "Downloads",
            isDirectory: true
        )
        do {
            try FileManager.default.createDirectory(
                at: directory,
                withIntermediateDirectories: true
            )
        } catch {
            return nil
        }
        // Downloaded files are re-obtainable copies, not
        // user documents: keep them (potentially hundreds
        // of MiB) out of iCloud/device backups.
        backupExclusionLock.lock()
        let needsExclusion = !backupExclusionApplied
        if needsExclusion { backupExclusionApplied = true }
        backupExclusionLock.unlock()
        if needsExclusion {
            var values = URLResourceValues()
            values.isExcludedFromBackup = true
            var mutableDirectory = directory
            try? mutableDirectory.setResourceValues(values)
        }
        return directory
    }

    /// Best-effort fsync of a finished download and its
    /// directory, so "download complete" does not precede
    /// durability across a crash/power loss.
    static func syncFileAndDirectory(_ url: URL) {
        if let handle = try? FileHandle(forUpdating: url) {
            try? handle.synchronize()
            try? handle.close()
        }
        syncDirectory(url)
    }

    static func syncDirectory(_ fileURL: URL) {
        let directory = fileURL.deletingLastPathComponent()
        let fd = open(directory.path, O_RDONLY)
        if fd >= 0 {
            fsync(fd)
            close(fd)
        }
    }

    /// Collision key for a destination: APFS is
    /// case-insensitive and normalization-insensitive, so
    /// "File.txt", "FILE.txt" and the NFD spelling of
    /// "café.txt" are the same file. Reservations keyed
    /// by exact URL let two in-flight downloads reserve
    /// case variants of one name and overwrite each
    /// other when the second file materialised.
    private static func reservationKey(for url: URL) -> String {
        url.standardizedFileURL.path
            .precomposedStringWithCanonicalMapping
            .lowercased()
    }

    private static func nameKey(_ name: String) -> String {
        name.precomposedStringWithCanonicalMapping.lowercased()
    }

    /// Destinations handed to in-flight downloads, shared by
    /// every account's delegate. A per-delegate set let two
    /// accounts downloading the same filename concurrently pick
    /// the same not-yet-existing path and overwrite each other.
    /// Picking and reserving happen under one lock, so the
    /// claim is atomic; callers release on finish/failure (or
    /// once the file exists on disk, for blob transfers).
    /// Keyed by reservationKey (case/normalization-folded).
    private static let reservationLock = NSLock()
    private static var reservedDestinations: Set<String> = []

    static func reserveUniqueDestination(
        suggestedFilename: String,
        mimeType: String?
    ) -> URL? {
        reservationLock.lock()
        defer { reservationLock.unlock() }
        guard let destination = uniqueDestination(
            suggestedFilename: suggestedFilename,
            mimeType: mimeType,
            avoiding: reservedDestinations
        ) else {
            return nil
        }
        reservedDestinations.insert(
            reservationKey(for: destination)
        )
        return destination
    }

    static func releaseReservedDestination(_ url: URL) {
        reservationLock.lock()
        defer { reservationLock.unlock() }
        reservedDestinations.remove(reservationKey(for: url))
    }

    /// How many files clearDownloads would remove, for the
    /// confirmation prompt. Call off the main thread.
    static func countDownloads(except keptURL: URL) -> Int {
        guard let directory = downloadsDirectory(),
              let entries = try? FileManager.default
                .contentsOfDirectory(
                    at: directory,
                    includingPropertiesForKeys: [.isRegularFileKey]
                ) else {
            return 0
        }
        let keptKey = reservationKey(for: keptURL)
        reservationLock.lock()
        let reserved = reservedDestinations
        reservationLock.unlock()
        return entries.filter { entry in
            let key = reservationKey(for: entry)
            guard key != keptKey,
                  !reserved.contains(key) else {
                return false
            }
            return (try? entry.resourceValues(
                forKeys: [.isRegularFileKey]
            ).isRegularFile) ?? false
        }.count
    }

    /// Removes every regular file in Downloads except
    /// `keptURL` and destinations reserved by in-flight
    /// downloads (their partial files must not vanish
    /// mid-write). Returns how many files were removed.
    /// Call off the main thread.
    static func clearDownloads(except keptURL: URL) -> Int {
        guard let directory = downloadsDirectory() else { return 0 }
        guard let entries = try? FileManager.default.contentsOfDirectory(
            at: directory,
            includingPropertiesForKeys: [.isRegularFileKey]
        ) else {
            return 0
        }
        // Compare folded keys: the same file can be spelled
        // via /var vs /private/var or a case variant, and a
        // miss would delete the file the user just saved.
        let keptKey = reservationKey(for: keptURL)
        var removed = 0
        for entry in entries
        where reservationKey(for: entry) != keptKey {
            let isRegular = (try? entry.resourceValues(
                forKeys: [.isRegularFileKey]
            ).isRegularFile) ?? false
            guard isRegular else { continue }
            // Re-check the reservation under the lock right
            // before deleting, and delete while holding it:
            // a download that reserved this path after the
            // directory listing (blob move / server write in
            // flight) must not have its file vanish mid-write.
            reservationLock.lock()
            let isReserved = reservedDestinations.contains(
                reservationKey(for: entry)
            )
            let didRemove = !isReserved
                && (try? FileManager.default.removeItem(
                    at: entry
                )) != nil
            reservationLock.unlock()
            if didRemove { removed += 1 }
        }
        return removed
    }

    private static func uniqueDestination(
        suggestedFilename: String,
        mimeType: String?,
        avoiding reserved: Set<String>
    ) -> URL? {
        guard let directory = downloadsDirectory() else { return nil }
        let fileName = sanitizedFileName(suggestedFilename, mimeType: mimeType)
        let name = (fileName as NSString).deletingPathExtension
        let ext = (fileName as NSString).pathExtension
        // Existing entries folded the same way, so a case
        // or normalization variant already on disk is
        // avoided even where fileExists would miss it.
        let existingKeys = Set(
            ((try? FileManager.default.contentsOfDirectory(
                atPath: directory.path
            )) ?? []).map { nameKey($0) }
        )
        var candidate = directory.appendingPathComponent(fileName)
        var candidateName = fileName
        var counter = 2
        while existingKeys.contains(nameKey(candidateName))
            || reserved.contains(reservationKey(for: candidate))
            || FileManager.default.fileExists(
                atPath: candidate.path
            ) {
            // Counter keeps counting past 999 instead of
            // switching to an unreadable UUID name in
            // Downloads / share sheets.
            candidateName = ext.isEmpty
                ? "\(name) (\(counter))"
                : "\(name) (\(counter)).\(ext)"
            candidate = directory
                .appendingPathComponent(candidateName)
            counter += 1
            if counter > 99_999 { return nil }
        }
        return candidate
    }

    static func sanitizedFileName(_ raw: String, mimeType: String?) -> String {
        // Keep only the last path component (both separators), so
        // "../../etc/passwd" or "a\b.txt" can never escape
        // Downloads. ":" renders as "/" in Files, so fold it too.
        var name = raw.replacingOccurrences(of: "\\", with: "/")
        name = (name as NSString).lastPathComponent
        name = name.replacingOccurrences(of: ":", with: "-")
        // Strip controls plus bidi embedding/override/
        // isolate and invisible format characters: a name
        // like "report\u{202E}fdp.exe" renders as
        // "reportexe.pdf" in Files (extension spoofing),
        // and zero-width/BOM characters make same-looking
        // names distinct. ZWJ/ZWNJ are kept (emoji and
        // Persian/Arabic shaping need them).
        let bidiAndInvisible: Set<Unicode.Scalar> = [
            "\u{061C}", "\u{200B}", "\u{200E}", "\u{200F}",
            "\u{202A}", "\u{202B}", "\u{202C}", "\u{202D}",
            "\u{202E}", "\u{2066}", "\u{2067}", "\u{2068}",
            "\u{2069}", "\u{FEFF}",
        ]
        name = String(name.unicodeScalars.filter {
            !CharacterSet.controlCharacters.contains($0)
                && !bidiAndInvisible.contains($0)
        })
        // No hidden files, no "." / "..", no leading or
        // trailing space/dot: trailing dots/spaces are
        // stripped by Windows and some share targets,
        // which would silently rename the file (and can
        // turn "file.txt." into a different extension).
        while name.hasPrefix(".") || name.hasPrefix(" ") {
            name.removeFirst()
        }
        while name.hasSuffix(".") || name.hasSuffix(" ") {
            name.removeLast()
        }
        name = name.trimmingCharacters(in: .whitespaces)
        if name.isEmpty {
            name = "download"
        }
        // Windows device names cannot be created/shared to
        // Windows targets; suffix them.
        let windowsReserved: Set<String> = [
            "CON", "PRN", "AUX", "NUL",
            "COM1", "COM2", "COM3", "COM4", "COM5",
            "COM6", "COM7", "COM8", "COM9",
            "LPT1", "LPT2", "LPT3", "LPT4", "LPT5",
            "LPT6", "LPT7", "LPT8", "LPT9",
        ]
        let baseName = (name as NSString).deletingPathExtension
        if windowsReserved.contains(baseName.uppercased()) {
            let ext = (name as NSString).pathExtension
            name = ext.isEmpty
                ? baseName + "_"
                : baseName + "_." + ext
        }
        // Extensionless names get one from the MIME type so Files
        // can open them (blob downloads often arrive nameless).
        // A generic placeholder extension (.bin/.tmp/...) is
        // replaced by the MIME extension for the same reason;
        // a real extension is never rewritten on the say-so
        // of an untrusted MIME type.
        let genericExtensions: Set<String> = [
            "bin", "tmp", "temp", "download", "part", "partial",
        ]
        let currentExtension = (name as NSString).pathExtension
        if currentExtension.isEmpty
            || genericExtensions.contains(
                currentExtension.lowercased()
            ),
           let mimeType, mimeType != "application/octet-stream",
           let ext = UTType(mimeType: mimeType)?.preferredFilenameExtension {
            let stem = currentExtension.isEmpty
                ? name
                : (name as NSString).deletingPathExtension
            name = stem + ".\(ext)"
        }
        // Cap length in UTF-8 bytes, not characters: the
        // filesystem limit is 255 bytes, and 180 CJK characters
        // are 540 bytes. 180 bytes leaves room for the
        // uniquifier's " (99999)" suffix. The extension is
        // kept intact unless it alone is absurd, in which
        // case it is byte-truncated too.
        let maxBytes = 180
        if name.utf8.count > maxBytes {
            var ext = (name as NSString).pathExtension
            let base = (name as NSString).deletingPathExtension
            if ext.utf8.count > 32 {
                ext = truncatedToUTF8Bytes(ext, maxBytes: 32)
            }
            let suffix = ext.isEmpty ? "" : ".\(ext)"
            let baseBudget = max(1, maxBytes - suffix.utf8.count)
            var truncatedBase = truncatedToUTF8Bytes(base, maxBytes: baseBudget)
            while truncatedBase.hasSuffix(" ") || truncatedBase.hasSuffix(".") {
                truncatedBase.removeLast()
            }
            if truncatedBase.isEmpty {
                truncatedBase = "download"
            }
            name = truncatedBase + suffix
        }
        return name
    }

    /// Longest prefix fitting `maxBytes` of UTF-8, cut only on
    /// grapheme boundaries so no scalar is split.
    private static func truncatedToUTF8Bytes(
        _ string: String,
        maxBytes: Int
    ) -> String {
        var result = ""
        var bytes = 0
        for character in string {
            let characterBytes = String(character).utf8.count
            if bytes + characterBytes > maxBytes { break }
            result.append(character)
            bytes += characterBytes
        }
        return result
    }
}
