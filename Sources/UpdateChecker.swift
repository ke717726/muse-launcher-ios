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

    /// Dedicated session instead of URLSession.shared (67) so
    /// cellular access is explicit: allowsCellularAccess /
    /// allowsExpensiveNetworkAccess /
    /// allowsConstrainedNetworkAccess all true (the update
    /// check must work on cellular and in Low Data Mode --
    /// it is a few KB and user-visible in settings).
    /// waitsForConnectivity rides out a brief connectivity
    /// gap (e.g. Wi-Fi -> cellular handover) instead of
    /// failing instantly; the 30 s resource timeout caps the
    /// total wait so the settings check can never hang.
    private static let session: URLSession = {
        let configuration = URLSessionConfiguration.default
        configuration.allowsCellularAccess = true
        configuration.allowsExpensiveNetworkAccess = true
        configuration.allowsConstrainedNetworkAccess = true
        configuration.waitsForConnectivity = true
        configuration.timeoutIntervalForResource = 30
        return URLSession(configuration: configuration)
    }()

    private static let repositoryPath = "ke717726/muse-launcher-ios"
    private static let latestReleaseAPI =
        "https://api.github.com/repos/ke717726/muse-launcher-ios/releases/latest"

    static var currentVersion: String {
        Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String ?? "0"
    }

    /// "1.5.8 (69)" for the About row: marketing version
    /// plus build number, so support reports name the exact
    /// build instead of only the marketing version.
    static var displayVersion: String {
        let build = Bundle.main.infoDictionary?[
            "CFBundleVersion"
        ] as? String ?? ""
        return build.isEmpty
            ? currentVersion
            : "\(currentVersion) (\(build))"
    }

    /// Returns update info when a strictly newer release exists.
    /// Callers treat nil as "no update or check failed".
    static func check() async -> UpdateInfo? {
        await checkWithStatus().update
    }

    /// In-flight check, shared by concurrent callers (launch
    /// check + settings check racing used to issue two GitHub
    /// requests). Guarded by a lock because check() is
    /// nonisolated; the lock is only ever held in the
    /// synchronous claim/clear helpers, never across an await.
    private static let inFlightLock = NSLock()
    private static var inFlightCheck:
        (token: UUID,
         task: Task<(succeeded: Bool, update: UpdateInfo?), Never>)?

    private static func claimInFlightCheck()
        -> (token: UUID,
            task: Task<(succeeded: Bool, update: UpdateInfo?), Never>) {
        inFlightLock.lock()
        defer { inFlightLock.unlock() }
        if let inFlightCheck {
            return inFlightCheck
        }
        let claim = (
            token: UUID(),
            task: Task { await performCheckWithStatus() }
        )
        inFlightCheck = claim
        return claim
    }

    private static func clearInFlightCheck(token: UUID) {
        inFlightLock.lock()
        defer { inFlightLock.unlock() }
        // Token compare: an awaiter of a finished check must
        // not drop a newer check's dedupe entry.
        if inFlightCheck?.token == token {
            inFlightCheck = nil
        }
    }

    /// True when the check itself succeeded (regardless of update), used to
    /// distinguish "up to date" from "check failed" in settings. A release
    /// whose tag is not a plain numeric version (e.g. "latest") counts as
    /// a failed check, never as "up to date": comparing it numerically
    /// would parse it as [0] and always report no update.
    static func checkWithStatus() async -> (succeeded: Bool, update: UpdateInfo?) {
        let claim = claimInFlightCheck()
        let result = await claim.task.value
        clearInFlightCheck(token: claim.token)
        return result
    }

    private static func performCheckWithStatus()
        async -> (succeeded: Bool, update: UpdateInfo?) {
        guard isValidVersion(normalize(currentVersion)),
              let latest = await fetchLatestRelease() else {
            return (false, nil)
        }
        if compare(latest.version, currentVersion) == .orderedDescending {
            return (true, latest)
        }
        return (true, nil)
    }

    private static func fetchLatestRelease() async -> UpdateInfo? {
        guard let url = URL(string: latestReleaseAPI) else { return nil }
        var request = URLRequest(url: url)
        request.setValue("application/vnd.github+json", forHTTPHeaderField: "Accept")
        request.timeoutInterval = 15
        do {
            let (data, response) = try await session.data(for: request)
            guard let http = response as? HTTPURLResponse, http.statusCode == 200,
                  let object = try JSONSerialization.jsonObject(with: data) as? [String: Any],
                  let tag = object["tag_name"] as? String,
                  let page = object["html_url"] as? String,
                  let pageURL = URL(string: page),
                  // Only ever offer a download page from this repository.
                  pageURL.scheme == "https",
                  pageURL.host == "github.com",
                  pageURL.path.hasPrefix("/\(repositoryPath)/") else {
                return nil
            }
            let version = normalize(tag)
            guard isValidVersion(version) else { return nil }
            return UpdateInfo(version: version, downloadPageURL: pageURL)
        } catch {
            return nil
        }
    }

    /// Strips a leading "v"/"V" (only when a digit follows, so a tag like
    /// "version2" is left intact and then rejected) and any "+build" suffix.
    static func normalize(_ version: String) -> String {
        var result = version.trimmingCharacters(in: .whitespacesAndNewlines)
        if let first = result.first, first == "v" || first == "V",
           result.dropFirst().first?.isNumber == true {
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
    static func isValidVersion(_ version: String) -> Bool {
        let parts = version.split(separator: "-", maxSplits: 1,
                                  omittingEmptySubsequences: false)
        guard let core = parts.first, !core.isEmpty else { return false }
        let segments = core.split(separator: ".", omittingEmptySubsequences: false)
        guard !segments.isEmpty,
              segments.allSatisfy({ !$0.isEmpty && $0.allSatisfy {
                  $0.isASCII && $0.isNumber
              } }) else {
            return false
        }
        if parts.count > 1 {
            let prerelease = parts[1]
            guard !prerelease.isEmpty,
                  prerelease.split(
                      separator: ".",
                      omittingEmptySubsequences: false
                  ).allSatisfy({ !$0.isEmpty }),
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
        func split(_ version: String) -> (numbers: [String], prerelease: [String]) {
            let parts = normalize(version).split(
                separator: "-", maxSplits: 1, omittingEmptySubsequences: false
            )
            // "".split(...) is empty; never subscript it.
            // Segments stay strings: converting to Int would
            // overflow (and silently read as 0) on a hostile
            // tag like 99999999999999999999.0.
            let numbers = (parts.first ?? "").split(separator: ".").map(String.init)
            let prerelease = parts.count > 1
                ? parts[1].split(separator: ".").map(String.init)
                : []
            return (numbers, prerelease)
        }
        let a = split(lhs)
        let b = split(rhs)
        let count = max(a.numbers.count, b.numbers.count)
        for index in 0..<count {
            let av = index < a.numbers.count ? a.numbers[index] : "0"
            let bv = index < b.numbers.count ? b.numbers[index] : "0"
            let order = compareNumericSegments(av, bv)
            if order != .orderedSame {
                return order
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
            let aNumeric = isNumericSegment(av)
            let bNumeric = isNumericSegment(bv)
            if aNumeric, bNumeric {
                let order = compareNumericSegments(av, bv)
                if order != .orderedSame { return order }
                continue
            }
            // Numeric identifiers sort before alphanumeric ones.
            if aNumeric { return .orderedAscending }
            if bNumeric { return .orderedDescending }
            return av < bv ? .orderedAscending : .orderedDescending
        }
        return .orderedSame
    }

    /// ASCII-digit segment (the only numeric form a valid
    /// version carries; Int() also accepted a leading "+",
    /// which isValidVersion already rejects).
    private static func isNumericSegment(_ segment: String) -> Bool {
        !segment.isEmpty && segment.allSatisfy { $0.isASCII && $0.isNumber }
    }

    /// Numeric comparison of digit strings of any length:
    /// strip leading zeros, longer wins, equal lengths
    /// compare lexicographically. No Int conversion, so a
    /// segment past Int.max orders correctly instead of
    /// overflowing to a fallback. Non-digit input (only
    /// reachable by calling compare() on an invalid version)
    /// still gets a deterministic order from the same rules.
    private static func compareNumericSegments(
        _ lhs: String, _ rhs: String
    ) -> ComparisonResult {
        func stripped(_ segment: String) -> Substring {
            var rest = segment[...]
            while rest.count > 1, rest.first == "0" {
                rest = rest.dropFirst()
            }
            return rest
        }
        let a = stripped(lhs)
        let b = stripped(rhs)
        if a.count != b.count {
            return a.count < b.count ? .orderedAscending : .orderedDescending
        }
        if a == b { return .orderedSame }
        return a < b ? .orderedAscending : .orderedDescending
    }
}
