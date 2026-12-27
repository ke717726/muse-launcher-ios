import Combine
import Foundation
import SwiftUI
import WebKit

enum AccountTaskStatus: String, Equatable {
    case waitingApproval
    case running
    case idle
    case unknown
    case notActivated
    /// Was activated (and probed) but its web view was evicted
    /// under the live cap; the last snapshot is retained.
    case dormant
}

struct AccountTaskSnapshot: Identifiable, Equatable {
    var accountID: UUID
    var accountName: String
    var status: AccountTaskStatus
    var title: String
    var urlString: String
    var summary: String
    var updatedAt: Date

    var id: UUID { accountID }
}

struct TaskBoardHistoryItem: Identifiable, Equatable {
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

    var badgeStatus: AccountTaskStatus? {
        let statuses = snapshots.values.map(\.status)
        if statuses.contains(.waitingApproval) { return .waitingApproval }
        if statuses.contains(.running) { return .running }
        if !history.isEmpty { return .idle }
        return nil
    }

    func refresh(accounts: [Account], activatedIDs: Set<UUID>,
                 webViewStore: WebViewStore, showSpinner: Bool = false) async {
        guard !refreshInFlight else { return }
        if KeyboardActivityCenter.shared.isBusyForPageWork,
           !showSpinner { return }
        refreshInFlight = true
        if showSpinner, !isRefreshing { isRefreshing = true }
        defer {
            refreshInFlight = false
            if showSpinner, isRefreshing { isRefreshing = false }
        }
        // Assemble locally, publish once at the end: assigning
        // into the @Published dictionary per account fired an
        // objectWillChange (and a ContentView/badge re-render)
        // for every account on every poll.
        var nextSnapshots = snapshots
        var newHistoryItems: [TaskBoardHistoryItem] = []
        for account in accounts {
            guard activatedIDs.contains(account.id),
                  let webView = webViewStore.existingWebView(for: account.id) else {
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
                    // Stable placeholder when never probed: a
                    // fresh Date() here made the snapshot differ
                    // on every poll, publishing (and re-rendering
                    // the badge/list) every cycle forever.
                    updatedAt: previous?.updatedAt ?? .distantPast
                )
                if nextSnapshots[account.id] != idle {
                    nextSnapshots[account.id] = idle
                }
                continue
            }
            // Re-check inside the loop: the keyboard can rise
            // while an earlier account's probe is awaited, and
            // probing the remaining accounts (DOM snapshot JS
            // per account) then competes with typing. Stop
            // here; unprobed accounts keep their previous
            // snapshot in nextSnapshots, and the next poll
            // after the keyboard hides picks them up. A manual
            // refresh (showSpinner) is the user explicitly
            // asking, so it runs through.
            if !showSpinner,
               KeyboardActivityCenter.shared.isBusyForPageWork {
                break
            }
            let snapshot = await Self.probe(
                webView: webView, account: account,
                allowDuringKeyboard: showSpinner
            )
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

    /// Resume-once box for the evaluate/timeout race below.
    /// MainActor-isolated: both racers (the evaluate
    /// completion, which WebKit calls on the main queue, and
    /// the main-queue timeout) resume through
    /// MainActor.assumeIsolated, so the flag needs no lock.
    @MainActor
    private final class EvaluationRace {
        private var resumed = false
        private let continuation: CheckedContinuation<String?, Never>
        var timeoutWorkItem: DispatchWorkItem?

        init(_ continuation: CheckedContinuation<String?, Never>) {
            self.continuation = continuation
        }

        func resume(_ value: String?) {
            guard !resumed else { return }
            resumed = true
            // Drop the timeout (and the retain cycle through
            // its closure) as soon as either side wins.
            timeoutWorkItem?.cancel()
            timeoutWorkItem = nil
            continuation.resume(returning: value)
        }
    }

    /// evaluateJavaScript with a 5s timeout race. A hung
    /// evaluation (busy/terminated WebContent process) must
    /// not hold refreshInFlight forever and freeze the board:
    /// after 5s the probe proceeds as if the script returned
    /// nothing, and the late completion is dropped. A task
    /// group cannot express this — its scope waits for the
    /// hung child even after cancellation — so the race is a
    /// checked continuation resumed by whichever side first.
    /// Only the string result is carried across; both probe
    /// scripts return a string or nothing.
    private static func evaluateStringWithTimeout(
        _ script: String, in webView: WKWebView
    ) async -> String? {
        await withCheckedContinuation { continuation in
            let race = EvaluationRace(continuation)
            webView.evaluateJavaScript(script) { result, _ in
                let value = result as? String
                MainActor.assumeIsolated { race.resume(value) }
            }
            let timeout = DispatchWorkItem {
                MainActor.assumeIsolated { race.resume(nil) }
            }
            race.timeoutWorkItem = timeout
            DispatchQueue.main.asyncAfter(
                deadline: .now() + 5, execute: timeout
            )
        }
    }

    private static func probe(
        webView: WKWebView, account: Account,
        allowDuringKeyboard: Bool = false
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
        func readSnapshot() async -> [String: Any]? {
            guard let json = await Self.evaluateStringWithTimeout(
                      InjectedScripts.taskProbeSnapshotScript,
                      in: webView
                  ),
                  let data = json.data(using: .utf8),
                  let object = try? JSONSerialization.jsonObject(
                      with: data
                  ) as? [String: Any]
            else {
                return nil
            }
            return object
        }
        // Snapshot first; install the probe only when the page
        // does not have it yet (snapshot script returns null).
        // The old order re-evaluated the full start script —
        // parse included — for every account on every poll even
        // though it early-returns when already running. The
        // first snapshot after installation may still be
        // approximate, as before.
        var object = await readSnapshot()
        // Keyboard rose during the snapshot read: do not
        // evaluate the large probe start script under typing;
        // the next poll installs it.
        if object == nil,
           allowDuringKeyboard
               || !KeyboardActivityCenter.shared.isBusyForPageWork {
            _ = await Self.evaluateStringWithTimeout(
                InjectedScripts.taskProbeStartScript, in: webView
            )
            object = await readSnapshot()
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
                            .foregroundColor(.secondary)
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
                                        .foregroundColor(.primary)
                                        .lineLimit(1)
                                    Text("\(item.accountName) · \(timeText(item.finishedAt))")
                                        .font(.caption)
                                        .foregroundColor(.secondary)
                                }
                            }
                            .buttonStyle(.plain)
                        }
                    }
                }
                Section {
                    Text(store.t("task_board_note"))
                        .font(.footnote)
                        .foregroundColor(.secondary)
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
                        .foregroundColor(.primary)
                        .lineLimit(1)
                    Text(statusText(snapshot.status))
                        .font(.caption)
                        .foregroundColor(.secondary)
                    if !snapshot.summary.isEmpty {
                        Text(snapshot.summary)
                            .font(.caption2)
                            .foregroundColor(.secondary)
                            .lineLimit(2)
                    } else if !snapshot.title.isEmpty, snapshot.status != .notActivated {
                        Text(snapshot.title)
                            .font(.caption2)
                            .foregroundColor(.secondary)
                            .lineLimit(1)
                    }
                }
                Spacer()
                Image(systemName: "chevron.right")
                    .font(.caption)
                    .foregroundColor(.secondary)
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
        let url = URL(string: urlString).flatMap {
            URLPolicy.isMuseHost($0.host) ? $0 : nil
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
