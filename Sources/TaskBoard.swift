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

    /// Weak web-view identity carried through the probe task
    /// group (WKWebView itself is not Sendable; everything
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

    func refresh(accounts: [Account], activatedIDs: Set<UUID>,
                 webViewStore: WebViewStore, showSpinner: Bool = false) async {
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
            return
        }
        if KeyboardActivityCenter.shared.isVisible, !showSpinner { return }
        refreshInFlight = true
        if showSpinner, !isRefreshing { isRefreshing = true }
        defer {
            refreshInFlight = false
            queuedRefresh = nil
            if isRefreshing { isRefreshing = false }
        }
        var current: QueuedRefresh? = QueuedRefresh(
            accounts: accounts,
            activatedIDs: activatedIDs,
            webViewStore: webViewStore
        )
        while let pass = current {
            current = nil
            await refreshOnce(
                accounts: pass.accounts,
                activatedIDs: pass.activatedIDs,
                webViewStore: pass.webViewStore
            )
            if !Task.isCancelled {
                current = queuedRefresh
            }
            queuedRefresh = nil
        }
    }

    private func refreshOnce(accounts: [Account], activatedIDs: Set<UUID>,
                             webViewStore: WebViewStore) async {
        // Assemble locally, publish once at the end: assigning
        // into the @Published dictionary per account fired an
        // objectWillChange (and a ContentView/badge re-render)
        // for every account on every poll.
        var nextSnapshots = snapshots
        var newHistoryItems: [TaskBoardHistoryItem] = []
        // Probe live accounts concurrently: sequential awaits
        // meant one hung page (evaluateJavaScript never
        // returning) stalled the whole board and, with
        // refreshInFlight latched, every later poll too. Each
        // probe now times out on its own; results are applied
        // below in account order.
        var probed: [UUID: (AccountTaskSnapshot, WeakWebViewBox)] = [:]
        // At most 8 probes in flight: every activated account
        // at once meant dozens of concurrent JS evaluations
        // (each up to 3 round trips) on every poll.
        let probeTargets: [(Account, WKWebView)] = accounts.compactMap {
            account in
            guard activatedIDs.contains(account.id),
                  let webView = webViewStore
                      .existingWebView(for: account.id) else {
                return nil
            }
            return (account, webView)
        }
        await withTaskGroup(
            of: (UUID, AccountTaskSnapshot, WeakWebViewBox).self
        ) { group in
            var nextIndex = 0
            func addNext() {
                guard nextIndex < probeTargets.count else { return }
                let (account, webView) = probeTargets[nextIndex]
                nextIndex += 1
                group.addTask { @MainActor in
                    (account.id, await Self.probe(
                        webView: webView, account: account,
                        webViewStore: webViewStore
                    ), WeakWebViewBox(webView))
                }
            }
            for _ in 0..<min(8, probeTargets.count) { addNext() }
            for await (id, snapshot, webView) in group {
                probed[id] = (snapshot, webView)
                addNext()
            }
        }
        // Cancelled mid-refresh: publish nothing. The partial
        // probe set would otherwise overwrite live rows with
        // unknown/dormant guesses.
        guard !Task.isCancelled else { return }
        for account in accounts {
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

    /// `evaluateJavaScript` with a hard timeout. Without
    /// this, one busy/hung page wedged `refresh` -- and with
    /// it every future poll -- forever.
    private static func evaluate(
        _ script: String,
        in webView: WKWebView,
        timeout: TimeInterval = 2
    ) async -> ProbeEvalResult {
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
        guard timeout > 0, timeout <= 60, !Task.isCancelled else {
            return .unavailable
        }
        guard probesInFlight.count < 128 else { return .unavailable }
        guard probesInFlight[id] == nil else { return .unavailable }
        let leaseToken = UUID()
        probesInFlight[id] = ProbeLease(
            webView: webView, startedAt: Date(), token: leaseToken
        )
        let once = ProbeContinuation()
        return await withTaskCancellationHandler {
            await withCheckedContinuation { continuation in
                once.setContinuation(continuation)
                Task { @MainActor in
                    let raw = try? await webView.evaluateJavaScript(script)
                    // Token, not start-date equality: a lease
                    // taken over after expiry (or a recycled
                    // ObjectIdentifier) must not be cleared by
                    // this evaluation finishing late.
                    if probesInFlight[id]?.token == leaseToken {
                        probesInFlight.removeValue(forKey: id)
                    }
                    once.resume(.value(raw as? String))
                }
                once.startTimeout(
                    nanoseconds: UInt64(timeout * 1_000_000_000)
                )
            }
        } onCancel: {
            once.resume(.unavailable)
        }
    }

    /// Resume-once box for the timeout/cancel races above.
    /// A result arriving before the continuation registers
    /// (already-cancelled caller) is stored, not lost; the
    /// timeout task is cancelled on resume.
    private final class ProbeContinuation: @unchecked Sendable {
        private let lock = NSLock()
        private var continuation: CheckedContinuation<ProbeEvalResult, Never>?
        private var earlyResult: ProbeEvalResult?
        private var finished = false
        private var timeoutTask: Task<Void, Never>?

        func setContinuation(
            _ continuation: CheckedContinuation<ProbeEvalResult, Never>
        ) {
            lock.lock()
            if finished {
                let result = earlyResult ?? .unavailable
                earlyResult = nil
                lock.unlock()
                continuation.resume(returning: result)
                return
            }
            self.continuation = continuation
            lock.unlock()
        }

        func startTimeout(nanoseconds: UInt64) {
            let task = Task { [weak self] in
                try? await Task.sleep(nanoseconds: nanoseconds)
                guard !Task.isCancelled else { return }
                self?.resume(.unavailable)
            }
            lock.lock()
            if finished {
                lock.unlock()
                task.cancel()
            } else {
                timeoutTask = task
                lock.unlock()
            }
        }

        func resume(_ value: ProbeEvalResult) {
            lock.lock()
            guard !finished else {
                lock.unlock()
                return
            }
            finished = true
            let pending = continuation
            continuation = nil
            if pending == nil {
                earlyResult = value
            }
            let timeout = timeoutTask
            timeoutTask = nil
            lock.unlock()
            timeout?.cancel()
            pending?.resume(returning: value)
        }
    }

    private static func probe(
        webView: WKWebView, account: Account,
        webViewStore: WebViewStore
    ) async -> AccountTaskSnapshot {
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
        // nil object + notInstalled: script answered null.
        // nil object + !notInstalled: no answer (timeout /
        // lease / cancel) -- do not stack more evaluations.
        func readSnapshot() async -> (
            object: [String: Any]?, notInstalled: Bool
        ) {
            switch await Self.evaluate(
                InjectedScripts.taskProbeSnapshotScript,
                in: webView
            ) {
            case .unavailable:
                return (nil, false)
            case .value(nil):
                return (nil, true)
            case .value(let json?):
                guard json.utf8.count <= 64 * 1024,
                      let data = json.data(using: .utf8),
                      let object = try? JSONSerialization.jsonObject(
                          with: data
                      ) as? [String: Any] else {
                    return (nil, false)
                }
                return (object, false)
            }
        }
        // Snapshot first; install the probe only when the page
        // does not have it yet (snapshot script returns null,
        // as opposed to timing out). The old order
        // re-evaluated the full start script — parse included
        // — for every account on every poll even though it
        // early-returns when already running. The first
        // snapshot after installation may still be
        // approximate, as before.
        var (object, notInstalled) = await readSnapshot()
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
        if object == nil, notInstalled, !Task.isCancelled,
           !webViewStore.isPageInteractionSuspended {
            _ = await Self.evaluate(
                InjectedScripts.taskProbeStartScript,
                in: webView
            )
            (object, _) = await readSnapshot()
        }
        guard let object else {
            return unknown()
        }
        let status = AccountTaskStatus(rawValue: object["status"] as? String ?? "")
            ?? .unknown
        return AccountTaskSnapshot(
            accountID: account.id,
            accountName: account.displayName,
            status: status,
            title: String((object["title"] as? String ?? "").prefix(160)),
            urlString: String((object["url"] as? String ?? "").prefix(2048)),
            summary: String((object["summary"] as? String ?? "").prefix(200)),
            updatedAt: Date()
        )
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
            .task {
                // One refresh on open only. Periodic polling has a
                // single owner — ContentView's foreground 4s task,
                // which keeps running under this sheet and also
                // drives the toolbar badge. This view used to run
                // its own identical 4s loop, so with the sheet open
                // every account was probed twice per cycle.
                refresh()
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
        Task { @MainActor in
            await taskBoard.refresh(
                accounts: store.accounts,
                activatedIDs: activatedIDs,
                webViewStore: webViewStore, showSpinner: true
            )
        }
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
