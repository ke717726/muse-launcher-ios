import Foundation
import MetricKit
import os
import SwiftUI

@main
struct MuseLauncherApp: App {
    @StateObject private var accountStore: AccountStore
    @StateObject private var webViewStore: WebViewStore
    private let initialSnapshot: AccountListSnapshot?

    init() {
        AppMetrics.beginColdStart()
        AppMetrics.startMetricKit()
        #if DEBUG
        if ProcessInfo.processInfo.environment["ML_SELFTEST"]
            == "1" {
            let failures = PureLogicSelfTests.run()
            assert(
                failures.isEmpty,
                "PureLogicSelfTests failed: \(failures)"
            )
        }
        #endif
        // SwiftUI creates the App on the main thread. Both stores are
        // @MainActor-isolated; constructing them inside assumeIsolated
        // makes the executor requirement explicit instead of relying on
        // an implicit nonisolated call into isolated initializers.
        let stores = MainActor.assumeIsolated {
            // Preconnect BEFORE the deferred account load
            // (56 P2-17): DNS/TLS warm-up then overlaps store
            // load + first-frame work instead of queueing
            // behind it. muse.ai only (api host dropped).
            ColdStartPreconnect.runOnce()
            let accountStore = AccountStore()
            // AccountStore loads deferred (1.5.8 (69)): the
            // skeleton account comes from the bounded
            // cold-start snapshot, not the placeholder store.
            // F-04: this is the ONLY synchronous cold-start
            // snapshot read; the whole snapshot is handed to
            // ContentView, whose init used to re-read the
            // same <=512KB file on the main thread.
            return (
                accountStore, WebViewStore(),
                ColdStartCache.load()
            )
        }
        _accountStore = StateObject(wrappedValue: stores.0)
        _webViewStore = StateObject(wrappedValue: stores.1)
        initialSnapshot = stores.2
    }

    var body: some Scene {
        WindowGroup {
            ContentView(
                accountStore: accountStore,
                webViewStore: webViewStore,
                initialSnapshot: initialSnapshot
            )
            .onAppear { AppMetrics.endColdStart() }
            .onOpenURL { url in
                guard url.isFileURL,
                      url.pathExtension.lowercased()
                          == "musecred" else { return }
                let scoped =
                    url.startAccessingSecurityScopedResource()
                defer {
                    if scoped {
                        url.stopAccessingSecurityScopedResource()
                    }
                }
                guard let data = ZipArchive.readBounded(
                    url: url,
                    limit: CredentialArchive.maxFileLength
                ), !data.isEmpty else { return }
                ExternalCredentialInbox.pendingData = data
                NotificationCenter.default.post(
                    name: ExternalCredentialInbox.arrived,
                    object: nil)
            }
        }
    }
}

// MARK: - P0-2 metrics (OSSignposter + MetricKit)
//
// Signpost intervals only; no payloads, no account ids, no URLs
// ever leave the process. MetricKit payloads are summarised to
// counts in the unified log (subsystem below) and dropped --
// nothing is uploaded, persisted, or shown in UI. The subscriber
// is a process-lifetime singleton registered once at launch;
// MXMetricManager holds subscribers weakly, so the static
// reference is what keeps it alive (documented MetricKit
// lifecycle), and it is never removed because the app has no
// metrics opt-out surface to honour.
enum AppMetrics {
    static let signposter = OSSignposter(
        subsystem: "com.misskey24.muselauncher",
        category: "performance"
    )
    private static let logger = Logger(
        subsystem: "com.misskey24.muselauncher",
        category: "metrickit"
    )
    private static let lock = NSLock()
    // Keyed by interval name (+ optional account UUID string for
    // per-page intervals). OSSignpostIntervalState is not
    // Sendable-annotated; every access is under `lock`.
    private static var openIntervals: [String: OSSignpostIntervalState] = [:]
    private static var coldStartEnded = false
    private static var metricKitSubscriber: MetricKitSubscriber?

    static func begin(_ name: StaticString, key: String? = nil) {
        let id = signposter.makeSignpostID()
        let state = signposter.beginInterval(name, id: id)
        lock.lock()
        // A re-begin for the same key (rebuild, re-switch)
        // supersedes the old interval: end it first so
        // Instruments never shows an unbalanced pair.
        if let old = openIntervals[key ?? "\(name)"] {
            signposter.endInterval(name, old)
        }
        openIntervals[key ?? "\(name)"] = state
        lock.unlock()
    }

    static func end(_ name: StaticString, key: String? = nil) {
        lock.lock()
        let state = openIntervals.removeValue(
            forKey: key ?? "\(name)"
        )
        lock.unlock()
        if let state {
            signposter.endInterval(name, state)
        }
    }

    /// Point event (no interval pairing, no payload: names
    /// are static and never carry account ids or URLs).
    static func event(_ name: StaticString) {
        signposter.emitEvent(name)
    }

    static func beginColdStart() {
        begin("ColdStartToFirstFrame")
    }

    static func endColdStart() {
        lock.lock()
        let already = coldStartEnded
        coldStartEnded = true
        lock.unlock()
        if !already { end("ColdStartToFirstFrame") }
    }

    static func startMetricKit() {
        lock.lock()
        defer { lock.unlock() }
        guard metricKitSubscriber == nil else { return }
        let subscriber = MetricKitSubscriber(logger: logger)
        metricKitSubscriber = subscriber
        MXMetricManager.shared.add(subscriber)
    }
}

private final class MetricKitSubscriber: NSObject,
    MXMetricManagerSubscriber {
    private let logger: Logger

    init(logger: Logger) {
        self.logger = logger
        super.init()
    }

    // Daily aggregated metrics: launch + memory (the closest
    // MetricKit surface to jetsam pressure; there is no direct
    // jetsam diagnostic) + hang time. Counts/averages only.
    func didReceive(_ payloads: [MXMetricPayload]) {
        for payload in payloads {
            let launch = payload.applicationLaunchMetrics
            let memory = payload.memoryMetrics
            let hang = payload.applicationResponsivenessMetrics
            logger.notice(
                "metrickit payload launchBuckets=\(launch?.histogrammedTimeToFirstDraw.totalBucketCount ?? 0, privacy: .public) peakMemoryMB=\(memory?.peakMemoryUsage.converted(to: .megabytes).value ?? 0, privacy: .public) hangBuckets=\(hang?.histogrammedApplicationHangTime.totalBucketCount ?? 0, privacy: .public)"
            )
        }
    }

    // Diagnostics (hang / crash / CPU / disk-write exceptions),
    // delivered on a later launch. Counts only, never the
    // call-stack trees (they can carry file paths).
    func didReceive(_ payloads: [MXDiagnosticPayload]) {
        for payload in payloads {
            logger.notice(
                "metrickit diagnostics hang=\(payload.hangDiagnostics?.count ?? 0, privacy: .public) crash=\(payload.crashDiagnostics?.count ?? 0, privacy: .public) cpu=\(payload.cpuExceptionDiagnostics?.count ?? 0, privacy: .public) diskWrite=\(payload.diskWriteExceptionDiagnostics?.count ?? 0, privacy: .public)"
            )
        }
    }
}
