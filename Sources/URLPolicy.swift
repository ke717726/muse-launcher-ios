import Foundation

/// Host/scheme classification for in-app vs external navigation.
/// Conservative rules: a host is trusted only when it is exactly the domain
/// or a proper subdomain of it, so look-alikes such as `evilmuse.ai` or
/// `muse.ai.evil.example` never match.
enum URLPolicy {
    static let homeURL = URL(string: "https://muse.ai")
        ?? URL(fileURLWithPath: "/")

    /// Schemes allowed to load inside the web view. Plain
    /// `http` is deliberately absent: Info.plist grants no ATS
    /// exception (NSAllowsArbitraryLoads /
    /// NSAllowsArbitraryLoadsInWebContent both false), so a
    /// cleartext load would be blocked by ATS anyway. Policy
    /// and ATS must agree -- http navigations/downloads are
    /// upgraded to https by the navigation delegate (see
    /// upgradedHTTPSURL) instead of being allowed here and
    /// then failing silently at the network layer, and they
    /// are never handed to Safari, which would drop the
    /// per-account proxy/data-store isolation.
    static let inAppSchemes: Set<String> = ["https", "about", "blob", "data", "javascript"]

    /// https version of a cleartext http URL, or nil when the
    /// URL is not http or has no host to upgrade. An explicit
    /// port 80 is dropped (it is the http default, not an
    /// https endpoint); any other explicit port is kept.
    static func upgradedHTTPSURL(_ url: URL) -> URL? {
        guard url.scheme?.lowercased() == "http",
              let host = url.host, !host.isEmpty,
              var components = URLComponents(
                  url: url, resolvingAgainstBaseURL: false
              ) else {
            return nil
        }
        components.scheme = "https"
        if components.port == 80 {
            components.port = nil
        }
        return components.url
    }

    /// Frames allowed to stream blob:/data: downloads to
    /// native code: https main frames only (the caller checks
    /// isMainFrame). Muse and external sites alike -- the
    /// injected hook additionally requires a trusted user
    /// gesture on external hosts, and native caps (32 MiB,
    /// concurrency, filename sanitising) bound a page that
    /// posts fabricated transfers directly. Cleartext http
    /// frames never qualify: they cannot load under ATS and
    /// are upgraded to https before they could run script.
    static func isBlobDownloadFrameURL(_ url: URL?) -> Bool {
        guard let url, url.scheme?.lowercased() == "https",
              let host = url.host, !host.isEmpty else {
            return false
        }
        return true
    }

    private static let museDomains = ["muse.ai"]
    /// Identity / sign-in domains that must stay in-app so the account's
    /// isolated data store keeps the whole login flow.
    private static let authDomains = [
        "muse.ai",
        "meta.ai",
        "meta.com",
        "facebook.com",
        "instagram.com",
        "accounts.google.com",
        "appleid.apple.com"
    ]
    /// Origins allowed media-capture permission without a prompt.
    private static let mediaTrustedDomains = [
        "muse.ai",
        "meta.ai",
        "metaaiusercontent.com",
        "ecto1usercontent.com"
    ]

    static func hostMatches(_ host: String, domains: [String]) -> Bool {
        let normalized = host.lowercased()
        return domains.contains { domain in
            normalized == domain || normalized.hasSuffix("." + domain)
        }
    }

    static func isMuseHost(_ host: String?) -> Bool {
        guard let host else { return false }
        return hostMatches(host, domains: museDomains)
    }

    static func isAuthHost(_ host: String?) -> Bool {
        guard let host else { return false }
        return hostMatches(host, domains: authDomains)
    }

    /// Meta hosts where the signed-in account email may be
    /// displayed (verified on device: the email lives on a Meta
    /// Account page, not anywhere on muse.ai; the exact page was
    /// seen under auth.meta.com, outside the old exact-host
    /// accounts-center list). Covers meta.com and every subdomain
    /// (www, auth, accountscenter, ...) plus the facebook /
    /// instagram accounts-center hosts — deliberately not all of
    /// facebook.com / instagram.com, where a DOM email scan could
    /// harvest unrelated addresses.
    static func isMetaIdentityHost(_ host: String?) -> Bool {
        guard let host else { return false }
        return hostMatches(
            host,
            domains: [
                "meta.com",
                "accountscenter.facebook.com",
                "accountscenter.instagram.com",
            ]
        )
    }

    static func isMediaTrustedHost(_ host: String?) -> Bool {
        guard let host else { return false }
        return hostMatches(host, domains: mediaTrustedDomains)
    }

    /// True when the page is a regular external site (not Muse, not a
    /// sign-in flow) and the "return" bar should be shown.
    /// Display classification only, not a load permission:
    /// http is listed so the return bar would still show if a
    /// cleartext URL ever became the current URL, even though
    /// inAppSchemes no longer lets http load (it is upgraded
    /// to https first).
    static func isExternalPage(_ url: URL?) -> Bool {
        guard let url, let scheme = url.scheme?.lowercased(),
              scheme == "http" || scheme == "https" else {
            return false
        }
        return !isMuseHost(url.host) && !isAuthHost(url.host)
    }
}
