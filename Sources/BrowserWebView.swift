import ImageIO
import SwiftUI
import UIKit
import UniformTypeIdentifiers
import WebKit

struct BrowserWebView: UIViewRepresentable {
    let webView: WKWebView
    var isActive: Bool = true

    // The representable vends a container, never the WKWebView
    // itself: WebViewStore rebuilds an account's web view in
    // place (blocked retry, eviction) and removes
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

    override func layoutSubviews() {
        super.layoutSubviews()
        // Report the real container size (66) so the next
        // cold/prewarmed page is created at shown size,
        // not full-screen height. Cheap: a size compare
        // in the store, no publishing.
        if bounds.width > 0, bounds.height > 0 {
            let size = bounds.size
            MainActor.assumeIsolated {
                WebViewStore.noteContainerSize(size)
            }
        }
    }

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
            if webView.superview !== self {
                webView.translatesAutoresizingMaskIntoConstraints = false
                addSubview(webView)
                // Pin to the container's edges, not its safe
                // area: the web view must keep receiving the
                // same safe-area insets it got when SwiftUI
                // hosted it directly.
                NSLayoutConstraint.activate([
                    webView.leadingAnchor.constraint(equalTo: leadingAnchor),
                    webView.trailingAnchor.constraint(equalTo: trailingAnchor),
                    webView.topAnchor.constraint(equalTo: topAnchor),
                    webView.bottomAnchor.constraint(equalTo: bottomAnchor)
                ])
            }
            hostedWebView = webView
            backgroundColor = webView.backgroundColor
            // Freshly hosted page never held the keyboard, so
            // set visibility directly without resigning input.
            webView.isHidden = !isActive
        } else if webView.isHidden == isActive {
            // Hidden web views stop compositing and cannot hold
            // first responder; instance/state preserved by
            // WebViewStore.
            webView.isHidden = !isActive
            if !isActive {
                webView.resignTextInputIfNeeded()
                // Hidden pages keep JS (probes/workflow) but must
                // not keep decoding media invisibly.
                webView.pauseAllMediaPlayback(completionHandler: nil)
            }
        }
        // Mirror visibility on the container so an inactive
        // account's page is out of compositing and hit-testing
        // even between instance swaps.
        if isHidden == isActive {
            isHidden = !isActive
        }
    }

    func unhost() {
        // Detach only if the page is still ours: on an identity
        // change SwiftUI may host the same instance in the new
        // container before dismantling this one, and yanking it
        // back out would blank the visible page. The instance
        // itself stays alive in WebViewStore for reuse.
        if let hostedWebView, hostedWebView.superview === self {
            // Leaving the tree (account switch: only the
            // selected page is mounted) must end the input
            // session and stop media exactly like the old
            // hidden-page path did -- a detached page must
            // never keep the keyboard's input context or keep
            // decoding audio/video invisibly.
            hostedWebView.resignTextInputIfNeeded()
            hostedWebView.pauseAllMediaPlayback(
                completionHandler: nil
            )
            hostedWebView.removeFromSuperview()
        }
        hostedWebView = nil
    }
}

final class BrowserWebViewDelegate: NSObject, WKNavigationDelegate, WKUIDelegate,
    WKDownloadDelegate, WKScriptMessageHandler {
    private let accountID: UUID
    private let onStateChange: (UUID, BrowserNavigationState) -> Void
    private let onFinish: (UUID, URL?) -> Void
    private var observations: [NSKeyValueObservation] = []
    private weak var webView: WKWebView?
    private weak var refreshControl: UIRefreshControl?
    private var terminationCount = 0
    /// Start of the current termination counting window,
    /// anchored at the FIRST termination in the window and
    /// never slid forward by later ones. The old sliding
    /// "60 s since the last termination" reset let a page
    /// that crashed, recovered, and crashed again just over
    /// a minute later auto-reload forever without ever
    /// reaching the overlay; a fixed window from the first
    /// termination caps auto-reloads per window instead.
    private var terminationWindowStartedAt: Date?
    /// True between a WebContent termination (or manual recovery)
    /// and the next finish/failure, so failures during recovery
    /// re-show the recovery overlay instead of a black page.
    private var awaitingRecovery = false
    /// Bounds awaitingRecovery: a recovery reload that
    /// never commits (wedged WebContent, load that never
    /// answers) otherwise left a black page with no
    /// overlay and no way out but killing the app. Armed
    /// when the recovery load is initiated (automatic
    /// reload or manual recovery), cancelled by didCommit
    /// / finish / recovery failure / detach; on expiry
    /// the overlay shows (a late finish still clears it
    /// via WebViewStore.handlePageFinished).
    private var recoveryWatchdogWorkItem: DispatchWorkItem?
    /// Pending backoff reload; cancelled and replaced on
    /// every repeat termination so reloads are
    /// single-flight (two terminations 0.4 s apart used
    /// to schedule two reloads 0.5 s and 1 s out).
    private var recoveryWorkItem: DispatchWorkItem?
    /// Last non-nil main-frame URL seen on the main thread.
    /// `webView.url` can be nil after a WebContent process
    /// termination; falling back to this keeps recovery on
    /// the conversation the user was reading instead of home.
    private var lastKnownURL: URL?
    private var lastState: BrowserNavigationState?
    private var lastPublishAt = Date.distantPast
    private var pendingPublish: DispatchWorkItem?
    /// Called only when automatic recovery is exhausted or a
    /// recovery load fails — not on every termination, so the
    /// overlay never covers a page that is reloading fine.
    var onTerminated: ((UUID) -> Void)?
    /// P2-2: task-board status push from the probe script
    /// (accountID, snapshot JSON). Set by WebViewStore.
    var onTaskBoardEvent: ((UUID, String) -> Void)?
    /// Mirrors WebViewStore.loadBlockedReasons for this account
    /// (fail-closed cookie cleanup). While true, no
    /// recovery path here may navigate: reloading or loading
    /// home would defeat the block. Kept in sync
    /// by the store, which owns the reason.
    var loadBlocked = false
    /// Last main-frame failure as "domain/code"; cleared on
    /// provisional start and finish. Published via state so
    /// the overlay can show it instead of a blank page.
    private var loadError: String?
    /// App language for download alerts; kept in sync by the store.
    var languageMode: LanguageMode = .system
    /// Single-flight gate for native image previews:
    /// repeated taps must not stack fetches/viewers.
    private var imagePreviewInFlight = false

    // MARK: - Download state

    /// Script-message name the injected blob/data download hook
    /// posts to (see InjectedScripts.downloadHookScript).
    static let downloadMessageHandlerName = "mlDownload"
    static let taskBoardMessageHandlerName = "mlTaskBoard"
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
    /// Concurrent WKDownloads per account. Subframe attachment
    /// responses are accepted (hidden-iframe / form-target
    /// exports are a normal download flow), so this cap -- with
    /// the size cap and the stall watchdog -- is the hard bound
    /// against a page flooding the disk with drive-by files.
    private static let maxConcurrentServerDownloads = 4
    /// Terminal download dialogs (complete / failure / export
    /// picker) retry presentation for this many 0.5 s ticks
    /// (60 s) while another alert or picker is up. 20 ticks
    /// (10 s) lost the dialog whenever the user was reading a
    /// JS panel or a prior download alert: the file was saved
    /// (or not) with no visible outcome -- the "spinner, then
    /// nothing" failure.
    private static let maxDownloadPresentationAttempts = 120

    /// Lock-protected KVO dispatch throttle (KVO fires off
    /// the main thread; the delegate's state is main-only).
    private final class DownloadProgressThrottle:
        @unchecked Sendable
    {
        private let lock = NSLock()
        private var lastDispatchAt = Date.distantPast
        private var lastCompleted: Int64 = 0
        private var capDispatched = false

        func shouldDispatch(completed: Int64, cap: Int64) -> Bool {
            lock.lock()
            defer { lock.unlock() }
            let isFirstByte = lastCompleted == 0 && completed > 0
            let overCap = completed > cap && !capDispatched
            let now = Date()
            guard isFirstByte || overCap
                    || now.timeIntervalSince(lastDispatchAt) >= 0.25
            else {
                return false
            }
            if overCap { capDispatched = true }
            lastCompleted = max(lastCompleted, completed)
            lastDispatchAt = now
            return true
        }
    }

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
        /// Rejected by the concurrency cap in adopt() (the
        /// decision-time checks raced); didFail reports the
        /// busy message instead of swallowing the cancel.
        var concurrencyRejected = false
        var httpStatusCode: Int?
        var progressObservation: NSKeyValueObservation?
        /// Watchdog state: last time received bytes advanced.
        /// A WKDownload whose connection stalls otherwise hangs
        /// forever -- self-retained, destination reserved,
        /// partial file on disk, no alert ever.
        var lastProgressAt = Date()
        var lastCompletedUnitCount: Int64 = 0
        var watchdogWorkItem: DispatchWorkItem?
        var timedOut = false
        /// Set once we cancel this download ourselves (size
        /// cap, concurrency cap, stall watchdog) or refuse it
        /// a destination: the stall watchdog must not then
        /// re-cancel it and overwrite the real reason with
        /// timedOut, and the terminal cleanup below is armed
        /// exactly once.
        var cancelRequested = false
        /// Fires 30 s after our cancellation if WebKit never
        /// delivers didFail/didFinish: force-runs the normal
        /// failure path so the concurrency slot, destination
        /// reservation and self-retain are released instead
        /// of being held for the process lifetime (the 240 s
        /// retain watchdog re-armed forever while an entry
        /// stayed in activeDownloads).
        var terminalCleanupWorkItem: DispatchWorkItem?
    }
    /// Grace period for WebKit to report a cancellation we
    /// initiated before the entry is force-cleaned.
    private static let downloadCancelCleanupTimeout:
        TimeInterval = 30
    /// No received-byte progress for this long = stalled.
    /// Adaptive (67) for slow cellular links: before the
    /// first byte the server may still be generating the
    /// file and the radio may be waking / renegotiating, so
    /// that window is 180 s; once bytes are flowing, 90 s
    /// with zero new bytes is a dead connection, not a slow
    /// one (the old flat 60 s cancelled healthy cellular
    /// downloads whose throughput merely paused). Both stay
    /// finite so a hung download never spins forever.
    private static let downloadFirstByteTimeout: TimeInterval = 180
    private static let downloadStallTimeout: TimeInterval = 90
    /// Retained until finish/failure so the download and its
    /// chosen destination outlive the navigation that spawned it.
    private var activeDownloads: [ObjectIdentifier: ActiveDownload] = [:]
    /// Downloads the 30 s terminal cleanup already
    /// force-failed, kept (strongly, capped) so a late
    /// WebKit callback for the same object is recognised
    /// and ignored instead of alerting twice or being
    /// re-adopted with a fresh destination. Strong
    /// retention also prevents address reuse from making a
    /// later, unrelated download alias a tombstone.
    private var forceCleanedDownloads:
        [ObjectIdentifier: WKDownload] = [:]

    private func isForceCleaned(_ download: WKDownload) -> Bool {
        forceCleanedDownloads[ObjectIdentifier(download)]
            === download
    }
    /// Blob transfers in flight OR finished external blobs
    /// awaiting the user's download confirmation.
    /// WKDownloads are tracked separately in
    /// activeDownloads and kept alive by
    /// downloadSelfRetain, so this deliberately does not
    /// cover them -- handleEnterBackground may still
    /// release a prewarm page with an active WKDownload.
    var hasActiveBlobTransfers: Bool {
        !blobTransfers.isEmpty
            || pendingExternalBlobConfirms > 0
    }
    /// WKDownload.delegate is weak and WebViewStore drops this
    /// delegate on eviction/rebuild; self-retain while a download
    /// is in flight so finish/failure (picker, partial cleanup)
    /// still runs. Cleared when the last download ends.
    private var downloadSelfRetain: BrowserWebViewDelegate?
    private var downloadRetainTimeoutWorkItem: DispatchWorkItem?

    /// Arm the self-retain with a hard timeout. The retain is
    /// taken BEFORE startDownload (whose completion may never
    /// fire if the page/process dies) and in adopt(); without
    /// a bound, a download that never adopts/finishes/fails
    /// retained this delegate (and its web view references)
    /// for the process lifetime. The watchdog cancels any
    /// adopted download within first-byte/stall windows, so
    /// 240s only ever fires for a never-adopted retain or a
    /// download whose terminal callback never arrived; it
    /// clears only when no download is active.
    private func armDownloadSelfRetain() {
        downloadSelfRetain = self
        downloadRetainTimeoutWorkItem?.cancel()
        let work = DispatchWorkItem { [weak self] in
            guard let self else { return }
            self.downloadRetainTimeoutWorkItem = nil
            if self.activeDownloads.isEmpty {
                self.downloadSelfRetain = nil
            } else {
                // Still active past every watchdog window:
                // re-arm once more rather than dropping the
                // retain under a live download.
                self.armDownloadSelfRetain()
            }
        }
        downloadRetainTimeoutWorkItem = work
        DispatchQueue.main.asyncAfter(
            deadline: .now() + 240, execute: work
        )
    }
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
        let sourceHost: String?
        var receivedSize: Int64 = 0
        var nextSeq = 0
        var lastActivity = Date()
        var writeFailed = false

        init(
            fileHandle: FileHandle,
            tempURL: URL,
            fileName: String,
            mimeType: String,
            expectedSize: Int64?,
            isExternal: Bool,
            sourceHost: String?
        ) {
            self.fileHandle = fileHandle
            self.tempURL = tempURL
            self.fileName = fileName
            self.mimeType = mimeType
            self.expectedSize = expectedSize
            self.isExternal = isExternal
            self.sourceHost = sourceHost
        }
    }
    private var blobTransfers: [String: BlobTransfer] = [:]
    /// External blobs whose bytes are complete and sitting
    /// in a temp file awaiting native confirmation. They
    /// still occupy the external concurrency slot (and one
    /// of the two total slots): finishBlobTransfer removes
    /// the transfer from blobTransfers before confirming,
    /// so without this count a second external transfer
    /// passed the concurrency check, consumed a
    /// 3-per-minute start, and was then silently discarded
    /// when its confirmation found the first alert up.
    /// Incremented on the main thread in finishBlobTransfer,
    /// decremented exactly once on every terminal path
    /// (write failure, confirm, cancel, timeout, queue-full
    /// or presentation failure -- all funnel through the
    /// confirmation completion).
    private var pendingExternalBlobConfirms = 0

    /// One queued non-Muse download confirmation. Blob
    /// confirmations and WKDownload (server download)
    /// confirmations share this serial queue: only one
    /// confirmation alert is ever presented at a time, the
    /// rest wait their turn instead of being silently
    /// refused because another alert occupied the presenter.
    private struct DownloadConfirmRequest {
        let host: String?
        let fileName: String?
        let deadline: Date
        let completion: (Bool) -> Void
    }
    private struct ActiveDownloadConfirm {
        let id: UUID
        let request: DownloadConfirmRequest
        var alert: UIAlertController?
        var timeoutWorkItem: DispatchWorkItem?
    }
    private var downloadConfirmQueue: [DownloadConfirmRequest] = []
    private var activeDownloadConfirm: ActiveDownloadConfirm?
    /// F-03: set when the page is torn down (detach/deinit).
    /// A confirmation enqueued after teardown -- including
    /// one whose DispatchQueue.main.async hop in
    /// confirmNonMuseDownload lands after detach -- is
    /// refused immediately instead of presenting an alert
    /// for a destroyed page or parking its decision handler
    /// until the 60s timeout. The delegate is never
    /// re-attached after detach (removeWebView discards it),
    /// so this latch never needs clearing.
    private var downloadConfirmsAborted = false
    /// Queued + active confirmations cap: a page firing
    /// drive-by downloads must not queue unbounded alerts
    /// (each retains its temp file / decision handler).
    /// Excess requests are refused with a visible busy
    /// alert, never silently.
    private static let maxPendingDownloadConfirms = 4
    /// A confirmation (queued or presented) that is not
    /// answered within this window is refused, its alert
    /// dismissed and its temp file / decision handler
    /// released, with a visible busy alert. Bounds the
    /// self-retain a pending confirmation holds.
    private static let downloadConfirmTimeout: TimeInterval = 60
    /// Self-retain while a blob transfer is in flight, like
    /// downloadSelfRetain: eviction/rebuild dropping this
    /// delegate must not silently delete a nearly-complete
    /// transfer. Cleared when the last transfer ends; a stale
    /// timer (see beginBlobTransfer) bounds the retain.
    private var blobSelfRetain: BrowserWebViewDelegate?
    /// Last blob-failure alert time. An external page posting
    /// fabricated error messages must not be able to stack
    /// failure alerts faster than the user can dismiss them;
    /// muse.ai is exempt (see shouldPresentBlobAlert) so a
    /// real download failure there is never swallowed.
    private var lastBlobErrorAlertAt = Date.distantPast
    /// Same 3 s gate for blocked/busy server-download alerts
    /// (subframe auto-download, unsupported scheme, popup,
    /// concurrency cap): external pages are throttled,
    /// muse.ai is not.
    private var lastBlockedDownloadAlertAt = Date.distantPast
    /// Download alert/complete presentations queued or
    /// retrying (68 audit P3): capped so a page firing
    /// fabricated failures cannot queue minutes of dialogs
    /// behind the 60s presentation retry.
    private var pendingDownloadPresentations = 0
    private static let maxPendingDownloadPresentations = 5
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

    /// Blocked/busy download alert with the reason-specific
    /// message. External hosts are throttled to one per 3 s
    /// (a page auto-firing blocked downloads must not stack
    /// dialogs); muse.ai always shows, so a download the user
    /// actually tapped there never fails silently. `host` is
    /// the acting page (source frame / current page), never
    /// the download target: an external page pointing blocked
    /// downloads at a muse.ai URL must stay throttled.
    private func presentBlockedDownloadAlert(
        message: String,
        host: String?
    ) {
        if !URLPolicy.isMuseHost(host) {
            let now = Date()
            guard now.timeIntervalSince(
                lastBlockedDownloadAlertAt
            ) >= 3 else { return }
            lastBlockedDownloadAlertAt = now
        }
        presentDownloadAlert(
            title: t("download_failed"),
            message: message
        )
    }

    /// Decision-time concurrency check for server downloads.
    /// Returns true (and shows the busy alert) when the cap is
    /// already reached, so the caller cancels instead of
    /// starting a WKDownload that adopt() would only reject.
    /// adopt() re-checks as the race-proof backstop.
    private func rejectIfServerDownloadsFull(host: String?) -> Bool {
        guard activeDownloads.count
            >= Self.maxConcurrentServerDownloads else {
            return false
        }
        presentBlockedDownloadAlert(
            message: t("download_busy"), host: host
        )
        return true
    }

    /// Non-Muse download starts (drive-by bound, 56 P2-10):
    /// at most 3 per rolling minute per account page, on top
    /// of concurrency/size caps. Muse host exempt.
    private var nonMuseDownloadStarts: [Date] = []

    private func admitNonMuseDownload(host: String?) -> Bool {
        if URLPolicy.isMuseHost(host) { return true }
        let now = Date()
        nonMuseDownloadStarts = nonMuseDownloadStarts.filter {
            now.timeIntervalSince($0) < 60
        }
        guard nonMuseDownloadStarts.count < 3 else {
            presentBlockedDownloadAlert(
                message: t("download_busy"), host: host
            )
            return false
        }
        nonMuseDownloadStarts.append(now)
        return true
    }

    /// Confirmation for a non-Muse download with no user
    /// gesture (script/subframe drive-by), and for external
    /// blob downloads before their temp file lands in
    /// Downloads. Requests are serialised through
    /// downloadConfirmQueue (shared by both paths): a
    /// second confirmation waits for the first instead of
    /// being silently refused because an alert already
    /// occupies the presenter. Completion is always called
    /// exactly once -- confirm, cancel, queue-full,
    /// presentation failure after retries, or the
    /// downloadConfirmTimeout deadline -- and every refusal
    /// except an explicit user cancel shows a visible busy
    /// alert, so a download is never dropped silently.
    private func confirmNonMuseDownload(
        host: String?,
        fileName: String? = nil,
        completion: @escaping (Bool) -> Void
    ) {
        // Confirmation-wait interval (queue + presentation +
        // user decision). The wrapped completion is the
        // exactly-once funnel for every terminal path, so
        // the interval always ends exactly once. No payload.
        let metricKey = "downloadConfirm:\(UUID().uuidString)"
        AppMetrics.begin("DownloadConfirmWait", key: metricKey)
        let wrappedCompletion: (Bool) -> Void = { confirmed in
            AppMetrics.end("DownloadConfirmWait", key: metricKey)
            completion(confirmed)
        }
        DispatchQueue.main.async { [self] in
            // F-03: teardown may have beaten this hop; the
            // abort sweep could not see a request that had
            // not queued yet.
            guard !downloadConfirmsAborted else {
                wrappedCompletion(false)
                return
            }
            let pending = downloadConfirmQueue.count
                + (activeDownloadConfirm == nil ? 0 : 1)
            guard pending
                    < Self.maxPendingDownloadConfirms else {
                wrappedCompletion(false)
                presentBlockedDownloadAlert(
                    message: t("download_busy"), host: host
                )
                return
            }
            downloadConfirmQueue.append(DownloadConfirmRequest(
                host: host,
                fileName: fileName,
                deadline: Date().addingTimeInterval(
                    Self.downloadConfirmTimeout
                ),
                completion: wrappedCompletion
            ))
            pumpDownloadConfirmQueue()
        }
    }

    /// Presents the next queued confirmation, if none is
    /// active. The active request's timeout is armed here;
    /// a queued request whose deadline already passed while
    /// waiting is refused (visibly) by the attempt below
    /// instead of presenting a stale alert.
    private func pumpDownloadConfirmQueue() {
        guard activeDownloadConfirm == nil,
              !downloadConfirmQueue.isEmpty else { return }
        let request = downloadConfirmQueue.removeFirst()
        let id = UUID()
        let remaining = request.deadline.timeIntervalSinceNow
        let timeout = DispatchWorkItem { [weak self] in
            guard let self,
                  self.activeDownloadConfirm?.id == id else {
                return
            }
            // Unanswered for the full window: dismiss the
            // alert (if up) and refuse, so the temp file /
            // decision handler / self-retain are released
            // instead of leaking for the process lifetime.
            self.activeDownloadConfirm?.alert?
                .dismiss(animated: true)
            self.finishDownloadConfirm(
                id: id, value: false, showBusyNotice: true
            )
        }
        activeDownloadConfirm = ActiveDownloadConfirm(
            id: id, request: request,
            alert: nil, timeoutWorkItem: timeout
        )
        DispatchQueue.main.asyncAfter(
            deadline: .now() + max(0, remaining),
            execute: timeout
        )
        attemptPresentDownloadConfirm(id: id)
    }

    private func attemptPresentDownloadConfirm(id: UUID) {
        guard let active = activeDownloadConfirm,
              active.id == id else { return }
        let request = active.request
        guard Date() < request.deadline else {
            finishDownloadConfirm(
                id: id, value: false, showBusyNotice: true
            )
            return
        }
        guard let presenter = downloadPresenter(),
              presenter.presentedViewController == nil,
              presenter.view.window != nil,
              !presenter.isBeingPresented,
              !presenter.isBeingDismissed else {
            // Another alert/picker (possibly another
            // account's confirmation) occupies the presenter:
            // wait and retry until the deadline instead of
            // the old immediate silent refusal.
            DispatchQueue.main.asyncAfter(
                deadline: .now() + 0.5
            ) { [weak self] in
                self?.attemptPresentDownloadConfirm(id: id)
            }
            return
        }
        let host = request.host
        let fileName = request.fileName
        let alert = UIAlertController(
            title: localized(
                zh: "下载文件？", en: "Download file?"
            ),
            message: localized(
                zh: "\(host ?? "") 想要下载文件\(fileName.map { "「\($0)」" } ?? "")到本机。",
                en: "\(host ?? "") wants to download \(fileName ?? "a file") to this device."
            ),
            preferredStyle: .alert
        )
        alert.addAction(UIAlertAction(
            title: t("cancel"), style: .cancel
        ) { [weak self] _ in
            self?.finishDownloadConfirm(
                id: id, value: false, showBusyNotice: false
            )
        })
        alert.addAction(UIAlertAction(
            title: localized(zh: "下载", en: "Download"),
            style: .default
        ) { [weak self] _ in
            self?.finishDownloadConfirm(
                id: id, value: true, showBusyNotice: false
            )
        })
        activeDownloadConfirm?.alert = alert
        presenter.present(alert, animated: true) {
            [weak self, weak alert] in
            // UIKit silently dropped the presentation
            // (presenter mid-transition / not in a window):
            // retry until the deadline rather than refusing
            // silently. The id + identity checks keep a
            // fast user answer (alert already dismissed,
            // request finished) from re-presenting.
            guard let self, let alert,
                  alert.presentingViewController == nil,
                  self.activeDownloadConfirm?.id == id,
                  self.activeDownloadConfirm?.alert === alert
            else { return }
            self.activeDownloadConfirm?.alert = nil
            DispatchQueue.main.asyncAfter(
                deadline: .now() + 0.5
            ) { [weak self] in
                self?.attemptPresentDownloadConfirm(id: id)
            }
        }
        // Hard fallback: if the present completion never
        // fires and the alert never actually presented,
        // retry the same way (bounded by the deadline).
        DispatchQueue.main.asyncAfter(
            deadline: .now() + 1.5
        ) { [weak self, weak alert] in
            guard let self, let alert,
                  alert.presentingViewController == nil,
                  self.activeDownloadConfirm?.id == id,
                  self.activeDownloadConfirm?.alert === alert
            else { return }
            self.activeDownloadConfirm?.alert = nil
            self.attemptPresentDownloadConfirm(id: id)
        }
    }

    /// Exactly-once resolution of the active confirmation:
    /// the id check makes user tap vs timeout vs dropped
    /// presentation resolve once, releases the timeout and
    /// the queue slot, then presents the next request.
    private func finishDownloadConfirm(
        id: UUID, value: Bool, showBusyNotice: Bool
    ) {
        guard let active = activeDownloadConfirm,
              active.id == id else { return }
        active.timeoutWorkItem?.cancel()
        activeDownloadConfirm = nil
        active.request.completion(value)
        if showBusyNotice {
            presentBlockedDownloadAlert(
                message: t("download_busy"),
                host: active.request.host
            )
        }
        pumpDownloadConfirmQueue()
    }

    /// F-03: resolve every pending confirmation exactly
    /// once when the page is destroyed (switch/rebuild,
    /// eviction, memory-warning shed, background release,
    /// account deletion). Without this, the active and
    /// queued completions never fired: WKDownload decision
    /// handlers hung, the DownloadConfirmWait metric
    /// interval leaked, temp blob files and the delegate
    /// self-retain (the queue's completions capture self)
    /// were held until the 60s timeout -- and the presented
    /// alert's buttons, capturing [weak self], silently
    /// dropped the user's tap. State is cleared BEFORE any
    /// completion runs, so a completion that releases the
    /// last retain (deinit re-entering here) or re-enters
    /// the queue sees an empty, latched queue and each
    /// request still resolves exactly once. Refusal is
    /// silent (no busy alert): the page is gone, and the
    /// gate path short-circuits on `confirmed == false`
    /// without consuming rate-limit budget.
    /// `dismissAlerts` is false from deinit, which must not
    /// touch UIKit.
    private func abortPendingDownloadConfirms(
        dismissAlerts: Bool
    ) {
        downloadConfirmsAborted = true
        let active = activeDownloadConfirm
        let queued = downloadConfirmQueue
        activeDownloadConfirm = nil
        downloadConfirmQueue = []
        active?.timeoutWorkItem?.cancel()
        if dismissAlerts {
            active?.alert?.dismiss(animated: true)
        }
        if let active {
            active.request.completion(false)
        }
        for request in queued {
            request.completion(false)
        }
    }

    /// Unified non-Muse download gate (68 audit P2): every
    /// server-download path -- navigation action, navigation
    /// response, http-upgrade startDownload, popup
    /// startDownload -- goes through the same confirm (when
    /// no user gesture / subframe) + rolling rate limit.
    /// Muse host and gestured main-frame downloads pass
    /// straight to the rate limit, as before.
    private func gateNonMuseDownload(
        host: String?,
        needsConfirm: Bool,
        completion: @escaping (Bool) -> Void
    ) {
        if needsConfirm, !URLPolicy.isMuseHost(host) {
            confirmNonMuseDownload(host: host) {
                [self] confirmed in
                completion(
                    confirmed && admitNonMuseDownload(host: host)
                )
            }
        } else {
            completion(admitNonMuseDownload(host: host))
        }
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
        // F-03 backstop (detach is the usual path; the
        // queue's completions retain self, so reaching
        // deinit with requests pending means that cycle was
        // already broken elsewhere). No UIKit from deinit.
        abortPendingDownloadConfirms(dismissAlerts: false)
        observations.forEach { $0.invalidate() }
        pendingPublish?.cancel()
        recoveryWorkItem?.cancel()
        recoveryWatchdogWorkItem?.cancel()
        downloadRetainTimeoutWorkItem?.cancel()
        for download in activeDownloads.values {
            download.progressObservation?.invalidate()
            download.watchdogWorkItem?.cancel()
            download.terminalCleanupWorkItem?.cancel()
            // Partial file + process-wide destination
            // reservation must not outlive the delegate
            // (release is lock-guarded, safe off-main).
            if let destination = download.destinationURL {
                DownloadFileStore.releaseReservedDestination(
                    destination
                )
                try? FileManager.default.removeItem(
                    at: destination
                )
            }
        }
        // Close/delete behind any queued chunk writes, never
        // concurrently with them.
        for transfer in blobTransfers.values {
            blobWriteQueue.async {
                try? transfer.fileHandle.close()
                try? FileManager.default.removeItem(at: transfer.tempURL)
            }
        }
    }

    func attach(to webView: WKWebView) {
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

    /// Tears down everything attach() armed, for
    /// WebViewStore.removeWebView: a trailing throttled
    /// publish must not fire for the removed page, KVO must
    /// stop observing it now instead of at deinit (the
    /// delegate can outlive teardown while a download
    /// self-retains it), and a pending recovery reload must
    /// not navigate a page that is being destroyed (the
    /// backoff closure re-checks awaitingRecovery). An
    /// in-flight transfer still finishes through its
    /// self-retain, but a not-yet-answered download
    /// confirmation is refused now (F-03): its alert
    /// belongs to the destroyed page.
    func detach() {
        abortPendingDownloadConfirms(dismissAlerts: true)
        pendingPublish?.cancel()
        pendingPublish = nil
        observations.forEach { $0.invalidate() }
        observations = []
        awaitingRecovery = false
        // The page is being destroyed: a watchdog firing
        // afterwards would re-insert this account into the
        // store's terminated set for a web view that no
        // longer exists, and a pending backoff reload
        // must not navigate it.
        cancelRecoveryWork()
    }

    @objc private func handleRefresh(_ sender: UIRefreshControl) {
        guard let webView, !loadBlocked else {
            sender.endRefreshing()
            return
        }
        webView.reload()
    }

    /// Set on didCommit, cleared on provisional start; fed
    /// into BrowserNavigationState.hasCommitted.
    private var hasCommittedNavigation = false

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
        var state = BrowserNavigationState(
            canGoBack: webView.canGoBack,
            canGoForward: webView.canGoForward,
            isLoading: webView.isLoading,
            progress: webView.estimatedProgress,
            currentURL: webView.url,
            hasCommitted: hasCommittedNavigation,
            loadError: loadError
        )
        // https only: about:blank/blob/data must not overwrite
        // the good session URL recovery falls back to.
        if let url = state.currentURL,
           url.scheme?.lowercased() == "https" {
            lastKnownURL = url
        }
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
           last.canGoForward == state.canGoForward,
           last.hasCommitted == state.hasCommitted,
           last.loadError == state.loadError {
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

    /// Non-web schemes a user tap may hand to the system.
    /// Everything else (app-specific schemes, shortcuts,
    /// settings deep links, ...) is refused: a page must not
    /// be able to drive another app just because the user
    /// tapped a link whose real destination was disguised.
    private static let externalSchemes: Set<String> = [
        "tel", "mailto", "sms", "facetime", "facetime-audio",
    ]

    private static func isMainFrameAction(
        _ navigationAction: WKNavigationAction
    ) -> Bool {
        navigationAction.targetFrame?.isMainFrame ?? true
    }

    private static func isUserGestureAction(
        _ navigationAction: WKNavigationAction
    ) -> Bool {
        navigationAction.navigationType == .linkActivated
            || navigationAction.navigationType == .formSubmitted
    }

    /// Explicit download intent (a[download]) only on a user
    /// gesture or in the main frame: a subframe must never
    /// auto-download without the user tapping it. Server
    /// attachment responses are a different path -- see the
    /// response policy, which accepts subframes too.
    private static func downloadAllowed(
        _ navigationAction: WKNavigationAction
    ) -> Bool {
        isUserGestureAction(navigationAction)
            || isMainFrameAction(navigationAction)
    }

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
            // blocked (pending-cookie cleanup) no navigation
            // may proceed — not a link tap, not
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
                    presentBlockedDownloadAlert(
                        message: t("download_blocked"),
                        host: navigationAction.sourceFrame
                            .request.url?.host ?? url.host
                    )
                }
            }
            return
        }
        if scheme == "http" {
            // ATS grants no cleartext exception and URLPolicy
            // no longer lists http as in-app, so policy and
            // ATS agree: upgrade to https in place (same web
            // view and data store preserved) instead of
            // allowing a load ATS then blocks, or handing the
            // link to Safari and dropping account isolation.
            handleCleartextHTTP(navigationAction, in: webView)
            decisionHandler(.cancel)
        } else if navigationAction.shouldPerformDownload,
           ["https", "blob", "data"].contains(scheme),
           Self.downloadAllowed(navigationAction) {
            // Explicit download intent (a[download] / context-menu
            // download). WKDownload fetches through this web
            // view's own data store, so the account cookies
            // apply exactly as for the page; never fetch
            // the URL natively. blob:/data: a[download] clicks
            // are intercepted earlier by the injected hook
            // (muse.ai always, external https main frames on
            // a user gesture), so reaching here with those
            // schemes means a subframe, a cross-origin blob, or
            // a gesture-less programmatic navigation -- let
            // WebKit try, and surface its failure if it cannot.
            let sourceHost = navigationAction.sourceFrame
                .request.url?.host ?? url.host
            if rejectIfServerDownloadsFull(host: sourceHost) {
                decisionHandler(.cancel)
            } else {
                gateNonMuseDownload(
                    host: sourceHost,
                    needsConfirm: !Self.isUserGestureAction(
                        navigationAction
                    )
                ) { allowed in
                    decisionHandler(allowed ? .download : .cancel)
                }
            }
        } else if navigationAction.shouldPerformDownload {
            // Subframe auto-download (no user gesture, not the
            // main frame) or a download scheme we never serve.
            // Name the actual reason: download_blocked blames
            // cookies, which sent users chasing the wrong fix.
            decisionHandler(.cancel)
            presentBlockedDownloadAlert(
                message: ["https", "blob", "data"].contains(scheme)
                    ? t("download_blocked_subframe")
                    : t("download_unsupported_scheme"),
                host: navigationAction.sourceFrame
                    .request.url?.host ?? url.host
            )
        } else if ["data", "blob"].contains(scheme),
           Self.isMainFrameAction(navigationAction),
           navigationAction.navigationType == .linkActivated {
            // Tapping an attached/selected image preview:
            // the page opens its blob:/data: image in the
            // main frame. Loading it here would replace the
            // chat, and the old plain cancel made the tap
            // do nothing at all (68, ke: selected image
            // cannot be previewed). Present the image in a
            // native viewer instead; the chat stays put.
            // Only a real link tap reaches here -- script
            // navigations to blob:/data: stay cancelled
            // below, and a[download] was handled above.
            decisionHandler(.cancel)
            presentImagePreview(url: url, in: webView)
        } else if scheme == "javascript"
            || (["data", "blob"].contains(scheme)
                && Self.isMainFrameAction(navigationAction))
            || (scheme == "about"
                && Self.isMainFrameAction(navigationAction)
                && !Self.isSafeWhileLoadBlocked(url)) {
            // Main-frame data:/blob:/about: navigation replaces
            // the chat with attacker-controlled content (and
            // javascript: runs in the current page's context);
            // none of them is a legitimate main-frame load.
            // Subframe data:/blob: embeds still work, and
            // a[download] was handled above.
            decisionHandler(.cancel)
        } else if URLPolicy.inAppSchemes.contains(scheme) {
            // Same-page navigation stays in-app even to external sites;
            // the return bar appears for non-Muse, non-auth pages.
            decisionHandler(.allow)
        } else if navigationAction.navigationType == .linkActivated,
                  Self.externalSchemes.contains(scheme) {
            // Only a real user tap may hand a whitelisted
            // non-web scheme (tel:/mailto:/sms:/facetime:) to
            // the system. A page redirect/script must never
            // auto-open an external app -- that escapes this
            // account's data-store isolation without the user
            // choosing it -- and arbitrary app schemes are
            // refused even on a tap.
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
    /// (same data store, so cookies apply); main-frame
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
                presentBlockedDownloadAlert(
                    message: t("download_unsupported_scheme"),
                    host: navigationAction.sourceFrame
                        .request.url?.host
                )
            }
            return
        }
        var request = navigationAction.request
        request.url = upgraded
        if navigationAction.shouldPerformDownload {
            guard Self.downloadAllowed(navigationAction) else {
                presentBlockedDownloadAlert(
                    message: t("download_blocked_subframe"),
                    host: navigationAction.sourceFrame
                        .request.url?.host ?? url.host
                )
                return
            }
            let sourceHost = navigationAction.sourceFrame
                .request.url?.host ?? url.host
            guard !rejectIfServerDownloadsFull(
                host: sourceHost
            ) else {
                return
            }
            // Same confirm + rate limit as the https paths
            // (68 P2): the http upgrade used to start the
            // download with neither.
            gateNonMuseDownload(
                host: sourceHost,
                needsConfirm: !Self.isUserGestureAction(
                    navigationAction
                )
            ) { [self] allowed in
                guard allowed, !loadBlocked else { return }
                armDownloadSelfRetain()
                webView.startDownload(using: request) {
                    [weak self] download in
                    self?.adopt(download)
                }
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
                presentBlockedDownloadAlert(
                    message: t("download_cleartext_blocked"),
                    host: webView.url?.host ?? response.url?.host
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
            // started (async cookie cleanup failure).
            // Cancelling at response time keeps the page
            // from committing and running script; downloads get
            // the same visible failure as the action policy.
            decisionHandler(.cancel)
            if !navigationResponse.canShowMIMEType || Self.isAttachment(response) {
                presentBlockedDownloadAlert(
                    message: t("download_blocked"),
                    host: webView.url?.host ?? response.url?.host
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
            // Main frame and subframe alike: a hidden iframe
            // or a form targeted at an iframe returning an
            // attachment is the standard export flow on many
            // sites, and killing every subframe attachment
            // silently lost those downloads (the page spinner
            // turned, no file ever arrived). The drive-by
            // bound is native instead: at most
            // maxConcurrentServerDownloads in flight, the
            // 512 MB cap, and the 60 s stall watchdog.
            // Gate host is the stricter of source page and
            // download target (69 audit P2-9): a Muse page
            // attachment-redirecting to an external host
            // (or an external page pointing at muse.ai)
            // must not inherit the Muse exemption from
            // whichever side happens to be Muse. Main-frame
            // attachments confirm too -- a server-driven
            // attachment navigation is not proof of a user
            // gesture (script/redirect can drive it); the
            // gate still exempts Muse->Muse outright.
            let sourceHost = webView.url?.host
            let targetHost = response.url?.host
            let pageHost = URLPolicy.isMuseHost(sourceHost)
                && URLPolicy.isMuseHost(targetHost)
                ? sourceHost
                : (URLPolicy.isMuseHost(sourceHost)
                    ? targetHost : sourceHost)
            if rejectIfServerDownloadsFull(host: pageHost) {
                decisionHandler(.cancel)
            } else {
                gateNonMuseDownload(
                    host: pageHost,
                    needsConfirm: true
                ) { allowed in
                    decisionHandler(allowed ? .download : .cancel)
                }
            }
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

    private func adopt(_ download: WKDownload) {
        download.delegate = self
        // Force-cleaned after our cancel: a late didBecome /
        // startDownload completion must not resurrect it
        // into a fresh slot. Keep the delegate so the real
        // terminal callback still lands and is ignored.
        guard !isForceCleaned(download) else {
            download.cancel { _ in }
            return
        }
        armDownloadSelfRetain()
        // Idempotent: startDownload's completion and a
        // didBecome can both reach here for one download;
        // re-adopting would reset the destination, the
        // reportable-failure flags and the watchdog clock.
        guard activeDownloads[ObjectIdentifier(download)] == nil else {
            return
        }
        var active = ActiveDownload(
            download: download,
            destinationURL: nil
        )
        // Concurrency backstop: decision-time checks can race
        // (several subframe responses deciding before any
        // didBecome registers), so the cap is enforced again
        // here, where registration is serial on the main
        // thread. Flagged, then cancelled below once the
        // entry exists for didFail to read.
        active.concurrencyRejected = activeDownloads.count
            >= Self.maxConcurrentServerDownloads
        // Streaming size-cap enforcement for responses that
        // declare no length (chunked): cancel as soon as received
        // bytes pass the cap instead of filling the disk and
        // only noticing at finish. The flag makes didFail report
        // the cap rather than swallow our own cancellation.
        // Throttle BEFORE hopping to main: KVO can fire per
        // chunk on a background queue, and every fire used to
        // enqueue a main-actor block even though the stamp
        // itself is 1s-throttled. First byte and size-cap
        // crossing always pass immediately.
        let progressThrottle = DownloadProgressThrottle()
        active.progressObservation = download.progress.observe(
            \.completedUnitCount,
            options: [.new]
        ) { [weak self, weak download] progress, _ in
            let completed = progress.completedUnitCount
            guard progressThrottle.shouldDispatch(
                completed: completed,
                cap: Self.maxServerDownloadSize
            ) else { return }
            DispatchQueue.main.async { [weak self, weak download] in
                guard let self, let download,
                      var current = self.activeDownloads[
                          ObjectIdentifier(download)
                      ] else { return }
                // Activity stamp for the stall watchdog. Only
                // a byte increase is progress: the old
                // condition's `|| lastCompletedUnitCount == 0`
                // (&& binds tighter than ||) re-stamped on
                // every KVO fire while completed stayed 0, so
                // a download that never received a byte never
                // looked stalled and spun forever. The stamp
                // itself is throttled to 1 s (KVO can fire per
                // chunk); lastCompletedUnitCount always tracks
                // the high-water mark.
                if completed > current.lastCompletedUnitCount {
                    // First byte (67): shrink the watchdog from
                    // the 180 s first-byte window to the 90 s
                    // stall window now, instead of letting the
                    // already-armed 180 s timer be the first
                    // chance to notice a later stall. Also
                    // covers resumed downloads, whose first KVO
                    // fire reports the resumed byte count.
                    let isFirstByte =
                        current.lastCompletedUnitCount == 0
                    current.lastCompletedUnitCount = completed
                    let now = Date()
                    if now.timeIntervalSince(
                        current.lastProgressAt
                    ) >= 1 {
                        current.lastProgressAt = now
                    }
                    self.activeDownloads[
                        ObjectIdentifier(download)
                    ] = current
                    if isFirstByte {
                        self.scheduleDownloadWatchdog(
                            for: download
                        )
                    }
                }
                guard completed > Self.maxServerDownloadSize,
                      !current.exceededSizeCap else { return }
                current.exceededSizeCap = true
                self.activeDownloads[ObjectIdentifier(download)] = current
                self.cancelDownload(download)
            }
        }
        activeDownloads[ObjectIdentifier(download)] = active
        scheduleDownloadWatchdog(for: download)
        if active.concurrencyRejected {
            cancelDownload(download)
        }
    }

    /// Stall watchdog: re-arms itself while the download is
    /// making progress; cancels (flagged, so didFail reports
    /// it) after the first-byte / stall window with no new
    /// bytes (see downloadFirstByteTimeout).
    private func scheduleDownloadWatchdog(for download: WKDownload) {
        let key = ObjectIdentifier(download)
        activeDownloads[key]?.watchdogWorkItem?.cancel()
        // Already cancelled by us: the 30 s terminal cleanup
        // owns this entry now. Re-arming the stall watchdog
        // (a late first-byte KVO fire does exactly that)
        // would let it stamp timedOut over the real cancel
        // reason before didFail reads the flags.
        guard activeDownloads[key]?.cancelRequested != true
        else { return }
        let work = DispatchWorkItem { [weak self, weak download] in
            guard let self, let download,
                  var current = self.activeDownloads[key],
                  !current.cancelRequested else {
                return
            }
            let stalledFor = Date().timeIntervalSince(
                current.lastProgressAt
            )
            let window = current.lastCompletedUnitCount == 0
                ? Self.downloadFirstByteTimeout
                : Self.downloadStallTimeout
            if stalledFor >= window {
                current.timedOut = true
                self.activeDownloads[key] = current
                self.cancelDownload(download)
            } else {
                self.scheduleDownloadWatchdog(for: download)
            }
        }
        activeDownloads[key]?.watchdogWorkItem = work
        // Fire when the stall window actually expires, not on
        // a fixed poll: progress just before it re-armed for
        // another full poll and the cancel landed up to
        // ~2x the timeout after the last byte. The window is
        // the first-byte one until any byte has landed.
        let entry = activeDownloads[key]
        let lastProgressAt = entry?.lastProgressAt ?? Date()
        let window = (entry?.lastCompletedUnitCount ?? 0) == 0
            ? Self.downloadFirstByteTimeout
            : Self.downloadStallTimeout
        let remaining = window
            - Date().timeIntervalSince(lastProgressAt)
        DispatchQueue.main.asyncAfter(
            deadline: .now() + min(window, max(0.5, remaining)),
            execute: work
        )
    }

    /// Cancel a download we decided to stop, arming the
    /// terminal cleanup first: WKDownload.cancel's
    /// completion (discarded here) and the delegate's
    /// didFail are both WebKit-delivered, and a wedged
    /// download process may deliver neither -- the entry
    /// then held its concurrency slot, destination
    /// reservation and the delegate self-retain forever.
    private func cancelDownload(_ download: WKDownload) {
        scheduleDownloadTerminalCleanup(for: download)
        download.cancel { _ in }
    }

    /// Arm the 30 s terminal cleanup for a download whose
    /// end we have already decided (our cancel, or a nil
    /// destination in decideDestination, which cancels it
    /// just the same). Idempotent: the first arming wins,
    /// so a second cancel cannot push the deadline out.
    /// If didFail/didFinish arrives in time it cancels this
    /// work item and runs the normal terminal path; if not,
    /// the work item runs that same path synthetically with
    /// NSURLErrorCancelled, so slot / reservation / partial
    /// file / self-retain release and the user-facing alert
    /// (per the flags already stamped on the entry) happen
    /// exactly as if WebKit had reported the cancellation.
    /// A real terminal callback landing after the forced
    /// cleanup finds no entry and is ignored (see
    /// downloadDidFinish / didFail), so nothing alerts twice.
    private func scheduleDownloadTerminalCleanup(
        for download: WKDownload
    ) {
        let key = ObjectIdentifier(download)
        guard var current = activeDownloads[key],
              current.terminalCleanupWorkItem == nil else {
            return
        }
        current.cancelRequested = true
        // Strong self, weak download: the entry in
        // activeDownloads retains the download until this
        // fires, and the self-retain cycle through the
        // stored work item is bounded by the same 30 s --
        // the terminal callback cancels the work item, and
        // the work item itself breaks the cycle by firing.
        // A weak self could dealloc first (retain dropped
        // while another download finished) and the cleanup
        // -- the whole point -- would never run.
        let work = DispatchWorkItem { [weak download] in
            guard let download,
                  self.activeDownloads[key] != nil else {
                return
            }
            // Cap tombstones at 32; eviction order is
            // arbitrary (Dictionary order), which is fine --
            // an evicted tombstone's late callback just
            // falls back to the generic path.
            if self.forceCleanedDownloads.count >= 32,
               let evicted = self.forceCleanedDownloads.keys
                   .first(where: { $0 != key }) {
                self.forceCleanedDownloads.removeValue(
                    forKey: evicted
                )
            }
            self.forceCleanedDownloads[key] = download
            self.download(
                download,
                didFailWithError: NSError(
                    domain: NSURLErrorDomain,
                    code: NSURLErrorCancelled
                ),
                resumeData: nil
            )
        }
        current.terminalCleanupWorkItem = work
        activeDownloads[key] = current
        DispatchQueue.main.asyncAfter(
            deadline: .now()
                + Self.downloadCancelCleanupTimeout,
            execute: work
        )
    }

    private func releaseDownloadSelfRetainIfIdle() {
        if activeDownloads.isEmpty {
            downloadSelfRetain = nil
            downloadRetainTimeoutWorkItem?.cancel()
            downloadRetainTimeoutWorkItem = nil
        }
    }

    // MARK: - WKDownloadDelegate

    func download(
        _ download: WKDownload,
        decideDestinationUsing response: URLResponse,
        suggestedFilename: String,
        completionHandler: @escaping (URL?) -> Void
    ) {
        // Late destination request for a force-cleaned
        // download: no destination, no resurrection.
        guard !isForceCleaned(download) else {
            completionHandler(nil)
            return
        }
        if activeDownloads[ObjectIdentifier(download)] == nil {
            adopt(download)
        }
        // Over the concurrency cap: no destination, no bytes
        // saved; didFail shows the busy message.
        if activeDownloads[ObjectIdentifier(download)]?
            .concurrencyRejected == true {
            scheduleDownloadTerminalCleanup(for: download)
            completionHandler(nil)
            return
        }
        // Declared-length pre-check: reject an over-cap file
        // before a single byte lands. Flagged so didFail shows
        // the cap message instead of swallowing the cancellation.
        // Error bodies are not files: a 401/403/404/500
        // attachment (or login page) saved under the target
        // name looks like a corrupt download. Reject before
        // reserving a destination; flagged so didFail reports
        // the status instead of swallowing the cancellation.
        if let http = response as? HTTPURLResponse,
           http.statusCode >= 400 {
            activeDownloads[ObjectIdentifier(download)]?.httpStatusCode =
                http.statusCode
            scheduleDownloadTerminalCleanup(for: download)
            completionHandler(nil)
            return
        }
        if response.expectedContentLength > Self.maxServerDownloadSize {
            activeDownloads[ObjectIdentifier(download)]?.exceededSizeCap = true
            scheduleDownloadTerminalCleanup(for: download)
            completionHandler(nil)
            return
        }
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
            activeDownloads[ObjectIdentifier(download)]?.destinationFailed = true
            scheduleDownloadTerminalCleanup(for: download)
        }
        completionHandler(destination)
    }

    func downloadDidFinish(_ download: WKDownload) {
        let context = activeDownloads.removeValue(
            forKey: ObjectIdentifier(download)
        )
        // No entry + tombstone: late callback for a
        // download the 30 s terminal cleanup already
        // force-failed. The user was already told; a second
        // "missing file" alert would be a lie. (No entry and
        // no tombstone keeps the old generic-alert path for
        // a download that somehow finished unadopted.)
        if context == nil, isForceCleaned(download) {
            forceCleanedDownloads.removeValue(
                forKey: ObjectIdentifier(download)
            )
            return
        }
        context?.progressObservation?.invalidate()
        context?.watchdogWorkItem?.cancel()
        context?.terminalCleanupWorkItem?.cancel()
        releaseDownloadSelfRetainIfIdle()
        if context?.concurrencyRejected == true {
            // Cancel raced a finish; it was still rejected
            // for the cap, not a missing file.
            presentBlockedDownloadAlert(
                message: t("download_busy"),
                host: webView?.url?.host
                    ?? download.originalRequest?.url?.host
            )
            return
        }
        if let destination = context?.destinationURL {
            DownloadFileStore.releaseReservedDestination(destination)
            if FileManager.default.fileExists(atPath: destination.path) {
                // Final backstop for the cap (e.g. progress KVO
                // coalesced past it): never keep an over-cap file.
                let size = (try? FileManager.default.attributesOfItem(
                    atPath: destination.path
                )[.size] as? NSNumber)?.int64Value ?? 0
                if size > Self.maxServerDownloadSize {
                    try? FileManager.default.removeItem(at: destination)
                    presentDownloadAlert(
                        title: t("download_failed"),
                        message: serverDownloadTooLargeMessage
                    )
                    return
                }
                presentDownloadComplete(for: destination)
                return
            }
        }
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
        // No entry + tombstone: late callback for a
        // download the 30 s terminal cleanup already
        // force-failed through this very method (see
        // downloadDidFinish). No tombstone keeps the old
        // generic-alert path for an unadopted failure.
        if context == nil, isForceCleaned(download) {
            forceCleanedDownloads.removeValue(
                forKey: ObjectIdentifier(download)
            )
            return
        }
        context?.progressObservation?.invalidate()
        context?.watchdogWorkItem?.cancel()
        context?.terminalCleanupWorkItem?.cancel()
        releaseDownloadSelfRetainIfIdle()
        var fileName = download.originalRequest?.url?.lastPathComponent ?? ""
        if let destination = context?.destinationURL {
            DownloadFileStore.releaseReservedDestination(destination)
            fileName = destination.lastPathComponent
            // Remove the partial at our destination: it is a
            // corrupt file in Downloads either way. This does
            // not invalidate resumeData (67) -- that blob
            // references WebKit/CFNetwork's own temporary file,
            // not this destination -- so the failure alert can
            // still offer resumeDownload(fromResumeData:),
            // whose decideDestination reserves a fresh path
            // (the reservation above is already released, so
            // it normally re-takes this same name). If the
            // resume itself fails, didFail fires again and the
            // alert reappears; nothing fails silently.
            try? FileManager.default.removeItem(at: destination)
        }
        // Cancellations we initiated for a reportable reason
        // (size cap, unreservable destination) arrive here as
        // NSURLErrorCancelled too -- surface those explicitly.
        if context?.concurrencyRejected == true {
            presentBlockedDownloadAlert(
                message: t("download_busy"),
                host: webView?.url?.host
                    ?? download.originalRequest?.url?.host
            )
            return
        }
        if context?.timedOut == true {
            presentDownloadAlert(
                title: t("download_failed"),
                message: localized(
                    zh: "下载长时间无进展，已中断，未保存完整文件。",
                    en: "The download stalled and was interrupted; no complete file was saved."
                ),
                resumeData: resumeData
            )
            return
        }
        if context?.exceededSizeCap == true {
            presentDownloadAlert(
                title: t("download_failed"),
                message: serverDownloadTooLargeMessage
            )
            return
        }
        if let status = context?.httpStatusCode {
            presentDownloadAlert(
                title: t("download_failed"),
                message: localized(
                    zh: "服务器返回 HTTP \(status)，未保存错误页面。请重新登录或稍后重试。",
                    en: "The server returned HTTP \(status); the error page was not saved. Sign in again or retry later."
                )
            )
            return
        }
        if context?.destinationFailed == true {
            presentDownloadAlert(
                title: t("download_failed"),
                message: t("download_missing")
            )
            return
        }
        // Other cancellations (eviction, rebuild, system
        // reclaim) used to vanish silently with the partial
        // file; tell the user it did not finish. There is no
        // cancel button in the UI, so this is never noise from
        // a deliberate user cancel.
        if (error as NSError).code == NSURLErrorCancelled {
            presentDownloadAlert(
                title: t("download_failed"),
                message: localized(
                    zh: "下载已中断，未保存完整文件。",
                    en: "The download was interrupted and no complete file was saved."
                ),
                resumeData: resumeData
            )
            return
        }
        let detail = fileName.isEmpty
            ? error.localizedDescription
            : "\(fileName)\n\(error.localizedDescription)"
        presentDownloadAlert(
            title: t("download_failed"), message: detail,
            resumeData: resumeData
        )
    }

    func webView(_ webView: WKWebView, didStartProvisionalNavigation navigation: WKNavigation!) {
        loadError = nil
        hasCommittedNavigation = false
        publishState(from: webView)
    }

    func webView(_ webView: WKWebView, didCommit navigation: WKNavigation!) {
        // A committed main-frame navigation replaces the
        // document that was streaming any unfinished blob
        // transfer (P2-7): its chunks can never arrive
        // from the old page, and the new page must not
        // complete it. Abort now instead of holding the
        // concurrency slot until the stale prune. A
        // transfer already finished and awaiting external
        // confirmation is not in blobTransfers and is
        // unaffected.
        for id in Array(blobTransfers.keys) {
            abortBlobTransfer(id: id)
        }
        hasCommittedNavigation = true
        // Committed = WebContent is alive again; a slow
        // finish after this is not a failed recovery.
        recoveryWatchdogWorkItem?.cancel()
        recoveryWatchdogWorkItem = nil
        publishState(from: webView)
    }

    func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) {
        awaitingRecovery = false
        cancelRecoveryWork()
        loadError = nil
        finishRefreshing(for: webView)
        onFinish(accountID, webView.url)
    }

    func webView(
        _ webView: WKWebView,
        didFail navigation: WKNavigation!,
        withError error: Error
    ) {
        recordLoadError(error)
        recoveryLoadFailed(error)
        finishRefreshing(for: webView)
    }

    func webView(
        _ webView: WKWebView,
        didFailProvisionalNavigation navigation: WKNavigation!,
        withError error: Error
    ) {
        recordLoadError(error)
        recoveryLoadFailed(error)
        finishRefreshing(for: webView)
    }

    /// -999 (superseded) and WebKitErrorDomain/102 (policy
    /// cancel / turned into download) are not load failures;
    /// surfacing them would overlay a healthy page.
    private func recordLoadError(_ error: Error) {
        let nsError = error as NSError
        guard nsError.code != NSURLErrorCancelled,
              !(nsError.domain == "WebKitErrorDomain" && nsError.code == 102)
        else { return }
        loadError = "\(nsError.domain)/\(nsError.code)"
    }

    private func recoveryLoadFailed(_ error: Error) {
        // Cancelled loads are superseded navigations, not failures.
        guard awaitingRecovery,
              (error as NSError).code != NSURLErrorCancelled else { return }
        awaitingRecovery = false
        cancelRecoveryWork()
        onTerminated?(accountID)
    }

    /// Arm (or re-arm) the 12 s recovery watchdog. The
    /// recovery load must reach didCommit within 12 s of
    /// being initiated; expiry shows the manual-recovery
    /// overlay instead of leaving a black page. The load
    /// is not stopped -- if it finishes late,
    /// handlePageFinished clears the overlay again.
    private func armRecoveryWatchdog() {
        recoveryWatchdogWorkItem?.cancel()
        let work = DispatchWorkItem { [weak self] in
            guard let self, self.awaitingRecovery else { return }
            self.recoveryWatchdogWorkItem = nil
            guard !self.hasCommittedNavigation else { return }
            self.awaitingRecovery = false
            self.onTerminated?(self.accountID)
            if let webView = self.webView {
                self.publishState(from: webView)
            }
        }
        recoveryWatchdogWorkItem = work
        DispatchQueue.main.asyncAfter(
            deadline: .now() + 12, execute: work
        )
    }

    private func cancelRecoveryWork() {
        recoveryWorkItem?.cancel()
        recoveryWorkItem = nil
        recoveryWatchdogWorkItem?.cancel()
        recoveryWatchdogWorkItem = nil
    }

    /// Manual recovery from the overlay: a failure of this load
    /// must bring the overlay back. Resets the fixed
    /// window/count and any pending automatic reload;
    /// the caller initiates the load right after, and
    /// the watchdog bounds its didCommit.
    func beginManualRecovery() {
        cancelRecoveryWork()
        awaitingRecovery = true
        terminationCount = 0
        terminationWindowStartedAt = nil
        hasCommittedNavigation = false
        armRecoveryWatchdog()
    }

    func webViewWebContentProcessDidTerminate(_ webView: WKWebView) {
        // Fail-closed account: the blank page was withheld on
        // purpose. Auto-reloading (or loading home when url is
        // nil) would bypass the cookie-replay block. The
        // blocked overlay
        // already explains and offers retry via rebuild.
        guard !loadBlocked else {
            awaitingRecovery = false
            cancelRecoveryWork()
            publishState(from: webView)
            return
        }
        let now = Date()
        // Fixed 60 s window anchored at the first
        // termination (see terminationWindowStartedAt):
        // at most 3 automatic reloads per window,
        // however the terminations are spaced inside it.
        // Only a termination after the window has fully
        // expired starts a new window; later terminations
        // never slide the anchor forward, so a crash /
        // recover / crash-again cycle cannot reset its own
        // count and reload forever.
        if let windowStartedAt = terminationWindowStartedAt,
           now.timeIntervalSince(windowStartedAt) <= 60 {
            terminationCount += 1
        } else {
            terminationWindowStartedAt = now
            terminationCount = 1
        }
        awaitingRecovery = true
        guard terminationCount <= 3 else {
            // Exhausted: stop auto-reloading (battery) and show
            // the manual recovery overlay instead of a black page.
            awaitingRecovery = false
            cancelRecoveryWork()
            onTerminated?(accountID)
            publishState(from: webView)
            return
        }
        // Backoff 0.5s / 1s / 2s; overlay stays hidden while an
        // automatic reload is in flight. Single-flight: a
        // repeat termination replaces the pending reload
        // instead of stacking a second navigation.
        recoveryWorkItem?.cancel()
        // The previous attempt's watchdog must not fire
        // during this backoff and kill the new reload;
        // it is re-armed when the reload initiates.
        recoveryWatchdogWorkItem?.cancel()
        recoveryWatchdogWorkItem = nil
        let delay = 0.5 * pow(2.0, Double(terminationCount - 1))
        let work = DispatchWorkItem { [weak self, weak webView] in
            guard let self, let webView, self.webView === webView,
                  self.awaitingRecovery else { return }
            self.recoveryWorkItem = nil
            // Block may have been set during the backoff delay
            // (async cookie cleanup); re-check before navigating.
            guard !self.loadBlocked else {
                self.awaitingRecovery = false
                self.cancelRecoveryWork()
                return
            }
            self.hasCommittedNavigation = false
            if webView.url != nil {
                webView.reload()
            } else if let fallback = self.lastKnownURL {
                webView.load(URLRequest(url: fallback))
            } else {
                webView.load(URLRequest(url: WebViewStore.homeURL))
            }
            // Watchdog starts at load initiation, not at
            // termination: the backoff must not eat the
            // 12 s didCommit budget.
            self.armRecoveryWatchdog()
        }
        recoveryWorkItem = work
        DispatchQueue.main.asyncAfter(
            deadline: .now() + delay, execute: work
        )
        publishState(from: webView)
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
            // around the fail-closed block (cookie cleanup):
            // loading it here would bypass the gate.
            if navigationAction.shouldPerformDownload {
                presentBlockedDownloadAlert(
                    message: t("download_blocked"),
                    host: navigationAction.sourceFrame
                        .request.url?.host ?? url.host
                )
            }
            return nil
        }
        // A popup loads into THIS web view (there is no second
        // window), so an unprompted window.open hijacks the
        // current chat. javaScriptCanOpenWindowsAutomatically
        // is off, so script popups already need a user
        // gesture; on top of that, a popup may only take over
        // the page when it is a real link tap or it comes
        // from a Muse / sign-in page (the auth flows that
        // legitimately open windows). Anything else is
        // dropped and the current page stays put.
        let sourceHost = navigationAction.sourceFrame.request.url?.host
        // Auth/muse source narrowed (68 audit P2): a script
        // popup from a sign-in page may only land on a muse /
        // auth host -- it used to hijack the page to ANY
        // https host. A real link tap may still go anywhere.
        let popupAllowed =
            navigationAction.navigationType == .linkActivated
            || ((URLPolicy.isMuseHost(sourceHost)
                 || URLPolicy.isAuthHost(sourceHost))
                && (URLPolicy.isMuseHost(url.host)
                    || URLPolicy.isAuthHost(url.host)))
        if scheme == "http" {
            // Same https upgrade as the action policy: a
            // cleartext popup/download must neither load under
            // a non-existent ATS exception nor escape to
            // Safari. targetFrame is nil here, so the helper
            // loads/downloads in this web view.
            if popupAllowed {
                handleCleartextHTTP(navigationAction, in: webView)
            } else if navigationAction.shouldPerformDownload {
                presentBlockedDownloadAlert(
                    message: t("download_blocked_popup"),
                    host: sourceHost
                )
            }
            return nil
        }
        if navigationAction.shouldPerformDownload,
           ["https", "blob", "data"].contains(scheme),
           popupAllowed {
            // target=_blank / window.open download: start a real
            // WKDownload on this web view (same data store, so
            // cookies apply) instead of loading the file
            // URL into the current page, which replaced the chat
            // and lost the download. blob:/data: anchors are
            // intercepted by the injected hook before they can
            // open a window (external hosts: user gesture only);
            // anything reaching here gets WebKit's attempt and
            // a visible failure.
            guard !rejectIfServerDownloadsFull(
                host: sourceHost ?? url.host
            ) else {
                return nil
            }
            gateNonMuseDownload(
                host: sourceHost ?? url.host,
                needsConfirm: !Self.isUserGestureAction(
                    navigationAction
                )
            ) { [self] allowed in
                guard allowed, !loadBlocked else { return }
                armDownloadSelfRetain()
                webView.startDownload(
                    using: navigationAction.request
                ) { [weak self] download in
                    self?.adopt(download)
                }
            }
            return nil
        }
        if navigationAction.shouldPerformDownload {
            presentBlockedDownloadAlert(
                message: ["https", "blob", "data"].contains(scheme)
                    ? t("download_blocked_popup")
                    : t("download_unsupported_scheme"),
                host: sourceHost
            )
            return nil
        }
        if ["blob", "data"].contains(scheme),
           navigationAction.navigationType == .linkActivated
               || URLPolicy.isMuseHost(sourceHost) {
            // Image-preview popup (target=_blank / window.open
            // on the composer attachment thumbnail): same
            // native viewer as the main-frame tap path,
            // instead of silently dropping the window and
            // leaving the tap dead. Script popups from
            // non-Muse pages still never reach a viewer.
            presentImagePreview(url: url, in: webView)
            return nil
        }
        if scheme == "https", popupAllowed {
            // Muse, sign-in and user-tapped external popups
            // stay inside this account's web view (the return
            // bar appears for external pages). Never auto-open
            // Safari: that would drop the per-account
            // data-store isolation. The explicit "open in
            // Safari" button remains available. data:/blob:/
            // javascript:/about: popups never load here: they
            // would replace the chat with page-controlled
            // content (downloads were handled above).
            webView.load(navigationAction.request)
        } else if navigationAction.navigationType == .linkActivated,
                  Self.externalSchemes.contains(scheme) {
            UIApplication.shared.open(url, options: [:], completionHandler: nil)
        }
        return nil
    }

    /// Presents a JS panel, guaranteeing `fallback` runs if
    /// presentation does not actually happen (presenter
    /// mid-transition, already presenting, or not in a
    /// window -- all cases where UIKit silently drops
    /// present() and the JS completion would otherwise never
    /// fire, hanging the page's script). Callers route their
    /// action handlers and the fallback through one
    /// once-box, so the JS completion fires exactly once.
    private func presentJavaScriptPanel(
        _ alert: UIAlertController,
        from webView: WKWebView,
        fallback: @escaping () -> Void
    ) {
        guard let presenter = topViewController(from: webView),
              !(presenter is UIAlertController),
              presenter.presentedViewController == nil,
              presenter.view.window != nil,
              !presenter.isBeingPresented,
              !presenter.isBeingDismissed else {
            fallback()
            return
        }
        presenter.present(alert, animated: true) {
            if alert.presentingViewController == nil {
                fallback()
            }
        }
        // Hard timeout: a JS panel nobody answers (user
        // switched account/app, alert buried under a sheet)
        // blocks the page's script thread forever. After
        // 120s dismiss and run the fallback; the callers'
        // once-box makes a late tap vs timeout race resolve
        // exactly once. Already-answered alerts have no
        // presenting controller and are left alone.
        DispatchQueue.main.asyncAfter(
            deadline: .now() + 120
        ) { [weak alert] in
            guard let alert,
                  alert.presentingViewController != nil else {
                return
            }
            alert.dismiss(animated: true) {
                fallback()
            }
        }
    }

    func webView(
        _ webView: WKWebView,
        runJavaScriptAlertPanelWithMessage message: String,
        initiatedByFrame frame: WKFrameInfo,
        completionHandler: @escaping () -> Void
    ) {
        var completed = false
        func complete() {
            guard !completed else { return }
            completed = true
            completionHandler()
        }
        let alert = UIAlertController(
            title: frame.request.url?.host ?? webView.url?.host,
            message: message, preferredStyle: .alert
        )
        alert.addAction(UIAlertAction(
            title: t("ok"), style: .default
        ) { _ in complete() })
        presentJavaScriptPanel(alert, from: webView) { complete() }
    }

    func webView(
        _ webView: WKWebView,
        runJavaScriptConfirmPanelWithMessage message: String,
        initiatedByFrame frame: WKFrameInfo,
        completionHandler: @escaping (Bool) -> Void
    ) {
        var completed = false
        func complete(_ value: Bool) {
            guard !completed else { return }
            completed = true
            completionHandler(value)
        }
        let alert = UIAlertController(
            title: frame.request.url?.host ?? webView.url?.host,
            message: message, preferredStyle: .alert
        )
        alert.addAction(UIAlertAction(
            title: t("cancel"), style: .cancel
        ) { _ in complete(false) })
        alert.addAction(UIAlertAction(
            title: t("ok"), style: .default
        ) { _ in complete(true) })
        presentJavaScriptPanel(alert, from: webView) {
            complete(false)
        }
    }

    func webView(
        _ webView: WKWebView,
        runJavaScriptTextInputPanelWithPrompt prompt: String,
        defaultText: String?,
        initiatedByFrame frame: WKFrameInfo,
        completionHandler: @escaping (String?) -> Void
    ) {
        var completed = false
        func complete(_ value: String?) {
            guard !completed else { return }
            completed = true
            completionHandler(value)
        }
        let alert = UIAlertController(
            title: frame.request.url?.host ?? webView.url?.host,
            message: prompt, preferredStyle: .alert
        )
        alert.addTextField { textField in
            textField.text = defaultText
        }
        alert.addAction(UIAlertAction(
            title: t("cancel"), style: .cancel
        ) { _ in complete(nil) })
        alert.addAction(UIAlertAction(
            title: t("ok"), style: .default
        ) { _ in complete(alert.textFields?.first?.text) })
        presentJavaScriptPanel(alert, from: webView) {
            complete(nil)
        }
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
    /// page reads its own blob (no network involved) and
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
    ///
    /// There is no ack channel back to JS, so a rejected
    /// begin MUST surface here: the hook has already consumed
    /// the click and will stream chunk/end into the void,
    /// which is exactly the silent-spinner failure. chunk/end
    /// for an unknown id stay silent (the begin rejection
    /// already alerted, and alerting on fabricated chunks
    /// would let any page stack dialogs).
    func userContentController(
        _ userContentController: WKUserContentController,
        didReceive message: WKScriptMessage
    ) {
        if message.name == Self.taskBoardMessageHandlerName {
            // Probe push: muse.ai main frame only, bounded
            // JSON string; anything else is dropped silently
            // (a page posting here directly gains nothing --
            // the payload only updates its own account's
            // task-board row, same as the poll snapshot).
            guard message.frameInfo.isMainFrame,
                  URLPolicy.isMuseHost(
                      message.frameInfo.request.url?.host
                  ),
                  let json = message.body as? String,
                  json.count <= 4096 else { return }
            onTaskBoardEvent?(accountID, json)
            return
        }
        let frameURL = message.frameInfo.request.url
        let isExternalFrame = !URLPolicy.isMuseHost(frameURL?.host)
        let rawBody = message.body as? [String: Any]
        let rawType = rawBody?["type"] as? String
        guard message.name == Self.downloadMessageHandlerName,
              message.frameInfo.isMainFrame,
              let frameURL,
              URLPolicy.isBlobDownloadFrameURL(frameURL),
              let body = rawBody,
              let type = rawType,
              let transferID = body["id"] as? String,
              !transferID.isEmpty, transferID.count <= 64 else {
            if rawType == "begin",
               shouldPresentBlobAlert(isExternal: isExternalFrame) {
                // Subframe / non-https frame: the hook only
                // installs in the https main frame, so this is
                // an embedded frame's own download attempt --
                // name that reason instead of dropping it.
                let frameRejected = !message.frameInfo.isMainFrame
                    || !(frameURL.map {
                        URLPolicy.isBlobDownloadFrameURL($0)
                    } ?? false)
                presentDownloadAlert(
                    title: t("download_failed"),
                    message: frameRejected
                        ? t("download_blob_frame_blocked")
                        : t("download_blob_failed")
                )
            }
            return
        }
        if loadBlocked {
            // Same fail-closed rule as WKDownload paths; report
            // once at begin instead of silently swallowing it.
            // Cookie wording is correct for this reason.
            if type == "begin",
               shouldPresentBlobAlert(isExternal: isExternalFrame) {
                presentDownloadAlert(
                    title: t("download_failed"),
                    message: t("download_blocked")
                )
            }
            return
        }
        // chunk/end/error must come from the same frame
        // host that began the transfer (69 audit P2-7):
        // after a navigation the new page (or another
        // origin) must not append to, finish, or abort a
        // transfer it did not start. Mismatches are
        // dropped silently, like unknown ids.
        func frameMatchesTransfer() -> Bool {
            guard let transfer = blobTransfers[transferID]
            else { return false }
            return transfer.sourceHost?.lowercased()
                == frameURL.host?.lowercased()
        }
        switch type {
        case "begin":
            beginBlobTransfer(
                id: transferID, body: body,
                isExternal: isExternalFrame,
                sourceHost: frameURL.host
            )
        case "chunk":
            if frameMatchesTransfer() {
                appendBlobChunk(id: transferID, body: body)
            }
        case "end":
            if frameMatchesTransfer() {
                finishBlobTransfer(id: transferID)
            }
        case "error":
            guard frameMatchesTransfer() else { return }
            abortBlobTransfer(id: transferID)
            presentBlobErrorAlert(
                code: body["code"] as? String,
                status: (body["status"] as? NSNumber)?.intValue,
                frameHost: frameURL.host,
                isExternal: isExternalFrame
            )
        default:
            break
        }
    }

    /// 3 s gate for blob-path failure alerts, external hosts
    /// only: begin/chunk/error messages are page-controlled,
    /// so without it an external page could stack alerts
    /// faster than the user can dismiss them. muse.ai is
    /// exempt -- throttling there swallowed the one failure
    /// alert for a download the user actually tapped (a prior
    /// alert within 3 s ate the begin rejection, leaving the
    /// spinner-and-nothing outcome).
    private func shouldPresentBlobAlert(isExternal: Bool) -> Bool {
        let now = Date()
        if isExternal,
           now.timeIntervalSince(lastBlobErrorAlertAt) < 3 {
            return false
        }
        lastBlobErrorAlertAt = now
        return true
    }

    /// Blob read failure: the hook already checked
    /// response.ok and retried the fetch once (D5), so this
    /// alert is the user-visible end of that path, with a
    /// Retry button that re-runs the retained download in
    /// the page. Throttled on external hosts so fabricated
    /// error messages cannot stack alerts; tooLarge has no
    /// retry (retrying cannot shrink the file).
    private func presentBlobErrorAlert(
        code: String?,
        status: Int?,
        frameHost: String?,
        isExternal: Bool
    ) {
        guard shouldPresentBlobAlert(isExternal: isExternal) else {
            return
        }
        if code == "timeout" {
            presentDownloadAlert(
                title: t("download_failed"),
                message: localized(
                    zh: "读取页面生成的文件超时（120 秒），未保存。可点「重试」，或重新点击页面上的下载。",
                    en: "Reading the file generated by the page timed out (120 s); nothing was saved. Tap Retry, or tap the download on the page again."
                ),
                retryHost: frameHost
            )
            return
        }
        if code == "blockedGesture" {
            presentDownloadAlert(
                title: t("download_failed"),
                message: localized(
                    zh: "文件生成耗时较久，下载已被拦截。请重新点击页面上的下载按钮。",
                    en: "Generating the file took too long and the download was blocked. Tap the download button on the page again."
                )
            )
            return
        }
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
        // Timed evaluation (WebViewStore's timeout
        // extension): the plain callback form never fires
        // on a wedged WebContent process, so tapping Retry
        // did nothing at all -- no re-run, no failure alert.
        // Timeout/throw lands in the same failure alert as
        // a false result.
        Task { @MainActor [weak self, weak webView] in
            guard let self, let webView else { return }
            var retried = false
            do {
                retried = (try await webView.evaluateJavaScript(
                    "window.__mlRetryFailedDownload"
                        + " ? window.__mlRetryFailedDownload() : false",
                    timeout: 5
                ) as? Bool) == true
            } catch {
                retried = false
            }
            guard !retried else { return }
            presentDownloadAlert(
                title: t("download_failed"),
                message: t("download_blob_failed")
            )
        }
    }

    private func beginBlobTransfer(
        id: String,
        body: [String: Any],
        isExternal: Bool,
        sourceHost: String?
    ) {
        pruneStaleBlobTransfers()
        abortBlobTransfer(id: id)
        let expectedSize = (body["size"] as? NSNumber)?.int64Value
        if let expectedSize,
           expectedSize < 0 || expectedSize > Self.maxBlobDownloadSize {
            if shouldPresentBlobAlert(isExternal: isExternal) {
                presentDownloadAlert(
                    title: t("download_failed"),
                    message: t("download_too_large")
                )
            }
            return
        }
        // Concurrency FIRST, rate admission second: a busy
        // rejection must not consume one of the external
        // host's 3-per-minute download starts.
        // Two concurrent for Muse, one for external hosts:
        // the JS gesture gate is bypassable by direct
        // handler posts, so external concurrency is the
        // native hard bound (see userContentController).
        // External blobs awaiting confirmation still occupy
        // their slot (see pendingExternalBlobConfirms), so
        // a second external begin is refused visibly here
        // instead of consuming a rate-limit start and being
        // discarded at its own confirmation.
        let externalInFlight = blobTransfers.values
            .filter { $0.isExternal }.count
            + pendingExternalBlobConfirms
        guard blobTransfers.count
                + pendingExternalBlobConfirms < 2,
              !isExternal || externalInFlight < 1 else {
            if shouldPresentBlobAlert(isExternal: isExternal) {
                presentDownloadAlert(
                    title: t("download_failed"),
                    message: t("download_busy")
                )
            }
            return
        }
        if isExternal, !admitNonMuseDownload(host: nil) {
            return
        }
        let tempURL = FileManager.default.temporaryDirectory
            .appendingPathComponent("ml-download-\(UUID().uuidString).partial")
        guard FileManager.default.createFile(
                  atPath: tempURL.path, contents: nil,
                  attributes: [
                      .protectionKey:
                          FileProtectionType.complete
                  ]
              ),
              let fileHandle = try? FileHandle(forWritingTo: tempURL) else {
            presentDownloadAlert(
                title: t("download_failed"),
                message: t("download_missing")
            )
            return
        }
        blobTransfers[id] = BlobTransfer(
            fileHandle: fileHandle,
            tempURL: tempURL,
            fileName: String((body["name"] as? String ?? "").prefix(512)),
            mimeType: String((body["mime"] as? String ?? "").prefix(128)),
            expectedSize: expectedSize,
            isExternal: isExternal,
            sourceHost: sourceHost
        )
        blobSelfRetain = self
        scheduleBlobPruneCheck()
    }

    private func appendBlobChunk(id: String, body: [String: Any]) {
        // Unknown id: silently drop. A real transfer whose
        // begin was rejected already got its alert at begin;
        // alerting here too would let any external page stack
        // failure alerts by posting fabricated chunks.
        guard let transfer = blobTransfers[id] else { return }
        guard (body["seq"] as? NSNumber)?.intValue == transfer.nextSeq,
              let base64 = body["data"] as? String,
              base64.count <= Self.maxBlobChunkBase64Length,
              base64.count % 4 == 0 else {
            abortBlobTransfer(id: id)
            if shouldPresentBlobAlert(
                isExternal: transfer.isExternal
            ) {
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
            if shouldPresentBlobAlert(
                isExternal: transfer.isExternal
            ) {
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
        // Re-arm the stale check on activity too: a transfer
        // that ran past the first check and then stalls must
        // still be pruned (the begin-only timer had already
        // fired and found it fresh).
        scheduleBlobPruneCheck()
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
        // Unknown id: begin was rejected (and alerted) or the
        // transfer already ended with its own alert; silent.
        guard let transfer = blobTransfers.removeValue(forKey: id) else {
            return
        }
        AppMetrics.event("BlobFinish")
        // External: occupy the concurrency slot from this
        // moment (main thread, before the write queue runs)
        // until the confirmation resolves, so no second
        // external transfer can slip through begin while
        // this one waits for the user.
        if transfer.isExternal {
            pendingExternalBlobConfirms += 1
        }
        // Queued behind every chunk write on the serial queue, so
        // close/size-check/move see the complete file. UI work
        // hops back to the main thread.
        // Strong capture: the bytes are all here, so eviction
        // between end and move must not delete the file. The
        // retain ends with this block; blobSelfRetain is
        // cleared below once no transfer remains.
        if blobTransfers.isEmpty,
           pendingExternalBlobConfirms == 0 {
            blobSelfRetain = nil
        }
        blobWriteQueue.async { [self] in
            try? transfer.fileHandle.close()
            let actualSize = (try? FileManager.default.attributesOfItem(
                atPath: transfer.tempURL.path
            )[.size] as? NSNumber)?.int64Value
            if transfer.writeFailed
                || actualSize != transfer.receivedSize
                || (transfer.expectedSize != nil
                    && transfer.expectedSize != actualSize) {
                try? FileManager.default.removeItem(at: transfer.tempURL)
                DispatchQueue.main.async { [self] in
                    // Terminal path for an external transfer
                    // that never reached confirmation: release
                    // its concurrency slot exactly once.
                    if transfer.isExternal {
                        pendingExternalBlobConfirms = max(
                            0, pendingExternalBlobConfirms - 1
                        )
                    }
                    if blobTransfers.isEmpty,
                       pendingExternalBlobConfirms == 0 {
                        blobSelfRetain = nil
                    }
                }
                self.presentDownloadAlert(
                    title: self.t("download_failed"),
                    message: self.t("download_blob_failed")
                )
                return
            }
            // M-1: external blob bytes sit in a non-visible
            // temp file until the user confirms; only then do
            // they land in Documents/Downloads. A hostile page
            // posting directly to mlDownload (bypassing the JS
            // gesture gate) cannot plant a visible file.
            if transfer.isExternal {
                DispatchQueue.main.async { [self] in
                    confirmNonMuseDownload(
                        host: transfer.sourceHost,
                        fileName: transfer.fileName.isEmpty
                            ? nil : String(transfer.fileName
                                .unicodeScalars.filter {
                                    !CharacterSet.controlCharacters
                                        .contains($0)
                                }.prefix(80))
                    ) { [self] confirmed in
                        // Exactly-once completion (confirm /
                        // cancel / timeout / queue-full /
                        // presentation failure): release the
                        // concurrency slot, and delete the
                        // temp file on every refusal so no
                        // partial download or self-retain
                        // leaks. finalize runs on the write
                        // queue behind any queued chunk work.
                        pendingExternalBlobConfirms = max(
                            0, pendingExternalBlobConfirms - 1
                        )
                        blobWriteQueue.async { [self] in
                            if confirmed {
                                finalizeBlobTransfer(transfer)
                            } else {
                                try? FileManager.default.removeItem(
                                    at: transfer.tempURL
                                )
                            }
                        }
                        if blobTransfers.isEmpty,
                           pendingExternalBlobConfirms == 0 {
                            blobSelfRetain = nil
                        }
                    }
                }
                return
            }
            finalizeBlobTransfer(transfer)
        }
    }

    /// Move a completed blob temp file into Downloads.
    /// Runs on blobWriteQueue.
    private func finalizeBlobTransfer(_ transfer: BlobTransfer) {
        let metricKey = "blobFinalize:\(ObjectIdentifier(transfer))"
        AppMetrics.begin("BlobFinalize", key: metricKey)
        defer { AppMetrics.end("BlobFinalize", key: metricKey) }
        // Same atomic reservation as WKDownload: the move below
        // is not the claim — another account could otherwise
        // reserve this name between the existence check and it.
        guard let destination = DownloadFileStore.reserveUniqueDestination(
            suggestedFilename: transfer.fileName,
            mimeType: transfer.mimeType.isEmpty ? nil : transfer.mimeType
        ) else {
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
            try? FileManager.default.removeItem(at: transfer.tempURL)
            self.presentDownloadAlert(
                title: self.t("download_failed"),
                message: error.localizedDescription
            )
            return
        }
        // The file exists on disk now; existence checks alone
        // keep later same-name downloads off this path.
        DownloadFileStore.releaseReservedDestination(destination)
        self.presentDownloadComplete(for: destination)
    }

    private func abortBlobTransfer(id: String) {
        guard let transfer = blobTransfers.removeValue(forKey: id) else {
            return
        }
        // Behind queued writes: closing/deleting concurrently
        // with an in-flight chunk write could resurrect the
        // partial file or write into a closed handle.
        if blobTransfers.isEmpty,
           pendingExternalBlobConfirms == 0 {
            blobSelfRetain = nil
        }
        blobWriteQueue.async {
            try? transfer.fileHandle.close()
            try? FileManager.default.removeItem(at: transfer.tempURL)
        }
    }

    /// Bound the blob self-retain: if the page dies
    /// mid-transfer (eviction, crash) no chunk/end ever
    /// arrives, so prune (and report) once the transfer is
    /// stale instead of retaining this delegate and its temp
    /// file forever. Scheduled at begin and on every chunk;
    /// prune itself only removes transfers idle >180s.
    /// The single pending stale-check, re-armed (cancel +
    /// reschedule) on activity instead of stacking one
    /// 185s timer per chunk: a long transfer used to leave
    /// hundreds of live timers all firing prune passes.
    private var blobPruneWorkItem: DispatchWorkItem?

    private func scheduleBlobPruneCheck() {
        blobPruneWorkItem?.cancel()
        let work = DispatchWorkItem { [weak self] in
            self?.blobPruneWorkItem = nil
            self?.pruneStaleBlobTransfers()
        }
        blobPruneWorkItem = work
        DispatchQueue.main.asyncAfter(
            deadline: .now() + 185, execute: work
        )
    }

    private func pruneStaleBlobTransfers() {
        let cutoff = Date().addingTimeInterval(-180)
        var prunedExternalOnly = false
        var prunedMuse = false
        for (id, transfer) in blobTransfers
        where transfer.lastActivity < cutoff {
            abortBlobTransfer(id: id)
            if transfer.isExternal {
                prunedExternalOnly = true
            } else {
                prunedMuse = true
            }
        }
        if (prunedMuse || prunedExternalOnly),
           shouldPresentBlobAlert(isExternal: !prunedMuse) {
            presentDownloadAlert(
                title: t("download_failed"),
                message: localized(
                    zh: "下载长时间无进展，已中断，未保存完整文件。请重新点击下载。",
                    en: "The download stalled and was interrupted; no complete file was saved. Tap download again."
                )
            )
        }
    }

    // MARK: - Download presentation

    /// Download-complete dialog: the file is already saved in
    /// Documents/Downloads; from here the user can export a copy
    /// elsewhere, clear out older downloads (the only cleanup
    /// entry point -- Downloads otherwise grows forever), or
    /// just dismiss. Same presenter/retry rules as the alert.
    private func presentDownloadComplete(for url: URL, attempt: Int = 0) {
        DispatchQueue.main.async { [self] in
            guard let presenter = downloadPresenter(),
                  !(presenter is ImagePreviewViewController)
            else {
                if attempt < Self.maxDownloadPresentationAttempts {
                    DispatchQueue.main.asyncAfter(deadline: .now() + 0.5) {
                        [self] in
                        presentDownloadComplete(for: url, attempt: attempt + 1)
                    }
                }
                return
            }
            let alert = UIAlertController(
                title: localized(zh: "下载完成", en: "Download complete"),
                message: localized(
                    zh: "\(url.lastPathComponent)\n已保存到「文件 → 我的 iPhone → Muse Launcher → Downloads」。",
                    en: "\(url.lastPathComponent)\nSaved to Files > On My iPhone > Muse Launcher > Downloads."
                ),
                preferredStyle: .alert
            )
            alert.addAction(UIAlertAction(
                title: localized(zh: "导出到其他位置", en: "Export a copy"),
                style: .default
            ) { [self] _ in
                presentExportPicker(for: url)
            })
            alert.addAction(UIAlertAction(
                title: localized(zh: "清理旧下载", en: "Clear older downloads"),
                style: .destructive
            ) { [self] _ in
                clearOlderDownloads(keeping: url)
            })
            alert.addAction(UIAlertAction(title: t("ok"), style: .cancel))
            presenter.present(alert, animated: true)
        }
    }

    /// Deletes every Downloads file except the one just saved
    /// and any destination an in-flight download has reserved.
    /// Runs off the main thread; reports how many were removed.
    private func clearOlderDownloads(keeping keptURL: URL) {
        // Second confirmation with count + total size (56
        // P1-9): one tap used to delete every older download.
        DispatchQueue.global(qos: .userInitiated).async { [self] in
            let summary = DownloadFileStore.downloadsSummary(
                except: keptURL
            )
            // The exact set the user is about to confirm
            // (P2-8): execution deletes only these URLs,
            // never whatever else landed in Downloads
            // while the confirmation was up.
            let confirmedURLs = summary.urls
            DispatchQueue.main.async { [self] in
                guard summary.count > 0,
                      let presenter = downloadPresenter() else {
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
                let sizeText = ByteCountFormatter.string(
                    fromByteCount: summary.bytes,
                    countStyle: .file
                )
                let alert = UIAlertController(
                    title: localized(
                        zh: "删除旧下载？",
                        en: "Delete older downloads?"
                    ),
                    message: localized(
                        zh: "将删除 \(summary.count) 个旧下载文件（共 \(sizeText)），刚下载的文件保留。此操作不可恢复。",
                        en: "This deletes \(summary.count) older download(s) (\(sizeText) total); the file you just downloaded is kept. This cannot be undone."
                    ),
                    preferredStyle: .alert
                )
                alert.addAction(UIAlertAction(
                    title: t("cancel"), style: .cancel
                ))
                alert.addAction(UIAlertAction(
                    title: localized(zh: "删除", en: "Delete"),
                    style: .destructive
                ) { [self] _ in
                    performClearOlderDownloads(
                        urls: confirmedURLs, keeping: keptURL
                    )
                })
                presenter.present(alert, animated: true)
            }
        }
    }

    private func performClearOlderDownloads(
        urls: [URL], keeping keptURL: URL
    ) {
        DispatchQueue.global(qos: .userInitiated).async { [self] in
            let removed = DownloadFileStore.clearDownloads(
                urls: urls, except: keptURL
            )
            presentDownloadAlert(
                title: localized(zh: "清理完成", en: "Cleanup complete"),
                message: localized(
                    zh: "已删除 \(removed) 个旧下载文件，刚下载的文件已保留。",
                    en: "Removed \(removed) older download(s); the file you just downloaded was kept."
                )
            )
        }
    }

    /// The file already lives in Documents/Downloads (visible in
    /// Files > On My iPhone > Muse Launcher > Downloads via
    /// UIFileSharingEnabled); the export picker additionally
    /// lets the user copy it into any local folder they pick.
    /// asCopy keeps the Downloads original if they cancel or
    /// pick another folder. Retries for up to 60 s while another alert
    /// or picker is up; if no presenter ever frees up (account
    /// evicted mid-download) the Downloads copy still stands.
    private func presentExportPicker(for url: URL, attempt: Int = 0) {
        // Strong capture: the delegate may have been dropped by
        // the store (eviction) with only the download keeping it
        // alive; it must survive until the picker is up.
        DispatchQueue.main.async { [self] in
            guard let presenter = downloadPresenter() else {
                if attempt < Self.maxDownloadPresentationAttempts {
                    DispatchQueue.main.asyncAfter(deadline: .now() + 0.5) {
                        [self] in
                        presentExportPicker(for: url, attempt: attempt + 1)
                    }
                }
                return
            }
            let picker = UIDocumentPickerViewController(
                forExporting: [url],
                asCopy: true
            )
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
            presenter.present(picker, animated: true)
        }
    }

    /// Resume a failed server download from didFail's
    /// resumeData (67). resumeDownload(fromResumeData:) is
    /// WKWebView API since iOS 15, so it is available on the
    /// iOS 17.1.2 target. The resumed WKDownload goes through
    /// the same adopt() path as a fresh one (concurrency cap,
    /// size cap, stall watchdog, destination reservation in
    /// decideDestination), so no download bound is bypassed.
    /// If this account's web view is gone (evicted while the
    /// alert was up), say so instead of silently dropping
    /// the tap.
    private func resumeFailedDownload(resumeData: Data) {
        // Load-blocked / deleted-account fence (68 audit P2):
        // resuming must not become a download path around the
        // cookie-cleanup block or resurrect a deleted
        // account's page.
        guard !loadBlocked,
              !MainActor.assumeIsolated({
                  CookieService.isAccountDeleted(accountID)
              }) else {
            presentDownloadAlert(
                title: t("download_failed"),
                message: t("download_blocked")
            )
            return
        }
        guard let webView else {
            presentDownloadAlert(
                title: t("download_failed"),
                message: localized(
                    zh: "页面已关闭，无法继续下载。请重新打开页面后点击下载。",
                    en: "The page is closed, so the download cannot resume. Reopen the page and tap download again."
                )
            )
            return
        }
        webView.resumeDownload(fromResumeData: resumeData) {
            [weak self] download in
            guard let self else {
                download.cancel { _ in }
                return
            }
            adopt(download)
        }
    }

    private func presentDownloadAlert(
        title: String,
        message: String,
        attempt: Int = 0,
        retryHost: String? = nil,
        resumeData: Data? = nil
    ) {
        DispatchQueue.main.async { [self] in
            if attempt == 0 {
                guard pendingDownloadPresentations
                        < Self.maxPendingDownloadPresentations
                else { return }
                pendingDownloadPresentations += 1
            }
            guard let presenter = downloadPresenter() else {
                if attempt < Self.maxDownloadPresentationAttempts {
                    DispatchQueue.main.asyncAfter(deadline: .now() + 0.5) {
                        [self] in
                        presentDownloadAlert(
                            title: title,
                            message: message,
                            attempt: attempt + 1,
                            retryHost: retryHost,
                            resumeData: resumeData
                        )
                    }
                } else {
                    pendingDownloadPresentations = max(
                        0, pendingDownloadPresentations - 1
                    )
                }
                return
            }
            pendingDownloadPresentations = max(
                0, pendingDownloadPresentations - 1
            )
            let alert = UIAlertController(
                title: title,
                message: message,
                preferredStyle: .alert
            )
            if let retryHost {
                alert.addAction(UIAlertAction(
                    title: localized(zh: "重试", en: "Retry"),
                    style: .default
                ) { [self] _ in
                    retryFailedBlobDownload(host: retryHost)
                })
            }
            // Server-download resume (67): only set when
            // didFail handed us resumeData for a transient
            // failure (stall / interruption / network error);
            // deterministic failures (size cap, HTTP status,
            // busy, unreservable destination) never pass it,
            // so they keep the plain OK-only alert.
            if let resumeData {
                alert.addAction(UIAlertAction(
                    title: localized(
                        zh: "重新下载", en: "Download again"
                    ),
                    style: .default
                ) { [self] _ in
                    resumeFailedDownload(resumeData: resumeData)
                })
            }
            alert.addAction(UIAlertAction(title: t("ok"), style: .default))
            presenter.present(alert, animated: true)
        }
    }

    /// Topmost controller that can actually present: never stack
    /// onto a JS alert or another document picker, and never
    /// present from a controller mid-transition.
    private func downloadPresenter() -> UIViewController? {
        guard let top = topViewController(),
              !(top is UIAlertController),
              !(top is UIDocumentPickerViewController),
              !top.isBeingPresented, !top.isBeingDismissed,
              // Actually in a visible window: a top controller
              // from a hidden/evicted account's window (or a
              // detached presented chain) silently drops
              // present(); returning nil lets callers retry
              // against the key window instead.
              let window = top.view.window,
              !window.isHidden else {
            return nil
        }
        return top
    }

    // MARK: - Native image preview (blob:/data:)

    /// Presents a page blob:/data: image (composer
    /// attachment preview tap) in a native viewer. The
    /// bytes never leave the device: data: is decoded
    /// locally, blob: is read back through the page that
    /// owns it (same-origin only, size-capped), exactly
    /// like the blob download hook. Non-image payloads
    /// and oversized images are refused with a visible
    /// alert instead of the old silent dead tap.
    private func presentImagePreview(
        url: URL, in webView: WKWebView
    ) {
        guard !loadBlocked, !imagePreviewInFlight else { return }
        imagePreviewInFlight = true
        let scheme = url.scheme?.lowercased() ?? ""
        if scheme == "data" {
            // Decode off the navigation-callback path: a
            // multi-MB data: image must not stall the UI.
            Task { @MainActor [weak self, weak webView] in
                guard let self else { return }
                let image = await Task.detached(
                    priority: .userInitiated
                ) {
                    Self.decodeDataImageURL(url)
                }.value
                self.imagePreviewInFlight = false
                guard let image, !self.loadBlocked,
                      let webView, !webView.isHidden,
                      webView.window != nil else {
                    if image == nil {
                        self.presentPreviewFailure()
                    }
                    return
                }
                self.presentImageViewer(image: image, attempt: 0)
            }
            return
        }
        guard scheme == "blob" else {
            imagePreviewInFlight = false
            return
        }
        // Same-origin blob only: blob:https://host/...
        // must match the page that minted it.
        guard let pageURL = webView.url,
              let pageHost = pageURL.host,
              url.absoluteString.hasPrefix(
                  "blob:https://\(pageHost)/"
              ) || url.absoluteString.hasPrefix(
                  "blob:https://\(pageHost):"
              ) else {
            imagePreviewInFlight = false
            presentPreviewFailure()
            return
        }
        let startHost = pageHost
        let literal = Self.jsStringLiteral(url.absoluteString)
        let script = """
        const response = await fetch(\(literal));
        if (!response.ok) return "";
        const blob = await response.blob();
        if (blob.size > \(32 * 1024 * 1024)) return "";
        if (blob.type && blob.type.indexOf("image/") !== 0) {
          return "";
        }
        const buffer = await blob.arrayBuffer();
        const bytes = new Uint8Array(buffer);
        let out = "";
        for (let i = 0; i < bytes.length; i += 32766) {
          out += btoa(String.fromCharCode.apply(
            null, bytes.subarray(i, i + 32766)));
        }
        return out;
        """
        Task { @MainActor [weak self, weak webView] in
            guard let self, let webView, !self.loadBlocked else {
                self?.imagePreviewInFlight = false
                return
            }
            let result = try? await webView.callAsyncJavaScript(
                script, timeout: 30
            )
            self.imagePreviewInFlight = false
            // Re-verify after the await: account switch,
            // load-block or navigation during the read must
            // not present the previous account's image.
            guard !self.loadBlocked, !webView.isHidden,
                  webView.window != nil,
                  webView.url?.host == startHost else {
                return
            }
            guard let base64 = result as? String,
                  !base64.isEmpty,
                  base64.count <= 45 * 1024 * 1024 else {
                self.presentPreviewFailure()
                return
            }
            let image = await Task.detached(
                priority: .userInitiated
            ) { () -> UIImage? in
                guard let data = Data(base64Encoded: base64),
                      data.count <= 32 * 1024 * 1024 else {
                    return nil
                }
                return Self.previewImage(from: data)
            }.value
            guard let image, !self.loadBlocked,
                  !webView.isHidden, webView.window != nil,
                  webView.url?.host == startHost else {
                if image == nil {
                    self.presentPreviewFailure()
                }
                return
            }
            self.presentImageViewer(image: image, attempt: 0)
        }
    }

    private func presentImageViewer(image: UIImage, attempt: Int) {
        DispatchQueue.main.async { [self] in
            guard let presenter = downloadPresenter() else {
                // Picker/sheet may still be dismissing.
                if attempt < 20 {
                    DispatchQueue.main.asyncAfter(
                        deadline: .now() + 0.5
                    ) { [self] in
                        presentImageViewer(
                            image: image, attempt: attempt + 1
                        )
                    }
                }
                return
            }
            let viewer = ImagePreviewViewController(image: image)
            viewer.modalPresentationStyle = .fullScreen
            presenter.present(viewer, animated: true)
        }
    }

    private func presentPreviewFailure() {
        presentDownloadAlert(
            title: localized(
                zh: "无法预览", en: "Cannot preview"
            ),
            message: localized(
                zh: "这张图片无法预览。",
                en: "This image cannot be previewed."
            )
        )
    }

    /// Decodes preview bytes with a pixel bound: a 32 MB
    /// compressed image can expand to a bitmap far larger
    /// than the byte cap, so presentation always goes
    /// through an ImageIO thumbnail (max 2560px side).
    nonisolated private static func previewImage(
        from data: Data
    ) -> UIImage? {
        guard let source = CGImageSourceCreateWithData(
                  data as CFData, nil
              ),
              CGImageSourceGetCount(source) > 0 else {
            return nil
        }
        let options: [CFString: Any] = [
            kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceCreateThumbnailWithTransform: true,
            kCGImageSourceThumbnailMaxPixelSize: 2560
        ]
        guard let cgImage = CGImageSourceCreateThumbnailAtIndex(
                  source, 0, options as CFDictionary
              ) else {
            return nil
        }
        return UIImage(cgImage: cgImage)
    }

    nonisolated private static func decodeDataImageURL(
        _ url: URL
    ) -> UIImage? {
        let text = url.absoluteString
        guard text.count <= 48 * 1024 * 1024,
              let comma = text.firstIndex(of: ",") else {
            return nil
        }
        let header = text[..<comma].lowercased()
        guard header.hasPrefix("data:image/") else { return nil }
        let payload = String(text[text.index(after: comma)...])
        let data: Data?
        if header.contains(";base64") {
            data = Data(base64Encoded: payload)
        } else {
            // Percent-decode to raw bytes (UTF-8 round-trip
            // would corrupt %FF-style binary payloads).
            var bytes: [UInt8] = []
            bytes.reserveCapacity(payload.count)
            var index = payload.startIndex
            var valid = true
            while index < payload.endIndex {
                let char = payload[index]
                if char == "%" {
                    let hexStart = payload.index(after: index)
                    guard let hexEnd = payload.index(
                              hexStart, offsetBy: 2,
                              limitedBy: payload.endIndex
                          ),
                          let byte = UInt8(
                              payload[hexStart..<hexEnd],
                              radix: 16
                          ) else {
                        valid = false
                        break
                    }
                    bytes.append(byte)
                    index = hexEnd
                } else {
                    bytes.append(contentsOf: String(char).utf8)
                    index = payload.index(after: index)
                }
            }
            data = valid ? Data(bytes) : nil
        }
        guard let data, data.count <= 32 * 1024 * 1024 else {
            return nil
        }
        return previewImage(from: data)
    }

    private static func jsStringLiteral(_ value: String) -> String {
        guard let data = try? JSONSerialization.data(
                  withJSONObject: [value]
              ),
              let text = String(data: data, encoding: .utf8),
              text.count >= 2 else {
            return "\"\""
        }
        return String(text.dropFirst().dropLast())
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
        return directory
    }

    /// Destinations handed to in-flight downloads, shared by
    /// every account's delegate. A per-delegate set let two
    /// accounts downloading the same filename concurrently pick
    /// the same not-yet-existing path and overwrite each other.
    /// Picking and reserving happen under one lock, so the
    /// claim is atomic; callers release on finish/failure (or
    /// once the file exists on disk, for blob transfers).
    private static let reservationLock = NSLock()
    private static var reservedDestinations: Set<URL> = []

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
        reservedDestinations.insert(destination)
        return destination
    }

    static func releaseReservedDestination(_ url: URL) {
        reservationLock.lock()
        defer { reservationLock.unlock() }
        reservedDestinations.remove(url)
    }

    /// Removes every regular file in Downloads except `keptURL`
    /// and destinations reserved by in-flight downloads (their
    /// partial files must not vanish mid-write). Returns how
    /// many files were removed. Call off the main thread.
    /// Count + total bytes clearDownloads would remove.
    static func downloadsSummary(
        except keptURL: URL
    ) -> (count: Int, bytes: Int64, urls: [URL]) {
        guard let directory = downloadsDirectory() else {
            return (0, 0, [])
        }
        reservationLock.lock()
        let reserved = reservedDestinations
        reservationLock.unlock()
        guard let entries = try? FileManager.default
            .contentsOfDirectory(
                at: directory,
                includingPropertiesForKeys: [
                    .isRegularFileKey, .fileSizeKey,
                ]
            ) else { return (0, 0, []) }
        var count = 0
        var bytes: Int64 = 0
        var urls: [URL] = []
        for entry in entries
        where entry != keptURL && !reserved.contains(entry) {
            let values = try? entry.resourceValues(
                forKeys: [.isRegularFileKey, .fileSizeKey]
            )
            if values?.isRegularFile == true {
                count += 1
                bytes += Int64(values?.fileSize ?? 0)
                urls.append(entry)
            }
        }
        return (count, bytes, urls)
    }

    /// Deletes ONLY the confirmed URL set (P2-8), never a
    /// fresh directory listing: a download that landed
    /// while the confirmation alert was up is not part of
    /// what the user approved. Reservation is re-checked
    /// under the lock held across each delete, so a
    /// destination reserved after the summary (in-flight
    /// download reusing the name) is skipped, not deleted
    /// mid-write.
    static func clearDownloads(
        urls: [URL], except keptURL: URL
    ) -> Int {
        guard let directory = downloadsDirectory() else { return 0 }
        var removed = 0
        for entry in urls where entry != keptURL {
            // Confirmed URLs come from our own listing;
            // still refuse anything outside Downloads.
            guard entry.deletingLastPathComponent().path
                    == directory.path else { continue }
            reservationLock.lock()
            let isReserved = reservedDestinations.contains(entry)
            var didRemove = false
            if !isReserved {
                let isRegular = (try? entry.resourceValues(
                    forKeys: [.isRegularFileKey]
                ).isRegularFile) ?? false
                if isRegular {
                    didRemove = (try? FileManager.default
                        .removeItem(at: entry)) != nil
                }
            }
            reservationLock.unlock()
            if didRemove { removed += 1 }
        }
        return removed
    }

    private static func uniqueDestination(
        suggestedFilename: String,
        mimeType: String?,
        avoiding reserved: Set<URL>
    ) -> URL? {
        guard let directory = downloadsDirectory() else { return nil }
        let fileName = sanitizedFileName(suggestedFilename, mimeType: mimeType)
        let name = (fileName as NSString).deletingPathExtension
        let ext = (fileName as NSString).pathExtension
        var candidate = directory.appendingPathComponent(fileName)
        var counter = 2
        while FileManager.default.fileExists(atPath: candidate.path)
            || reserved.contains(candidate) {
            let uniqueName = ext.isEmpty
                ? "\(name) (\(counter))"
                : "\(name) (\(counter)).\(ext)"
            candidate = directory.appendingPathComponent(uniqueName)
            counter += 1
            if counter > 999 {
                let fallback = ext.isEmpty
                    ? "\(name)-\(UUID().uuidString)"
                    : "\(name)-\(UUID().uuidString).\(ext)"
                candidate = directory.appendingPathComponent(fallback)
                break
            }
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
        // Strip controls plus bidi overrides/isolates and
        // directional marks (56 P2-22): "invoice\u{202E}fdp.exe"
        // must not display as a different extension in Files.
        let bidiControls: Set<UInt32> = [
            0x061C, 0x200E, 0x200F, 0x202A, 0x202B, 0x202C,
            0x202D, 0x202E, 0x2066, 0x2067, 0x2068, 0x2069,
            0xFEFF,
        ]
        name = String(name.unicodeScalars.filter {
            !CharacterSet.controlCharacters.contains($0)
                && !bidiControls.contains($0.value)
        })
        // No hidden files, no "." / "..", no leading/trailing space.
        while name.hasPrefix(".") || name.hasPrefix(" ") {
            name.removeFirst()
        }
        name = name.trimmingCharacters(in: .whitespaces)
        if name.isEmpty {
            name = "download"
        }
        // Extensionless names get one from the MIME type so Files
        // can open them (blob downloads often arrive nameless).
        if (name as NSString).pathExtension.isEmpty,
           let mimeType, mimeType != "application/octet-stream",
           let ext = UTType(mimeType: mimeType)?.preferredFilenameExtension {
            name += ".\(ext)"
        }
        // Cap length in UTF-8 bytes, not characters: the
        // filesystem limit is 255 bytes, and 180 CJK characters
        // are 540 bytes. 180 bytes leaves room for the
        // uniquifier's " (999)" or "-<UUID>" suffix. The
        // extension is kept intact unless it alone is absurd,
        // in which case it is byte-truncated too.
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


/// Full-screen native image viewer for blob:/data:
/// attachment previews: pinch zoom, double-tap zoom,
/// close button. Presented only from a user tap on a
/// page image preview (see presentImagePreview).
final class ImagePreviewViewController: UIViewController,
    UIScrollViewDelegate {
    private let image: UIImage
    private let scrollView = UIScrollView()
    private let imageView = UIImageView()

    init(image: UIImage) {
        self.image = image
        super.init(nibName: nil, bundle: nil)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    override func viewDidLoad() {
        super.viewDidLoad()
        view.backgroundColor = .black
        scrollView.delegate = self
        scrollView.minimumZoomScale = 1
        scrollView.maximumZoomScale = 4
        scrollView.showsVerticalScrollIndicator = false
        scrollView.showsHorizontalScrollIndicator = false
        scrollView.translatesAutoresizingMaskIntoConstraints = false
        view.addSubview(scrollView)
        NSLayoutConstraint.activate([
            scrollView.leadingAnchor.constraint(
                equalTo: view.leadingAnchor
            ),
            scrollView.trailingAnchor.constraint(
                equalTo: view.trailingAnchor
            ),
            scrollView.topAnchor.constraint(
                equalTo: view.topAnchor
            ),
            scrollView.bottomAnchor.constraint(
                equalTo: view.bottomAnchor
            )
        ])
        imageView.image = image
        imageView.contentMode = .scaleAspectFit
        imageView.isUserInteractionEnabled = true
        scrollView.addSubview(imageView)
        let doubleTap = UITapGestureRecognizer(
            target: self, action: #selector(handleDoubleTap)
        )
        doubleTap.numberOfTapsRequired = 2
        view.addGestureRecognizer(doubleTap)
        let close = UIButton(type: .system)
        close.setImage(
            UIImage(systemName: "xmark.circle.fill"), for: .normal
        )
        close.tintColor = .white
        close.translatesAutoresizingMaskIntoConstraints = false
        close.addTarget(
            self, action: #selector(closeViewer), for: .touchUpInside
        )
        view.addSubview(close)
        NSLayoutConstraint.activate([
            close.topAnchor.constraint(
                equalTo: view.safeAreaLayoutGuide.topAnchor,
                constant: 12
            ),
            close.trailingAnchor.constraint(
                equalTo: view.safeAreaLayoutGuide.trailingAnchor,
                constant: -16
            ),
            close.widthAnchor.constraint(equalToConstant: 36),
            close.heightAnchor.constraint(equalToConstant: 36)
        ])
    }

    override func viewDidLayoutSubviews() {
        super.viewDidLayoutSubviews()
        let bounds = scrollView.bounds
        guard bounds.width > 0, bounds.height > 0 else { return }
        if scrollView.zoomScale == 1 {
            imageView.frame = bounds
            scrollView.contentSize = bounds.size
        }
    }

    func viewForZooming(
        in scrollView: UIScrollView
    ) -> UIView? {
        imageView
    }

    @objc private func handleDoubleTap() {
        let target: CGFloat = scrollView.zoomScale > 1 ? 1 : 2.5
        scrollView.setZoomScale(target, animated: true)
    }

    @objc private func closeViewer() {
        dismiss(animated: true)
    }
}
