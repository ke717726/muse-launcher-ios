import Combine
import Foundation
import SwiftUI
import WebKit

enum AccountTaskStatus: String, Equatable, Sendable {
    case waitingApproval
    case running
    case idle
    case unknown
    case notActivated
    /// Was activated (and probed) but its web view was evicted
    /// under the live cap; the last snapshot is retained.
    case dormant
}

struct AccountTaskSnapshot: Identifiable, Equatable, Sendable {
    var accountID: UUID
    var accountName: String
    var status: AccountTaskStatus
    var title: String
    var urlString: String
    var summary: String
    var updatedAt: Date

    var id: UUID { accountID }
}

struct TaskBoardHistoryItem: Identifiable, Equatable, Sendable {
    var id: UUID
    var accountID: UUID
    var accountName: String
    var title: String
    var urlString: String
    var finishedAt: Date
    var wasWaitingApproval: Bool
}

/// Foreground-only task board. Polls activated accounts' web views with
/// the injected probe snapshot; nothing runs while the app is backgrounded
/// (iOS freezes web-view JavaScript there anyway). In-memory only.
@MainActor
final class TaskBoardStore: ObservableObject {
    @Published private(set) var snapshots: [UUID: AccountTaskSnapshot] = [:]
    @Published private(set) var history: [TaskBoardHistoryItem] = []
    @Published private(set) var isRefreshing = false
    private(set) var lastRefreshedAt: Date?

    private var previousStatuses: [UUID: AccountTaskStatus] = [:]
    private var refreshInFlight = false
    /// A manual (spinner) refresh requested while a poll was
    /// already in flight: queued with its own parameters and
    /// run once the current pass finishes, instead of being
    /// silently dropped (the tap did nothing, no spinner).
    private struct QueuedRefresh {
        var accounts: [Account]
        var activatedIDs: Set<UUID>
        var webViewStore: WebViewStore
    }
    private var queuedRefresh: QueuedRefresh?

    /// Weak web-view identity carried through a probe pass
    /// (WKWebView itself is not Sendable; everything
    /// here is MainActor-confined).
    private final class WeakWebViewBox: @unchecked Sendable {
        weak var webView: WKWebView?
        init(_ webView: WKWebView) { self.webView = webView }
    }

    var badgeStatus: AccountTaskStatus? {
        let statuses = snapshots.values.map(\.status)
        if statuses.contains(.waitingApproval) { return .waitingApproval }
        if statuses.contains(.running) { return .running }
        if !history.isEmpty { return .idle }
        return nil
    }

    // MARK: - GCD polling (P1-2)

    /// One poll tick's inputs, re-read live by the provider
    /// on every tick (accounts, activation, modal/foreground
    /// gates all change between ticks).
    struct PollContext {
        var accounts: [Account]
        var activatedIDs: Set<UUID>
        var webViewStore: WebViewStore
    }

    /// Cancellation handle for one refresh pass, replacing
    /// Task cancellation on the GCD path: stopPolling
    /// cancels the in-flight poll pass, which then breaks
    /// between probes and publishes nothing, exactly as the
    /// cancelled .task loop did. MainActor-confined.
    final class RefreshToken {
        private(set) var isCancelled = false
        func cancel() { isCancelled = true }
    }

    /// Poll cadence: first refresh one interval after the
    /// start, then one interval after each pass finishes
    /// (the old sleep-then-refresh loop's timing).
    private static let pollInterval: TimeInterval = 4
    /// P3-1: at most this many accounts probed per round,
    /// rotating through the rest on later rounds, and a
    /// whole round's probing bounded by this budget --
    /// a hung page used to stretch a round to N x timeout.
    private static let maxProbesPerRound = 3
    private static let probeRoundBudget: TimeInterval = 6
    /// Hard timeout per probe evaluation.
    private static let evaluateTimeout: TimeInterval = 2

    /// Non-nil while polling. Stored provider retains the
    /// caller's live-state captures; stopPolling clears it,
    /// breaking that retain.
    private var pollProvider: (() -> PollContext?)?
    private var pollWorkItem: DispatchWorkItem?
    private var pollGeneration = 0
    private var pollRefreshToken: RefreshToken?
    /// Last account probed in a rotated (>maxProbesPerRound)
    /// round; the next round starts after it.
    private var probeRotationCursorID: UUID?

    /// Start GCD recursive polling. Idempotent: a second
    /// call while polling only swaps in the fresher
    /// provider, never double-schedules. Main queue only
    /// (the provider reads view/store state).
    func startPolling(provider: @escaping () -> PollContext?) {
        if pollProvider != nil {
            pollProvider = provider
            return
        }
        pollProvider = provider
        pollGeneration += 1
        scheduleNextPoll(generation: pollGeneration)
    }

    func stopPolling() {
        pollProvider = nil
        pollWorkItem?.cancel()
        pollWorkItem = nil
        pollGeneration += 1
        pollRefreshToken?.cancel()
        pollRefreshToken = nil
    }

    private func scheduleNextPoll(generation: Int) {
        let item = DispatchWorkItem { [weak self] in
            MainActor.assumeIsolated {
                self?.pollTick(generation: generation)
            }
        }
        pollWorkItem = item
        DispatchQueue.main.asyncAfter(
            deadline: .now() + Self.pollInterval, execute: item
        )
    }

    private func pollTick(generation: Int) {
        guard generation == pollGeneration,
              let provider = pollProvider else { return }
        // Gate closed this tick (modal up, backgrounded,
        // keyboard deferring, board disabled): skip the
        // refresh, keep the cadence.
        guard let context = provider() else {
            scheduleNextPoll(generation: generation)
            return
        }
        pollRefreshToken = refresh(
            accounts: context.accounts,
            activatedIDs: context.activatedIDs,
            webViewStore: context.webViewStore
        ) { [weak self] in
            guard let self,
                  generation == pollGeneration,
                  pollProvider != nil else { return }
            pollRefreshToken = nil
            scheduleNextPoll(generation: generation)
        }
    }

    // MARK: - Refresh

    /// Completion-based refresh (the GCD path). Completion
    /// fires exactly once, on the main queue: immediately
    /// when the pass coalesces into / queues behind an
    /// in-flight pass or the keyboard gate skips it (the
    /// old async version returned at those points too),
    /// otherwise when the pass (plus any queued manual
    /// re-run) finishes.
    @discardableResult
    func refresh(accounts: [Account], activatedIDs: Set<UUID>,
                 webViewStore: WebViewStore, showSpinner: Bool = false,
                 completion: @escaping () -> Void) -> RefreshToken {
        let token = RefreshToken()
        if refreshInFlight {
            // Background polls coalesce into the running pass;
            // a manual refresh queues one re-run with fresh
            // parameters and shows the spinner meanwhile.
            if showSpinner {
                queuedRefresh = QueuedRefresh(
                    accounts: accounts,
                    activatedIDs: activatedIDs,
                    webViewStore: webViewStore
                )
                if !isRefreshing { isRefreshing = true }
            }
            completion()
            return token
        }
        if KeyboardActivityCenter.shared.isVisible, !showSpinner {
            completion()
            return token
        }
        refreshInFlight = true
        if showSpinner, !isRefreshing { isRefreshing = true }
        runPass(
            QueuedRefresh(
                accounts: accounts,
                activatedIDs: activatedIDs,
                webViewStore: webViewStore
            ),
            token: token
        ) { [weak self] in
            guard let self else {
                completion()
                return
            }
            refreshInFlight = false
            queuedRefresh = nil
            if isRefreshing { isRefreshing = false }
            completion()
        }
        return token
    }

    /// Async shell over the completion refresh, for any
    /// async caller. The poll/sheet paths use the
    /// completion form directly; this shell is the only
    /// place a Task still waits on the board, and it waits
    /// by polling a box -- no continuation anywhere in
    /// this file. Cancelling the shell's task cancels the
    /// pass token; the shell still returns only once the
    /// pass has wound down, as the old async refresh did.
    func refresh(accounts: [Account], activatedIDs: Set<UUID>,
                 webViewStore: WebViewStore,
                 showSpinner: Bool = false) async {
        let box = CompletionBox<Bool>()
        let token = refresh(
            accounts: accounts, activatedIDs: activatedIDs,
            webViewStore: webViewStore, showSpinner: showSpinner
        ) { box.set(true) }
        while box.value == nil {
            if Task.isCancelled { token.cancel() }
            try? await Task.sleep(nanoseconds: 200_000_000)
        }
    }

    /// One pass, then the queued manual re-run if one
    /// arrived meanwhile (and this pass was not cancelled).
    private func runPass(_ pass: QueuedRefresh, token: RefreshToken,
                         completion: @escaping () -> Void) {
        refreshOnce(
            accounts: pass.accounts,
            activatedIDs: pass.activatedIDs,
            webViewStore: pass.webViewStore,
            token: token
        ) { [weak self] in
            guard let self, !token.isCancelled,
                  let queued = queuedRefresh else {
                completion()
                return
            }
            queuedRefresh = nil
            runPass(queued, token: token, completion: completion)
        }
    }

    /// Lock-guarded one-shot value for the async shells.
    private final class CompletionBox<T>: @unchecked Sendable {
        private let lock = NSLock()
        private var stored: T?
        var value: T? {
            lock.lock()
            defer { lock.unlock() }
            return stored
        }
        func set(_ newValue: T) {
            lock.lock()
            stored = newValue
            lock.unlock()
        }
    }

    private func refreshOnce(accounts: [Account], activatedIDs: Set<UUID>,
                             webViewStore: WebViewStore,
                             token: RefreshToken,
                             completion: @escaping () -> Void) {
        // Assemble locally, publish once at the end: assigning
        // into the @Published dictionary per account fired an
        // objectWillChange (and a ContentView/badge re-render)
        // for every account on every poll.
        var nextSnapshots = snapshots
        var newHistoryItems: [TaskBoardHistoryItem] = []
        // Probe live accounts sequentially; each probe times
        // out on its own, results applied below in order.
        var probed: [UUID: (AccountTaskSnapshot, WeakWebViewBox)] = [:]
        let probeTargets: [(Account, WKWebView)] = accounts.compactMap {
            account in
            guard activatedIDs.contains(account.id),
                  let webView = webViewStore
                      .existingWebView(for: account.id) else {
                return nil
            }
            return (account, webView)
        }
        // P3-1 rotation: with more live accounts than the
        // per-round cap, probe the next slice after the
        // last probed account (wrapping); the rest keep
        // their previous row this round and are probed on
        // a later round. At or under the cap every account
        // is probed in list order, as before.
        let selectedTargets: [(Account, WKWebView)]
        var skippedLiveIDs: Set<UUID> = []
        if probeTargets.count > Self.maxProbesPerRound {
            let start = probeRotationCursorID
                .flatMap { cursor in
                    probeTargets.firstIndex { $0.0.id == cursor }
                }
                .map { ($0 + 1) % probeTargets.count } ?? 0
            let rotated = Array(probeTargets[start...])
                + Array(probeTargets[..<start])
            selectedTargets = Array(
                rotated.prefix(Self.maxProbesPerRound)
            )
            skippedLiveIDs = Set(
                rotated.dropFirst(Self.maxProbesPerRound)
                    .map(\.0.id)
            )
        } else {
            selectedTargets = probeTargets
        }
        var lastProbedID: UUID?
        let probeDeadline = Date().addingTimeInterval(
            Self.probeRoundBudget
        )

        func publish() {
            // Cancelled mid-refresh: publish nothing. The partial
            // probe set would otherwise overwrite live rows with
            // unknown/dormant guesses.
            guard !token.isCancelled else {
                completion()
                return
            }
            if probeTargets.count > Self.maxProbesPerRound {
                if let lastProbedID {
                    probeRotationCursorID = lastProbedID
                }
            } else {
                probeRotationCursorID = nil
            }
            for account in accounts {
                // Live but not probed this round (rotation or
                // budget): keep the previous row untouched --
                // it is not dormant, its page is right there.
                // A never-probed account gets an honest
                // unknown row so it still appears.
                if skippedLiveIDs.contains(account.id),
                   activatedIDs.contains(account.id),
                   webViewStore.existingWebView(for: account.id)
                       != nil {
                    if nextSnapshots[account.id] == nil {
                        nextSnapshots[account.id] =
                            AccountTaskSnapshot(
                                accountID: account.id,
                                accountName: account.displayName,
                                status: .unknown,
                                title: "", urlString: "",
                                summary: "", updatedAt: Date()
                            )
                    }
                    continue
                }
                // The probed page must still be this account's
                // live page: evicted/deleted/rebuilt during the
                // probe means the snapshot describes a page that
                // no longer exists, so it falls into the
                // dormant/notActivated path below and records no
                // history transition.
                let probedEntry = probed[account.id]
                let probeStillLive = probedEntry.map {
                    webViewStore.existingWebView(for: account.id) === $0.1.webView
                } ?? false
                guard activatedIDs.contains(account.id),
                      probeStillLive else {
                    // Activated but no live web view = evicted under
                    // the cap: mark dormant and keep the last known
                    // title/summary/url instead of blanking the row.
                    // Never-activated accounts stay notActivated.
                    // previousStatuses is left untouched so a
                    // running -> dormant -> idle sequence still
                    // records its history transition on return.
                    let previous = nextSnapshots[account.id]
                    let isDormant = activatedIDs.contains(account.id)
                    let idle = AccountTaskSnapshot(
                        accountID: account.id, accountName: account.displayName,
                        status: isDormant ? .dormant : .notActivated,
                        title: isDormant ? (previous?.title ?? "") : "",
                        urlString: isDormant ? (previous?.urlString ?? "") : "",
                        summary: isDormant ? (previous?.summary ?? "") : "",
                        updatedAt: previous?.updatedAt ?? Date()
                    )
                    if nextSnapshots[account.id] != idle {
                        nextSnapshots[account.id] = idle
                    }
                    continue
                }
                guard let snapshot = probedEntry?.0 else { continue }
                // A transient unknown (probe timeout / lease held
                // by a hung evaluation) is not evidence the task
                // state changed: keep the last known row instead
                // of flapping to unknown, and leave
                // previousStatuses untouched so a later idle
                // still records the running -> idle transition.
                if snapshot.status == .unknown,
                   let previous = nextSnapshots[account.id],
                   previous.status != .unknown,
                   previous.status != .notActivated,
                   previous.status != .dormant,
                   // Bounded: a page wedged past a minute reports
                   // unknown honestly instead of a stale running.
                   Date().timeIntervalSince(previous.updatedAt) < 60 {
                    var kept = previous
                    kept.accountName = account.displayName
                    if kept != previous {
                        nextSnapshots[account.id] = kept
                    }
                    continue
                }
                if let item = recordTransition(snapshot) {
                    newHistoryItems.append(item)
                }
                // Ignore updatedAt churn: only publish on real change.
                if var old = nextSnapshots[account.id] {
                    let newUpdated = snapshot.updatedAt
                    old.updatedAt = newUpdated
                    if old != snapshot { nextSnapshots[account.id] = snapshot }
                } else { nextSnapshots[account.id] = snapshot }
            }
            let liveIDs = Set(accounts.map(\.id))
            nextSnapshots = nextSnapshots.filter { liveIDs.contains($0.key) }
            previousStatuses = previousStatuses.filter { liveIDs.contains($0.key) }
            newHistoryItems = newHistoryItems.filter {
                liveIDs.contains($0.accountID)
            }
            if history.contains(where: { !liveIDs.contains($0.accountID) }) {
                history = history.filter { liveIDs.contains($0.accountID) }
            }
            var changed = false
            if nextSnapshots != snapshots {
                snapshots = nextSnapshots
                changed = true
            }
            if !newHistoryItems.isEmpty {
                // Preserve the old insert-at-0 order (later accounts
                // first) in a single publish, capped at 50.
                history = Array(
                    (Array(newHistoryItems.reversed()) + history).prefix(50)
                )
                changed = true
            }
            if changed { lastRefreshedAt = Date() }
            completion()
        }

        // Sequential probes, no withTaskGroup (build 22
        // crash class): each probe has its own hard timeout,
        // so one hung page delays the board by at most that
        // timeout instead of wedging every later poll. The
        // round deadline additionally caps the total (P3-1):
        // accounts past it keep their row and rotate in
        // next round.
        func probeNext(_ index: Int) {
            guard !token.isCancelled, index < selectedTargets.count
            else {
                publish()
                return
            }
            guard Date() < probeDeadline else {
                skippedLiveIDs.formUnion(
                    selectedTargets[index...].map(\.0.id)
                )
                publish()
                return
            }
            let (account, webView) = selectedTargets[index]
            Self.probe(
                webView: webView, account: account,
                webViewStore: webViewStore, token: token,
                deadline: probeDeadline
            ) { snapshot in
                probed[account.id] = (snapshot, WeakWebViewBox(webView))
                lastProbedID = account.id
                probeNext(index + 1)
            }
        }
        probeNext(0)
    }

    /// Returns the history item for a running/waiting -> idle
    /// transition; the caller batches items into one publish.
    private func recordTransition(
        _ snapshot: AccountTaskSnapshot
    ) -> TaskBoardHistoryItem? {
        // Unknown is a failed read, not a state: it must not
        // overwrite the last known status (running ->
        // unknown -> idle would lose the history entry).
        guard snapshot.status != .unknown else { return nil }
        let previous = previousStatuses[snapshot.accountID]
        previousStatuses[snapshot.accountID] = snapshot.status
        guard let previous,
              previous == .running || previous == .waitingApproval,
              snapshot.status == .idle else {
            return nil
        }
        return TaskBoardHistoryItem(
            id: UUID(),
            accountID: snapshot.accountID,
            accountName: snapshot.accountName,
            title: snapshot.title,
            urlString: snapshot.urlString,
            finishedAt: Date(),
            wasWaitingApproval: previous == .waitingApproval
        )
    }

    /// Web views with a probe evaluation still outstanding. A
    /// timed-out evaluation keeps running in the page; stacking
    /// another one on the same web view every poll would pile
    /// up behind a hung renderer, so later probes skip until
    /// the outstanding one actually finishes.
    private struct ProbeLease {
        weak var webView: WKWebView?
        var startedAt: Date
        var token: UUID
    }
    private static var probesInFlight: [ObjectIdentifier: ProbeLease] = [:]

    /// `.value` is what the script answered (a JSON string, or
    /// nil for JS null = probe not installed). `.unavailable`
    /// is no answer at all: timeout, lease held by an earlier
    /// hung evaluation, or cancellation. Conflating the two
    /// made a timed-out snapshot look like "not installed",
    /// so the caller stacked the start script behind the
    /// hung evaluation the lease exists to avoid.
    private enum ProbeEvalResult {
        case value(String?)
        case unavailable
    }

    /// `evaluateJavaScript` with a hard timeout, completion
    /// form (P1-2): no continuation, the timeout is a GCD
    /// work item on the main queue and the JS completion
    /// handler answers directly. Without the bound, one
    /// busy/hung page wedged `refresh` -- and with it every
    /// future poll -- forever. Completion fires exactly
    /// once on the main queue.
    private static func evaluate(
        _ script: String,
        in webView: WKWebView,
        timeout: TimeInterval = 2,
        completion: @escaping (ProbeEvalResult) -> Void
    ) {
        let id = ObjectIdentifier(webView)
        // Lease expiry: a hung evaluation must not block probes
        // forever, and a recycled ObjectIdentifier (deallocated
        // web view) must not block its successor. After 30s a
        // fresh probe may stack; the outstanding one still
        // cleans up only its own lease.
        probesInFlight = probesInFlight.filter {
            $0.value.webView != nil
                && Date().timeIntervalSince($0.value.startedAt) < 30
        }
        guard timeout > 0, timeout <= 60 else {
            completion(.unavailable)
            return
        }
        guard probesInFlight.count < 128 else {
            completion(.unavailable)
            return
        }
        guard probesInFlight[id] == nil else {
            completion(.unavailable)
            return
        }
        let leaseToken = UUID()
        probesInFlight[id] = ProbeLease(
            webView: webView, startedAt: Date(), token: leaseToken
        )
        let once = ProbeOnce(completion: completion)
        once.startTimeout(seconds: timeout)
        webView.evaluateJavaScript(script) { raw, _ in
            // Hop to the main queue explicitly rather than
            // assuming the handler's queue: lease state is
            // MainActor-confined. A JS error answers nil,
            // exactly as the old try? await did.
            DispatchQueue.main.async {
                MainActor.assumeIsolated {
                    // Token, not start-date equality: a lease
                    // taken over after expiry (or a recycled
                    // ObjectIdentifier) must not be cleared by
                    // this evaluation finishing late.
                    if probesInFlight[id]?.token == leaseToken {
                        probesInFlight.removeValue(forKey: id)
                    }
                    once.finish(.value(raw as? String))
                }
            }
        }
    }

    /// Async shell over the completion evaluate, retained
    /// for async callers; the probe chain uses the
    /// completion form directly. Waits by polling a box --
    /// no continuation -- and, like the old async evaluate
    /// (which had no cancellation handler), returns only
    /// when the evaluation answers or times out.
    private static func evaluate(
        _ script: String,
        in webView: WKWebView,
        timeout: TimeInterval = 2
    ) async -> ProbeEvalResult {
        let box = CompletionBox<ProbeEvalResult>()
        evaluate(script, in: webView, timeout: timeout) {
            box.set($0)
        }
        while box.value == nil {
            try? await Task.sleep(nanoseconds: 200_000_000)
        }
        return box.value ?? .unavailable
    }

    /// Finish-once box for the timeout/answer race above.
    /// Whichever side finishes first delivers the result
    /// on the main queue; the loser is dropped and the
    /// GCD timeout is cancelled on delivery.
    private final class ProbeOnce: @unchecked Sendable {
        private let lock = NSLock()
        private var finished = false
        private var timeoutItem: DispatchWorkItem?
        private let completion: (ProbeEvalResult) -> Void

        init(completion: @escaping (ProbeEvalResult) -> Void) {
            self.completion = completion
        }

        func startTimeout(seconds: TimeInterval) {
            let item = DispatchWorkItem { [weak self] in
                self?.finish(.unavailable)
            }
            lock.lock()
            if finished {
                lock.unlock()
                item.cancel()
            } else {
                timeoutItem = item
                lock.unlock()
                DispatchQueue.main.asyncAfter(
                    deadline: .now() + seconds, execute: item
                )
            }
        }

        func finish(_ value: ProbeEvalResult) {
            lock.lock()
            guard !finished else {
                lock.unlock()
                return
            }
            finished = true
            let timeout = timeoutItem
            timeoutItem = nil
            lock.unlock()
            timeout?.cancel()
            let completion = completion
            DispatchQueue.main.async {
                MainActor.assumeIsolated {
                    completion(value)
                }
            }
        }
    }

    private static func probe(
        webView: WKWebView, account: Account,
        webViewStore: WebViewStore, token: RefreshToken,
        deadline: Date,
        completion: @escaping (AccountTaskSnapshot) -> Void
    ) {
        func unknown() -> AccountTaskSnapshot {
            AccountTaskSnapshot(
                accountID: account.id,
                accountName: account.displayName,
                status: .unknown,
                title: String((webView.title ?? "").prefix(160)),
                urlString: String(
                    (webView.url?.absoluteString ?? "").prefix(2048)
                ),
                summary: "",
                updatedAt: Date()
            )
        }
        // Per-evaluation timeout, additionally capped by
        // the round deadline (P3-1) so a round's probing
        // stays inside its budget even when one account
        // needs all three evaluations.
        func cappedTimeout() -> TimeInterval {
            min(
                evaluateTimeout,
                deadline.timeIntervalSinceNow
            )
        }
        // nil object + notInstalled: script answered null.
        // nil object + !notInstalled: no answer (timeout /
        // lease / budget) -- do not stack more evaluations.
        func readSnapshot(
            _ done: @escaping ([String: Any]?, Bool) -> Void
        ) {
            let timeout = cappedTimeout()
            guard timeout > 0.05 else {
                done(nil, false)
                return
            }
            Self.evaluate(
                InjectedScripts.taskProbeSnapshotScript,
                in: webView, timeout: timeout
            ) { result in
                switch result {
                case .unavailable:
                    done(nil, false)
                case .value(nil):
                    done(nil, true)
                case .value(let json?):
                    guard json.utf8.count <= 64 * 1024,
                          let data = json.data(using: .utf8),
                          let object = try? JSONSerialization
                              .jsonObject(with: data)
                              as? [String: Any] else {
                        done(nil, false)
                        return
                    }
                    done(object, false)
                }
            }
        }
        func finish(_ object: [String: Any]?) {
            guard let object else {
                completion(unknown())
                return
            }
            let status = AccountTaskStatus(
                rawValue: object["status"] as? String ?? ""
            ) ?? .unknown
            completion(AccountTaskSnapshot(
                accountID: account.id,
                accountName: account.displayName,
                status: status,
                title: String(
                    (object["title"] as? String ?? "").prefix(160)
                ),
                urlString: String(
                    (object["url"] as? String ?? "").prefix(2048)
                ),
                summary: String(
                    (object["summary"] as? String ?? "").prefix(200)
                ),
                updatedAt: Date()
            ))
        }
        // Snapshot first; install the probe only when the page
        // does not have it yet (snapshot script returns null,
        // as opposed to timing out). The old order
        // re-evaluated the full start script — parse included
        // — for every account on every poll even though it
        // early-returns when already running. The first
        // snapshot after installation may still be
        // approximate, as before.
        readSnapshot { object, notInstalled in
            // A modal that rose during the snapshot read --
            // native (JS alert, download notice; suspends
            // through WebViewStore's counted path without
            // flipping SwiftUI state) or SwiftUI -- must not
            // have the probe installed behind it: that is what
            // the suspension stopped. The row reports unknown
            // this round; the next poll after dismissal
            // installs it. A manual refresh from the task-board
            // sheet still reads an already-installed probe's
            // snapshot above; it just does not install a new
            // one behind its own sheet.
            guard object == nil, notInstalled,
                  !token.isCancelled,
                  !webViewStore.isPageInteractionSuspended else {
                finish(object)
                return
            }
            let timeout = cappedTimeout()
            guard timeout > 0.05 else {
                finish(nil)
                return
            }
            Self.evaluate(
                InjectedScripts.taskProbeStartScript,
                in: webView, timeout: timeout
            ) { _ in
                readSnapshot { object, _ in
                    finish(object)
                }
            }
        }
    }
}

struct TaskBoardView: View {
    @ObservedObject var store: AccountStore
    @ObservedObject var taskBoard: TaskBoardStore
    /// Plain reference (refresh action only): observing it
    /// re-rendered this list on every navigation-state publish.
    var webViewStore: WebViewStore
    var activatedIDs: Set<UUID>
    var onOpen: (Account, URL?) -> Void

    @Environment(\.dismiss) private var dismiss

    private var orderedSnapshots: [AccountTaskSnapshot] {
        store.accounts.compactMap { taskBoard.snapshots[$0.id] }
    }

    var body: some View {
        let snapshots = orderedSnapshots
        return NavigationStack {
            List {
                Section(store.t("task_board_accounts")) {
                    if snapshots.isEmpty {
                        Text(store.t("task_board_empty"))
                            .foregroundStyle(.secondary)
                    }
                    ForEach(snapshots) { snapshot in
                        row(for: snapshot)
                    }
                }
                if !taskBoard.history.isEmpty {
                    Section(store.t("task_board_recent")) {
                        ForEach(taskBoard.history) { item in
                            Button {
                                open(accountID: item.accountID, urlString: item.urlString)
                            } label: {
                                VStack(alignment: .leading, spacing: 2) {
                                    Text(item.title.isEmpty ? item.accountName : item.title)
                                        .foregroundStyle(.primary)
                                        .lineLimit(1)
                                    Text("\(item.accountName) · \(timeText(item.finishedAt))")
                                        .font(.caption)
                                        .foregroundStyle(.secondary)
                                }
                            }
                            .buttonStyle(.plain)
                        }
                    }
                }
                Section {
                    Text(store.t("task_board_note"))
                        .font(.footnote)
                        .foregroundStyle(.secondary)
                }
            }
            .navigationTitle(store.t("task_board"))
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button(store.t("done")) { dismiss() }
                }
                ToolbarItem(placement: .primaryAction) {
                    Button {
                        refresh()
                    } label: {
                        if taskBoard.isRefreshing {
                            ProgressView()
                        } else {
                            Image(systemName: "arrow.clockwise")
                        }
                    }
                    .accessibilityLabel(store.t("reload"))
                }
            }
            .onAppear {
                // One refresh on open only (P1-7: GCD hop,
                // not .task). Periodic polling has a single
                // owner -- the store's GCD scheduler driven
                // by ContentView, which keeps running under
                // this sheet and also drives the toolbar
                // badge. This view used to run its own
                // identical 4s loop, so with the sheet open
                // every account was probed twice per cycle.
                DispatchQueue.main.async {
                    MainActor.assumeIsolated { refresh() }
                }
            }
        }
    }

    private func row(for snapshot: AccountTaskSnapshot) -> some View {
        Button {
            open(accountID: snapshot.accountID, urlString: snapshot.urlString)
        } label: {
            HStack(spacing: 12) {
                Circle()
                    .fill(statusColor(snapshot.status))
                    .frame(width: 11, height: 11)
                VStack(alignment: .leading, spacing: 2) {
                    Text(snapshot.accountName)
                        .font(.body.weight(.semibold))
                        .foregroundStyle(.primary)
                        .lineLimit(1)
                    Text(statusText(snapshot.status))
                        .font(.caption)
                        .foregroundStyle(.secondary)
                    if !snapshot.summary.isEmpty {
                        Text(snapshot.summary)
                            .font(.caption2)
                            .foregroundStyle(.secondary)
                            .lineLimit(2)
                    } else if !snapshot.title.isEmpty, snapshot.status != .notActivated {
                        Text(snapshot.title)
                            .font(.caption2)
                            .foregroundStyle(.secondary)
                            .lineLimit(1)
                    }
                }
                Spacer()
                Image(systemName: "chevron.right")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
    }

    private func refresh() {
        taskBoard.refresh(
            accounts: store.accounts,
            activatedIDs: activatedIDs,
            webViewStore: webViewStore, showSpinner: true
        ) {}
    }

    private func open(accountID: UUID, urlString: String) {
        guard let account = store.accounts.first(where: { $0.id == accountID }) else {
            return
        }
        // Scheme matters, not just host: a harvested
        // "javascript://muse.ai/..." or "file://muse.ai/..."
        // string satisfied the host check alone.
        let url = URL(string: String(urlString.prefix(4096))).flatMap {
            // No userinfo or nonstandard port either: a harvested
            // "https://user@muse.ai:8443/..." is not a page this
            // account was on.
            $0.scheme?.lowercased() == "https"
                && URLPolicy.isMuseHost($0.host)
                && $0.user == nil && $0.password == nil
                && $0.port == nil ? $0 : nil
        }
        onOpen(account, url)
        dismiss()
    }

    private func statusColor(_ status: AccountTaskStatus) -> Color {
        switch status {
        case .waitingApproval: return .orange
        case .running: return .blue
        case .idle: return .green
        case .unknown, .notActivated, .dormant: return .secondary
        }
    }

    private func statusText(_ status: AccountTaskStatus) -> String {
        switch status {
        case .waitingApproval: return store.t("task_status_waiting")
        case .running: return store.t("task_status_running")
        case .idle: return store.t("task_status_idle")
        case .unknown: return store.t("task_status_unknown")
        case .notActivated: return store.t("task_status_not_activated")
        case .dormant: return store.t("task_status_dormant")
        }
    }

    /// Shared formatter (was allocated per history row per pass).
    private static let timeFormatter: DateFormatter = {
        let formatter = DateFormatter()
        formatter.dateStyle = .none
        formatter.timeStyle = .short
        return formatter
    }()

    private func timeText(_ date: Date) -> String {
        Self.timeFormatter.string(from: date)
    }
}
