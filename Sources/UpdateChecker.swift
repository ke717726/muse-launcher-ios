import Foundation

/// Checks the GitHub Releases of this fork's own repository for a newer
/// version. It must not point at the upstream repository: an upstream
/// release would prompt downloading a build without this fork's changes.
/// Failures are silent in `check()` (returns nil); `checkWithStatus()`
/// reports them so settings never claims "up to date" on a failed or
/// unparseable response.
enum UpdateChecker {
    struct UpdateInfo: Equatable {
        var version: String
        var downloadPageURL: URL
    }

    private static let repositoryPath = "ke717726/muse-launcher-ios"
    private static let latestReleaseAPI =
        "https://api.github.com/repos/ke717726/muse-launcher-ios/releases/latest"
    /// Release JSON is a few KB; 1MB is a generous hard cap.
    /// Exceeding it cancels the download immediately instead of
    /// buffering an unbounded (or hostile) body.
    private static let maxResponseBytes = 1024 * 1024

    // In-flight fetch registry, keyed by account (checks
    // with no account under a fixed key). The fetch
    // snapshots the account's proxy configuration, so a
    // proxy/credential/forceProxy change must abort it
    // instead of letting it finish through the old proxy
    // -- or, for a check started direct, keep going direct
    // after the account became force-proxy. Cancellation
    // cancels the URLSession task itself, not just the
    // awaiting caller. ProxyCredentialStore cancels on
    // every password write/block and the edit form cancels
    // on save; other proxy-change paths (import/delete/
    // rollback in AccountStore) must call
    // `cancelInFlight(for:)` alongside their proxyRevision
    // bump.
    private static let inFlightLock = NSLock()
    private static var inFlight: [String: [UUID: @Sendable () -> Void]] = [:]

    static func cancelInFlight(for accountID: UUID) {
        inFlightLock.lock()
        let closures = inFlight.removeValue(
            forKey: accountID.uuidString
        )?.values.map { $0 } ?? []
        inFlightLock.unlock()
        closures.forEach { $0() }
    }

    static func cancelAllInFlight() {
        inFlightLock.lock()
        let closures = inFlight.values.flatMap { $0.values }
        inFlight.removeAll()
        inFlightLock.unlock()
        closures.forEach { $0() }
    }

    private static func registerInFlight(
        accountID: UUID?,
        cancel: @escaping @Sendable () -> Void
    ) -> (key: String, token: UUID) {
        let key = accountID?.uuidString ?? "unscoped"
        let token = UUID()
        inFlightLock.lock()
        inFlight[key, default: [:]][token] = cancel
        inFlightLock.unlock()
        return (key, token)
    }

    private static func unregisterInFlight(
        key: String, token: UUID
    ) {
        inFlightLock.lock()
        inFlight[key]?.removeValue(forKey: token)
        if inFlight[key]?.isEmpty == true {
            inFlight.removeValue(forKey: key)
        }
        inFlightLock.unlock()
    }

    static var currentVersion: String {
        let raw = Bundle.main
            .infoDictionary?["CFBundleShortVersionString"] as? String ?? "0"
        return String(raw.prefix(64))
    }

    /// Returns update info when a strictly newer release exists.
    /// Callers treat nil as "no update or check failed".
    /// Callback core (P1-5): the launch path calls this from
    /// GCD, so no Task/continuation is created to start a
    /// check. Completion always runs on the main queue.
    static func check(
        account: Account?,
        completion: @escaping @Sendable (UpdateInfo?) -> Void
    ) {
        checkWithStatus(account: account) { _, update in
            completion(update)
        }
    }

    /// Async shell over the callback core for existing
    /// await callers (settings). Polls a concrete result
    /// box instead of bridging with a continuation, so the
    /// whole check path stays continuation-free. A
    /// cancelled caller returns failure early; the fetch
    /// itself keeps running under the in-flight registry
    /// (a proxy change still cancels it) and its late
    /// result is discarded.
    static func check(account: Account?) async -> UpdateInfo? {
        await checkWithStatus(account: account).update
    }

    /// True when the check itself succeeded (regardless of update), used to
    /// distinguish "up to date" from "check failed" in settings. A release
    /// whose tag is not a plain numeric version (e.g. "latest") counts as
    /// a failed check, never as "up to date": comparing it numerically
    /// would parse it as [0] and always report no update.
    static func checkWithStatus(
        account: Account?,
        completion: @escaping @Sendable (Bool, UpdateInfo?) -> Void
    ) {
        // Completion always on the main queue, including
        // the synchronous validation failures below, so UI
        // callers can touch state directly in the callback.
        let deliver: @Sendable (Bool, UpdateInfo?) -> Void = {
            succeeded, update in
            DispatchQueue.main.async {
                completion(succeeded, update)
            }
        }
        guard isValidVersion(normalize(currentVersion)) else {
            deliver(false, nil)
            return
        }
        fetchLatestRelease(account: account) { latest in
            guard let latest else {
                deliver(false, nil)
                return
            }
            if Self.compare(latest.version, Self.currentVersion)
                == .orderedDescending {
                deliver(true, latest)
            } else {
                deliver(true, nil)
            }
        }
    }

    static func checkWithStatus(account: Account?) async -> (succeeded: Bool, update: UpdateInfo?) {
        let box = CheckResultBox()
        checkWithStatus(account: account) { succeeded, update in
            box.store(succeeded: succeeded, update: update)
        }
        while true {
            if let result = box.poll() { return result }
            if Task.isCancelled { return (false, nil) }
            try? await Task.sleep(nanoseconds: 200_000_000)
        }
    }

    /// Concrete result box for the async shell above
    /// (no generic box, no continuation).
    private final class CheckResultBox: @unchecked Sendable {
        private let lock = NSLock()
        private var result: (Bool, UpdateInfo?)?

        func store(succeeded: Bool, update: UpdateInfo?) {
            lock.lock()
            if result == nil { result = (succeeded, update) }
            lock.unlock()
        }

        func poll() -> (Bool, UpdateInfo?)? {
            lock.lock()
            defer { lock.unlock() }
            return result
        }
    }

    /// Completion runs on the session delegate queue (or
    /// synchronously for the pre-session failures);
    /// `checkWithStatus` re-hops to the main queue.
    private static func fetchLatestRelease(
        account: Account?,
        completion: @escaping @Sendable (UpdateInfo?) -> Void
    ) {
        guard let url = URL(string: latestReleaseAPI) else {
            completion(nil)
            return
        }
        var request = URLRequest(url: url)
        request.setValue("application/vnd.github+json", forHTTPHeaderField: "Accept")
        request.timeoutInterval = 15
        // Register for cancellation BEFORE building the
        // proxy configuration: a proxy change landing while
        // the Keychain password is read must still abort
        // this check, and a delegate cancelled before its
        // task exists makes `fetch` return nil without
        // ever creating the task.
        let delegate = CappedFetchDelegate(maxBytes: maxResponseBytes)
        let registration = registerInFlight(accountID: account?.id) {
            delegate.cancel()
        }
        // Unregistered exactly once on every exit below:
        // synchronously for the pre-session failures, in
        // the fetch completion otherwise.
        let unregister: @Sendable () -> Void = {
            Self.unregisterInFlight(
                key: registration.key, token: registration.token
            )
        }
        // Through the selected account's proxy when it has one
        // (fail-closed if the proxy config is invalid/unusable
        // or the account forces a proxy it does not have): a
        // direct fetch would leak the real IP / bypass
        // force-proxy. A retained invalid proxy therefore
        // blocks the check exactly like it blocks loading.
        // (No account at all is the one direct case: there
        // is no account proxy/forceProxy to honour, and a
        // fresh install must still be able to check. Callers
        // must pass the selected account whenever one
        // exists.)
        let configuration = URLSessionConfiguration.ephemeral
        configuration.httpCookieStorage = nil
        configuration.httpShouldSetCookies = false
        configuration.timeoutIntervalForResource = 20
        if let account, let settings = account.proxySettings {
            // passwordState: an unreadable Keychain password
            // fails the check closed instead of fetching
            // unauthenticated through the proxy (or direct).
            guard case .success(let proxy) = settings.makeConfiguration(
                passwordState: ProxyCredentialStore.passwordState(
                    for: account.id
                )
            ) else {
                unregister()
                completion(nil)
                return
            }
            configuration.proxyConfigurations = [proxy]
        } else if account?.forceProxy == true {
            unregister()
            completion(nil)
            return
        }
        let session = URLSession(
            configuration: configuration, delegate: delegate,
            delegateQueue: nil
        )
        delegate.fetch(session: session, request: request) { data in
            session.finishTasksAndInvalidate()
            unregister()
            completion(Self.parseLatestRelease(data))
        }
    }

    private static func parseLatestRelease(
        _ data: Data?
    ) -> UpdateInfo? {
        guard let data,
              let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              // /releases/latest already excludes drafts and
              // prereleases; reject explicitly anyway so a
              // changed/foreign response can never offer one.
              object["draft"] as? Bool != true,
              object["prerelease"] as? Bool != true,
              let tag = object["tag_name"] as? String, tag.count <= 128,
              let page = object["html_url"] as? String, page.count <= 2048,
              let pageURL = URL(string: page),
              // Only ever offer a download page from this repository.
              pageURL.scheme == "https",
              pageURL.host == "github.com",
              pageURL.user == nil, pageURL.password == nil,
              pageURL.port == nil,
              pageURL.path.hasPrefix("/\(repositoryPath)/") else {
            return nil
        }
        let version = normalize(tag)
        guard isValidVersion(version) else { return nil }
        return UpdateInfo(version: version, downloadPageURL: pageURL)
    }

    /// Delegate fetch with three hard gates, all enforced by
    /// cancelling the task (not merely ignoring the result):
    /// redirects only to https://api.github.com (max 5 hops),
    /// non-200 responses abort before the body, and the body is
    /// capped at `maxBytes` -- a declared Content-Length over
    /// the cap aborts at header time, otherwise the chunk that
    /// crosses the cap cancels the download.
    // @unchecked Sendable: completion/task/finished are
    // lock-guarded; data/hops are touched only on the
    // session's serial delegate queue.
    private final class CappedFetchDelegate: NSObject,
        URLSessionDataDelegate, @unchecked Sendable {
        private let maxBytes: Int
        private var data = Data()
        private var hops = 0
        private var completion: (@Sendable (Data?) -> Void)?
        private var earlyResult: Data??
        private var finished = false
        private let lock = NSLock()

        init(maxBytes: Int) {
            self.maxBytes = maxBytes
        }

        private var task: URLSessionDataTask?

        /// Callback fetch (P1-5): no continuation anywhere
        /// in the check path. External cancellation still
        /// arrives via the in-flight registry cancel(),
        /// which cancels the URLSession task and finishes
        /// nil through didCompleteWithError/finish.
        /// Completion runs on the delegate queue, or
        /// synchronously when cancellation already latched
        /// a result before the fetch started.
        func fetch(
            session: URLSession, request: URLRequest,
            completion: @escaping @Sendable (Data?) -> Void
        ) {
            lock.lock()
            if finished {
                // Cancellation landed before the fetch
                // started; deliver the stored result
                // instead of creating the task.
                let result = earlyResult ?? nil
                earlyResult = nil
                lock.unlock()
                completion(result)
                return
            }
            self.completion = completion
            let task = session.dataTask(with: request)
            self.task = task
            lock.unlock()
            task.resume()
        }

        /// External cancellation (proxy changed mid-check):
        /// cancels the URLSession task itself and resolves
        /// the fetch as failed. Safe before `fetch` runs --
        /// `finish` latches, so the task is never created.
        func cancel() {
            lock.lock()
            let task = self.task
            lock.unlock()
            task?.cancel()
            finish(nil)
        }

        private func finish(_ result: Data?) {
            lock.lock()
            guard !finished else {
                lock.unlock()
                return
            }
            finished = true
            let completion = self.completion
            self.completion = nil
            if completion == nil {
                earlyResult = result
            }
            lock.unlock()
            completion?(result)
        }

        func urlSession(
            _ session: URLSession, task: URLSessionTask,
            willPerformHTTPRedirection response: HTTPURLResponse,
            newRequest request: URLRequest,
            completionHandler: @escaping (URLRequest?) -> Void
        ) {
            hops += 1
            guard hops <= 5, let url = request.url,
                  url.scheme == "https",
                  url.host == "api.github.com",
                  url.user == nil, url.password == nil,
                  url.port == nil else {
                completionHandler(nil)
                return
            }
            completionHandler(request)
        }

        func urlSession(
            _ session: URLSession, dataTask: URLSessionDataTask,
            didReceive response: URLResponse,
            completionHandler: @escaping (URLSession.ResponseDisposition) -> Void
        ) {
            guard let http = response as? HTTPURLResponse,
                  http.statusCode == 200,
                  response.expectedContentLength <= Int64(maxBytes)
            else {
                completionHandler(.cancel)
                finish(nil)
                return
            }
            completionHandler(.allow)
        }

        func urlSession(
            _ session: URLSession, dataTask: URLSessionDataTask,
            didReceive chunk: Data
        ) {
            guard chunk.count <= maxBytes - data.count else {
                dataTask.cancel()
                finish(nil)
                return
            }
            data.append(chunk)
        }

        func urlSession(
            _ session: URLSession, task: URLSessionTask,
            didCompleteWithError error: Error?
        ) {
            finish(error == nil ? data : nil)
        }
    }

    /// Strips a leading "v"/"V" (only when a digit follows, so a tag like
    /// "version2" is left intact and then rejected) and any "+build" suffix.
    static func normalize(_ version: String) -> String {
        var result = version.trimmingCharacters(in: .whitespacesAndNewlines)
        if let first = result.first, first == "v" || first == "V",
           result.dropFirst().first.map({
               $0.isASCII && $0.isNumber
           }) == true {
            result.removeFirst()
        }
        if let plus = result.firstIndex(of: "+") {
            result = String(result[..<plus])
        }
        return result
    }

    /// A plain numeric version: dot-separated numbers, optionally followed
    /// by a "-prerelease" suffix of dot-separated alphanumerics/hyphens.
    /// Anything else ("latest", "release-1.2", "") is not a version.
    /// Segments are length-capped so comparison can never overflow
    /// Int (a 30-digit segment used to parse as 0 and compare as
    /// older than everything).
    static func isValidVersion(_ version: String) -> Bool {
        let parts = version.split(separator: "-", maxSplits: 1,
                                  omittingEmptySubsequences: false)
        guard let core = parts.first, !core.isEmpty else { return false }
        let segments = core.split(separator: ".", omittingEmptySubsequences: false)
        guard !segments.isEmpty, segments.count <= 8,
              segments.allSatisfy({
                  !$0.isEmpty && $0.count <= 9
                      && $0.allSatisfy({ $0.isASCII && $0.isNumber })
              }) else {
            return false
        }
        if parts.count > 1 {
            let prerelease = parts[1]
            guard !prerelease.isEmpty, prerelease.count <= 64,
                  prerelease.allSatisfy({
                      $0.isASCII && ($0.isLetter || $0.isNumber || $0 == "." || $0 == "-")
                  }) else {
                return false
            }
        }
        return true
    }

    /// Numeric segment comparison; a release version beats a prerelease
    /// of the same numbers (e.g. 1.2.0 > 1.2.0-beta), and prereleases
    /// compare segment by segment (beta.2 < beta.10). Both sides are
    /// normalized first, so a "v" prefix or "+build" suffix on either
    /// side (release tag or bundle version) cannot skew the result.
    /// CI publishes releases under a plain numeric tag ("v1.5.3")
    /// matching MARKETING_VERSION; see .github/workflows/build.yml.
    static func compare(_ lhs: String, _ rhs: String) -> ComparisonResult {
        func split(_ version: String) -> (numbers: [Int], prerelease: [String]) {
            let parts = normalize(version).split(
                separator: "-", maxSplits: 1, omittingEmptySubsequences: false
            )
            // "".split(...) is empty; never subscript it.
            let numbers = (parts.first ?? "").split(separator: ".")
                .map { Int($0) ?? 0 }
            let prerelease = parts.count > 1
                ? parts[1].split(separator: ".").map(String.init)
                : []
            return (numbers, prerelease)
        }
        // Numeric prerelease identifiers compare by value without
        // Int overflow: strip leading zeros, longer wins, then
        // lexicographic.
        func compareNumeric(_ a: String, _ b: String) -> ComparisonResult? {
            guard a.allSatisfy({ $0.isASCII && $0.isNumber }),
                  b.allSatisfy({ $0.isASCII && $0.isNumber }),
                  !a.isEmpty, !b.isEmpty else { return nil }
            let na = String(a.drop(while: { $0 == "0" }))
            let nb = String(b.drop(while: { $0 == "0" }))
            if na.count != nb.count {
                return na.count < nb.count
                    ? .orderedAscending : .orderedDescending
            }
            if na == nb { return .orderedSame }
            return na < nb ? .orderedAscending : .orderedDescending
        }
        let a = split(lhs)
        let b = split(rhs)
        let count = max(a.numbers.count, b.numbers.count)
        for index in 0..<count {
            let av = index < a.numbers.count ? a.numbers[index] : 0
            let bv = index < b.numbers.count ? b.numbers[index] : 0
            if av != bv {
                return av < bv ? .orderedAscending : .orderedDescending
            }
        }
        if a.prerelease.isEmpty || b.prerelease.isEmpty {
            if a.prerelease.isEmpty == b.prerelease.isEmpty { return .orderedSame }
            return a.prerelease.isEmpty ? .orderedDescending : .orderedAscending
        }
        for index in 0..<max(a.prerelease.count, b.prerelease.count) {
            if index >= a.prerelease.count { return .orderedAscending }
            if index >= b.prerelease.count { return .orderedDescending }
            let av = a.prerelease[index]
            let bv = b.prerelease[index]
            if av == bv { continue }
            if let numeric = compareNumeric(av, bv) {
                return numeric
            }
            // Numeric identifiers sort before alphanumeric ones.
            if av.allSatisfy({ $0.isASCII && $0.isNumber }) {
                return .orderedAscending
            }
            if bv.allSatisfy({ $0.isASCII && $0.isNumber }) {
                return .orderedDescending
            }
            return av < bv ? .orderedAscending : .orderedDescending
        }
        return .orderedSame
    }
}
