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

    static var currentVersion: String {
        Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String ?? "0"
    }

    /// Returns update info when a strictly newer release exists.
    /// Callers treat nil as "no update or check failed".
    static func check() async -> UpdateInfo? {
        await checkWithStatus().update
    }

    /// True when the check itself succeeded (regardless of update), used to
    /// distinguish "up to date" from "check failed" in settings. A release
    /// whose tag is not a plain numeric version (e.g. "latest") counts as
    /// a failed check, never as "up to date": comparing it numerically
    /// would parse it as [0] and always report no update.
    static func checkWithStatus() async -> (succeeded: Bool, update: UpdateInfo?) {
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
            let (data, response) = try await URLSession.shared.data(for: request)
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
              segments.allSatisfy({ !$0.isEmpty && $0.allSatisfy(\.isNumber) }) else {
            return false
        }
        if parts.count > 1 {
            let prerelease = parts[1]
            guard !prerelease.isEmpty,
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
            let numbers = (parts.first ?? "").split(separator: ".").map { Int($0) ?? 0 }
            let prerelease = parts.count > 1
                ? parts[1].split(separator: ".").map(String.init)
                : []
            return (numbers, prerelease)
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
            if let ai = Int(av), let bi = Int(bv) {
                return ai < bi ? .orderedAscending : .orderedDescending
            }
            // Numeric identifiers sort before alphanumeric ones.
            if Int(av) != nil { return .orderedAscending }
            if Int(bv) != nil { return .orderedDescending }
            return av < bv ? .orderedAscending : .orderedDescending
        }
        return .orderedSame
    }
}
